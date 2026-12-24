---
status: accepted
---

# A root watcher lets Homebrew's Caddy through the firewall after an upgrade, on the node's notification

## Context and Problem Statement

A `brew upgrade caddy` while Caddy runs as a Homebrew service deletes the program the running Caddy started from and does not restart it. The macOS firewall then finds no path for the process and drops each connection from another machine after its first packet. The firewall also keys its entry on the Cellar path, `<brew prefix>/Cellar/caddy/<version>/bin/caddy`, which the upgrade changes; Homebrew's Caddy is ad-hoc signed and runs under launchd, so macOS shows no prompt for the new path (#250, as for dnsmasq in #252). Loopback is exempt, so `.localhost` names keep working and only other machines see the fault.

`devsite doctor` and setup repair both faults (#264), but only when the user runs them. A change to the firewall's list needs root, and devsite asks for root only in the setup's one `sudo` call.

## Considered Options

- **A root watcher that acts on the devsite node's notification**
- **launchd `WatchPaths` on `opt/caddy`**: `man launchd.plist` calls it race-prone and says it can miss changes.
- **A 60-second `StartInterval`**: runs all the time for a change that comes every few months.
- **The dnsmasq watcher doing Caddy's work**: a machine with no Tailscale runs no dnsmasq watcher, and one daemon would carry two jobs.
- **A launchd socket the node connects to**: `inetdCompatibility` "should be avoided" (`man launchd.plist`), and a socket needs a protocol where a notification needs none.
- **An `SMAppService` helper**: it ties the root part to devsite.app's signature and its approval in System Settings, for a job a LaunchDaemon file does.
- **devsite's own Developer ID signed Caddy**: it leaves Homebrew's Caddy and `brew services`, which ADR 0002 and ADR 0004 keep.
- **An admin password prompt from the node**: a prompt after each upgrade, often when no one is at the screen.
- **`doctor` only**: other machines stay cut off until someone runs it.

## Decision Outcome

Chosen option: "A root watcher that acts on the devsite node's notification", because other machines reach this one again within seconds of an upgrade, with no `devsite init`, no password, and no timer.

- A root LaunchDaemon, `/Library/LaunchDaemons/ai.den.devsite.caddy-firewall.plist`, runs a zsh watcher in the dnsmasq watcher's shape (ADR 0003). At its start and on each notify(3) notification `ai.den.devsite.caddy-firewall` (`notifyutil -w`), it allows `<brew prefix>/Cellar/caddy/<version>/bin/caddy`, the resolved path of `opt/caddy`, and removes the entries of Caddy Cellar paths that no longer exist. It allows no other path, since any process of the user's can post the notification and point `opt/caddy`. It does nothing while the firewall is off, and it records each path it added, for `devsite uninstall`.
- Setup installs it in its one `sudo` call, only for Homebrew's Caddy; `doctor` compares its files with the ones this devsite writes, as for the dnsmasq watcher.
- The devsite node watches `<brew prefix>/opt` with kqueue, because Homebrew deletes and recreates `opt/<formula>` on every upgrade (`Keg#optlink`), and it runs the same check at its own start. When the firewall does not allow the installed Caddy, the node posts the notification and waits up to 10 s until `socketfilterfw --listapps` lists it as allowed. When Caddy started before Homebrew installed its program, the node runs `brew services restart caddy`. A Caddy with `caddy.run` set to manual, a root Caddy, and a Caddy that `brew services` does not run are left alone.
- The same watch covers dnsmasq: when devsite's dnsmasq started before Homebrew installed its program, the node posts `ai.den.devsite.dnsmasq`, and the dnsmasq watcher restarts dnsmasq; its start lets the installed program through the firewall (ADR 0003).
- notify(3) has one namespace for every client, so a notification the node posts as the user reaches the root watchers; a run on a machine with a root LaunchDaemon confirmed it.

### Consequences

- Good, because after a `brew upgrade` of Caddy or dnsmasq, other machines reach this one again within seconds, with no `devsite init` and no password.
- Good, because an existing machine gets the watcher from the setup that a red `doctor` line starts after a devsite update.
- Bad, because a `brew reinstall` counts as an upgrade, as it replaces the program a running process started from. The node compares a process's start, which `ps` gives for any user's process, with the status-change time of the installed program: a pour keeps the bottle's creation and modification times, from the day the bottle was built, and `lsof` cannot read a root process's program as the user.
- Bad, because a Caddy from another installer gets no automatic repair (`docs/limitations.md`).
