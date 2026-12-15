// The node's API as the clients (init, uninstall, and the checks) read it. devsite.app's node serves it (apps/macos/Sources/DevsiteNode), with its own Codable copies of these types.

// Each call between nodes carries this number, and each answer carries the answering node's; a node on another number shows in `doctor`.
export const PROTOCOL = 1;

// The receiving node serves a request with this header from its own projects only, so two nodes never pass one request back and forth.
export const RELAYED_HEADER = "devsite-relayed";

export type StartCommand = { cwd: string; command: string };

export type Project = {
  // The package.json name of the project, for the offline page.
  project: string;
  port: number;
  folder: string;
  machine: string;
  live: boolean;
  // The moment of the last start, in UTC (2026-01-31T09:00:00Z); a day (2026-01-31) from an older node.
  lastUsed: string;
  devsiteVersion: string;
  // Absent when the node could not find it, and from an older devsite.
  startCommand?: StartCommand;
};

// One per Tailscale IP of this machine: the address the node listens on for other machines, with the error code while another program holds the port, and the fallback address it listens on meanwhile.
export type TailnetListener = { address: string; error?: string; fallback?: string };

// no-secret: the login Keychain holds no OAuth client secret. unknown: the route is not read yet, or Tailscale's API gave no answer; why says which.
export type RouteState =
  | { role: "main"; ip: string }
  | { role: "follower"; machine: string; ip: string }
  | { role: "no-secret" }
  | { role: "unknown"; why: string };

export type Status = {
  version: string;
  pid: number;
  projects: Record<string, Project>;
  // Absent from an older node.
  tailnetListeners?: TailnetListener[];
  route?: RouteState;
  // The program the node runs on, and whether a call from this machine to the node on its Tailscale IP gets the node's answer: the macOS firewall check reads both. Absent from an older node; answersOnTailnet is also absent with no Tailscale IP.
  runtime?: string;
  answersOnTailnet?: boolean;
  // The name Tailscale gives this machine, which the other machines list it by. Absent from an older node and with no tailnet.
  tailnetName?: string;
};

// What the node's call to another machine's node got: same-protocol for a node that answered, and blocked for a node that gave no answer on a machine that is up (#126). ip and port, the port the call went to, are absent from an older node. programOnUpMachine: another program gave an HTTP answer on a machine that answers `tailscale ping` (#171).
export type PeerState = { machine: string; ip?: string; port?: number } & (
  | { state: "same-protocol" | "denied" | "refused" | "timeout" | "blocked" }
  | { state: "not-a-node"; programOnUpMachine?: true }
  | { state: "other-protocol"; protocol: number | null }
);
