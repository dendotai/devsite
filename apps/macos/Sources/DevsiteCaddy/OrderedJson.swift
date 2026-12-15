// A JSON value that keeps each object's keys in the order its text has them, because the setup writes a user's JSON config back, and JSONSerialization keeps no key order. It writes as JavaScript's JSON.stringify writes, as the JSON configs devsite edited before ADR 0007 were written.
import Foundation

indirect enum Json {
    case null
    case bool(Bool)
    /// The number's text as parsed, so a number keeps its digits.
    case number(String)
    case string(String)
    case array([Json])
    case object([(key: String, value: Json)])

    subscript(key: String) -> Json? {
        if case let .object(fields) = self {
            return fields.last { $0.key == key }?.value
        }
        if case let .array(items) = self, let index = Int(key), items.indices.contains(index) {
            return items[index]
        }
        return nil
    }

    var fields: [(key: String, value: Json)]? {
        if case let .object(fields) = self {
            return fields
        }
        return nil
    }

    var items: [Json]? {
        if case let .array(items) = self {
            return items
        }
        return nil
    }

    var text: String? {
        if case let .string(text) = self {
            return text
        }
        return nil
    }

    func value(at path: [String]) -> Json? {
        path.reduce(self as Json?) { node, key in node?[key] }
    }

    /// Sets key in an object: in place when the object has it, last when it does not, as JavaScript's assignment does.
    mutating func set(_ key: String, _ value: Json) {
        guard case var .object(fields) = self else { return }
        if let index = fields.firstIndex(where: { $0.key == key }) {
            fields[index].value = value
        } else {
            fields.append((key, value))
        }
        self = .object(fields)
    }

    /// Runs change on the value at path; false when path leads nowhere.
    mutating func update(at path: ArraySlice<String>, _ change: (inout Json) -> Void) -> Bool {
        guard let key = path.first else {
            change(&self)
            return true
        }
        switch self {
        case var .object(fields):
            guard let index = fields.lastIndex(where: { $0.key == key }) else { return false }
            let found = fields[index].value.update(at: path.dropFirst(), change)
            self = .object(fields)
            return found
        case var .array(items):
            guard let index = Int(key), items.indices.contains(index) else { return false }
            let found = items[index].update(at: path.dropFirst(), change)
            self = .array(items)
            return found
        default:
            return false
        }
    }
}

// MARK: - Equality

/// As Node's isDeepStrictEqual: an object's key order does not count, and numbers compare by value.
extension Json: Equatable {
    static func == (lhs: Json, rhs: Json) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null):
            return true
        case let (.bool(first), .bool(second)):
            return first == second
        case let (.number(first), .number(second)):
            return Double(first) == Double(second)
        case let (.string(first), .string(second)):
            return first == second
        case let (.array(first), .array(second)):
            return first == second
        case let (.object(first), .object(second)):
            let left = Dictionary(first, uniquingKeysWith: { $1 })
            let right = Dictionary(second, uniquingKeysWith: { $1 })
            return left.keys.sorted() == right.keys.sorted() && left.allSatisfy { right[$0.key] == $0.value }
        default:
            return false
        }
    }
}

// MARK: - Parsing

extension Json {
    /// nil for text that is not one JSON value.
    static func parse(_ text: String) -> Json? {
        var parser = JsonParser(Array(text.utf8))
        guard let value = parser.value() else { return nil }
        parser.skipSpace()
        return parser.atEnd ? value : nil
    }

    static func parse(_ data: Data) -> Json? {
        String(bytes: data, encoding: .utf8).flatMap(parse)
    }
}

private struct JsonParser {
    let bytes: [UInt8]
    var offset = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var atEnd: Bool {
        offset >= bytes.count
    }

    mutating func skipSpace() {
        while !atEnd, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[offset]) {
            offset += 1
        }
    }

    mutating func take(_ word: String) -> Bool {
        let expected = Array(word.utf8)
        guard bytes.count - offset >= expected.count,
              Array(bytes[offset ..< offset + expected.count]) == expected else { return false }
        offset += expected.count
        return true
    }

    mutating func value() -> Json? {
        skipSpace()
        guard !atEnd else { return nil }
        switch bytes[offset] {
        case UInt8(ascii: "{"): return object()
        case UInt8(ascii: "["): return array()
        case UInt8(ascii: "\""): return string().map(Json.string)
        case UInt8(ascii: "t"): return take("true") ? .bool(true) : nil
        case UInt8(ascii: "f"): return take("false") ? .bool(false) : nil
        case UInt8(ascii: "n"): return take("null") ? .null : nil
        default: return number()
        }
    }

    mutating func object() -> Json? {
        offset += 1
        var fields: [(key: String, value: Json)] = []
        skipSpace()
        if take("}") {
            return .object(fields)
        }
        while true {
            skipSpace()
            guard !atEnd, bytes[offset] == UInt8(ascii: "\""), let key = string() else { return nil }
            skipSpace()
            guard take(":"), let item = value() else { return nil }
            // A repeated key keeps its first place and takes the last value, as JSON.parse does.
            if let index = fields.firstIndex(where: { $0.key == key }) {
                fields[index].value = item
            } else {
                fields.append((key, item))
            }
            skipSpace()
            if take("}") {
                return .object(fields)
            }
            guard take(",") else { return nil }
        }
    }

    mutating func array() -> Json? {
        offset += 1
        var items: [Json] = []
        skipSpace()
        if take("]") {
            return .array(items)
        }
        while true {
            guard let item = value() else { return nil }
            items.append(item)
            skipSpace()
            if take("]") {
                return .array(items)
            }
            guard take(",") else { return nil }
        }
    }

    mutating func number() -> Json? {
        let start = offset
        while !atEnd, "+-0123456789.eE".utf8.contains(bytes[offset]) {
            offset += 1
        }
        let text = String(bytes: bytes[start ..< offset], encoding: .utf8) ?? ""
        guard text.wholeMatch(of: /-?(0|[1-9]\d*)(\.\d+)?([eE][+-]?\d+)?/) != nil else { return nil }
        return .number(text)
    }

    mutating func hex4() -> UInt32? {
        guard bytes.count - offset >= 4,
              let code = UInt32(String(bytes: bytes[offset ..< offset + 4], encoding: .utf8) ?? "", radix: 16)
        else { return nil }
        offset += 4
        return code
    }

    mutating func string() -> String? {
        offset += 1
        var out: [UInt8] = []
        while !atEnd {
            let byte = bytes[offset]
            offset += 1
            switch byte {
            case UInt8(ascii: "\""):
                return String(bytes: out, encoding: .utf8)
            case UInt8(ascii: "\\"):
                guard !atEnd else { return nil }
                let escape = bytes[offset]
                offset += 1
                let simple: [UInt8: String] = [
                    UInt8(ascii: "\""): "\"", UInt8(ascii: "\\"): "\\", UInt8(ascii: "/"): "/",
                    UInt8(ascii: "b"): "\u{08}", UInt8(ascii: "f"): "\u{0C}", UInt8(ascii: "n"): "\n",
                    UInt8(ascii: "r"): "\r", UInt8(ascii: "t"): "\t",
                ]
                if let char = simple[escape] {
                    out += Array(char.utf8)
                    continue
                }
                guard escape == UInt8(ascii: "u"), var code = hex4() else { return nil }
                if (0xD800 ..< 0xDC00).contains(code), take("\\u"), let low = hex4(),
                   (0xDC00 ..< 0xE000).contains(low)
                {
                    code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                }
                out += Array(String(Unicode.Scalar(code).map(Character.init) ?? "\u{FFFD}").utf8)
            default:
                guard byte >= 0x20 else { return nil }
                out.append(byte)
            }
        }
        return nil
    }
}

// MARK: - Writing

extension Json {
    /// As JSON.stringify(value, null, indent): indent nil writes one line; a number of spaces or a tab writes one value per line.
    func stringify(indent: String?) -> String {
        var out = ""
        write(into: &out, indent: indent.flatMap { $0.isEmpty ? nil : $0 }, depth: 0)
        return out
    }

    private func write(into out: inout String, indent: String?, depth: Int) {
        let newline = { (level: Int) in indent.map { "\n" + String(repeating: $0, count: level) } ?? "" }
        switch self {
        case .null:
            out += "null"
        case let .bool(value):
            out += value ? "true" : "false"
        case let .number(text):
            out += jsNumber(text)
        case let .string(text):
            out += quote(text)
        case let .array(items):
            guard !items.isEmpty else {
                out += "[]"
                return
            }
            out += "["
            for (index, item) in items.enumerated() {
                out += (index == 0 ? "" : ",") + newline(depth + 1)
                item.write(into: &out, indent: indent, depth: depth + 1)
            }
            out += newline(depth) + "]"
        case let .object(fields):
            guard !fields.isEmpty else {
                out += "{}"
                return
            }
            out += "{"
            for (index, field) in fields.enumerated() {
                out += (index == 0 ? "" : ",") + newline(depth + 1) + quote(field.key) + (indent == nil ? ":" : ": ")
                field.value.write(into: &out, indent: indent, depth: depth + 1)
            }
            out += newline(depth) + "}"
        }
    }
}

/// JavaScript writes a whole number below 1e21 with no fraction or exponent; any other number keeps its text.
private func jsNumber(_ text: String) -> String {
    guard let value = Double(text), value == value.rounded(), abs(value) < 1e21 else { return text }
    return value == 0 ? "0" : String(format: "%.0f", value)
}

/// JSON.stringify's escapes: the quote, the backslash, and each control character.
private func quote(_ text: String) -> String {
    var out = "\""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\u{08}": out += "\\b"
        case "\u{0C}": out += "\\f"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
        default: out.unicodeScalars.append(scalar)
        }
    }
    return out + "\""
}
