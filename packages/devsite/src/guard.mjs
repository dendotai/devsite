// The LAN guard every devsite route starts with (ADR 0002), as Caddy's live config holds it; devsite.app's setup writes its lines (apps/macos/Sources/DevsiteSetup/CaddyFiles.swift).
export const ALLOWED_SOURCES = ["127.0.0.1", "::1", "100.64.0.0/10"];
/**
 * The sources outside ALLOWED_SOURCES that the guard of a route from Caddy's live config lets in, or null when the route starts with no guard. A guard starts the way Caddy's adapter makes devsite's guard lines: a subroute whose first route aborts every request from outside the sources it lists. A guard that allows fewer sources still keeps the LAN out, so it lets in none.
 *
 * @param {{ handle?: unknown[] }} route
 * @returns {string[] | null}
 */
export function sourcesGuardLetsIn(route) {
  const sub =
    /** @type {{ handler?: string; routes?: { match?: unknown[]; handle?: unknown[] }[] } | undefined} */ (
      route.handle?.[0]
    );
  const first = sub?.handler === "subroute" ? sub.routes?.[0] : undefined;
  const not = /** @type {{ not?: { remote_ip?: { ranges?: string[] } }[] } | undefined} */ (
    first?.match?.[0]
  )?.not;
  const ranges = not?.length === 1 ? not[0]?.remote_ip?.ranges : undefined;
  const abort = /** @type {{ handler?: string; abort?: boolean } | undefined} */ (
    first?.handle?.[0]
  );
  const guard =
    first?.match?.length === 1 &&
    ranges !== undefined &&
    first.handle?.length === 1 &&
    abort?.handler === "static_response" &&
    abort.abort === true;
  return guard ? ranges.filter((r) => !ALLOWED_SOURCES.includes(r)) : null;
}
