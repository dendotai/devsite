// devsite.app's main executable: registers the node as the app's agent, so macOS names devsite with its icon in the "App Background Activity" notice and in Login Items.
// register() fails with "Operation not permitted" from a program a shell started; run it through `open` (`open -a devsite --args unregister`).
import Foundation
import ServiceManagement

let agent = SMAppService.agent(plistName: "ai.den.devsite.app.node.plist")

switch CommandLine.arguments.dropFirst().first ?? "register" {
case "register":
    do { try agent.register() } catch {
        FileHandle.standardError.write(Data("devsite: could not register the devsite node: \(error)\n".utf8))
        exit(1)
    }
case "unregister":
    do { try agent.unregister() } catch {
        FileHandle.standardError.write(Data("devsite: could not unregister the devsite node: \(error)\n".utf8))
        exit(1)
    }
default:
    FileHandle.standardError.write(Data("usage: devsite-app [register | unregister]\n".utf8))
    exit(2)
}
