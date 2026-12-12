// scripts/upload-app-release.ts against one local server that stands in for Cloudflare's token verify API and R2's S3 API.
import { afterEach, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { s3Keys, uploadRelease } from "../scripts/upload-app-release";

const SCRIPT = join(import.meta.dir, "../scripts/upload-app-release.ts");

const TOKEN = "made-up-r2-token-value";
const TOKEN_ID = "0123456789abcdef0123456789abcdef";
const ACCOUNT = "fedcba9876543210fedcba9876543210";

const servers: ReturnType<typeof Bun.serve>[] = [];
afterEach(() => {
  for (const s of servers.splice(0)) s.stop(true);
});

function standIn() {
  const puts: { path: string; body: string; auth: string; type: string }[] = [];
  const server = Bun.serve({
    port: 0,
    async fetch(req) {
      const path = new URL(req.url).pathname;
      if (path === `/accounts/${ACCOUNT}/tokens/verify`) {
        return req.headers.get("authorization") === `Bearer ${TOKEN}`
          ? Response.json({ success: true, result: { id: TOKEN_ID, status: "active" } })
          : Response.json({ success: false }, { status: 401 });
      }
      if (req.method === "PUT") {
        puts.push({
          path,
          body: await req.text(),
          auth: req.headers.get("authorization") ?? "",
          type: req.headers.get("content-type") ?? "",
        });
        return new Response(null, { headers: { etag: '"x"' } });
      }
      return new Response(null, { status: 404 });
    },
  });
  servers.push(server);
  const url = `http://127.0.0.1:${server.port}`;
  return { puts, env: { DEVSITE_CLOUDFLARE_API: url, DEVSITE_R2_ENDPOINT: url } };
}

function files() {
  const dir = mkdtempSync(join(tmpdir(), "devsite-release-"));
  writeFileSync(join(dir, "devsite-macos-arm64.tar.gz"), "archive bytes");
  writeFileSync(join(dir, "appcast.xml"), "<rss/>");
  return { archive: join(dir, "devsite-macos-arm64.tar.gz"), appcast: join(dir, "appcast.xml") };
}

test("the S3 keys are the token's id and the SHA-256 of its value", () => {
  expect(s3Keys(TOKEN_ID, TOKEN)).toEqual({
    accessKeyId: TOKEN_ID,
    secretAccessKey: createHash("sha256").update(TOKEN).digest("hex"),
  });
});

test("the script writes the archive under its version, then the feed, in the bucket releases, signed with the token's id", async () => {
  const r2 = standIn();
  const { archive, appcast } = files();
  const run = Bun.spawn(["bun", SCRIPT, "2.4.0", archive, appcast], {
    env: {
      ...process.env,
      ...r2.env,
      R2_RELEASES_API_TOKEN: TOKEN,
      CLOUDFLARE_ACCOUNT_ID: ACCOUNT,
    },
    stdout: "pipe",
  });
  expect(await run.exited).toBe(0);
  expect(await new Response(run.stdout).text()).toBe(
    "uploaded devsite 2.4.0 to https://releases.den.ai/devsite/\n",
  );
  expect(r2.puts.map((p) => [p.path, p.body, p.type])).toEqual([
    ["/releases/devsite/2.4.0/devsite-macos-arm64.tar.gz", "archive bytes", "application/gzip"],
    ["/releases/devsite/appcast.xml", "<rss/>", "application/xml"],
  ]);
  for (const put of r2.puts) expect(put.auth).toContain(`Credential=${TOKEN_ID}/`);
});

test("a token Cloudflare does not verify: the script uploads nothing", async () => {
  const r2 = standIn();
  const { archive, appcast } = files();
  const upload = uploadRelease("2.4.0", archive, appcast, {
    ...r2.env,
    R2_RELEASES_API_TOKEN: "another-token",
    CLOUDFLARE_ACCOUNT_ID: ACCOUNT,
  });
  await expect(upload).rejects.toThrow(
    "Cloudflare did not verify R2_RELEASES_API_TOKEN (HTTP 401)",
  );
  expect(r2.puts).toEqual([]);
});

test("the script with a missing argument prints its usage and exits 2", () => {
  const run = Bun.spawnSync(["bun", SCRIPT, "2.4.0"], { stderr: "pipe" });
  expect(run.exitCode).toBe(2);
  expect(run.stderr.toString()).toContain("usage: bun scripts/upload-app-release.ts");
});
