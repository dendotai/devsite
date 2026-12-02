// devsite node: runs the node until launchd stops it (ADR 0005). Its first line on stdout names the port it listens on, so a test that asks for port 0 learns the port the OS gave.
import DevsiteNode
import Foundation

/// Caddy's one route proxies to this port, so it is fixed: the OS never assigns a port below 49152 on macOS.
let nodePort = 47380

let usage = "usage: devsite node [--port <n>]"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())
guard args.first == "node" else { fail(usage) }
args.removeFirst()

var portText: String?
while let arg = args.first {
    args.removeFirst()
    if arg == "--port", let value = args.first {
        args.removeFirst()
        portText = value
    } else if arg.hasPrefix("--port=") {
        portText = String(arg.dropFirst("--port=".count))
    } else {
        fail(usage)
    }
}

let port: Int
if let portText {
    guard let number = Int(portText), (0 ... 65535).contains(number) else {
        fail("--port must be a port number, not \"\(portText)\"")
    }
    port = number
} else {
    port = nodePort
}

do {
    let node = try startNode(port: port, env: ProcessInfo.processInfo.environment)
    print("devsite node: listening on 127.0.0.1:\(node.port)")
    fflush(stdout)
    // launchd and the tests stop the node with SIGTERM, whose default action ends it: the state is on disk after each change.
    try node.wait()
} catch NodeError.portTaken {
    fail("devsite node: another process listens on 127.0.0.1:\(port); `lsof -i :\(port)` names it")
} catch {
    fail("devsite node: \(error)")
}
