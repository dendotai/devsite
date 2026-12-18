// The Tailscale OAuth client secret in the login Keychain (#180). The node stores and reads it through the Security framework, because Keychain checks the process that asks: an item this signed binary adds trusts this binary alone and carries the partition `teamid:<devsite's Team ID>`, so any other program, `security` included, gets a prompt.
import Foundation
import Security

/// The Keychain item's service and account, which the setup and `uninstall` also read through `security`.
package let secretService = "devsite"
/// As above.
package let secretAccount = "tailscale-oauth-client-secret"
/// The item as `security` names it.
package let secretArgs = ["-s", secretService, "-a", secretAccount]
/// The secret as `security` reads it, for an item stored before #180 and for a test's stand-in.
package let secretReadArgs = ["find-generic-password"] + secretArgs + ["-w"]
private let label = "devsite: Tailscale OAuth client secret (dns scope) for the split DNS route"
/// The setup and `doctor` read this comment through `security`, which shows an item's attributes with no prompt, to tell an item stored this way from one stored before #180.
package let secretComment = "Only devsite.app reads this secret with no prompt."

private func item() -> [String: Any] {
    [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: secretService,
        kSecAttrAccount as String: secretAccount,
    ]
}

package enum StoreError: Error {
    /// The item was stored by another program, which this binary may not delete (errSecInvalidOwnerEdit); the setup deletes it through `security` first.
    case notOwner
    case status(OSStatus)
}

/// Stores the secret in place of an item this binary stored earlier.
package func storeSecret(_ secret: String) throws(StoreError) {
    let deleted = SecItemDelete(item() as CFDictionary)
    if deleted == errSecInvalidOwnerEdit {
        throw .notOwner
    }
    guard deleted == errSecSuccess || deleted == errSecItemNotFound else { throw .status(deleted) }
    var add = item()
    add[kSecAttrLabel as String] = label
    add[kSecAttrComment as String] = secretComment
    add[kSecValueData as String] = Data(secret.utf8)
    let added = SecItemAdd(add as CFDictionary, nil)
    guard added == errSecSuccess else { throw .status(added) }
}

/// The node's read. nil when the Keychain holds no secret, is locked, or holds an item stored before #180, which trusts only `security`.
package func readSecret(env: [String: String]) async -> String? {
    if let program = env.devsite.security {
        let args = secretReadArgs
        let read = await ProgramCall(program, args, env: env, seconds: 3).run()
        return read.status == 0 && !read.out.isEmpty ? read.out : nil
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
