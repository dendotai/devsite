---
status: accepted
---

# devsite.app installs, sets up, and updates devsite, and the npm package is a client

## Context and Problem Statement

The devsite node is the signed devsite.app (#112). Three faults follow when the npm package `@den-ai/devsite` owns it, with an `init` that installs it, sets up the machine, and is the only thing that updates it (#179):

- A dev dependency of one project installs an app for the whole machine, with a Login Items row and a menu bar part to come.
- The node updates only when someone runs `init`. Renovate updates `@den-ai/devsite` in each project on its own schedule, so a project soon runs a newer devsite than the node, and `doctor` turns red.
- The setup lives in the TypeScript CLI, while the program it sets up is Swift (ADR 0006), so a later setup screen in the app would need a second copy of the steps.

## Considered Options

- **devsite.app installs, sets up, and updates devsite, and the npm package is a client**
- **The npm package installs and updates the node (#112, #179 as written)**: a project's dev dependency installs a machine-wide app, and the node updates only on `init`.
- **Setup only at the app's first launch**: a machine could no longer be set up over SSH.
- **Setup in both the CLI and the app**: two copies of the same steps drift apart.
- **Only the setup in the app, with `doctor`'s checks, `uninstall`, and `ca` kept in the CLI**: each check and each path the setup writes would exist in two languages.
- **The feed on GitHub's release address**: it can never move for copies already installed.
- **`releases.den.ai` as a redirect to GitHub's release files**: free with no upload step, but it cannot serve a private product's files without a GitHub login, and every app should get its updates one way.
- **The trust over SSH through the authorization database (loosen the `com.apple.trust-settings.admin` rule for the time of the trust)**: macOS refuses to change that rule over SSH, even for root (`security authorizationdb write` fails with `NO (-60005)`), so the trust stays a step for the machine's screen (#122).

## Decision Outcome

Chosen option: "devsite.app installs, sets up, and updates devsite, and the npm package is a client", because a project's dependency then installs no machine-wide app, the app stays at least as new as every project by updating itself, and the setup exists once.

- devsite.app is devsite's install. `init` downloads the newest release from the update feed on `https://releases.den.ai/devsite/` into `/Applications`, with no sudo, so a release whose app job failed leaves `init` on the last good one (#320).
- The app holds the setup: every setup step (the node's registration, Caddy's route, the dnsmasq LaunchDaemon, the CA root import and its trust, the Tailscale secret) is Swift code in the app, written once, and so are the checks `doctor` runs, `uninstall`, and `ca`, because the setup plans a step for each failed check and `uninstall` removes each thing the setup writes. Two things start the setup:
  - A launch of the app from Finder: it runs the checks, and when one fails it opens a Terminal window that runs the app's `setup`, so the plan, the diff of the user's files, and the prompts have one front end. When every check passes, it only registers the devsite node.
  - The app's command line, `devsite.app/Contents/MacOS/devsite setup`, in a terminal, with `sudo` there.
- `bunx devsite init` stays as one command that sets up a machine from a terminal, over SSH included (`ssh -t <machine> bunx devsite init`): when the app is missing or older than the newest release, it downloads it, checks that devsite's Team ID signed it, and installs it; then it runs the app's `setup` in the same terminal. `init` holds no setup step of its own.
- macOS refuses a change to certificate trust with no one at the machine's screen (#122), so over SSH the setup does every other step and ends by naming the trust as the one step left for that machine's screen. `doctor` on that machine shows the CA as not trusted, with the fix; the menu bar part shows it too once it exists.
- Over SSH the login Keychain is locked, so when the Tailscale secret's write fails as locked, the setup runs `security unlock-keychain`, which asks for the login password in the terminal, and then stores the secret (#122). The login item (`open` with the app's `register`) and the firewall step (`socketfilterfw --unblockapp` under `sudo`) work over SSH while the user is logged in at the machine's screen (#122).
- A run over SSH on a second machine, with a build signed with the Developer ID, confirmed these steps (#228): devsite.app's own Keychain write after `security unlock-keychain`, the login item, and the firewall step. With the CA not trusted, the setup named "Open devsite.app at this machine's screen" and exited 1, and `doctor` showed the CA as not trusted. Opening devsite.app at that machine's screen trusted the CA, and `doctor` turned green.
- The app updates itself with Sparkle, set up as the io app sets it up, with one change: the feed lives at `https://releases.den.ai/devsite/appcast.xml`, served from one R2 bucket for every app, because an installed app keeps the feed address it shipped with, so an address on GitHub's domain could never move. The release workflow uploads the app and `appcast.xml` there, the app reads the feed about once a day, each update is signed with an EdDSA key whose private half is `SPARKLE_EDDSA_PRIVATE_KEY` in the secret store and the repo's CI secrets, and only a published build starts the updater. ADR 0008 names the process that runs it and when it installs.
- The npm package is a client: the Vite plugin, and the CLI, whose `doctor`, `uninstall`, and `ca` run the app's commands of the same names. Renovate updates it in each project, and the app updates itself; the two meet only at the node's HTTP API. The node is the newest release, so it is at least as new as any project's devsite.

### Consequences

- Good, because the setup steps, `doctor`'s checks, `uninstall`, and `ca` exist once, in Swift.
- Good, because `init` installs the newest app, not the one of its own version. A node newer than the CLI is the normal case.
- Bad, because the release workflow publishes the npm package and the app to GitHub and also uploads the app and `appcast.xml` to the R2 bucket, with an R2 token in the secret store and the repo's CI secrets.
- Bad, because the EdDSA pair is one more key to keep. A new pair locks out every installed app, because an installed app accepts only updates signed with the key it shipped with.

## More Information

This ADR replaces #112's user stories 10 and 15 (`init` downloads the app of its own version and never installs an older node).
