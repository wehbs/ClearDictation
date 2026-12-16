#!/bin/sh
# Xcode Cloud runs this right after cloning, before building or archiving.
# Enforces that MARKETING_VERSION is consistent across targets (and project.yml) and strictly
# greater than the live App Store version so closed version trains fail fast before archiving
# or uploading to App Store Connect (ITMS-90186 / ITMS-90062 / ITMS-90362).
set -eu

REPO_ROOT="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$REPO_ROOT"

if command -v python3 >/dev/null 2>&1 && [ -f Scripts/check-marketing-version.py ]; then
  python3 Scripts/check-marketing-version.py --check-app-store
fi
