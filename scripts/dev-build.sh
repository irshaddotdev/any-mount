#!/bin/sh
# Builds a debug anymount that may start virtual machines.
set -e
cd "$(dirname "$0")/.."
swift build --product anymount 2>&1 | grep -E 'error|warning:|Build complete' || true
codesign -s - -f --entitlements Resources/anymount.entitlements .build/debug/anymount 2>/dev/null
