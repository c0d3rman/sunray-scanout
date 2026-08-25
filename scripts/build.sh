#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"

usage() {
    echo "Usage: $0 <version> [--clean]"
    echo "  version  Semver string, e.g. 1.1.0"
    echo "  --clean  Remove .build/ before compiling"
    exit 1
}

VERSION="${1:-}"
[ -z "$VERSION" ] && usage

cd "$REPO"

[ "${2:-}" = "--clean" ] && make clean

make app

# Stamp version into the COPY inside the bundle — never the tracked source plist.
BUNDLE=".build/Sunray Scanout.app"
BUNDLE_PLIST="${BUNDLE}/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $VERSION" "${BUNDLE_PLIST}"
/usr/libexec/PlistBuddy -c "Set CFBundleVersion $VERSION" "${BUNDLE_PLIST}"
# Re-sign after touching the bundle plist.
codesign --force --deep --sign "-" "${BUNDLE}" >/dev/null

echo "Built Sunray Scanout $VERSION → .build/Sunray Scanout.app"
