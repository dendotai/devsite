// Uploads a release of devsite.app to https://releases.den.ai (ADR 0008): the .tar.gz to devsite/<version>/ and the signed feed to devsite/appcast.xml, in the bucket `releases`, through R2's S3 API. publish.yml's app job runs it.
// Usage: bun scripts/upload-app-release.ts <version> <archive> <appcast>, with R2_RELEASES_API_TOKEN and CLOUDFLARE_ACCOUNT_ID set.
// The token is limited to the bucket, and Cloudflare's REST object API answers 403 to such a token, so the S3 keys come from the token itself, as R2's docs give: the access key id is the token's id, the secret access key is the SHA-256 of its value. DEVSITE_CLOUDFLARE_API and DEVSITE_R2_ENDPOINT point the script at local stand-ins in tests.
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import type { S3Client } from "bun";

const BUCKET = "releases";
const ARCHIVE = "devsite-macos-arm64.tar.gz";

export function s3Keys(tokenId: string, token: string) {
  return {
    accessKeyId: tokenId,
    // codeql[js/insufficient-password-hash] R2's S3 API takes the token's SHA-256 as its secret key; no password is stored.
    secretAccessKey: createHash("sha256").update(token).digest("hex"),
  };
}

async function tokenId(api: string, account: string, token: string): Promise<string> {
  const res = await fetch(`${api}/accounts/${account}/tokens/verify`, {
    headers: { Authorization: `Bearer ${token}` },
  });
  const body = (await res.json().catch(() => null)) as { result?: { id?: string } } | null;
  const id = body?.result?.id;
  if (!res.ok || !id)
    throw new Error(`Cloudflare did not verify R2_RELEASES_API_TOKEN (HTTP ${res.status})`);
  return id;
}

// `Client` is bun's S3Client. The caller passes it, because the unit tests run this function under Node, which has no module `bun`.
export async function uploadRelease(
  version: string,
  archive: string,
  appcast: string,
  env: Record<string, string | undefined>,
  Client: typeof S3Client,
) {
  const token = env.R2_RELEASES_API_TOKEN;
  const account = env.CLOUDFLARE_ACCOUNT_ID;
  if (!token || !account)
    throw new Error("R2_RELEASES_API_TOKEN and CLOUDFLARE_ACCOUNT_ID must be set");
  const api = env.DEVSITE_CLOUDFLARE_API ?? "https://api.cloudflare.com/client/v4";
  const client = new Client({
    ...s3Keys(await tokenId(api, account, token), token),
    bucket: BUCKET,
    endpoint: env.DEVSITE_R2_ENDPOINT ?? `https://${account}.r2.cloudflarestorage.com`,
  });
  // The archive first, so the feed never names a file the host lacks.
  await client.write(`devsite/${version}/${ARCHIVE}`, readFileSync(archive), {
    type: "application/gzip",
  });
  await client.write("devsite/appcast.xml", readFileSync(appcast), { type: "application/xml" });
}

if (import.meta.main) {
  const [version, archive, appcast] = process.argv.slice(2);
  if (!version || !archive || !appcast) {
    console.error("usage: bun scripts/upload-app-release.ts <version> <archive> <appcast>");
    process.exit(2);
  }
  const { S3Client } = await import("bun");
  await uploadRelease(version, archive, appcast, process.env, S3Client);
  console.log(`uploaded devsite ${version} to https://releases.den.ai/devsite/`);
}
