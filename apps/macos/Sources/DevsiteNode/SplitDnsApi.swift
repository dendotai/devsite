// The `internal` split DNS route through Tailscale's API (#110, src/node/split-dns-api.ts), with an OAuth client secret of the `dns` scope. The API docs: https://tailscale.com/kb/1215/oauth-clients (the token), and the API's OpenAPI schema (`getSplitDns`, `updateSplitDns`).
import Foundation
import NIOConcurrencyHelpers

private let apiSeconds = 5.0
private let splitDnsDomain = "internal"

final class SplitDnsApi: Sendable {
    private let secret: String
    /// DEVSITE_TAILSCALE_API points the node at a fake of the API in tests.
    private let base: String
    /// Each token lasts an hour; it is taken again a minute before it ends.
    private let token = NIOLockedValueBox<(value: String, until: Date)?>(nil)
    private let session: URLSession

    init(secret: String, env: [String: String]) {
        self.secret = secret
        base = env["DEVSITE_TAILSCALE_API"].flatMap { $0.isEmpty ? nil : $0 } ?? "https://api.tailscale.com"
        let config = URLSessionConfiguration.ephemeral
        // The limit holds for the whole call, not for each packet.
        config.timeoutIntervalForResource = apiSeconds
        session = URLSession(configuration: config)
    }

    /// The secret carries its client ID (`tskey-client-<ID>-<secret>`); Tailscale's own client sends a placeholder ID with it (feature/oauthkey/oauthkey.go).
    private var clientId: String {
        secret.firstMatch(of: /^tskey-client-([^-]+)-/).map { String($0.1) } ?? ""
    }

    private func accessToken() async throws -> String? {
        if let kept = token.withLockedValue({ $0 }), kept.until > Date() {
            return kept.value
        }
        guard let url = URL(string: "\(base)/api/v2/oauth/token") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "content-type")
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "grant_type", value: "client_credentials"),
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "client_secret", value: secret),
        ]
        request.httpBody = Data((form.percentEncodedQuery ?? "").replacing("+", with: "%2B").utf8)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            logError("Tailscale refused the OAuth client secret (HTTP \(status))")
            return nil
        }
        let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let value = body?["access_token"] as? String else { return nil }
        let seconds = (body?["expires_in"] as? Double) ?? 3600
        token.withLockedValue { $0 = (value, Date().addingTimeInterval(seconds - 60)) }
        return value
    }

    private func call(method: String, body: Data? = nil) async -> [String: Any]? {
        do {
            guard let bearer = try await accessToken(),
                  let url = URL(string: "\(base)/api/v2/tailnet/-/dns/split-dns") else { return nil }
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.httpBody = body
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "authorization")
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200 ..< 300).contains(status) else {
                logError("Tailscale's split DNS API answered HTTP \(status)")
                return nil
            }
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            logError("Tailscale's API gave no answer: \(error.localizedDescription)")
            return nil
        }
    }

    private func nameservers(_ map: [String: Any]) -> [String] {
        (map[splitDnsDomain] as? [Any])?.compactMap { $0 as? String } ?? []
    }

    /// The nameservers of the route, [] for none; nil when the API gave no answer.
    func read() async -> [String]? {
        await call(method: "GET").map(nameservers)
    }

    /// PATCH changes only the domains it names, so the user's other routes stay.
    func write(_ ip: String) async -> Bool {
        let body = try? JSONSerialization.data(withJSONObject: [splitDnsDomain: [ip]])
        guard let map = await call(method: "PATCH", body: body) else { return false }
        return nameservers(map) == [ip]
    }

    /// Tailscale's API spec: a domain set to null in a PATCH loses its route.
    func clear() async -> Bool {
        let body = try? JSONSerialization.data(withJSONObject: [splitDnsDomain: NSNull()])
        guard let map = await call(method: "PATCH", body: body) else { return false }
        return nameservers(map).isEmpty
    }
}
