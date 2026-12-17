#!/bin/bash
# Generates Oxtun.xcodeproj from project.yml with the pinned XcodeGen release,
# whose archive is kept in Tools/ (gitignored). Safe to run repeatedly.
set -euo pipefail

XCODEGEN_VERSION="2.49.1"
# SHA-256 of xcodegen.zip from the GitHub release; matches the asset digest GitHub publishes.
XCODEGEN_SHA256="85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b"
XCODEGEN_URL="https://github.com/yonaskolb/XcodeGen/releases/download/${XCODEGEN_VERSION}/xcodegen.zip"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOLS="$ROOT/Tools"
ZIP="$TOOLS/xcodegen-$XCODEGEN_VERSION.zip"

if [[ ! -f "$ZIP" ]]; then
    echo "Downloading XcodeGen $XCODEGEN_VERSION"
    mkdir -p "$TOOLS"
    curl --fail --location --silent --show-error --output "$ZIP.part" "$XCODEGEN_URL"
    mv "$ZIP.part" "$ZIP"
fi
# Checked on every run and unpacked afresh, so nothing in Tools/ runs unverified.
actual="$(shasum -a 256 "$ZIP" | awk '{print $1}')"
if [[ "$actual" != "$XCODEGEN_SHA256" ]]; then
    rm -f "$ZIP"
    echo "error: $ZIP has the wrong checksum and was deleted; run again to download it" >&2
    echo "  expected $XCODEGEN_SHA256" >&2
    echo "  actual   $actual" >&2
    exit 1
fi
work="$(mktemp -d "${TMPDIR:-/tmp}/oxtun-bootstrap.XXXXXX")"
trap 'rm -rf "$work"' EXIT
# The binary needs the SettingPresets shipped next to it, so unpack the whole tree.
ditto -x -k "$ZIP" "$work"
"$work/xcodegen/bin/xcodegen" generate --spec "$ROOT/project.yml" --project "$ROOT"
