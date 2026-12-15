// The dev servers behind each name (#276): which one the name opens, which earlier ones still run, and the end of each one's process. All on the node's loop.
import Darwin
import DevsiteMachine
import Dispatch
import NIOCore

/// The process of a dev server. macOS gives the pid of an ended process out again, so the start time is part of it.
struct DevServerProcess: Codable, Hashable {
    let pid: Int
    /// Microseconds since 1970.
    let startedAt: Int

    /// The process that runs under the pid now; nil when none of this user does.
    init?(pid: Int) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard let id = pid_t(exactly: pid), id > 0, proc_pidinfo(id, PROC_PIDTBSDINFO, 0, &info, size) == size
        else { return nil }
        self.pid = pid
        startedAt = Int(info.pbi_start_tvsec) * 1_000_000 + Int(info.pbi_start_tvusec)
    }

    var runs: Bool {
        DevServerProcess(pid: pid) == self
    }
}

extension NodeState {
    /// The newest earlier dev server of the name gets it, else the name is not live.
    private mutating func giveBack(_ name: String) {
        if let earlier = earlier[name]?.popLast() {
            projects[name] = earlier
        } else {
            projects[name]?.live = false
        }
        if earlier[name]?.isEmpty == true {
            earlier[name] = nil
        }
    }

    /// Every dev server that `ended` names leaves the state, and its name goes back to the newest one left. The answer names each project that is no longer live.
    mutating func end(where ended: (StoredProject) -> Bool) -> [String] {
        for (name, held) in earlier {
            let left = held.filter { !ended($0) }
            earlier[name] = left.isEmpty ? nil : left
        }
        let gone = projects.filter { $0.value.live && ended($0.value) }.map(\.key).sorted()
        for name in gone {
            giveBack(name)
        }
        return gone.filter { projects[$0]?.live != true }
    }

    /// A start of a project's dev server: it gets the name, and the one that held it waits behind it. The same process on a new port, as after a restart inside Vite, replaces its old port.
    mutating func start(_ name: String, _ project: StoredProject) {
        // A port the OS gave a dead dev server can go to the next one.
        _ = end { $0.port == project.port }
        let process = project.process
        earlier[name]?.removeAll { process != nil && $0.process == process }
        if let held = projects[name], held.live, process == nil || held.process != process {
            earlier[name, default: []].append(held)
        }
        if earlier[name]?.isEmpty == true {
            earlier[name] = nil
        }
        projects[name] = project
    }

    var processes: Set<DevServerProcess> {
        Set((projects.values.filter(\.live) + earlier.values.joined()).compactMap(\.process))
    }
}

extension NodeCore {
    /// The answer completes once the start is on disk.
    @discardableResult
    func register(_ name: String, _ project: StoredProject) -> EventLoopFuture<Void> {
        var next = state
        next.start(name, project)
        _ = removeUnused(&next)
        state = next
        loggedOffline.withLockedValue { _ = $0.remove(name) }
        watchProcesses()
        return save()
    }

    /// A dev server of the name that stopped, or that a request or a check could not reach.
    func markNotLive(_ name: String, port: Int, because reason: String) {
        var next = state
        guard let held = next.projects[name], (held.live && held.port == port)
            || next.earlier[name]?.contains(where: { $0.port == port }) == true
        else { return }
        // A port belongs to one dev server, so the port alone names it.
        _ = next.end { $0.port == port }
        change(to: next, because: reason)
    }

    /// Ends each dev server whose process ended while the node did not run.
    func endStoppedProcesses() {
        var next = state
        _ = next.end { $0.process?.runs == false }
        change(to: next, because: "its dev server ended")
        watchProcesses()
    }

    private func change(to next: NodeState, because reason: String) {
        let old = state
        for (name, project) in old.projects.sorted(by: { $0.key < $1.key }) where project.live {
            guard let now = next.projects[name], now.port != project.port || !now.live else { continue }
            logError(now.live
                ? "\(name) goes back to the dev server in \(shownFolder(now.folder)): \(reason)"
                : "\(name) is not live: \(reason)")
        }
        guard next.projects != old.projects || next.earlier != old.earlier else { return }
        state = next
        save()
        watchProcesses()
    }

    /// Hears the end of each dev server's process, and no longer of one that left the state.
    private func watchProcesses() {
        let wanted = state.processes
        for (process, watch) in processWatches where !wanted.contains(process) {
            watch.cancel()
            processWatches[process] = nil
        }
        for process in wanted where processWatches[process] == nil {
            let ended: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                loop.execute { self.processEnded(process) }
            }
            let watch = DispatchSource.makeProcessSource(
                identifier: pid_t(process.pid), eventMask: .exit, queue: .global(),
            )
            // Read once the watch is in place, so a process that ended just before it is not missed.
            watch.setRegistrationHandler { if !process.runs { ended() } }
            watch.setEventHandler(handler: ended)
            processWatches[process] = watch
            watch.activate()
        }
    }

    private func processEnded(_ process: DevServerProcess) {
        var next = state
        _ = next.end { $0.process == process }
        change(to: next, because: "its dev server ended")
    }
}
