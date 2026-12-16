#!/usr/bin/env python3
"""Verify MARKETING_VERSION is consistent across targets and strictly greater than the live App Store version.

Prevents App Store Connect upload rejections after a release closes its version train:
  - ITMS-90186: Invalid Pre-Release Train (train version is closed for new build submissions)
  - ITMS-90062: CFBundleShortVersionString must be higher than the previously approved version
  - ITMS-90362: App and extension targets must share the same CFBundleShortVersionString

Usage:
  python3 Scripts/check-marketing-version.py                  # offline checks (pbxproj + project.yml consistency)
  python3 Scripts/check-marketing-version.py --check-app-store # also checks live iTunes Lookup API for app ID 6843825770
  python3 Scripts/check-marketing-version.py --check-app-store --strict-network

Stdlib only — runs cleanly on macOS, Linux CI, and Xcode Cloud (ci_post_clone.sh).
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
PBXPROJ = REPO_ROOT / "ClearDictation.xcodeproj" / "project.pbxproj"
PROJECT_YML = REPO_ROOT / "project.yml"
APP_STORE_ID = "6843825770"
APP_STORE_COUNTRY = "us"

VERSION_RE = re.compile(r"^\d+(?:\.\d+){1,2}$")
PBX_VERSION_RE = re.compile(r'MARKETING_VERSION\s*=\s*"?([^";\s]+)"?\s*;')
YML_VERSION_RE = re.compile(r'^\s*MARKETING_VERSION\s*:\s*"?([^"#\s]+)"?')


def parse_version(raw: str) -> tuple[int, int, int]:
    if not VERSION_RE.match(raw):
        raise ValueError(f"invalid CFBundleShortVersionString {raw!r} (expected MAJOR.MINOR or MAJOR.MINOR.PATCH)")
    parts = [int(p) for p in raw.split(".")]
    while len(parts) < 3:
        parts.append(0)
    return (parts[0], parts[1], parts[2])


def next_patch_suggestion(raw: str) -> str:
    major, minor, patch = parse_version(raw)
    return f"{major}.{minor}.{patch + 1}"


def read_project_versions() -> list[tuple[int, str]]:
    text = PBXPROJ.read_text(encoding="utf-8")
    found: list[tuple[int, str]] = []
    for line_no, line in enumerate(text.splitlines(), start=1):
        for match in PBX_VERSION_RE.finditer(line):
            found.append((line_no, match.group(1)))
    return found


def read_project_yml_versions() -> list[tuple[int, str]]:
    if not PROJECT_YML.is_file():
        return []
    text = PROJECT_YML.read_text(encoding="utf-8")
    found: list[tuple[int, str]] = []
    for line_no, line in enumerate(text.splitlines(), start=1):
        match = YML_VERSION_RE.match(line)
        if match:
            found.append((line_no, match.group(1)))
    return found


def fetch_live_app_store_version(app_id: str, country: str, timeout: float = 10.0) -> str | None:
    url = f"https://itunes.apple.com/lookup?id={app_id}&country={country}&_t={int(time.time())}"
    req = urllib.request.Request(url, headers={"User-Agent": "ClearDictation-VersionCheck/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        payload = json.loads(resp.read().decode("utf-8"))
    results = payload.get("results") or []
    if not results:
        return None
    ver = results[0].get("version")
    return ver.strip() if isinstance(ver, str) and ver.strip() else None


def main() -> int:
    parser = argparse.ArgumentParser(description="Check MARKETING_VERSION against live App Store train.")
    parser.add_argument(
        "--check-app-store",
        action="store_true",
        help="Query Apple's public iTunes Lookup API for the live App Store version.",
    )
    parser.add_argument(
        "--strict-network",
        action="store_true",
        help="Fail if the iTunes Lookup API request errors or times out.",
    )
    args = parser.parse_args()

    entries = read_project_versions()
    if not entries:
        print(f"ERROR: No MARKETING_VERSION found in {PBXPROJ.relative_to(REPO_ROOT)}.", file=sys.stderr)
        return 1

    unique_versions = sorted({v for _, v in entries})
    for line_no, v in entries:
        try:
            parse_version(v)
        except ValueError as exc:
            print(f"ERROR: {PBXPROJ.relative_to(REPO_ROOT)}:{line_no}: {exc}", file=sys.stderr)
            return 1

    if len(unique_versions) > 1:
        details = ", ".join(f"line {ln}={v}" for ln, v in entries)
        print(
            f"ERROR: Mismatched MARKETING_VERSION entries in {PBXPROJ.relative_to(REPO_ROOT)} ({details}). "
            "All build configurations and extension targets must share one version (avoids ITMS-90362).",
            file=sys.stderr,
        )
        return 1

    project_ver = unique_versions[0]
    project_tuple = parse_version(project_ver)
    errors: list[str] = []

    yml_entries = read_project_yml_versions()
    for line_no, v in yml_entries:
        try:
            parse_version(v)
        except ValueError as exc:
            errors.append(f"{PROJECT_YML.relative_to(REPO_ROOT)}:{line_no}: {exc}")
        else:
            if v != project_ver:
                errors.append(
                    f"{PROJECT_YML.relative_to(REPO_ROOT)}:{line_no} has MARKETING_VERSION={v}, "
                    f"but {PBXPROJ.relative_to(REPO_ROOT)} has {project_ver}. "
                    "Keep project.yml and ClearDictation.xcodeproj in sync via `xcodegen generate`."
                )

    live_ver: str | None = None
    if args.check_app_store:
        try:
            live_ver = fetch_live_app_store_version(APP_STORE_ID, APP_STORE_COUNTRY)
        except (urllib.error.URLError, TimeoutError, json.JSONDecodeError, OSError) as exc:
            msg = f"Could not query iTunes Lookup API for app {APP_STORE_ID}: {exc}"
            if args.strict_network:
                errors.append(msg)
            else:
                print(f"WARNING: {msg}", file=sys.stderr)
        else:
            if live_ver is not None:
                live_tuple = parse_version(live_ver)
                if project_tuple <= live_tuple:
                    suggested = next_patch_suggestion(live_ver)
                    errors.append(
                        f"MARKETING_VERSION ({project_ver}) is <= live App Store version ({live_ver}). "
                        f"Apple closes the '{live_ver}' train once approved/released (ITMS-90186 / ITMS-90062). "
                        f"Bump MARKETING_VERSION in project.yml (for example to {suggested}) and run `xcodegen generate`."
                    )

    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1

    parts = [f"MARKETING_VERSION={project_ver} ({len(entries)} pbxproj"]
    if yml_entries:
        parts[0] += f", {len(yml_entries)} project.yml"
    parts[0] += " entries match)"
    if live_ver is not None:
        parts.append(f"> live App Store {live_ver}")
    print("OK: " + " ".join(parts) + ".")
    return 0


if __name__ == "__main__":
    sys.exit(main())
