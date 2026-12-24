---
status: accepted
---

# devsite sets defaults and refuses little, so the user can always keep their setup

## Context and Problem Statement

devsite changes things the user or other programs also use: the Caddyfile's global options, a running Caddy and its runtime routes, dnsmasq's config, the trust store. A design that covers the known scenarios still misses some. In a missed scenario, a user whose own setup breaks must not have to choose between that setup and devsite.

## Considered Options

- **devsite sets a default for each change to a shared thing and refuses only what it cannot work with**
- **devsite prohibits a setup it does not prefer, such as a root Caddy**: fewer privileges is a real reason to set a default, and not a good reason to prohibit.
- **devsite covers the known scenarios only, with safe handling or a warning**: it still misses some.

## Decision Outcome

Chosen option: "devsite sets a default for each change to a shared thing and refuses only what it cannot work with", because some scenario is always missed, and a user in it must not have to turn devsite off to keep their own setup working.

- devsite picks a default for each change to a shared thing, and prohibits nothing it can work with. A preference (fewer privileges, less code) sets the default; only a case devsite cannot work in is refused.
- A machine setting in `~/Library/Application Support/devsite/config.json` (ADR 0005) hands a change to a shared thing to the user: `caddy.config` names the Caddy config, `caddy.user` the user Caddy runs as, and `caddy.run` and `dnsmasq.run`, set to `manual`, leave the Caddy process and dnsmasq to the user. With a `run` setting on, `init` skips the change and prints what must be true instead. The trust of Caddy's CA root and devsite's own firewall entry have no setting, because the setup skips each one when its result is already there.
- `doctor` checks outcomes, never devsite's method: `.internal` resolves to the right address, the served certificate chains to the pinned CA, each devsite route has the LAN guard and answers. A setup the user built another way passes. The "Setup" section `doctor` prints above the checks (install kind, config files, service manager, user, storage) is information, not a check: it never changes the exit code.
- A message that stops `init` names the setting that gets the user past it.

### Consequences

- Good, because a root Caddy the user runs stays, with `sudo` on each reload (ADR 0002).
- Bad, because each shared change with a setting adds a path through `init` to test.
- Bad, because the split DNS route is an exception, with no setting (#110): a devsite node with no stored OAuth client secret never writes it, and `doctor` is red there, a route made by hand included.
