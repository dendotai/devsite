// The y/n question the setup asks before it changes anything, on the terminal, as the npm package's yeah-no asks it: one key answers, Enter takes the default, and Ctrl-C ends the process as it always does.
import Foundation

/// The letters the Y and N keys type on the macOS layouts in yeah-no's table (src/tables.generated.ts, from Unicode CLDR release-43, which does not change), so the keys answer on every layout there: `н` and `т` on Russian.
private let otherLayoutAnswers: [String: Bool] = [
    "Ν": false, "Υ": true, "ν": false, "υ": true, // Greek
    "Н": true, "Т": false, "н": true, "т": false, // Cyrillic
    "Յ": true, "Ն": false, "յ": true, "ն": false, // Armenian
    "ט": true, "מ": false, // Hebrew
    "إ": false, "ر": false, "غ": true, // Arabic
    "ნ": false, "ყ": true, // Georgian
]

private let pressYOrN = "Press y or n."
private let switchLayout = "Press y or n. A non-Latin layout types another letter, so switch to a Latin layout."

/// Reads keys from `terminal`; the default shows as `[Y/n]` or `[y/N]`.
func confirm(_ question: String, defaultYes: Bool, terminal: Int32) -> Bool {
    let prompt = "\(question) \(defaultYes ? "[Y/n]" : "[y/N]") "
    var saved = termios()
    tcgetattr(terminal, &saved)
    var raw = saved
    raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
    // Raw mode first: the terminal echoes a key typed between the two calls, and the answer would print it again.
    tcsetattr(terminal, TCSANOW, &raw)
    defer { tcsetattr(terminal, TCSANOW, &saved) }
    let out = FileHandle.standardOutput
    out.write(Data(prompt.utf8))
    while true {
        let answer: Bool
        switch readKey(terminal) {
        case nil, "\r", "\n":
            answer = defaultYes
        case "\u{03}":
            tcsetattr(terminal, TCSANOW, &saved)
            out.write(Data("\n".utf8))
            kill(getpid(), SIGINT)
            return false
        case "y", "Y":
            answer = true
        case "n", "N":
            answer = false
        case "\u{1B}":
            dropEscapeSequence(raw, terminal)
            continue
        case let .some(key) where otherLayoutAnswers[key] != nil:
            answer = otherLayoutAnswers[key] ?? defaultYes
        case let .some(key):
            out.write(Data("\n\(isOtherLayoutLetter(key) ? switchLayout : pressYOrN)\n\(prompt)".utf8))
            continue
        }
        out.write(Data("\(answer ? "y" : "n")\n".utf8))
        return answer
    }
}

/// One key as the text it types; nil at the end of the input.
private func readKey(_ terminal: Int32) -> String? {
    var bytes: [UInt8] = []
    while true {
        var byte: UInt8 = 0
        guard read(terminal, &byte, 1) == 1 else { return nil }
        bytes.append(byte)
        if let key = String(bytes: bytes, encoding: .utf8) {
            return key
        }
        // A letter outside ASCII arrives as up to 4 bytes.
        if bytes.count >= 4 {
            bytes = []
        }
    }
}

/// An escape sequence (an arrow key, a function key) is one key, not letters: the rest of it, which follows at once, is dropped.
private func dropEscapeSequence(_ raw: termios, _ terminal: Int32) {
    var wait = raw
    wait.c_cc.16 = 0 // VMIN
    wait.c_cc.17 = 1 // VTIME, in tenths of a second
    tcsetattr(terminal, TCSANOW, &wait)
    var rest = [UInt8](repeating: 0, count: 8)
    _ = read(terminal, &rest, rest.count)
    var back = raw
    tcsetattr(terminal, TCSANOW, &back)
}

/// A letter outside Latin comes from another layout, so the hint names the layout.
private func isOtherLayoutLetter(_ key: String) -> Bool {
    !key.allSatisfy(\.isASCII) && key.unicodeScalars.count == 1
        && key.unicodeScalars.allSatisfy(CharacterSet.letters.contains)
}

/// The question needs a terminal on stdin: a pipe has no key to press.
func stdinIsTerminal() -> Bool {
    isatty(STDIN_FILENO) == 1
}

/// A line typed with nothing shown, as a password prompt reads it; nil for Ctrl-C or the end of the input.
func readHidden(_ question: String, terminal: Int32) -> String? {
    var saved = termios()
    tcgetattr(terminal, &saved)
    var raw = saved
    raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
    tcsetattr(terminal, TCSANOW, &raw)
    defer { tcsetattr(terminal, TCSANOW, &saved) }
    let out = FileHandle.standardOutput
    out.write(Data(question.utf8))
    defer { out.write(Data("\n".utf8)) }
    var line = ""
    while true {
        switch readKey(terminal) {
        case nil, "\u{03}":
            return nil
        case "\r", "\n":
            return line.trimmingCharacters(in: .whitespaces)
        case "\u{7F}", "\u{08}":
            if !line.isEmpty {
                line.removeLast()
            }
        case let .some(key):
            line += key
        }
    }
}

extension Context {
    /// The terminal the setup asks on: stdin, or, when stdin was a pipe a flag read (`--ca -`), the process's controlling terminal. DEVSITE_TTY names a test's terminal. nil when there is none.
    func askTerminal(stdinPiped: Bool) -> Int32? {
        guard stdinPiped else { return stdinIsTerminal() ? STDIN_FILENO : nil }
        let path = env["DEVSITE_TTY"].flatMap { $0.isEmpty ? nil : $0 } ?? "/dev/tty"
        let terminal = open(path, O_RDWR | O_NOCTTY)
        guard terminal >= 0 else { return nil }
        guard isatty(terminal) == 1 else {
            close(terminal)
            return nil
        }
        return terminal
    }
}

/// Closes a terminal askTerminal opened; stdin stays open.
func closeAskTerminal(_ terminal: Int32?) {
    if let terminal, terminal != STDIN_FILENO {
        close(terminal)
    }
}
