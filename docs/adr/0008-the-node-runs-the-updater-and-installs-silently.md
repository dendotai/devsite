---
status: accepted
---

# The devsite node runs the updater and installs silently, because no other process stays on

## Context and Problem Statement

ADR 0007 has devsite.app update itself with Sparkle, from `https://releases.den.ai/devsite/appcast.xml`. Sparkle runs inside a process of the app, and devsite.app has no window and no menu bar part: its main program (`devsite-app`) exits right after it registers the devsite node or runs the checks (#199). The devsite node is the only process of the app that stays on, and it is also the proxy of every dev site on the machine. An update replaces the app, so it stops the node, and a new version can add a check whose setup step needs the `sudo` password or the machine's screen.

## Considered Options

- **The devsite node runs the updater and installs an update at once, with no prompt**
- **A helper process that the node starts once a day to run the updater**: a second process and scheduler, and the node must restart for the update anyway.
- **A menu bar part that runs the updater**: a large build for this change; the node still restarts.
- **Install only when the node has no open connection**: a machine with a tab that keeps a websocket open never updates.
- **Install only on the user's command**: the node falls behind its projects, the problem ADR 0007 removes.
- **The start after an update opens Terminal for every red check**: a check that stays red, such as the CA trust that waits for the machine's screen, would open a window at every update.
- **A red check after an update leaves the node down, as a start from Finder does (#199)**: the proxy of every dev site stays down until someone runs the setup.
- **The node waits for its daily check when a newer project registers**: a project can run up to a day on a node without its new feature.

## Decision Outcome

Chosen option: "The devsite node runs the updater and installs an update at once, with no prompt", because the node is the only process of the app that stays on, and with no menu bar part nothing exists for a click.

- The devsite node runs Sparkle's updater. Only the release workflow builds the app with the updater on, so a local build never replaces itself.
- The node installs an update as soon as it finds one, with no prompt. Until devsite.app has a menu bar part, nothing exists for a click; once it has one, the update waits for a click there, as io's does.
- Sparkle waits only on the app's main program (`devsite-app`), which is not running, so it replaces the bundle under the running node and relaunches nothing, as a run on a real machine showed (#254). The node then ends with exit code 75, and the agent's `KeepAlive` starts the new node from the new bundle.
- The node checks the feed about once a day, and at once when a project registers with a devsite newer than the node. `bun dev` then prints one line that names both versions and says the node updates now. `doctor` keeps its red check for a project newer than the node, and its fix says that the node updates itself and that `bunx devsite init` updates it at once.
- Before it installs, the node writes a marker file in `~/Library/Application Support/devsite/`. The node's own start under launchd after the update finds the marker and has the app's launcher run `devsite after-update` in the user's login shell, as a Finder launch runs its checks. It runs the checks and opens Terminal with `devsite setup` only for a red check whose setup step no earlier start has shown. It adds that step to a list of shown steps in the same directory and deletes the marker. A start of the app from Finder by hand stays as #199 has it.

### Consequences

- Good, because the node stays at least as new as the projects on the machine, with no step for the user.
- Bad, because an update restarts the proxy: a request in flight at that moment fails, and the dev sites are down for the seconds the restart takes.
- Bad, because a setup step that a new version adds shows once, as a Terminal window, possibly with no one at the screen; a step left red after that shows only in `doctor`.
- Bad, because the node holds Sparkle, so the app's build embeds Sparkle.framework and signs it.
