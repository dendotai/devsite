import { describe, expect, test } from "bun:test";
import { buildManifests } from "./build-dependency-snapshot.mjs";

const lock = JSON.stringify({
  lockfileVersion: 1,
  workspaces: { "": { name: "acme" } },
  packages: {
    "@acme/web": ["@acme/web@workspace:apps/web"],
    "@types/node": ["@types/node@24.1.0", "", {}, "sha512-x"],
    typescript: ["typescript@5.9.3", "", {}, "sha512-y"],
  },
});

const build = (packageFiles, locks = {}) => buildManifests(packageFiles, (path) => locks[path]);

describe("buildManifests", () => {
  test("sends an npm pin and every registry package of the bun.lock beside it, scoped names with %40", () => {
    const { manifests, unknown } = build(
      {
        bun: [
          {
            packageFile: "package.json",
            deps: [
              {
                depName: "typescript",
                packageName: "typescript",
                datasource: "npm",
                currentValue: "5.9.3",
              },
            ],
          },
        ],
      },
      { "bun.lock": lock },
    );
    expect(unknown).toEqual([]);
    expect(manifests["package.json"].resolved).toEqual({
      "pkg:npm/typescript@5.9.3": {
        package_url: "pkg:npm/typescript@5.9.3",
        relationship: "direct",
        scope: "development",
      },
      "pkg:npm/%40types/node@24.1.0": {
        package_url: "pkg:npm/%40types/node@24.1.0",
        relationship: "indirect",
        scope: "development",
      },
    });
  });

  test("reads the bun.lock in the package file's own folder", () => {
    const { manifests } = build(
      { bun: [{ packageFile: "template/.github/package.json", deps: [] }] },
      { "template/.github/bun.lock": lock },
    );
    expect(Object.keys(manifests["template/.github/package.json"].resolved)).toContain(
      "pkg:npm/typescript@5.9.3",
    );
  });

  test("sends an action at the version in its comment, and a Swift package from Package.resolved as runtime", () => {
    const { manifests } = build({
      "github-actions": [
        {
          packageFile: ".github/workflows/test.yml",
          deps: [
            {
              depName: "actions/checkout",
              packageName: "actions/checkout",
              datasource: "github-tags",
              depType: "action",
              currentValue: "v6.1.0",
            },
          ],
        },
      ],
      regex: [
        {
          packageFile: "App.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
          deps: [
            {
              depName: "sparkle-project/Sparkle",
              datasource: "github-tags",
              currentValue: "2.9.1",
            },
          ],
        },
      ],
    });
    expect(Object.values(manifests[".github/workflows/test.yml"].resolved)).toEqual([
      {
        package_url: "pkg:githubactions/actions/checkout@6.1.0",
        relationship: "direct",
        scope: "development",
      },
    ]);
    expect(
      Object.values(
        manifests["App.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"]
          .resolved,
      ),
    ).toEqual([
      {
        package_url: "pkg:swift/github.com/sparkle-project/Sparkle@2.9.1",
        relationship: "direct",
        scope: "runtime",
      },
    ]);
  });

  test("leaves out the pins GitHub keeps no advisories for, a pin whose version another file sets, and a workspace package", () => {
    const { manifests, unknown } = build({
      "github-actions": [
        {
          packageFile: ".github/workflows/test.yml",
          deps: [
            {
              depName: "ubuntu",
              datasource: "github-runners",
              depType: "github-runner",
              currentValue: "26.04",
            },
            {
              depName: "node",
              packageName: "actions/node-versions",
              datasource: "github-releases",
              depType: "uses-with",
              skipReason: "unspecified-version",
            },
            {
              depName: "wrangler",
              datasource: "npm",
              depType: "uses-with",
              skipReason: "unspecified-version",
            },
            {
              depName: "ghcr.io/renovatebot/renovate",
              datasource: "docker",
              currentValue: "44.165.3",
            },
          ],
        },
      ],
      bun: [
        {
          packageFile: "apps/web/package.json",
          deps: [
            {
              depName: "@acme/api",
              currentValue: "workspace:*",
              skipReason: "unspecified-version",
            },
          ],
        },
      ],
      nodenv: [
        {
          packageFile: ".node-version",
          deps: [{ depName: "node", datasource: "node-version", currentValue: "22.23.3" }],
        },
      ],
      regex: [
        {
          packageFile: ".github/workflows/lint.yml",
          deps: [{ depName: "ubuntu", datasource: "github-runners", currentValue: "26.04" }],
        },
        {
          packageFile: "packages/api/e2e/CONVEX_LOCAL_BACKEND_VERSION",
          deps: [
            {
              depName: "convex-local-backend",
              packageName: "get-convex/convex-backend",
              datasource: "github-releases",
              currentValue: "precompiled-2026-10-10-bb95347",
            },
          ],
        },
        {
          packageFile: "packages/api/convex/_generated/ai/ai-files.state.json",
          deps: [{ depName: "convex-agent-skills", datasource: "git-refs", currentValue: "main" }],
        },
        {
          packageFile: "App.xcodeproj/project.pbxproj",
          deps: [
            {
              depName: "sparkle-project/Sparkle",
              datasource: "github-tags",
              currentValue: "2.0.0",
            },
          ],
        },
      ],
    });
    expect(unknown).toEqual([]);
    expect(manifests).toEqual({});
  });

  test("sends a tool in tools.toml as a development Swift package", () => {
    const { manifests, unknown } = build({
      regex: [
        {
          packageFile: "tools.toml",
          deps: [
            {
              depName: "nicklockwood/SwiftFormat",
              datasource: "github-releases",
              currentValue: "0.64.7",
            },
          ],
        },
      ],
    });
    expect(unknown).toEqual([]);
    expect(Object.values(manifests["tools.toml"].resolved)).toEqual([
      {
        package_url: "pkg:swift/github.com/nicklockwood/SwiftFormat@0.64.7",
        relationship: "direct",
        scope: "development",
      },
    ]);
  });

  test("leaves out a requirement in Package.swift, because Package.resolved holds the version in use", () => {
    const { manifests, unknown } = build({
      swift: [
        {
          packageFile: "apps/macos/Package.swift",
          deps: [
            {
              depName: "apple/swift-nio",
              packageName: "apple/swift-nio",
              datasource: "github-tags",
              currentValue: 'from: "2.106.0"',
            },
          ],
        },
      ],
    });
    expect(unknown).toEqual([]);
    expect(manifests).toEqual({});
  });

  test("sends a Go module as a development Go package", () => {
    const { manifests, unknown } = build({
      regex: [
        {
          packageFile: "tests/CADDY_VERSION",
          deps: [
            {
              depName: "caddy",
              packageName: "github.com/caddyserver/caddy/v2",
              datasource: "go",
              currentValue: "v2.11.9",
            },
          ],
        },
      ],
    });
    expect(unknown).toEqual([]);
    expect(Object.values(manifests["tests/CADDY_VERSION"].resolved)).toEqual([
      {
        package_url: "pkg:golang/github.com/caddyserver/caddy/v2@v2.11.9",
        relationship: "direct",
        scope: "development",
      },
    ]);
  });

  test("names a pin it has no package URL for, so the job fails instead of dropping it", () => {
    const { unknown } = build({
      regex: [
        {
          packageFile: "versions.txt",
          deps: [{ depName: "acme/tool", datasource: "github-releases", currentValue: "1.0.0" }],
        },
      ],
    });
    expect(unknown).toEqual(["acme/tool (github-releases, 1.0.0) in versions.txt"]);
  });

  test("names a bun.lock entry that is not a registry version", () => {
    const gitLock = JSON.stringify({ packages: { left: ["left@github:acme/left#abc123", {}] } });
    expect(() =>
      build({ bun: [{ packageFile: "package.json", deps: [] }] }, { "bun.lock": gitLock }),
    ).toThrow("left@github:acme/left#abc123");
  });
});
