// The processes of this machine with their starts, for the repairs after a `brew upgrade`.
import Foundation

/// A process `ps` lists, with its start, which `ps` gives to the second.
package struct ListedProcess {
    package let pid: Int
    package let user: String
    package let started: Date
    package let args: String

    package var program: String {
        String(args.split(separator: " ").first ?? "")
    }
}

/// None when `ps` fails.
package func listedProcesses(_ env: [String: String]) -> [ListedProcess] {
    let call = ProgramCall("ps", ["-axo", "pid=,user=,lstart=,args="], env: env, seconds: TimeLimit.read)
    return parseProcesses(call.runNow().succeeded ?? "")
}

/// The lines of `ps -axo pid=,user=,lstart=,args=`: lstart is five words, as `Mon Jan  6 10:00:00 2020`, in local time.
func parseProcesses(_ text: String) -> [ListedProcess] {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
    return text.split(separator: "\n").compactMap { line in
        let words = line.split(separator: " ", omittingEmptySubsequences: true)
        guard words.count > 7, let pid = Int(words[0]),
              let started = formatter.date(from: words[2 ... 6].joined(separator: " ")) else { return nil }
        return ListedProcess(
            pid: pid,
            user: String(words[1]),
            started: started,
            args: words[7...].joined(separator: " "),
        )
    }
}
