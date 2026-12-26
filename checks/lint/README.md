# Lint

The root `lint` script in [`package.json`](../../package.json) runs Biome on the repo, then `wrapped-comments.mjs`, then zizmor on the workflow files ("Workflow files" below), then the `lint` of each project (`scripts/run-in-every-app.mjs`), SwiftLint for `apps/macos` included ([`maintenance/code-style/README.md`](../../maintenance/code-style/README.md)).

A warning fails lint too (`--error-on-warnings`), because a warning that passes is read by no one. Fix the code, or mute the line with `// biome-ignore lint/<group>/<rule>: <reason>`. An info does not fail it: Biome has no flag for that.

## Imports

- `noImportCycles` fails when files import each other in a loop. A type-only import does not count. The order in which a loop is fixed is in [`CLAUDE.md`](../../CLAUDE.md), "Code layout".
- `noRestrictedImports` fails an import past a directory's `index.ts`, once `biome.json` names the directory. No directory has an `index.ts` today; the first one that gets it as its entry adds the rule under `style` in the same change. `./reports/index.ts` then passes, `./reports/totals.ts` fails, and `./totals.ts` inside the directory passes:

```json
"noRestrictedImports": {
  "level": "error",
  "options": {
    "patterns": [
      {
        "group": ["**/reports/**", "!**/reports/index.ts"],
        "message": "Import a directory module through its index.ts, not a file inside it."
      }
    ]
  }
}
```

## File names

`useFilenamingConvention` checks that a name is kebab-case, as the "File names" section of [`CLAUDE.md`](../../CLAUDE.md) says. The rule reads the names of TypeScript, JavaScript, HTML and SVG files, not of JSON, Markdown or Swift files, and never the name of a directory. A file whose name has a reason outside this rule is left out by its path in an `overrides` entry of `biome.json`: `apps/macos/AppIcon.svg` has the name of the `AppIcon.icns` the app's build makes from it.

`file-names.test.mjs` lints empty files with good and bad names under the repo's config, and fails when the config stops flagging a bad one.

## Wrapped comments

`wrapped-comments.mjs` checks the "Line breaks" rule of [`CLAUDE.md`](../../CLAUDE.md) in the comments of each TypeScript, JavaScript and CSS file git tracks or would track. `bun run lint` fails on a comment point wrapped over several lines and names the file and the line; `bun run format` joins it. Biome cannot do it: it leaves the text of a comment alone. Nothing checks Markdown or Swift.

- A comment line continues the point above it, unless that line ends a sentence (`.`, `!`, `?`, `:`, `;`, a bracket), a heading between dashes (`// --- setup ---`) or a link, because this repo writes the points of one comment on consecutive lines. So a heading with no full stop is joined to the text under it: end it with a full stop, or put an empty comment line after it.
- An empty comment line, a list item (`-`, `* `, `1.`) and a JSDoc tag (`@`) start a new point.
- A directive (`biome-ignore`, `@ts-expect-error`), a line indented past the comment's text, a fenced block, the code of an `@example`, commented-out code and a divider line (`// ----`) stay as written.
- The check misses a wrapped line that looks like code: one that starts with a bracket or with a word such as `import`.
- A file with a syntax error is skipped, and Biome reports the error.

`wrapped-comments.test.mjs` holds each of these cases and runs the script in a scratch git repo.

## Workflow files

[zizmor](https://docs.zizmor.sh) checks the files in `.github/workflows/` and `.github/actions/` for security faults: a permission no job needs, a token that can do more than its step, a git login that later steps can read. CodeQL misses most of them. zizmor is a tool of `tools.toml` ([maintenance/tools/README.md](../../maintenance/tools/README.md)): the first `bun run lint` in a clone downloads the tools (zizmor is 9 MB), and later runs need no network until its version changes. A new version can bring a new audit, so an update PR can fail here; the fix goes into that PR as a commit by hand.

A finding of any severity fails. Most have one fix:

- `artipacked`: `persist-credentials: false` on the checkout. A job whose later step uses git's login (a push) has `true`, with the step named in a comment.
- `self-repository`: a local action is `$/.github/actions/setup`, not `./.github/actions/setup`. It needs GitHub's runner 2.336.0 or newer.
- `excessive-permissions`: `permissions: {}` on the workflow, and each job lists its own.
- `github-app`: the step that makes an app token lists each permission as a `permission-<name>` input. The app must hold each one, or the step fails.

A false alarm is excused on its line: `# zizmor: ignore[<audit>] <reason>`. There is no `zizmor.yml`: an ignore there is far from its line, and an empty one stops zizmor.

- `bun run lint:workflows`: checks the workflow files alone. `bun run lint:workflows ../other/.github` checks another directory too.

## Biome plugins

`biome.json` loads each GritQL plugin in this folder under `plugins`, so its error shows in the editor and in `bun run lint`. An exception is `// biome-ignore lint/plugin/<file name>: <reason>` on the line above.

- `time-without-zone.grit` flags `toLocaleString`, `toLocaleTimeString`, `toLocaleDateString` and `Intl.DateTimeFormat`, because a time with no zone fits every zone; a number formatted with `toLocaleString` is flagged too, because its text changes with the machine's locale. It cannot see a date put into a string by hand. `time-without-zone.test.mjs` lints `time-without-zone.sample.ts`, one line per call the plugin catches, and fails when a line is not flagged; `biome.json` keeps the sample out of `bun run lint`. HTML files are left out, because a script in a page runs in the browser and shows the viewer their own local time.
