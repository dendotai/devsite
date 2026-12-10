#!/bin/sh
# devsite.app's Resources hold this file; a launch of the app from Finder opens it in Terminal when a check is red (Sources/DevsiteSetup/FinderLaunch.swift). Terminal keeps the window open after the script, so the last line says what to do.
"$(dirname "$0")/../MacOS/devsite" setup
status=$?
if [ "$status" -eq 0 ]; then
  printf '\ndevsite is set up. Close this window with Cmd-W.\n'
else
  printf '\nThe setup did not finish. Read the lines above, then close this window with Cmd-W.\n'
fi
exit "$status"
