// Reads bun.lock for the patch scripts and the update scripts.

// `lastIndexOf`, because a scoped name starts with `@` too.
export const split = (id) => {
  const at = id.lastIndexOf("@");
  return { name: id.slice(0, at), version: id.slice(at + 1) };
};

// Each entry's first element is `<name>@<version>`; the entry's key is not the name for a nested copy (`parent/name`).
const ids = (lock) => Object.values(lock.packages ?? {}).map(([id]) => id);
const resolvedIds = (lockText) => ids(Bun.JSONC.parse(lockText));

export const resolvedVersions = (name, lockText) => [
  ...new Set(
    resolvedIds(lockText)
      .map(split)
      .filter((id) => id.name === name)
      .map((id) => id.version),
  ),
];

export function stalePatches(pkg, lockText) {
  const resolved = new Set(resolvedIds(lockText));
  return Object.entries(pkg.patchedDependencies ?? {})
    .filter(([key]) => !resolved.has(key))
    .map(([key, path]) => {
      const { name, version } = split(key);
      const versions = resolvedVersions(name, lockText);
      const reason = `${name}: the patch is for ${version}, but bun.lock resolves ${versions.join(", ") || "no version"}`;
      return { key, path, name, version, versions, reason };
    });
}

const dependencyFields = [
  "dependencies",
  "devDependencies",
  "optionalDependencies",
  "peerDependencies",
];

// The keys a workspace of bun.lock lists in its package.json.
export const listedPackages = (workspace) =>
  dependencyFields.flatMap((field) => Object.keys(workspace[field] ?? {}));

// A workspace whose version differs from the root's gets its own copy under `<workspace name>/<key>`; the others resolve the root's `<key>`. The key is the name the workspace lists, an `npm:` alias included, so the package's name comes from the entry.
export function unpatchedWorkspaces(pkg, lockText) {
  const lock = Bun.JSONC.parse(lockText);
  const packages = lock.packages ?? {};
  const resolved = new Set(ids(lock));
  const patched = new Map();
  for (const key of Object.keys(pkg.patchedDependencies ?? {})) {
    if (!resolved.has(key)) continue;
    const { name, version } = split(key);
    patched.set(name, (patched.get(name) ?? new Set()).add(version));
  }
  const found = [];
  for (const [path, workspace] of Object.entries(lock.workspaces ?? {})) {
    for (const key of listedPackages(workspace)) {
      const entry = (path && packages[`${workspace.name}/${key}`]) || packages[key];
      if (!entry) continue;
      const { name, version } = split(entry[0]);
      const versions = patched.get(name);
      if (!versions || versions.has(version)) continue;
      const file = path ? `${path}/package.json` : "package.json";
      found.push({
        reason: `${name}: the workspace of ${file} resolves ${version}, but the patch is for ${[...versions].join(", ")}, so that workspace loads ${name} unpatched`,
      });
    }
  }
  return found;
}
