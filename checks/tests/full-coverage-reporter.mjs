import { existsSync, readFileSync } from "node:fs";
import { join, relative } from "node:path";
import { amount, countedFiles, KINDS } from "./counted-files.mjs";

export const REASONS = ["connects parts", "needs an outside service"];
const SKIP_COMMENT = /\b(v8|c8|istanbul) ignore\b/;

const unique = (numbers) => [...new Set(numbers)].sort((a, b) => a - b);

/** What no test runs, as the line numbers of each kind; `count` is a number of its own, because one line can hold several branches. */
function missedIn(fileCoverage) {
  const { f, fnMap, b, branchMap } = fileCoverage.data;
  const functions = Object.keys(f).filter((id) => f[id] === 0);
  const branches = Object.keys(b).flatMap((id) =>
    b[id].flatMap((hits, arm) => {
      if (hits > 0) return [];
      // An `if` with no `else` has a second branch with no place of its own.
      return [branchMap[id].locations[arm].start.line ?? branchMap[id].loc.start.line];
    }),
  );
  const lines = fileCoverage.getUncoveredLines().map(Number);
  return {
    lines: { count: lines.length, at: unique(lines) },
    functions: {
      count: functions.length,
      at: unique(functions.map((id) => fnMap[id].loc.start.line)),
    },
    branches: { count: branches.length, at: unique(branches) },
  };
}

function exceptionFaults(root, file, { reason, test }) {
  const faults = [];
  if (!REASONS.includes(reason)) {
    faults.push(`${file}: the reason of an exception is "${REASONS.join('" or "')}"`);
  }
  if (!test || !existsSync(join(root, test))) {
    faults.push(`${file}: an exception names the file of the test that covers it, not "${test}"`);
  }
  return faults;
}

/**
 * Vitest's own limits cannot hold the rule "unit tests run 100% of the code": they leave out a file Vitest cannot read, and they stay green when a file gets better than its exception. So this coverage reporter compares each counted file with its exact numbers (README.md).
 */
export default class FullCoverageReporter {
  constructor({ projectRoot, include, exclude, exceptions }) {
    this.root = projectRoot;
    this.files = countedFiles({ root: projectRoot, include, exclude });
    this.exceptions = exceptions;
  }

  execute(context) {
    const coverage = new Map();
    context.getTree("flat").visit({
      onDetail: (node) => {
        const fileCoverage = node.getFileCoverage();
        coverage.set(relative(this.root, fileCoverage.path), missedIn(fileCoverage));
      },
    });
    const faults = this.files.flatMap((file) => this.#faultsOf(file, coverage.get(file)));
    for (const [file, exception] of Object.entries(this.exceptions)) {
      if (this.files.includes(file)) faults.push(...exceptionFaults(this.root, file, exception));
      else faults.push(`${file}: is an exception, and no counted file has this path`);
    }
    if (faults.length === 0) return;
    console.error(`\nUnit tests run 100% of the code (checks/tests/README.md):\n`);
    for (const fault of faults) console.error(`- ${fault}`);
    process.exitCode = 1;
  }

  #faultsOf(file, missed) {
    if (!missed) return [`${file}: Vitest cannot read this file, so nothing in it is counted`];
    const faults = [];
    if (SKIP_COMMENT.test(readFileSync(join(this.root, file), "utf8"))) {
      faults.push(`${file}: has a comment that skips code; write the test or an exception`);
    }
    for (const kind of KINDS) {
      const allowed = this.exceptions[file]?.[kind] ?? 0;
      const { count, at } = missed[kind];
      if (count > allowed) {
        const limit = allowed ? `, and its exception allows ${allowed}` : "";
        faults.push(`${file}: no test runs ${amount(count, kind)}${limit} (line ${at.join(", ")})`);
      } else if (count < allowed) {
        faults.push(
          `${file}: no test runs ${amount(count, kind)}; lower its exception from ${allowed}`,
        );
      }
    }
    return faults;
  }
}
