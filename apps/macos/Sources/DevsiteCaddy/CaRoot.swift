// One CA root for every machine (#104): the working copy is Caddy's own local CA in its storage, a copy is in the user's secret store, and the root moves between them only through a pipe: `devsite ca export` prints it, `devsite setup --ca -` reads it.
import CryptoKit
import DevsiteMachine
import DevsiteSteps
import Foundation
import Security

/// A CA root from `--ca -`: the PEM blocks as they came, the certificate's DER, and the name a user sees in Keychain Access.
package struct CaRoot {
    let certPem: String
    let keyPem: String
    let der: Data
    let name: String

    /// "Test Root (SHA-256 1A:2B:3C:4D…)": the name, and enough of the fingerprint to tell two roots of one name apart.
    var described: String {
        describeRoot(der, name: name)
    }
}

func describeRoot(_ der: Data, name: String) -> String {
    let fingerprint = SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    return "\(name) (SHA-256 \(fingerprint.prefix(11))…)"
}

/// The name a user sees in Keychain Access for a certificate.
func certificateName(_ der: Data) -> String {
    SecCertificateCreateWithData(nil, der as CFData).flatMap { SecCertificateCopySubjectSummary($0) as String? }
        ?? "an unnamed root"
}

func rootKey(in storageRoot: String) -> String {
    "\(storageRoot)/pki/authorities/local/root.key"
}

func firstCertificateDer(_ pem: String) -> Data? {
    guard let block = pem.firstMatch(of: /-----BEGIN CERTIFICATE-----([\s\S]+?)-----END CERTIFICATE-----/) else {
        return nil
    }
    return Data(base64Encoded: String(block.1.filter { !$0.isWhitespace }))
}

/// macOS's LibreSSL, by its full path, as tests put only stand-ins on PATH.
private let openssl = "/usr/bin/openssl"

extension Context {
    /// The root on stdin, or why it cannot be imported.
    package func parseCaRoot(_ text: String) -> Result<CaRoot, StopError> {
        let blocks = text.matches(of: /-----BEGIN ([A-Z ]+)-----[\s\S]+?-----END ([A-Z ]+)-----/)
            .filter { $0.1 == $0.2 }
        let certs = blocks.filter { $0.1 == "CERTIFICATE" }
        let keys = blocks.filter { $0.1.hasSuffix("PRIVATE KEY") }
        guard certs.count == 1, keys.count == 1 else {
            return .failure(StopError(
                "standard input needs one CERTIFICATE and one PRIVATE KEY block, as `devsite ca export` prints them",
            ))
        }
        let certPem = "\(certs[0].0)\n", keyPem = "\(keys[0].0)\n"
        guard let der = firstCertificateDer(certPem), SecCertificateCreateWithData(nil, der as CFData) != nil else {
            return .failure(StopError("the certificate on standard input does not parse"))
        }
        let shown = exec(openssl, ["x509", "-noout", "-text"], input: certPem, seconds: TimeLimit.read)
        guard shown.out.contains("CA:TRUE") else {
            return .failure(StopError("the certificate on standard input is not a CA certificate"))
        }
        let keyPublic = exec(openssl, ["pkey", "-pubout"], input: keyPem, seconds: TimeLimit.read)
        guard keyPublic.status == 0, !keyPublic.out.isEmpty else {
            return .failure(StopError("the private key on standard input does not parse"))
        }
        guard exec(openssl, ["x509", "-noout", "-pubkey"], input: certPem, seconds: TimeLimit.read).out == keyPublic
            .out
        else {
            return .failure(StopError("the private key on standard input is not the certificate's key"))
        }
        return .success(CaRoot(certPem: certPem, keyPem: keyPem, der: der, name: certificateName(der)))
    }

    /// Caddy keeps an intermediate it finds without checking it against the root (caddypki ca.go), and serves a certificate it holds in storage while it is valid, so both go: Caddy makes a new intermediate at its next start and signs each name again at its next visit.
    func importCaRoot(_ root: CaRoot, into storageRoot: String) throws(StepFailure) {
        let dir = (rootCrt(in: storageRoot) as NSString).deletingLastPathComponent
        let files = FileManager.default
        do {
            try files.createDirectory(atPath: dir, withIntermediateDirectories: true)
            for gone in ["\(dir)/intermediate.crt", "\(dir)/intermediate.key", "\(storageRoot)/certificates/local"]
                where exists(gone)
            {
                try files.removeItem(atPath: gone)
            }
            // The certificate lands last, each file whole by rename: a run that stops before it leaves the old root.crt, so the next `--ca -` sees a different root and imports again.
            func place(_ path: String, _ text: String, _ mode: Int) throws {
                let staged = "\(path).devsite-import"
                guard files.createFile(
                    atPath: staged, contents: Data(text.utf8), attributes: [.posixPermissions: mode],
                ), rename(staged, path) == 0 else {
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
                }
            }
            try place(rootKey(in: storageRoot), root.keyPem, 0o600)
            try place(rootCrt(in: storageRoot), root.certPem, 0o644)
        } catch {
            throw StepFailure("could not put the CA root into \(storageRoot): \(error.localizedDescription)")
        }
    }
}

package extension Context {
    /// The root's certificate and key as `devsite ca export` prints them, or why there is none to print.
    func exportCaRoot(_ settings: Settings) async -> Result<String, StopError> {
        let storage: Storage
        switch await findCaddyAndStorage(settings) {
        case let .known(_, found): storage = found
        case let .unknown(why):
            return .failure(StopError("""
            This machine's Caddy is an install devsite does not know: \(why).
            To use it anyway, \(unknownFix()).
            """))
        }
        guard let root = storage.root else {
            return .failure(StopError("devsite cannot read Caddy's storage (\(storage.source))."))
        }
        guard let cert = readText(rootCrt(in: root)), let key = readText(rootKey(in: root)) else {
            return .failure(StopError("""
            Caddy's storage holds no CA root: \(rootKey(in: root)) is missing. Caddy makes one at its first start, \
            or `devsite init --ca -` imports one.
            """))
        }
        func trimmedEnd(_ text: String) -> String {
            String(text.reversed().drop(while: \.isWhitespace).reversed())
        }
        return .success("\(trimmedEnd(cert))\n\(trimmedEnd(key))\n")
    }
}
