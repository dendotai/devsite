#!/usr/bin/env bash
# The job `install` of e2e.yml (checks/README.md): the parts of devsite.app that only a real machine shows. It installs the newest release's devsite.app and runs its `setup`, replaces the app with the branch's build as an update does, and checks that launchd starts the node from the new app and that `doctor` is green but for the checks a runner cannot pass.
# It replaces /Applications/devsite.app and runs `devsite setup`, which calls sudo, so it runs only on a GitHub-hosted runner.
#
#   scripts/check-install-on-runner.sh <the branch's devsite.app>
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ] || [ "${RUNNER_ENVIRONMENT:-}" != github-hosted ]; then
  echo "check-install-on-runner.sh runs only on a GitHub-hosted runner: it replaces /Applications/devsite.app and runs devsite setup with sudo." >&2
  exit 1
fi

branch_app=$(cd "$1" && pwd)
app=/Applications/devsite.app
devsite=$app/Contents/MacOS/devsite
marker="$HOME/Library/Application Support/devsite/update-installed"
work=$RUNNER_TEMP/install-check
mkdir -p "$work"
export NO_COLOR=1

# The labels of the checks a runner fails. A red check not listed, after a setup run or in doctor, fails the job.
# - Signed by devsite: the job builds devsite.app ad hoc, with no secret; the `app` job of publish.yml checks the Developer ID signature on each release.
# The runner has no Tailscale, so setup and doctor show no Tailscale, dnsmasq, or other machines' checks.
expected_red=(
  "the devsite node runs from devsite.app, signed by devsite"
)

# Fails when the checks in $1 hold a red one not in expected_red; $2 names the run.
only_expected_red() {
  local label known listed unexpected=""
  while IFS= read -r label; do
    listed=false
    for known in "${expected_red[@]}"; do
      [ "$label" = "$known" ] && listed=true
    done
    [ "$listed" = true ] || unexpected+="  $label"$'\n'
  done < <(tr -d '\r' <"$1" | sed -n 's/^  ✗ \(.*\)$/\1/p' | sed 's/ — .*$//')
  [ -z "$unexpected" ] || fail "$2 shows red checks a runner should pass:
$unexpected"
}

version_of() {
  plutil -extract CFBundleShortVersionString raw "$1/Contents/Info.plist"
}

fail() {
  {
    echo "::error::$1"
    echo "The devsite node's log:"
    cat "$HOME/Library/Logs/devsite/node.log" 2>/dev/null || echo "(no log)"
  } >&2
  exit 1
}

# The node's answer to GET /status.
node_status() {
  curl -fsS --max-time 2 http://127.0.0.1:47380/status 2>/dev/null || true
}

# Waits up to 30 s for the node to answer with the version $1 from a pid other than $2; prints the pid.
wait_for_node() {
  local status
  for _ in $(seq 60); do
    status=$(node_status)
    if [ -n "$status" ] && jq -e --arg v "$1" --arg old "$2" '.version == $v and (.pid | tostring) != $old' <<<"$status" >/dev/null; then
      jq -r .pid <<<"$status"
      return 0
    fi
    sleep 0.5
  done
  fail "the devsite node did not answer with devsite $1 within 30 s; its last answer: ${status:-none}"
}

# `setup` asks once, on a terminal: `script` gives it one, and `yes` answers.
run_setup() {
  local code=0
  yes | script -q "$work/setup-$1.log" "$devsite" setup || code=$?
  echo "devsite setup exited with $code"
  sed -n '/Checks after this run/,$p' "$work/setup-$1.log" >"$work/setup-$1-after.log"
  # A setup with no step prints no checks after its run, only the checks before.
  [ -s "$work/setup-$1-after.log" ] || cp "$work/setup-$1.log" "$work/setup-$1-after.log"
  only_expected_red "$work/setup-$1-after.log" "devsite setup ($1 run)"
}

echo "::group::Install the newest release's devsite.app"
# The newest release as bunx devsite init finds it: the item of the update feed on releases.den.ai. Only a feed that does not exist yet falls back; any other failure fails the job, so the check never shrinks unseen.
feed_code=$(curl -sS -o "$work/appcast.xml" -w '%{http_code}' https://releases.den.ai/devsite/appcast.xml)
if [ "$feed_code" = 200 ]; then
  archive_url=$(sed -n 's/.*<enclosure[^>]* url="\([^"]*\)".*/\1/p' "$work/appcast.xml" | head -n 1)
  [ -n "$archive_url" ] || { echo "::error::The update feed has no enclosure"; exit 1; }
  curl -fsSL -o "$work/devsite-macos-arm64.tar.gz" "$archive_url"
  tar -xzf "$work/devsite-macos-arm64.tar.gz" -C "$work"
  ditto "$work/devsite.app" "$app"
elif [ "$feed_code" = 404 ]; then
  echo "::notice::releases.den.ai has no update feed yet, so the branch's build is installed first and replaced by itself."
  ditto "$branch_app" "$app"
else
  echo "::error::https://releases.den.ai/devsite/appcast.xml answered HTTP $feed_code"
  exit 1
fi
first_version=$(version_of "$app")
echo "devsite.app $first_version is in /Applications"
echo "::endgroup::"

echo "::group::devsite setup from devsite.app $first_version"
run_setup first
first_pid=$(wait_for_node "$first_version" none)
echo "::endgroup::"

# As an update does (ADR 0008): the node writes the marker, Sparkle copies the new app over the old one, and the node exits with a failure, so launchd starts it again from the new app.
echo "::group::Replace devsite.app with the branch's build"
branch_version=$(version_of "$branch_app")
mkdir -p "$(dirname "$marker")"
touch "$marker"
ditto "$branch_app" "$app"
kill -KILL "$first_pid"
wait_for_node "$branch_version" "$first_pid" >/dev/null
# doctor's check of the node's program also asks for the Developer ID, so the program is read here.
runtime=$(node_status | jq -r '.runtime // empty')
[[ $runtime == "$app/"* ]] || fail "the devsite node runs from ${runtime:-an unknown program}, not from $app"
echo "launchd started the devsite node $branch_version from the new devsite.app"
# The node's start after an update runs `devsite after-update`, which deletes the marker once its checks ran.
for _ in $(seq 120); do
  [ -e "$marker" ] || break
  sleep 1
done
[ ! -e "$marker" ] || fail "the start after the update did not finish its checks within 120 s: $marker is still there"
echo "::endgroup::"

echo "::group::devsite setup from the branch's devsite.app"
run_setup branch
echo "::endgroup::"

echo "::group::devsite doctor"
code=0
"$devsite" doctor >"$work/doctor.log" 2>&1 || code=$?
cat "$work/doctor.log"
echo "::endgroup::"
only_expected_red "$work/doctor.log" "devsite doctor"
echo "devsite doctor exited with $code; every red check is one a runner cannot pass."
