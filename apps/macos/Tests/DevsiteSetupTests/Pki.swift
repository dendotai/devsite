import Foundation

/// Two CAs made with the system's openssl: the one in Caddy's storage (root, intermediate, leaf: the chain Caddy serves) and an unrelated one.
struct Pki {
    let root: String
    let served: String
    let otherRoot: String

    static let shared = make()

    private static func make() -> Pki {
        let dir = NSTemporaryDirectory() + "devsite-pki-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        write("basicConstraints=critical,CA:true\n", to: "\(dir)/ca.ext")
        func root(_ name: String, _ commonName: String) {
            openssl(
                [
                    "req", "-x509", "-sha256", "-days", "2", "-subj", "/CN=\(commonName)",
                    "-keyout", "\(name).key", "-out", "\(name).crt",
                ] + curveKey, in: dir,
            )
        }
        func signed(_ name: String, _ commonName: String, by issuer: String, isCA: Bool) {
            openssl(
                ["req", "-subj", "/CN=\(commonName)", "-keyout", "\(name).key", "-out", "\(name).csr"] + curveKey,
                in: dir,
            )
            openssl(
                ["x509", "-req", "-sha256", "-days", "2", "-in", "\(name).csr", "-CA", "\(issuer).crt"]
                    + ["-CAkey", "\(issuer).key", "-CAcreateserial", "-out", "\(name).crt"]
                    + (isCA ? ["-extfile", "ca.ext"] : []),
                in: dir,
            )
        }
        root("root", "Test Root")
        root("other", "Other Root")
        signed("inter", "Test Intermediate", by: "root", isCA: true)
        signed("leaf", host, by: "inter", isCA: false)
        func read(_ name: String) -> String {
            (try? String(contentsOfFile: "\(dir)/\(name).crt", encoding: .utf8)) ?? ""
        }
        return Pki(root: read("root"), served: read("leaf") + read("inter"), otherRoot: read("other"))
    }

    /// A named curve, as Caddy's keys use: macOS reads no key with explicit curve parameters, which LibreSSL writes by default.
    private static let curveKey = [
        "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-pkeyopt", "ec_param_enc:named_curve", "-nodes",
    ]

    private static func openssl(_ args: [String], in dir: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: dir)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }
}
