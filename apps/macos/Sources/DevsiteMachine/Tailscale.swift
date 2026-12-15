// The Tailscale CLI, for the node and the setup.

/// The domain of the split DNS route devsite keeps.
package let splitDnsDomain = "internal"

/// The name devsite asks its dnsmasq and Caddy for: devsite's dnsmasq answers every `.internal` name with this machine's own IP.
package let probeName = "devsite-check.\(splitDnsDomain)"

/// The Tailscale apps from the Mac App Store and Tailscale's site put no `tailscale` on PATH; their CLI sits inside the app. That CLI, run with no terminal as launchd runs the node, starts the Tailscale GUI and prints no answer; TAILSCALE_BE_CLI=1 makes it act as the CLI.
package func tailscaleCall(_ args: [String], env: [String: String], seconds: Double) -> ProgramCall {
    let app = systemPath(env, ["Applications", "Tailscale.app", "Contents", "MacOS", "Tailscale"])
    let cli = env.devsite.tailscale ?? programPath("tailscale", env: env) ?? app
    return ProgramCall(cli, args, env: env.merging(["TAILSCALE_BE_CLI": "1"]) { $1 }, seconds: seconds)
}

/// A dotted IPv4 address, as Tailscale lists one beside its IPv6 address.
package func isIpv4(_ address: String) -> Bool {
    address.wholeMatch(of: /\d{1,3}(?:\.\d{1,3}){3}/) != nil
}

/// The one Tailscale IP of a machine that other nodes call and key it by.
package func peerIp(of ips: [String]) -> String? {
    ips.first(where: isIpv4) ?? ips.first
}
