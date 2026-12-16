// What a failed connect says: only a refused one shows that nothing listens on the port (#240, #267).
import Darwin
@testable import DevsiteForwarding
import NIOCore
import NIOPosix
import Testing

private func failure(ofConnectTo port: Int) async -> ConnectFailure? {
    do {
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.milliseconds(300)).connect(host: "127.0.0.1", port: port).get()
        try await channel.close()
        return nil
    } catch {
        return ConnectFailure(error)
    }
}

@Test func `a connect to a port nothing holds is refused`() async throws {
    let gone = try ClosedPort()
    #expect(await failure(ofConnectTo: gone.port) == .refused)
}

@Test func `a connect to a dev server whose listen queue is full says it is busy`() async throws {
    let busy = try FullPort()
    #expect(await failure(ofConnectTo: busy.port) == .busy)
}

@Test func `a connect with no answer times out`() async throws {
    let silent = try SilentPort()
    #expect(await failure(ofConnectTo: silent.port) == .timedOut)
}

@Test(arguments: [EHOSTUNREACH, ENETUNREACH, EHOSTDOWN])
func `a connect to a machine out of reach has no route`(code: Int32) {
    #expect(ConnectFailure(IOError(errnoCode: code, reason: "connect")) == .noRoute)
}
