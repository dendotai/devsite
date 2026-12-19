// The certificate chain check: whether each certificate Caddy serves is signed by the next one, and the last by the CA root in Caddy's storage. It checks the signatures only, never the dates, so a Caddy that serves an expired leaf still reads as using this CA.
import Foundation
import Security

/// One certificate: its DER bytes and the signed part, algorithm, and signature it carries.
struct Certificate {
    let der: Data
    let tbs: Data
    let algorithm: SecKeyAlgorithm
    let signature: Data

    var publicKey: SecKey? {
        SecCertificateCreateWithData(nil, der as CFData).flatMap(SecCertificateCopyKey)
    }

    /// Whether `issuer`'s key made this certificate's signature.
    func isSigned(by issuer: Certificate) -> Bool {
        guard let key = issuer.publicKey else { return false }
        return SecKeyVerifySignature(key, algorithm, tbs as CFData, signature as CFData, nil)
    }
}

/// Every certificate of a PEM text that devsite can read; a block it cannot read makes the whole text unreadable, as the check then has no chain to judge.
func pemCertificates(_ text: String) -> [Certificate]? {
    let blocks = text.matches(of: /-----BEGIN CERTIFICATE-----([\s\S]+?)-----END CERTIFICATE-----/)
    var certificates: [Certificate] = []
    for block in blocks {
        let base64 = block.1.filter { !$0.isWhitespace }
        guard let der = Data(base64Encoded: String(base64)), let certificate = parseCertificate(der) else {
            return nil
        }
        certificates.append(certificate)
    }
    return certificates
}

/// Each served certificate is signed by the next one, and the last by the root in Caddy's storage.
func chains(_ served: [Certificate], to root: Certificate) -> Bool {
    guard let last = served.last else { return false }
    for (certificate, next) in zip(served, served.dropFirst()) where !certificate.isSigned(by: next) {
        return false
    }
    return last.der == root.der || last.isSigned(by: root)
}

/// The signature algorithms a CA signs with, by the content bytes of their OIDs (RFC 4055, RFC 5758).
private let algorithms: [String: SecKeyAlgorithm] = [
    "2a864886f70d010105": .rsaSignatureMessagePKCS1v15SHA1,
    "2a864886f70d01010b": .rsaSignatureMessagePKCS1v15SHA256,
    "2a864886f70d01010c": .rsaSignatureMessagePKCS1v15SHA384,
    "2a864886f70d01010d": .rsaSignatureMessagePKCS1v15SHA512,
    "2a8648ce3d040302": .ecdsaSignatureMessageX962SHA256,
    "2a8648ce3d040303": .ecdsaSignatureMessageX962SHA384,
    "2a8648ce3d040304": .ecdsaSignatureMessageX962SHA512,
]

/// One DER element: its tag, its whole bytes, and its content.
private struct Element {
    let tag: UInt8
    let whole: Data
    let content: Data
}

/// The DER elements in a row, as a SEQUENCE's content holds them; nil for bytes that are no DER.
private func elements(_ data: Data) -> [Element]? {
    var out: [Element] = []
    var index = data.startIndex
    while index < data.endIndex {
        let start = index
        let tag = data[index]
        index += 1
        guard index < data.endIndex else { return nil }
        var length = Int(data[index])
        index += 1
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard count > 0, count <= 4, index + count <= data.endIndex else { return nil }
            length = data[index ..< index + count].reduce(0) { $0 << 8 | Int($1) }
            index += count
        }
        guard index + length <= data.endIndex else { return nil }
        out.append(Element(tag: tag, whole: data[start ..< index + length], content: data[index ..< index + length]))
        index += length
    }
    return out
}

/// Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm SEQUENCE { OID, ... }, signatureValue BIT STRING } (RFC 5280).
private func parseCertificate(_ der: Data) -> Certificate? {
    let sequence: UInt8 = 0x30, oid: UInt8 = 0x06, bitString: UInt8 = 0x03
    guard let outer = elements(der), outer.count == 1, outer[0].tag == sequence,
          let parts = elements(outer[0].content), parts.count == 3,
          parts[0].tag == sequence, parts[1].tag == sequence, parts[2].tag == bitString,
          let identifier = elements(parts[1].content)?.first, identifier.tag == oid,
          let algorithm = algorithms[identifier.content.map { String(format: "%02x", $0) }.joined()],
          parts[2].content.first == 0 else { return nil }
    return Certificate(
        der: Data(der), tbs: Data(parts[0].whole), algorithm: algorithm, signature: Data(parts[2].content.dropFirst()),
    )
}
