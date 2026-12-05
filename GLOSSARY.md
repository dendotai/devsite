# devsite

devsite serves each project's dev server at `https://<name>.internal` and `https://<name>.localhost`, on each machine and on the phone.

## Language

**Machine**:
A computer of your Tailscale user that runs a devsite node.
_Avoid_: Mac, host

**devsite node**:
The devsite server that stays on, one on each machine; it holds all of devsite's logic and files.
_Avoid_: daemon, agent, service

**Client**:
A program that sends a request to the devsite node and shows the answer: the command-line tool, the Vite plugin, the menu bar app.

**Peer**:
The devsite node on another machine of your Tailscale user.

**Peer port**:
The port, 47380, on which each devsite node listens for the other devsite nodes on its machine's Tailscale IPs.

**Fallback port**:
A port where a devsite node listens while another program holds the peer port on its Tailscale IP: one of 47381–47384, or a free port the OS gives when those are taken too.

**Protocol number**:
The number each call between devsite nodes carries; a devsite node on another number shows in `doctor` and does not count as gone.

**Live**:
A project is live on a machine when its dev server there answers; a machine that gives no answer, or serves only the offline page, does not count.
_Avoid_: running, up

**Start command**:
The command that last started a project's dev server, with the folder it was started in; the offline page shows it as one line to copy.

**Unused**:
A project is unused on a machine when it is not live there and has not started there for 90 days.

**Main machine**:
The machine the `internal` split DNS route names; the phone's requests reach it first.
_Avoid_: Main Mac, route's machine, primary

**Heartbeat**:
What the main machine's devsite node sends every 2 seconds on the open connection from each other devsite node; 3 missed heartbeats start a takeover, unless the main machine answers `tailscale ping` while no call reaches its devsite node.

**Follower**:
A devsite node that listens for the main machine's heartbeats.

**Takeover**:
Another machine becomes the main machine when the main machine is gone.

**Pass**:
The Caddy of a machine whose devsite node is stopped sends a request to the main machine.

**Relay**:
A devsite node sends a request for a name live on another machine over HTTPS to the Caddy of that machine, not to its dev server.
