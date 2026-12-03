// `devsite read-route` and `devsite delete-route`, for `uninstall` on the last Mac (#180). Only this signed binary reads the Tailscale secret with no prompt, so the binary calls Tailscale's API itself and the secret never leaves it.
import Foundation

/// Prints the nameservers of the `internal` route, one per line, none for no route.
public func readRouteCommand(env: [String: String]) async -> Int32 {
    guard let secret = await readSecret(env: env),
          let route = await SplitDnsApi(secret: secret, env: env).read() else { return 1 }
    for nameserver in route {
        print(nameserver)
    }
    return 0
}

/// Deletes the `internal` route; 0 once Tailscale's API shows none.
public func deleteRouteCommand(env: [String: String]) async -> Int32 {
    guard let secret = await readSecret(env: env) else { return 1 }
    return await SplitDnsApi(secret: secret, env: env).clear() ? 0 : 1
}
