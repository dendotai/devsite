// Caddy's local CA root as its admin API gives it, for the setup, which trusts the root, and for the relay, which checks another machine's Caddy against it (#104).
import Foundation

/// The admin API's path that answers the root, and the answer's field that holds it as PEM.
package let caRootApiPath = "/pki/ca/local"
package let caRootField = "root_certificate"

/// The root in an answer of caRootApiPath, as PEM.
package func caRootPem(inAnswer body: Data) -> String? {
    (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?[caRootField] as? String
}

/// The DER bytes of the first certificate in a PEM text.
package func firstCertificateDer(_ pem: String) -> Data? {
    guard let block = pem.firstMatch(of: /-----BEGIN CERTIFICATE-----([\s\S]+?)-----END CERTIFICATE-----/) else {
        return nil
    }
    return Data(base64Encoded: String(block.1.filter { !$0.isWhitespace }))
}
