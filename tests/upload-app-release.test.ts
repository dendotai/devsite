// scripts/upload-app-release.ts against one local server that stands in for Cloudflare's token verify API and R2's S3 API.
import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtempSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { text } from "node:stream/consumers";
import { afterEach, expect, test, vi } from "vitest";
import { s3Keys, uploadRelease } from "../scripts/upload-app-release";

const SCRIPT = join(import.meta.dirname, "../scripts/upload-app-release.ts");

const TOKEN = "made-up-r2-token-value";
const TOKEN_ID = "0123456789abcdef0123456789abcdef";
const ACCOUNT = "fedcba9876543210fedcba9876543210";

const servers: Server[] = [];
afterEach(() => {
  vi.unstubAllGlobals();
  for (const s of servers.splice(0)) {
    s.closeAllConnections();
    s.close();
  }
});

async function standIn() {
  const puts: { path: string; body: string; auth: string; type: string }[] = [];
  const server = createServer(async (req, res) => {
    const { authorization = "", "content-type": type = "" } = req.headers;
    const { pathname: path } = new URL(req.url as string, "http://127.0.0.1");
    if (path === `/accounts/${ACCOUNT}/tokens/verify`) {
      const verified = authorization === `Bearer ${TOKEN}`;
      res.statusCode = verified ? 200 : 401;
      res.end(
        JSON.stringify(
          verified
            ? { success: true, result: { id: TOKEN_ID, status: "active" } }
            : { success: false },
        ),
      );
      return;
    }
    if (req.method !== "PUT") res.statusCode = 404;
    else {
      puts.push({ path, body: await text(req), auth: authorization, type });
      res.setHeader("etag", '"x"');
    }
    res.end();
  });
  servers.push(server);
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  const url = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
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

// With bun, as publish.yml runs it: only bun has the S3 client, so this run is not counted (the exception in vitest.config.ts).
test("the script writes the archive under its version, then the feed, in the bucket releases, signed with the token's id", async () => {
  const r2 = await standIn();
  const { archive, appcast } = files();
  const run = spawn("bun", [SCRIPT, "2.4.0", archive, appcast], {
    env: {
      ...process.env,
      ...r2.env,
      R2_RELEASES_API_TOKEN: TOKEN,
      CLOUDFLARE_ACCOUNT_ID: ACCOUNT,
    },
    stdio: ["ignore", "pipe", "inherit"],
  });
  expect(await text(run.stdout)).toBe(
    "uploaded devsite 2.4.0 to https://releases.den.ai/devsite/\n",
  );
  expect(r2.puts.map((p) => [p.path, p.body, p.type])).toEqual([
    ["/releases/devsite/2.4.0/devsite-macos-arm64.tar.gz", "archive bytes", "application/gzip"],
    ["/releases/devsite/appcast.xml", "<rss/>", "application/xml"],
  ]);
  for (const put of r2.puts) expect(put.auth).toContain(`Credential=${TOKEN_ID}/`);
});

type Client = Parameters<typeof uploadRelease>[4];

// Stands in for bun's S3 client: keeps its options and the key of each write, and fails the write of a key that ends in `failOn`.
function recordingClient(failOn?: string) {
  const made: { options: unknown; written: string[] } = { options: undefined, written: [] };
  class RecordingClient {
    constructor(options: unknown) {
      made.options = options;
    }
    async write(key: string) {
      if (failOn && key.endsWith(failOn)) throw new Error(`no write of ${key}`);
      made.written.push(key);
    }
  }
  return { made, Client: RecordingClient as unknown as Client };
}

const SECRETS = { R2_RELEASES_API_TOKEN: TOKEN, CLOUDFLARE_ACCOUNT_ID: ACCOUNT };

test("an archive that does not upload: the feed stays as it was, so it names no missing file", async () => {
  const r2 = await standIn();
  const { archive, appcast } = files();
  const { made, Client } = recordingClient(".tar.gz");
  await expect(
    uploadRelease("2.4.0", archive, appcast, { ...r2.env, ...SECRETS }, Client),
  ).rejects.toThrow("no write of devsite/2.4.0/devsite-macos-arm64.tar.gz");
  expect(made.written).toEqual([]);
});

test("a token Cloudflare does not verify: the script uploads nothing", async () => {
  const r2 = await standIn();
  const { archive, appcast } = files();
  const { made, Client } = recordingClient();
  const env = { ...r2.env, ...SECRETS, R2_RELEASES_API_TOKEN: "another-token" };
  await expect(uploadRelease("2.4.0", archive, appcast, env, Client)).rejects.toThrow(
    "Cloudflare did not verify R2_RELEASES_API_TOKEN (HTTP 401)",
  );
  expect(made.written).toEqual([]);
});

test("with no stand-ins it asks Cloudflare's API and writes to the account's R2; a refusal names its HTTP status", async () => {
  const { archive, appcast } = files();
  const { made, Client } = recordingClient();
  const asked: string[] = [];
  const answers = [
    Response.json({ result: { id: TOKEN_ID } }),
    new Response("<h1>Bad gateway</h1>", { status: 502 }),
    Response.json({ result: { id: TOKEN_ID } }, { status: 403 }),
  ];
  vi.stubGlobal("fetch", async (url: string) => {
    asked.push(url);
    return answers.shift();
  });
  await uploadRelease("2.4.0", archive, appcast, SECRETS, Client);
  expect(asked).toEqual([`https://api.cloudflare.com/client/v4/accounts/${ACCOUNT}/tokens/verify`]);
  expect(made.options).toMatchObject({
    bucket: "releases",
    endpoint: `https://${ACCOUNT}.r2.cloudflarestorage.com`,
  });
  for (const status of [502, 403]) {
    await expect(uploadRelease("2.4.0", archive, appcast, SECRETS, Client)).rejects.toThrow(
      `(HTTP ${status})`,
    );
  }
});

test("without the token or the account id it stops before any request", async () => {
  const { archive, appcast } = files();
  const { Client } = recordingClient();
  for (const name of Object.keys(SECRETS)) {
    const env = { ...SECRETS, [name]: undefined };
    await expect(uploadRelease("2.4.0", archive, appcast, env, Client)).rejects.toThrow(
      "R2_RELEASES_API_TOKEN and CLOUDFLARE_ACCOUNT_ID must be set",
    );
  }
});

test("the script with a missing argument prints its usage and exits 2", () => {
  for (const args of [[], ["2.4.0"], ["2.4.0", "devsite.tar.gz"]]) {
    const run = spawnSync(process.execPath, [SCRIPT, ...args], { encoding: "utf8" });
    expect(run.status).toBe(2);
    expect(run.stderr).toContain("usage: bun scripts/upload-app-release.ts");
  }
});
