// The Tailscale OAuth client secret in the login Keychain (#180). The node stores and reads it through the Security framework, because Keychain checks the process that asks: an item this signed binary adds trusts this binary alone and carries the partition `teamid:<devsite's Team ID>`, so any other program, `security` included, gets a prompt.
import Foundation
import Security

/// The Keychain item's service and account, which the setup and packages/devsite/src/keychain.ts also read through `security`.
public let secretService = "devsite"
/// As above.
public let secretAccount = "tailscale-oauth-client-secret"
private let label = "devsite: Tailscale OAuth client secret (dns scope) for the split DNS route"
/// The setup and `doctor` read this comment through `security`, which shows an item's attributes with no prompt, to tell an item stored this way from one stored before #180.
private let comment = "Only devsite.app reads this secret with no prompt."

private func item() -> [String: Any] {
    [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: secretService,
        kSecAttrAccount as String: secretAccount,
    ]
}

public enum StoreError: Error {
    /// The item was stored by another program, which this binary may not delete (errSecInvalidOwnerEdit); the setup deletes it through `security` first.
    case notOwner
    case status(OSStatus)
}

/// Stores the secret in place of an item this binary stored earlier.
public func storeSecret(_ secret: String) throws(StoreError) {
    let deleted = SecItemDelete(item() as CFDictionary)
    if deleted == errSecInvalidOwnerEdit {
        throw .notOwner
    }
    guard deleted == errSecSuccess || deleted == errSecItemNotFound else { throw .status(deleted) }
    var add = item()
    add[kSecAttrLabel as String] = label
    add[kSecAttrComment as String] = comment
    add[kSecValueData as String] = Data(secret.utf8)
    let added = SecItemAdd(add as CFDictionary, nil)
    guard added == errSecSuccess else { throw .status(added) }
}

/// The node's read. DEVSITE_SECURITY names a stand-in for the Keychain in tests. nil when the Keychain holds no secret, is locked, or holds an item stored before #180, which trusts only `security`.
func readSecret(env: [String: String]) async -> String? {
    if let program = env["DEVSITE_SECURITY"], !program.isEmpty {
        let args = ["find-generic-password", "-s", secretService, "-a", secretAccount, "-w"]
        let secret = await run(program, args, env: env, seconds: 3)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return secret?.isEmpty == false ? secret : nil
    }
    // The node runs with no one present, so an item that would prompt fails at once instead. An LAContext with interactionNotAllowed does not stop the prompt of a login Keychain item's access list; this call does.
    SecKeychainSetUserInteractionAllowed(false)
    var query = item()
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var data: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &data) == errSecSuccess,
          let bytes = data as? Data,
          let secret = String(bytes: bytes, encoding: .utf8), !secret.isEmpty else { return nil }
    return secret
}
