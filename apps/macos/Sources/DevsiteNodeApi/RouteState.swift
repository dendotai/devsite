/// This machine's part in the `internal` split DNS route: `route` in `GET /status`, and the answer to `POST /route`. noSecret: the login Keychain holds no OAuth client secret. unknown: the route is not read yet, or Tailscale's API gave no answer; why says which.
package enum RouteState: Codable, Equatable, Sendable {
    case main(ip: String)
    case follower(machine: String, ip: String)
    case noSecret
    case unknown(why: String)

    private enum Keys: String, CodingKey {
        case role, ip, machine, why
        /// devsite 2.0's node, which a machine can still run, names the machine `mac`.
        case mac
    }

    private enum Role: String {
        case main
        case follower
        case noSecret = "no-secret"
        case unknown
    }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        let role = try fields.decode(String.self, forKey: .role)
        switch Role(rawValue: role) {
        case .main:
            self = try .main(ip: fields.decode(String.self, forKey: .ip))
        case .follower:
            self = try .follower(
                machine: fields.decodeIfPresent(String.self, forKey: .machine)
                    ?? fields.decode(String.self, forKey: .mac),
                ip: fields.decode(String.self, forKey: .ip),
            )
        case .noSecret:
            self = .noSecret
        case .unknown:
            self = try .unknown(why: fields.decode(String.self, forKey: .why))
        case nil:
            self = .unknown(why: "the role \(role) is not one this devsite knows")
        }
    }

    package func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Keys.self)
        switch self {
        case let .main(ip):
            try fields.encode(Role.main.rawValue, forKey: .role)
            try fields.encode(ip, forKey: .ip)
        case let .follower(machine, ip):
            try fields.encode(Role.follower.rawValue, forKey: .role)
            try fields.encode(machine, forKey: .machine)
            try fields.encode(ip, forKey: .ip)
        case .noSecret:
            try fields.encode(Role.noSecret.rawValue, forKey: .role)
        case let .unknown(why):
            try fields.encode(Role.unknown.rawValue, forKey: .role)
            try fields.encode(why, forKey: .why)
        }
    }
}
