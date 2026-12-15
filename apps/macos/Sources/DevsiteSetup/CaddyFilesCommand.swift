// `devsite caddy-files <dir> [--page <file>]`: writes guard.caddy and node.caddy into dir as the setup writes them, with the page of the file given, for the npm package's tests that run a real Caddy on devsite's route.
import DevsiteCaddy
import DevsiteMachine
import DevsiteSteps
import Foundation

/// 1 on a page the route refuses.
package func caddyFilesCommand(args: [String]) -> Int32 {
    var rest = args[...]
    guard let dir = rest.popFirst() else {
        FileHandle.standardError.write(Data("usage: devsite caddy-files <dir> [--page <file>]\n".utf8))
        return 1
    }
    var page: String?
    if rest.popFirst() == "--page", let file = rest.popFirst() {
        page = readText(file) ?? ""
    }
    do {
        try writeRouteFiles(into: dir, page: page)
    } catch {
        FileHandle.standardError.write(Data("\((error as? StopError)?.message ?? error.localizedDescription)\n".utf8))
        return 1
    }
    return 0
}
