#!/bin/bash
# Format every Swift file in place with the pinned SwiftFormat and the repo's .swiftformat. With --check, list the files that need formatting and change none.
#
#   maintenance/code-style/format-swift.sh [--check]
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"

if [ ! -x .tools/bin/swiftformat ] || ! cmp -s tools.toml .tools/swiftformat/tools.toml; then
    maintenance/tools/install-tools.sh swiftformat
fi

case "${1:-}" in
    "") exec .tools/bin/swiftformat apps/macos ;;
    --check) exec .tools/bin/swiftformat apps/macos --lint ;;
    *)
        echo "usage: $0 [--check]" >&2
        exit 2
        ;;
esac
