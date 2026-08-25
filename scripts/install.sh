#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_NAME="Sunray Scanout"
APP_PATH="/Applications/${APP_NAME}.app"

cd "$REPO"

# Optional version argument — stamps semver before building.
VERSION="${1:-}"
if [ -n "$VERSION" ]; then
    "$SCRIPT_DIR/build.sh" "$VERSION"
else
    make app
fi

echo "Installing to $APP_PATH..."
rm -rf "$APP_PATH"
ditto ".build/${APP_NAME}.app" "$APP_PATH"
touch "$APP_PATH"

echo "Verifying signature..."
codesign --verify --deep --strict "$APP_PATH"

# Gracefully restart if already running.
if pgrep -x SunrayScanout >/dev/null 2>&1; then
    echo "Restarting $APP_NAME..."
    pkill -x SunrayScanout || true
    sleep 1
fi

echo "Launching $APP_NAME..."
open "$APP_PATH"

echo "$APP_NAME installed successfully."
