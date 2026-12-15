// The machine settings in devsite's Application Support folder: each one hands a change devsite would make to a shared thing over to the user (ADR 0004).
import Foundation

package enum CaddyUser: String {
    case user
    case root
}

package struct Settings {
    /// The main Caddy config, for an install devsite does not know.
    package internal(set) var caddyConfig: String?
    /// The user Caddy runs as; overrides what devsite found.
    package internal(set) var caddyUser: CaddyUser?
    /// "manual": the setup writes devsite's files and the user starts, reloads, and restarts Caddy.
    package internal(set) var caddyRunManual = false
    /// "manual": the setup runs no dnsmasq of devsite's, and the user makes a DNS server answer .internal on the Tailscale IP.
    package internal(set) var dnsmasqRunManual = false
}

/// Why devsite cannot use the settings file.
package struct SettingsError: Error {
    package let message: String
}

private struct Rule: Sendable {
    let valid: @Sendable (Any) -> Bool
    let expected: String
}

private let manual = Rule(valid: { $0 as? String == "manual" }, expected: "\"manual\"")

/// In the order the error that lists them names them.
private let rules: [(section: String, keys: [(key: String, rule: Rule)])] = [
    ("caddy", [
        ("config", Rule(valid: { ($0 as? String)?.hasPrefix("/") == true }, expected: "an absolute path")),
        ("user", Rule(valid: { $0 as? String == "user" || $0 as? String == "root" }, expected: "\"user\" or \"root\"")),
        ("run", manual),
    ]),
    ("dnsmasq", [("run", manual)]),
]

private let known = rules.flatMap { section in section.keys.map { "\(section.section).\($0.key)" } }
    .joined(separator: ", ")

/// A JSON value as JavaScript's JSON.stringify writes it, for an error that names the value the user wrote.
package func jsonText(_ value: Any) -> String {
    if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
        return number.boolValue ? "true" : "false"
    }
    guard let data = try? JSONSerialization.data(
        withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes, .sortedKeys],
    ) else { return String(describing: value) }
    return String(bytes: data, encoding: .utf8) ?? ""
}

/// The keys and values JavaScript's `Object.entries` gives a JSON value: an array's and a string's indexes as keys, and none for a number, a bool, or null.
private func entries(_ raw: Any) -> [(key: String, value: Any)] {
    if let object = raw as? [String: Any] {
        return object.sorted { $0.key < $1.key }
    }
    if let array = raw as? [Any] {
        return array.enumerated().map { (String($0.offset), $0.element) }
    }
    if let text = raw as? String {
        return text.enumerated().map { (String($0.offset), String($0.element)) }
    }
    return []
}

/// A missing file is no settings. A file devsite cannot use stops the command: a setting the user wrote and devsite ignored would act on the shared thing the user took over.
package func readSettings(_ env: [String: String]) -> Result<Settings, SettingsError> {
    let path = settingsFile(env)
    var settings = Settings()
    guard let data = FileManager.default.contents(atPath: path) else { return .success(settings) }
    let raw: Any
    do {
        raw = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    } catch {
        let detail = (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription
        return .failure(SettingsError(message: "\(path) is not valid JSON: \(detail)"))
    }
    for (section, value) in entries(raw) {
        guard let sectionRules = rules.first(where: { $0.section == section })?.keys else {
            return .failure(SettingsError(message: "\(path): unknown setting \(section) (known: \(known))"))
        }
        guard let fields = value as? [String: Any] else {
            return .failure(SettingsError(message: "\(path): \(section) must be an object"))
        }
        for (key, field) in fields.sorted(by: { $0.key < $1.key }) {
            guard let rule = sectionRules.first(where: { $0.key == key })?.rule else {
                return .failure(SettingsError(message: "\(path): unknown setting \(section).\(key) (known: \(known))"))
            }
            guard rule.valid(field) else {
                return .failure(SettingsError(message:
                    """
                    \(path): \(section).\(key) must be \(rule.expected), not \(jsonText(field)); \
                    delete the key to use the default
                    """))
            }
        }
        switch section {
        case "caddy":
            settings.caddyConfig = fields["config"] as? String
            settings.caddyUser = (fields["user"] as? String).flatMap(CaddyUser.init(rawValue:))
            settings.caddyRunManual = fields["run"] != nil
        default:
            settings.dnsmasqRunManual = fields["run"] != nil
        }
    }
    return .success(settings)
}
