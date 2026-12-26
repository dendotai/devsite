# Triage Labels

The skills speak in terms of five canonical triage roles. This file maps those roles to the actual label strings used in this repo's issue tracker.

| Label in mattpocock/skills | Label in our tracker | Meaning                                  |
| -------------------------- | -------------------- | ---------------------------------------- |
| `needs-triage`             | `needs-triage`       | Maintainer needs to evaluate this issue  |
| `needs-info`               | `needs-info`         | Waiting on reporter for more information |
| `ready-for-agent`          | `ready-for-agent`    | Fully specified, ready for an AFK agent  |
| `needs-human`              | `needs-human`        | Steps only a human can do                |
| `wontfix`                  | `wontfix`            | Will not be actioned                     |

When a skill mentions a role (e.g. "apply the AFK-ready triage label"), use the corresponding label string from this table.

## Repo-specific labels

- `tracking` — sixth state, applied by `/to-tickets` to a parent spec after it is split into child tickets. Not grabbable by `/next`; closes when all children close.
- `in-progress` — seventh state, an agent is implementing this issue right now; applied by `/implement` when it starts. Not grabbable by `/next`, which prints it as a one-line status instead so a stalled one stays visible. The PR's `Closes #N` closes the issue on merge; the maintenance workflow then strips the label.
- `in-review` — a ready pull request waits on a human reviewer; exclusive with `in-progress` and `needs-human`. The maintenance workflow strips it on close, as it strips `needs-human`.
- `needs-human` — the issue waits on answers or steps only a human can do, listed in one issue comment, a letter per item. Exclusive with `ready-for-agent`. A PR gets it from the `unit-test-exceptions` job when it lets unit tests run less code (`checks/tests/README.md`).
- `p0`–`p3` — priority, orthogonal to the state labels. `p0` = critical (rare), `p1` = high, `p2` = normal (the default; an unlabeled issue sorts as `p2`), `p3` = low. Assigned when a grill or `/triage` settles that an issue stays open. `/next` picks highest priority first, oldest within a priority.

## The label `blocks-release`

While an issue with `blocks-release` is open, the `release-blockers` workflow fails each PR from `dev` into `main` and names the issue. It is for a change that several PRs bring into `dev`: until the last one, `dev` is in a state that must not reach production.

The PR that opens such a gap also gives the label to the issue that closes it. That issue's own PR closes it with `Closes #<number>`, which lifts the hold. The check on an open release PR does not run again by itself: run the job again after the issue closed.

The label says what the issue does, not its state, so it stays on a closed issue.

## Exit convention: labels are stripped on close

Closing an issue is the terminal state. The maintenance workflow removes every live state label (`needs-triage`, `needs-info`, `ready-for-agent`, `tracking`, `in-progress`, `needs-human`, `in-review`) from each closed issue; `wontfix` stays as the closing reason. It runs on every issue close and on manual dispatch, so a missed event self-heals on the next run. Agents never strip these labels themselves.
