#!/bin/sh
# devsite.app's Resources hold this file; a launch of the app from Finder opens it in Terminal when a check is red (Sources/DevsiteSetup/FinderLaunch.swift).
exec "$(dirname "$0")/../MacOS/devsite" setup
