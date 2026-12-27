# Tools

`install-tools.sh` downloads each command-line tool listed in `tools.toml` at the repo root and links its executable into `.tools/bin/`, which git ignores. Nothing is built from source: each tool comes as the release file its author publishes on GitHub.

Each table in `tools.toml` is one tool:

- the table name is the name of the executable at the top level of the release file;
- `repo` is the GitHub repo, `version` the release tag, and `file` the `.zip` or `.tar.gz` in that release. A tool with one file per machine has a name in `file` that the script fills in:
  - `{target}`: Rust's name of the machine that installs it (`aarch64-apple-darwin`, `x86_64-unknown-linux-gnu`);
  - `{os_arch}`: the name that GoReleaser, the release tool of many Go projects, gives it (`darwin_all`, `linux_amd64`, `linux_arm64`);
  - `{version}`: `version` without its `v`.

A new tool of the same kind is one more table, with no new install code. Renovate reads `repo` and `version` from every table, with `version` on the line after `repo`, and opens a PR when a tool has a new release. `maintenance/updates/build-dependency-snapshot.mjs` sends each table to the dependency graph as a Swift package, and zizmor as a Rust crate, so another tool that is no Swift package needs its own package URL in `toolUrls` there.

The script downloads only a version that is not in `.tools/` yet, so a second run makes no network call. With a name (`maintenance/tools/install-tools.sh zizmor`) it installs only that tool, so a command waits for no other download. It keeps a copy of `tools.toml` beside each tool it installs: the commands in `maintenance/code-style/` and the root `lint:workflows` run it for their own tool when that copy is missing or differs from `tools.toml`. The macOS jobs in `ci.yml` run it for every tool as their own step and cache `.tools/` by the hash of `tools.toml`.
