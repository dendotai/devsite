# Maintenance

Keeps the project current and working after its first setup. Each folder here holds one part and its own `README.md`: `updates/` (Renovate and the advisory checks), `tools/` (the command-line tools downloaded from GitHub releases) and `code-style/` (the Swift formatter and linter). `patches/` holds only `lock.mjs`, which reads `bun.lock` for the update scripts, because the repo patches no dependency.

A new script, check, or doc that keeps the project working over time goes into the folder of its part here, or into a new folder beside them.
