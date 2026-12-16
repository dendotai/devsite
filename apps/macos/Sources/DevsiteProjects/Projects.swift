// This machine's projects: which dev server each name opens, whether it is live, and the state file that keeps them.
import DevsiteForwarding
import DevsiteMachine
import DevsiteNodeApi
import Foundation
import NIOConcurrencyHelpers
import NIOCore

/// A dev server that starts, as its client tells the node.
package struct DevServerStart: Sendable {
    /// The package.json name of the project, for the offline page.
    let project: String
    let port: Int
    let folder: String
    let devsiteVersion: String
    /// nil from a client that does not send it: then only the dev server's port tells whether it runs.
    let pid: Int?
    /// The npm values of the dev server's process, which only it can read.
    let npmEnv: [String: String]

    package init(
        project: String, port: Int, folder: String, devsiteVersion: String, pid: Int?, npmEnv: [String: String],
    ) {
        self.project = project
        self.port = port
        self.folder = folder
        self.devsiteVersion = devsiteVersion
        self.pid = pid
        self.npmEnv = npmEnv
    }
}

/// A start the state file holds. earlier: the dev server that gets the name back when this one ends.
package struct Started: Sendable {
    package let project: Project
    package let earlier: Project?
}

/// A call from another module may come from any thread: a read gives the projects as the last change left them, and a change hops to `loop`. The internal calls that read or change the state run on `loop` alone.
package final class Projects: Sendable {
    let loop: EventLoop
    let env: [String: String]
    /// On the loop alone, as the box stops the program on access from another thread. Each change goes through `keep`.
    let state: NIOLoopBoundBox<SavedState>
    /// The watch on each dev server's process, on the loop alone too.
    let processWatches: NIOLoopBoundBox<[DevServerProcess: any DispatchSourceProcess]>
    private let published: NIOLockedValueBox<(projects: [String: Project], ports: SavedPorts)>
    private let file: String
    private let machine = machineName()
    private let forwarder: Forwarder
    private let writes = DispatchQueue(label: "devsite.state")

    /// Reads the state file. A project unused for 90 days leaves it, and a dev server whose process ended while the node did not run is no longer live.
    package init(loop: EventLoop, env: [String: String], forwarder: Forwarder) {
        self.loop = loop
        self.env = env
        self.forwarder = forwarder
        file = stateFile(env)
        let saved = readState(file)
        var current = saved
        current.removeUnused()
        let before = current
        current.end { $0.process?.runs == false }
        logChanges(from: before, to: current, because: "its dev server ended", env: env)
        state = .makeBoxSendingValue(current, eventLoop: loop)
        processWatches = .makeBoxSendingValue([:], eventLoop: loop)
        published = NIOLockedValueBox(([:], current.ports))
        publish(current)
        if current != saved {
            write(current)
        }
        loop.execute { self.watchProcesses() }
    }

    package var all: [String: Project] {
        published.withLockedValue { $0.projects }
    }

    package subscript(_ name: String) -> Project? {
        published.withLockedValue { $0.projects[name] }
    }

    /// The port of the dev server the name opens on this machine; nil when the name is not live here.
    package func livePort(_ name: String) -> Int? {
        self[name].flatMap { $0.live ? $0.port : nil }
    }

    /// The line that last started the project, for the offline page here and on another machine.
    package func startLine(of project: Project) -> String? {
        project.startCommand.map { DevsiteProjects.startLine(of: $0) { [env] in shownDir(env, $0) } }
    }

    /// Finds the start command and gives the name to the dev server; the one that held it waits behind it. The answer completes once the start is on disk.
    package func start(_ name: String, _ start: DevServerStart) -> EventLoopFuture<Started> {
        let command = loop.makePromise(of: StartCommand?.self)
        if let pid = start.pid {
            DispatchQueue.global().async { command.succeed(findStartCommand(pid: pid, env: start.npmEnv)) }
        } else {
            command.succeed(nil)
        }
        // The state changes once the start command is found, so another change made during the wait is not lost.
        return command.futureResult.flatMap { command in
            let project = StoredProject(
                project: start.project, port: start.port, folder: start.folder, machine: self.machine, live: true,
                lastUsed: moment(Date()), devsiteVersion: start.devsiteVersion, startCommand: command,
                process: start.pid.flatMap { DevServerProcess(pid: $0) },
            )
            var next = self.state.value
            next.start(name, project)
            next.removeUnused()
            let started = Started(project: project.answer, earlier: next.earlier[name]?.last?.answer)
            return self.keep(next).map { started }
        }
    }

    /// A dev server of the name says that it stops. The answer does not wait for the disk.
    package func stop(_ name: String, port: Int) -> EventLoopFuture<Void> {
        loop.submit { self.markNotLive(name, port: port, because: "its dev server stopped") }
    }

    package var savedPorts: SavedPorts {
        published.withLockedValue { $0.ports }
    }

    /// Changes the ports the state file keeps for the calls between machines. The answer completes once the change is on disk.
    @discardableResult
    package func savePorts(_ change: @escaping @Sendable (inout SavedPorts) -> Void) -> EventLoopFuture<Void> {
        loop.flatSubmit {
            var next = self.state.value
            change(&next.ports)
            return next == self.state.value ? self.loop.makeSucceededVoidFuture() : self.keep(next)
        }
    }

    /// Completes once every change made so far is on disk.
    package func saved() async {
        try? await loop.submit {}.get()
        await withCheckedContinuation { done in writes.async { done.resume() } }
    }

    /// The one way the state changes. On the loop. The answer completes once the change is on disk.
    @discardableResult
    func keep(_ next: SavedState) -> EventLoopFuture<Void> {
        state.value = next
        publish(next)
        watchProcesses()
        return write(next)
    }

    /// Publishes the projects to the other threads, their ports to the forwarder first, so no request reads a project whose port the forwarder does not take yet.
    private func publish(_ state: SavedState) {
        forwarder.setLivePorts(Set(state.projects.values.filter(\.live).map(\.port)))
        let projects = state.projects.mapValues(\.answer)
        published.withLockedValue { $0 = (projects, state.ports) }
    }

    /// The writes run on a queue of their own, one after another, so the file ends with the last change.
    @discardableResult
    private func write(_ state: SavedState) -> EventLoopFuture<Void> {
        let written = loop.makePromise(of: Void.self)
        writes.async { [file] in
            do { try writeState(file, state) } catch { logError("cannot write \(file): \(error)") }
            written.succeed()
        }
        return written.futureResult
    }
}
