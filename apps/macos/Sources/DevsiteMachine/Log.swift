import Foundation

/// A line in the node's log, which the agent's `--log` sends to ~/Library/Logs/devsite/node.log.
package func logError(_ message: String) {
    FileHandle.standardError.write(Data("devsite node: \(message)\n".utf8))
}
