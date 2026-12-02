import { expect, test } from "bun:test";
import { createServer, type Socket } from "node:net";
import { refused } from "./two-macs";

// The node closes a fallback port with `server.close()`, which keeps the connections already open. A check of the port that reuses a connection from an earlier check reaches the old server and finds the port taken (#162). A net server keeps its connections after close(), as the node's server did there.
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
  expect(await refused(port, "::1")).toBe(false);
  server.close();
  const after = await refused(port, "::1");
  for (const s of sockets) s.destroy();
  expect(after).toBe(true);
});
