// The split DNS route as `uninstall` on the last machine reads and deletes it (#180). Only this signed binary reads the secret devsite.app stored with no prompt, so the binary calls Tailscale's API itself and that secret never leaves it; a secret stored before #180 comes in read through `security`.

/// The nameservers of the `internal` route, none for no route; nil when the secret or Tailscale's API gives no answer. secret: one read elsewhere, as `security` reads one stored before #180; nil reads the one this binary stored.
public func readRoute(secret: String?, env: [String: String]) async -> [String]? {
    guard let key = await secretOrStored(secret, env) else { return nil }
    return await SplitDnsApi(secret: key, env: env).read()
}

/// True once Tailscale's API shows no `internal` route.
public func deleteRoute(secret: String?, env: [String: String]) async -> Bool {
    guard let key = await secretOrStored(secret, env) else { return false }
    return await SplitDnsApi(secret: key, env: env).clear()
}

private func secretOrStored(_ secret: String?, _ env: [String: String]) async -> String? {
    if let secret {
        return secret
    }
    return await readSecret(env: env)
}
