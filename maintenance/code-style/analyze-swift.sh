#!/bin/bash
# Run SwiftLint's analyzer rules (`analyzer_rules` in .swiftlint.yml) over a full `swift build -v` log of apps/macos, with --strict, so a finding fails it. With no argument, it does a clean build into .scratch/analyze-swift first; CI passes the log of its own build instead.
#
#   maintenance/code-style/analyze-swift.sh [<swift build -v log>]
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"

if [ ! -x .tools/bin/swiftlint ] || ! cmp -s tools.toml .tools/swiftlint/tools.toml; then
    maintenance/tools/install-tools.sh swiftlint
fi

case $# in
    0)
        out="$root/.scratch/analyze-swift"
        mkdir -p "$out"
        log="$out/swift-build.log"
        # `clean`, because a build with nothing to recompile logs no compiler calls, and `unused_declaration` needs every file.
        swift package --package-path apps/macos --scratch-path "$out/build" clean
        if ! swift build --package-path apps/macos --scratch-path "$out/build" -v >"$log" 2>&1; then
            # The compiler colours the word `error` in the log too.
            grep -E $'^/.*: (\e\\[[0-9;]*m)*error: ' "$log" | sort -u >&2 || tail -n 40 "$log" >&2
            exit 1
        fi
        ;;
    1) log=$1 ;;
    *)
        echo "usage: $0 [<swift build -v log>]" >&2
        exit 2
        ;;
esac

# A log with no compiler call (an incremental build, or a build without -v) makes `analyze` pass with no finding.
if ! grep -q 'swiftc .*-module-name DevsiteNode ' "$log"; then
    echo "$log holds no swiftc call for the DevsiteNode module, so analyze would check nothing" >&2
    exit 1
fi

# Findings go to stdout. `analyze` re-runs each compiler call and repeats its warnings on stderr, so stderr is shown only when a failure printed no finding.
analyze_stderr="$log.analyze-stderr"
findings=$(.tools/bin/swiftlint analyze --strict --quiet --compiler-log-path "$log" 2>"$analyze_stderr") && status=0 || status=$?
if [ "$status" -ne 0 ]; then
    if [ -n "$findings" ]; then
        echo "$findings"
    else
        cat "$analyze_stderr" >&2
    fi
fi
rm -f "$analyze_stderr"
exit "$status"
