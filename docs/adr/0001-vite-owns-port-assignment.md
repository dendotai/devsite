---
status: accepted
---

# Vite owns port assignment, so no other process can take the port first

## Context and Problem Statement

The dev server needs a fresh ephemeral port per run, so any number of projects can run at once. The tempting way is that the plugin picks the port: a `freePort()` helper binds a throwaway socket to port 0, reads the number the OS assigned, closes the socket, and passes the number to Vite with `strictPort: true`.

Between that close and Vite's own bind, a window that spans all of Vite's config resolution and plugin setup, the port belongs to nobody. Any other process can take it, a second dev server that does the same included, and `strictPort: true` then kills the server with "Port N is already in use", with no retry (#11).

## Considered Options

- **Vite binds port 0, and the plugin reads the bound port**
- **The plugin picks a free port and passes it with `strictPort: true`**: the port belongs to nobody through Vite's whole startup, and a collision stops the server with no retry.

## Decision Outcome

Chosen option: "Vite binds port 0, and the plugin reads the bound port", because the OS assigns the number at the moment of binding, so no pre-picked number exists to race over.

The plugin sets `server: { port: 0 }` and lets Vite bind the port. It reads the real port in the `listening` callback (`server.httpServer.address().port`) and registers it with the devsite node there (ADR 0005). It sets no `strictPort`, which has no meaning without a pre-picked port.

### Consequences

- Good, because the race over the startup window is gone.
- Bad, because a gap of milliseconds remains inside Vite: it probes with a throwaway socket, then binds, and a collision there makes Vite exit with a hard error. Accepted, because the window is smaller by orders of magnitude and a restart recovers.
- Bad, because the port number does not exist until the server is bound. Anything that needs it must read it at listen time, as this plugin does. Another Vite plugin or tool that reads `server.port` from the resolved config sees `0`; none exist in our projects today, and this is the constraint to check before adding one.
- Vite `^8.0.0` stays the peer range. Vite 8.2.1+ has an explicit `port: 0` code path that binds a port the OS assigns. Earlier 8.x reads 0 as no port: 8.1.0's `startServer` starts at 5173 and takes the next free port. The plugin reads the bound port on both paths, so registration works on both; printed URLs read it from the bound server too.
