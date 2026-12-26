#!/usr/bin/env bash
# Re-captures the first two calls of a boot: `boot`, then the date that keeps iOS from showing its
# "Ready for Apple Intelligence" banner. Every call targets a throwaway device this script creates
# and deletes.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd -P)"
out="$here/../../Tests/Fixtures/Simctl"
work="$(cd "$(mktemp -d)" && pwd -P)"
domain="com.apple.generativeexperiences.corefollowup"
key="DateOfLastAppleIntelligenceReadinessCFU"

record() {
  local name="$1"
  shift
  xcrun simctl "$@" >"$out/$name.stdout" 2>"$work/stderr"
  echo "$?" >"$out/$name.status"
  sed -e "s#$work#/SCRATCH#g" "$work/stderr" >"$out/$name.stderr"
}

device="$(xcrun simctl create "swiftgate capture banner" \
  com.apple.CoreSimulator.SimDeviceType.iPhone-17 com.apple.CoreSimulator.SimRuntime.iOS-26-2)"
cleanup() {
  xcrun simctl shutdown "$device" >/dev/null 2>&1
  xcrun simctl delete "$device" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

record boot boot "$device"
record spawn-defaults-write spawn "$device" defaults write "$domain" "$key" \
  -date "2026-12-26 12:00:00 +0000"
