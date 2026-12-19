import Darwin

/// This Mac's host name, without the `.local` macOS adds.
package func machineName() -> String {
    var name = [CChar](repeating: 0, count: 256)
    Darwin.gethostname(&name, name.count)
    let host = name.withUnsafeBufferPointer { $0.baseAddress.flatMap(String.init(validatingCString:)) } ?? ""
    return host.hasSuffix(".local") ? String(host.dropLast(".local".count)) : host
}
