// What a failed connect says: only a refused one shows that nothing listens on the port (#240, #267).
import Darwin
@testable import DevsiteForwarding
import NIOCore
import NIOPosix
import Testing

private func failure(ofConnectTo port: Int, within limit: TimeAmount) async -> ConnectFailure? {
    do {
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(limit).connect(host: "127.0.0.1", port: port).get()
        try await channel.close()
        return nil
    } catch {
        return ConnectFailure(error)
    }
}

@Test func `a connect to a port nothing holds is refused`() async throws {
    let gone = try ClosedPort()
    #expect(await failure(ofConnectTo: gone.port, within: .seconds(60)) == .refused)
}

/// With a made error, as macOS resets a connect to a full listen queue either before it opens or just after, so a real one fails only sometimes.
@Test func `a connect that is reset says the dev server is busy`() {
    #expect(ConnectFailure(IOError(errnoCode: ECONNRESET, reason: "connect")) == .busy)
}

@Test func `a connect with no answer times out`() async throws {
    let silent = try SilentPort()
    defer { withExtendedLifetime(silent) {} }
    #expect(await failure(ofConnectTo: silent.port, within: .milliseconds(300)) == .timedOut)
}

@Test(arguments: [EHOSTUNREACH, ENETUNREACH, EHOSTDOWN])
func `a connect to a machine out of reach has no route`(code: Int32) {
    #expect(ConnectFailure(IOError(errnoCode: code, reason: "connect")) == .noRoute)
}
