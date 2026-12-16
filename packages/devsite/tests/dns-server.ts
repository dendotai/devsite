// A DNS server in place of Tailscale's: it answers one IPv4 address for every name.
import { afterEach } from "bun:test";
import { createSocket, type Socket } from "node:dgram";

const open: Socket[] = [];
afterEach(() => {
  for (const s of open.splice(0)) s.close();
});

// ip: null for a server that never replies. Returns its address.
export async function startDnsServer(ip: string | null): Promise<string> {
  const udp = createSocket("udp4");
  udp.on("message", (q, from) => {
    if (ip === null) return;
    let end = 12;
    while (q[end] !== 0) end += (q[end] ?? 0) + 1;
    const question = q.subarray(12, end + 5);
    const head = Buffer.from([q[0] ?? 0, q[1] ?? 0, 0x85, 0x80, 0, 1, 0, 1, 0, 0, 0, 0]);
    const answer = Buffer.from([
      0xc0,
      0x0c,
      0,
      1,
      0,
      1,
      0,
      0,
      0,
      0,
      0,
      4,
      ...ip.split(".").map(Number),
    ]);
    udp.send(Buffer.concat([head, question, answer]), from.port, from.address);
  });
  await new Promise<void>((r) => udp.bind(0, "127.0.0.1", r));
  open.push(udp);
  return `127.0.0.1:${udp.address().port}`;
}
