#!/usr/bin/env bash
# Removes from each SARIF file CodeQL's analyze step wrote the findings that a `// codeql[<query id>] <reason>` comment on the line above marks, before the upload. GitHub's code scanning ignores that mark and would open an alert for each, so the comment in the code is the one record of the exception.
#
#   .github/codeql/drop-excused-findings.sh <SARIF directory>
set -euo pipefail

for sarif in "$1"/*.sarif; do
    jq '.runs[].results |= map(select((.suppressions // []) == []))' "$sarif" > "$sarif.tmp"
    mv "$sarif.tmp" "$sarif"
done
