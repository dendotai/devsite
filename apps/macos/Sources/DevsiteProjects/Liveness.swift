// Whether a live project's dev server still runs: a request it did not answer, and `GET /status`, check its port, as a dev server that stops with Ctrl-C or a crash sends no stop.
import DevsiteForwarding
import NIOCore
import NIOPosix

package extension Projects {
    /// A request the dev server did not answer: the project stays live while its port takes a new connection, as one failed connect in a burst says nothing of the dev server (#240). The answer is whether it stays live.
    func stillListens(_ name: String, port: Int) -> EventLoopFuture<Bool> {
        loop.flatSubmit { [self] in
            let project = state.value.projects[name]
            guard let project, project.live, project.port == port else {
                // Stopped since the request started: not live. Started again on another port: still live there.
                return loop.makeSucceededFuture(project?.live ?? false)
            }
            return markNotLiveIfGone(name, port: port).map { !$0 }
        }
    }

    /// Checks the dev server of each live project, so the projects read next are live only when it answers.
    func checkAllLive() -> EventLoopFuture<Void> {
        loop.flatSubmit { [self] in
            .andAllComplete(state.value.projects.keys.map { checkLive($0) }, on: loop)
        }
    }

    /// As `checkAllLive`, for one project.
    func checkLive(_ name: String) -> EventLoopFuture<Void> {
        loop.flatSubmit { [self] in
            guard let project = state.value.projects[name], project.live else { return loop.makeSucceededVoidFuture() }
            return markNotLiveIfGone(name, port: project.port).map { _ in }
        }
    }

    /// Whether the dev server on the port is gone: a connect with a short limit that is refused, as nothing holds the port. A full listen queue resets the connect, and a slow one times out: the dev server is busy, not gone (#267).
    private func isGone(_ port: Int) -> EventLoopFuture<Bool> {
        ClientBootstrap(group: loop)
            .connectTimeout(.milliseconds(300))
            .connect(host: "127.0.0.1", port: port)
            .flatMap { channel in channel.close().map { false } }
            .recover { ConnectFailure($0) == .refused }
    }

    /// The answer is whether the dev server on the port was gone.
    private func markNotLiveIfGone(_ name: String, port: Int) -> EventLoopFuture<Bool> {
        isGone(port).map { gone in
            if gone {
                self.markNotLive(name, port: port, because: "nothing listens on port \(port)")
            }
            return gone
        }
    }
}
