# Lint

The root `lint` script in [`package.json`](../../package.json) runs Biome on the repo, then the `lint` of each project (`scripts/run-in-every-app.mjs`), SwiftLint for `apps/macos` included ([`maintenance/code-style/README.md`](../../maintenance/code-style/README.md)).

## Biome plugins

`biome.json` loads each GritQL plugin in this folder under `plugins`, so its error shows in the editor and in `bun run lint`. An exception is `// biome-ignore lint/plugin/<file name>: <reason>` on the line above, and for a rule of Biome's own `// biome-ignore lint/<group>/<rule>: <reason>`.

- `time-without-zone.grit` flags `toLocaleString`, `toLocaleTimeString`, `toLocaleDateString` and `Intl.DateTimeFormat`, because a time with no zone fits every zone; a number formatted with `toLocaleString` is flagged too, because its text changes with the machine's locale. It cannot see a date put into a string by hand. `time-without-zone.test.mjs` lints `time-without-zone.sample.ts`, one line per call the plugin catches, and fails when a line is not flagged; `biome.json` keeps the sample out of `bun run lint`. HTML files are left out, because a script in a page runs in the browser and shows the viewer their own local time.
