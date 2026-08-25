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

# Stamp version into the bundle plist (CFBundleShortVersionString + CFBundleVersion).
/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $VERSION" Packaging/Info.plist
/usr/libexec/PlistBuddy -c "Set CFBundleVersion $VERSION" Packaging/Info.plist

[ "${2:-}" = "--clean" ] && make clean

make app

echo "Built Sunray Scanout $VERSION → .build/Sunray Scanout.app"
