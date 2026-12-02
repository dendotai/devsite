import { expect, spyOn, test } from "bun:test";
import { createServer, type Socket } from "node:net";
import { fallbackPorts } from "../src/node/tailnet";
import { freePort, refused } from "./two-macs";

// A net server keeps its open connections after close(), as the node's fallback listener does (#162).
test("refused sees a closed listener, though a connection from an earlier check stays open", async () => {
  const sockets: Socket[] = [];
  const server = createServer((socket) => {
    sockets.push(socket);
    socket.on("data", () =>
      socket.write("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: keep-alive\r\n\r\nhello"),
    );
  });
  await new Promise<void>((r) => server.listen(0, "::1", r));
  const { port } = server.address() as { port: number };
  try {
    expect(await refused(port, "::1")).toBe(false);
    server.close();
    expect(await refused(port, "::1")).toBe(true);
  } finally {
    server.close();
    for (const s of sockets) s.destroy();
  }
});

// Two picks never share a port or a fallback port (#191: the relay tests failed when they did).
test("freePort never gives a port, or a fallback port, that it gave just before", async () => {
  const draws = [0.5, 0.5, 0.2];
  const random = spyOn(Math, "random").mockImplementation(() => draws.shift() ?? 0.8);
  try {
    const first = await freePort();
    const second = await freePort();
    expect([second, ...fallbackPorts(second)]).not.toContain(first);
    expect([first, ...fallbackPorts(first)]).not.toContain(second);
  } finally {
    random.mockRestore();
  }
});
