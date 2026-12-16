// A port for a real Caddy of the pass tests, which takes its port from a config file and cannot ask the OS for one.
import { createServer } from "node:net";

const isFree = (port: number, host: string) =>
  new Promise<boolean>((resolve) => {
    const s = createServer();
    s.once("error", () => resolve(false));
    s.listen(port, host, () => s.close(() => resolve(true)));
  });

// Under `bun test --parallel`, each worker (BUN_TEST_WORKER_ID, from 1) picks from its own slice of the range, so two workers never pick one port between the check and the listen. A machine with more than 16 workers shares slices.
const RANGE_START = 20_000;
const RANGE_SIZE = 12_000;
const WORKER_SLICES = 16;
const workerId = Number(process.env.BUN_TEST_WORKER_ID) || 0;
const [sliceStart, sliceSize] =
  workerId === 0
    ? [RANGE_START, RANGE_SIZE]
    : [
        RANGE_START + ((workerId - 1) % WORKER_SLICES) * (RANGE_SIZE / WORKER_SLICES),
        RANGE_SIZE / WORKER_SLICES,
      ];

// A test picks its ports before anything listens on them, so a port given out still looks free: the recent picks stay out of the next ones.
const RECENT_PICKS_KEPT = 32;
const recentPicks: number[] = [];

// A port free on both loopback addresses. It lies below the ephemeral range of macOS (49152 up) and of Linux (32768 up): the OS gives a port 0 server or an outgoing connection a port from that range, so a port there can be taken between this check and the listen.
export async function freePort(): Promise<number> {
  for (;;) {
    const port = sliceStart + Math.floor(Math.random() * sliceSize);
    if (recentPicks.includes(port)) continue;
    if ((await isFree(port, "127.0.0.1")) && (await isFree(port, "::1"))) {
      recentPicks.push(port);
      if (recentPicks.length > RECENT_PICKS_KEPT) recentPicks.shift();
      return port;
    }
  }
}
