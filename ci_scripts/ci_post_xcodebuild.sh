#!/bin/zsh
# Xcode Cloud runs this after each xcodebuild action. For builds signed for App Store
# Connect, it writes the last three non-merge commit subjects as TestFlight's "What to Test"
# notes (TestFlight/WhatToTest.en-US.txt beside ClearDictation.xcodeproj).
# See https://developer.apple.com/documentation/xcode/including-notes-for-testers-with-a-beta-release-of-your-app
set -euo pipefail

REPO_ROOT="${CI_PRIMARY_REPOSITORY_PATH:-${0:A:h}/..}"

if [[ -n "${CI_APP_STORE_SIGNED_APP_PATH:-}" && -d "$CI_APP_STORE_SIGNED_APP_PATH" ]]; then
  TESTFLIGHT_DIR_PATH="$REPO_ROOT/TestFlight"
  mkdir -p "$TESTFLIGHT_DIR_PATH"
  if [[ "$(git -C "$REPO_ROOT" rev-parse --is-shallow-repository 2>/dev/null || echo false)" == "true" ]]; then
    git -C "$REPO_ROOT" fetch --deepen 10 || true
  fi
  NOTES="$(git -C "$REPO_ROOT" log -3 --no-merges --pretty=tformat:"• %s" \
    | sed -E 's/ *\[(skip actions|ci skip)\]//g' || true)"
  if [[ -z "${NOTES//[[:space:]]/}" ]]; then
    NOTES="• Stability improvements and bug fixes."
  fi
  printf '%s\n' "$NOTES" >! "$TESTFLIGHT_DIR_PATH/WhatToTest.en-US.txt"
fi
