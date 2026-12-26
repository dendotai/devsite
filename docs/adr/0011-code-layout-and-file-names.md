---
status: accepted
---

# A TypeScript module is a file or a directory with an `index.ts`, and file names are kebab-case

## Context and Problem Statement

`CLAUDE.md` says which Swift module holds what, and a test checks it. Nothing placed or named the TypeScript and JavaScript code, so each change and each review judged the grouping and the names afresh, with judgements that drifted.

TypeScript has no access level between a file and the whole project: an `export` makes a name visible to every file and every test. A module's inside is guarded only by where its files sit and which paths an import may name.

The tempting shape, one small file per function in a shared directory, keeps each file short, but a reader cannot tell which exports are the subject's interface and which are its parts, and a test that imports a part pins it, so the part cannot change without the test.

## Considered Options

- **A file, or a directory whose `index.ts` is its interface, with kebab-case file names**
- **`@package` tags checked by Biome's `noPrivateImports`**: Biome follows a re-export to its source, so a function that `index.ts` re-exports cannot carry `@package`, and it stays importable past `index.ts`.
- **A directory for every module, one of a single file included**: its `index.ts` re-exports a file that has nothing to hide.
- **An export on `index.ts` for a test**: a file that never ships widens the interface every caller sees.
- **A lint pattern that fails every import into a directory**: it also fails imports into directories that only group files, such as `packages/devsite/src/commands/`.
- **File names by hand, with no lint rule**: a wrong name then waits for a reviewer to see it.

## Decision Outcome

Chosen option: "A file, or a directory whose `index.ts` is its interface, with kebab-case file names", because an import path then shows what is an interface, and kebab-case is the form the repo's files already have.

The rules are in `CLAUDE.md`, "Code layout" and "File names", and how lint checks them is in [checks/lint/README.md](../../checks/lint/README.md). The Swift code keeps its own rule: a subject of several files is a SwiftPM target.

### Consequences

- Good, because building and reviewing read one rule for where code goes, and a module's parts change without a change to the callers or tests outside it.
- Good, because lint fails on a wrong name, an import cycle, and an import past the `index.ts` of a directory that `biome.json` names.
- Bad, because `biome.json` names each such directory by hand, so a new one that is not named there is not checked.
- Bad, because lint does not see the name of a directory. A review does.
- Bad, because a rename that changes only capitals needs `git mv`.
