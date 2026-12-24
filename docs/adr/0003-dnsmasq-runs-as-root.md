---
status: accepted
---

# One root dnsmasq, on the Tailscale IP only, answers the phone's `.internal` lookups

## Context and Problem Statement

The phone reaches `.internal` through Tailscale split DNS, which sends its queries to port 53 on the machine's Tailscale IP. Something on the machine must answer there.

Caddy runs without root (ADR 0002). dnsmasq cannot: dnsmasq 2.93, run as the user on a port below 1024, failed to bind `127.0.0.1` and the Tailscale IP with `Permission denied`, with and without `listen-address`. dnsmasq on macOS always forces `bind-interfaces` and binds each address on its own, and macOS lets only root do that below port 1024.

The same binding rule makes a dnsmasq that names an absent address exit at start. A dnsmasq that listens on `127.0.0.1` and the Tailscale IP therefore dies whenever Tailscale is off, and a machine that sends its `.internal` lookups to it through `/etc/resolver/internal` waits for a timeout on each one.

With Tailscale on, the machine's main DNS server is Tailscale's `100.100.100.100`, which follows the same split DNS route as the phone, so the machine resolves `.internal` with no resolver file. With Tailscale off, `.internal` names get NXDOMAIN from the network's DNS server at once.

## Considered Options

- **One root dnsmasq of devsite's own, on the Tailscale IP only, which a root watcher starts and stops**
- **dnsmasq run as the user**: macOS refuses the bind below port 1024 with `Permission denied`.
- **launchd `KeepAlive` on dnsmasq alone**: while Tailscale is off, a failed start and a log line about every 10 s, and the phone waits up to about 10 s after Tailscale connects.
- **launchd `WatchPaths` on DNS files**: `/var/run/resolv.conf` and the SystemConfiguration plists never fired; the `/etc/resolv.conf` symlink fired on 3 of 4 changes, 2 to 7 s late.
- **A second dnsmasq for the machine's own lookups, run as the user on `127.0.0.1:5354`, with `/etc/resolver/internal` pointing at it**: one more service and one more `sudo` file, only so that `.internal` also works on the machine while Tailscale is off.
- **devsite's lines inside the user's dnsmasq config**: its listen lines apply to the whole dnsmasq and would cut the user's dnsmasq off their LAN or kill it when Tailscale is off.

## Decision Outcome

Chosen option: "One root dnsmasq of devsite's own, on the Tailscale IP only, which a root watcher starts and stops", because only root can bind port 53 on the Tailscale IP, and a root dnsmasq carries none of the costs ADR 0002 lists for a root Caddy.

- devsite runs one dnsmasq of its own, as root, under its own LaunchDaemon and config file. It listens on the Tailscale IP only and answers `address=/internal/<Tailscale IP>`.
- devsite writes no `/etc/resolver/internal` and runs no dnsmasq for the machine itself. It never changes a dnsmasq the user runs.
- With no Tailscale on the machine, devsite installs no dnsmasq.
- devsite's LaunchDaemon runs a small root watcher that waits on macOS's network-change notifications (`State:/Network/Interface/[^/]+/IPv4`, `State:/Network/Global/IPv4`), finds the Tailscale IP by its `100.64.0.0/10` address, and starts dnsmasq when the IP appears and stops it when the IP goes, after the burst of events settles. In a test, the notifications arrived 99 to 124 ms after Tailscale went down or up.
- Before each dnsmasq start, the watcher adds dnsmasq's real path, the Homebrew Cellar path that a `brew upgrade` changes, to the macOS firewall's list as allowed. The firewall otherwise blocks the root dnsmasq, even for a query from the machine itself to its Tailscale IP, and `socketfilterfw --unblockapp` alone adds no entry (#252). The watcher records each path it added, for `devsite uninstall`, and removes the entries of dnsmasq Cellar paths that no longer exist.
- The watcher exits non-zero only when `scutil` ends, and launchd starts it again only then (`KeepAlive` with `SuccessfulExit` false), so a lost notifier does not leave dnsmasq down until the next `init`.

### Consequences

- Good, because a root dnsmasq needs no password on every `init`, has no root-owned Homebrew paths, no files in the user's storage, and no admin API; after the bind it runs as `nobody`.
- Good, because `.localhost` always works on the machine, `.internal` works there while Tailscale is on, and with Tailscale off a `.internal` URL shows "site not found" at once.
- Good, because `doctor` compares the installed watcher and LaunchDaemon with the ones this devsite writes, so an update that changes either opens the setup for one `sudo` step.
- Bad, because `sudo` runs on the first setup and when the Tailscale IP changes: dnsmasq rereads `address=` and `listen-address=` only on a restart.
- Bad, because a user's own dnsmasq that binds every address at its start, the Tailscale IP included, takes that address first; devsite's dnsmasq then fails alone, and `doctor` checks the answer on the Tailscale IP, not which dnsmasq gives it.

## More Information

The watcher also restarts dnsmasq when the devsite node notifies it after a `brew upgrade` ([ADR 0009](0009-a-root-watcher-repairs-the-firewall-after-a-brew-upgrade.md)).
