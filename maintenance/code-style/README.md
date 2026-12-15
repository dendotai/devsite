# Code style: Swift

SwiftFormat keeps the Swift code in one style, and SwiftLint reports likely bugs. Both run over `apps/macos`, at the versions in `tools.toml` (`maintenance/tools/README.md`). The TypeScript side is Biome's (`biome.json`).

| Command          | Script                    | CI job (`ci.yml`) |
| ---------------- | ------------------------- | ----------------- |
| `bun run format` | `format-swift.sh`         |                   |
|                  | `format-swift.sh --check` | `format-swift`    |
| `bun run lint`   | `lint-swift.sh`           | `lint-swift`      |
|                  | `analyze-swift.sh`        | `test-swift`      |

The root commands reach these scripts through `apps/macos/scripts/lint` and `apps/macos/scripts/format` (`scripts/run-in-every-app.mjs`), so `pre-commit` runs SwiftLint too, and the CI jobs call the same two files. The scripts use no bun, so CI runs them on GitHub's macOS runner with no bun setup step, and a flag in a script reaches the Mac and CI alike.

## SwiftFormat (`.swiftformat`)

- The default rules, with no opt-in rule.
- `--indent 4`: SwiftFormat's default, and the io app's.
- `--maxwidth 120`: SwiftFormat wraps a code line wider than SwiftLint's `line_length` warning, so the two tools never disagree on a line.
- `--disable wrapSingleLineComments`: each comment paragraph stays on one line.
- `--swiftversion 6.2`: the package's `swift-tools-version`, so its language mode.

## SwiftLint (`.swiftlint.yml`)

- The default rules, every opt-in rule of kind `lint`, `force_unwrapping` and `closure_body_length`.
- `required_deinit` stays off: it asks for an empty `deinit` in each class and finds no bug.
- The analyzer rules (`capture_variable`, `typesafe_array_init`, `unused_declaration`, `unused_import`) run only under `swiftlint analyze`, over the log of a `swift build -v` that compiled every file. `analyze-swift.sh` runs them with `--strict` after a clean build into `.scratch/analyze-swift`, or on a log it is given; CI's `analyze-swift` job, which runs after the merge to `dev`, gives it the log of its own debug build. They stay out of `bun run lint`, because they need that full build. A Claude Code hook (`.claude/hooks/block-pr-until-swift-analyze-passes.sh`) runs the script before Claude opens a PR whose branch changes a Swift file.
- The style opt-in rules and the other idiomatic opt-in rules stay off: they repeat or contradict SwiftFormat and fix no bug.
- `devsite_variable`, a rule of this repo, refuses the name of a `DEVSITE_*` variable in quotes outside `DevsiteMachine/Variables.swift`, so each variable is read in one place.
- `opening_brace` is off and `trailing_comma` takes `mandatory_comma: true`, so SwiftFormat owns braces and commas.
- `line_length` ignores comments, because a comment paragraph is one line.
- `identifier_name` allows `x`, `y`, `i`, `id`, and `ip`, the name the peer protocol's JSON gives a Tailscale IP.
- `lint-swift.sh` runs SwiftLint with `--strict`, so a warning fails it.
- A finding that is safe where it stands, as a force unwrap that cannot fail, carries `// swiftlint:disable:next <rule>` with its reason.
