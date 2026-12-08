#!/usr/bin/env bash
# Fails when a SARIF file CodeQL's analyze step wrote holds a finding, and lists each one. The analyze action has no input that fails it on a finding; the upload has already sent the alerts to the Security tab.
#
#   .github/codeql/fail-on-findings.sh <SARIF directory>
set -euo pipefail

findings=$(jq -rs '.[].runs[].results[] | "\(.ruleId) \(.locations[0].physicalLocation.artifactLocation.uri // "?"):\(.locations[0].physicalLocation.region.startLine // "?") \(.message.text | split("\n")[0])"' "$1"/*.sarif)
if [ -n "$findings" ]; then
    echo "CodeQL found these; fix each one, or exclude a false one by its query id in .github/codeql/codeql-config.yml:"
    echo "$findings"
    exit 1
fi
