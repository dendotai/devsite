// Whether this machine can serve `.internal` names (#110): a machine whose node answers but whose dnsmasq or Caddy does not would take every name down by taking the route.
import Darwin
import DevsiteMachine
import Dispatch
import NIOCore
import NIOPosix

private let dnsSeconds = 0.5
private let caddySeconds = 0.5

/// The 4 or 16 bytes of an IP address.
private func bytes(of ip: String) -> [UInt8]? {
    var ipv4 = in_addr()
    if inet_pton(AF_INET, ip, &ipv4) == 1 {
        return withUnsafeBytes(of: &ipv4) { Array($0) }
    }
    var ipv6 = in6_addr()
    if inet_pton(AF_INET6, ip, &ipv6) == 1 {
        return withUnsafeBytes(of: &ipv6) { Array($0) }
    }
    return nil
}

/// One DNS query over UDP, as a blocking call with a short limit.
private func dnsmasqAnswers(_ ip: String, env: [String: String]) -> Bool {
    let (host, port) = env.devsite.dnsmasqAt ?? (ip, 53)
    guard let want = bytes(of: ip), let server = try? SocketAddress(ipAddress: host, port: port) else { return false }
    let queryType: UInt8 = want.count == 16 ? 28 : 1
    var query: [UInt8] = [0x64, 0x76, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]
    for label in probeName.split(separator: ".") {
        query.append(UInt8(label.utf8.count))
        query.append(contentsOf: label.utf8)
    }
    query += [0, 0, queryType, 0, 1]
    let family = server.protocol == .inet6 ? AF_INET6 : AF_INET
    let descriptor = socket(family, SOCK_DGRAM, 0)
    guard descriptor >= 0 else { return false }
    defer { close(descriptor) }
    var limit = timeval(tv_sec: 0, tv_usec: Int32(dnsSeconds * 1_000_000))
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    let sent = server.withSockAddr { address, size in
        sendto(descriptor, query, query.count, 0, address, socklen_t(size))
    }
    guard sent == query.count else { return false }
    var answer = [UInt8](repeating: 0, count: 512)
    let got = recv(descriptor, &answer, answer.count, 0)
    guard got > 12 else { return false }
    return records(in: Array(answer[..<got]), type: queryType).contains(want)
}

/// The data of each answer record of one type, in a DNS reply.
private func records(in reply: [UInt8], type: UInt8) -> [[UInt8]] {
    let questions = Int(reply[4]) << 8 | Int(reply[5])
    let answers = Int(reply[6]) << 8 | Int(reply[7])
    var offset = 12
    func skipName() {
        while offset < reply.count {
            let length = Int(reply[offset])
            if length & 0xC0 == 0xC0 {
                offset += 2
                return
            }
            offset += 1 + length
            if length == 0 {
                return
            }
        }
    }
    for _ in 0 ..< questions {
        skipName()
        offset += 4
    }
    var found: [[UInt8]] = []
    for _ in 0 ..< answers {
        skipName()
        guard offset + 10 <= reply.count else { break }
        let recordType = Int(reply[offset]) << 8 | Int(reply[offset + 1])
        let length = Int(reply[offset + 8]) << 8 | Int(reply[offset + 9])
        offset += 10
        guard offset + length <= reply.count else { break }
        if recordType == Int(type) {
            found.append(Array(reply[offset ..< offset + length]))
        }
        offset += length
    }
    return found
}

private func caddyAccepts(_ ip: String, on loop: EventLoop, env: [String: String]) async -> Bool {
    let (host, port) = env.devsite.caddyAt ?? (ip, 443)
    guard let address = try? SocketAddress(ipAddress: host, port: port) else { return false }
    let channel = try? await ClientBootstrap(group: loop)
        .connectTimeout(.milliseconds(Int64(caddySeconds * 1000)))
        .connect(to: address).get()
    try? await channel?.close()
    return channel != nil
}

func servesInternalNames(_ ip: String, on loop: EventLoop, env: [String: String]) async -> Bool {
    async let caddy = caddyAccepts(ip, on: loop, env: env)
    let dns = await withCheckedContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(returning: dnsmasqAnswers(ip, env: env)) }
    }
    let accepts = await caddy
    return dns && accepts
}
