// Whether a live project's dev server still runs: a request it did not answer, and `GET /status`, check its port, as a dev server that stops with Ctrl-C or a crash sends no stop.
import NIOCore
import NIOPosix

extension NodeCore {
    /// A request the dev server did not answer: the project stays live while its port takes a new connection, as one failed connect in a burst says nothing of the dev server (#240). The answer is whether it stays live. From any thread.
    func stillListens(_ name: String, port: Int) -> EventLoopFuture<Bool> {
        loop.flatSubmit { [self] in
            guard let project = state.projects[name], project.live, project.port == port else {
                // Stopped since the request started: not live. Started again on another port: still live there.
                return loop.makeSucceededFuture(state.projects[name]?.live ?? false)
            }
            return markNotLiveIfGone(name, port: port).map { !$0 }
        }
    }

    /// Whether the dev server on the port is gone: a connect with a short limit that is refused, as nothing holds the port. A full listen queue resets the connect, and a slow one times out: the dev server is busy, not gone (#267).
    func isGone(_ port: Int) -> EventLoopFuture<Bool> {
        ClientBootstrap(group: loop)
            .connectTimeout(.milliseconds(300))
            .connect(host: "127.0.0.1", port: port)
            .flatMap { channel in channel.close().map { false } }
            .recover(isRefused)
    }

    /// The answer is whether the dev server on the port was gone.
    private func markNotLiveIfGone(_ name: String, port: Int) -> EventLoopFuture<Bool> {
        isGone(port).assumeIsolated().map { gone in
            if gone {
                self.markNotLive(name, port: port, because: "nothing listens on port \(port)")
            }
            return gone
        }.nonisolated()
    }

    /// A live project whose dev server is gone is no longer live.
    func checkLive(_ name: String) -> EventLoopFuture<Void> {
        guard let project = state.projects[name], project.live else { return loop.makeSucceededVoidFuture() }
        return markNotLiveIfGone(name, port: project.port).map { _ in }
    }
}

/// Whether a connect failed because nothing listens on the port. A connect by host name wraps the socket's error in a `NIOConnectionError`.
func isRefused(_ error: Error) -> Bool {
    if let failure = error as? NIOConnectionError {
        return failure.connectionErrors.contains { isRefused($0.error) }
    }
    return (error as? IOError)?.errnoCode == ECONNREFUSED
}
