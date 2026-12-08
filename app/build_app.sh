#!/usr/bin/env bash
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$APP_DIR")"
DIST_DIR="$PROJECT_DIR/dist"
APP_BUNDLE="$DIST_DIR/FlightRunner.app"
USER_APPS="$HOME/Applications"

ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macosx14.0"
SDK_PATH="$(xcrun --show-sdk-path)"

echo "🔨 Compiling FlightRunner ($TARGET)..."
mkdir -p "$DIST_DIR"
rm -rf "$APP_BUNDLE" "$DIST_DIR/FlightWidget.app"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

swiftc \
  -target "$TARGET" \
  -sdk "$SDK_PATH" \
  -swift-version 5 \
  -j "$(sysctl -n hw.ncpu)" \
  -framework AppKit \
  -framework SwiftUI \
  -framework CoreLocation \
  -framework UserNotifications \
  "$APP_DIR"/Sources/*.swift \
  -o "$APP_BUNDLE/Contents/MacOS/FlightRunner"

chmod +x "$APP_BUNDLE/Contents/MacOS/FlightRunner"

# Render Info.plist with resolved project directory
sed "s|__PROJECT_DIR__|$PROJECT_DIR|g" "$APP_DIR/Info.plist" > "$APP_BUNDLE/Contents/Info.plist"
cp "$PROJECT_DIR/engine/airports.json" "$APP_BUNDLE/Contents/Resources/airports.json"
if [ -f "$APP_DIR/AppIcon.icns" ]; then
  cp "$APP_DIR/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

echo "🔏 Ad-hoc code signing FlightRunner.app (required for CoreLocation)..."
codesign --force --deep --sign - "$APP_BUNDLE"

mkdir -p "$USER_APPS"
rm -rf "$USER_APPS/FlightRunner.app" "$USER_APPS/FlightWidget.app"
cp -R "$APP_BUNDLE" "$USER_APPS/FlightRunner.app"
codesign --force --deep --sign - "$USER_APPS/FlightRunner.app"

echo "✅ Built: $APP_BUNDLE"
echo "✅ Installed copy: $USER_APPS/FlightRunner.app"

RUNTIME_DIR="${FLIGHT_RUNNER_HOME:-${FLIGHT_WIDGET_HOME:-$HOME/.flight-widget}}/runtime"
if [[ -d "$RUNTIME_DIR" ]]; then
  mkdir -p "$RUNTIME_DIR/engine"
  rsync -a --delete --exclude '__pycache__' --exclude '*.pyc' "$PROJECT_DIR/engine/" "$RUNTIME_DIR/engine/"
  if [[ -d "$PROJECT_DIR/node_modules" ]]; then
    mkdir -p "$RUNTIME_DIR/node_modules"
    rsync -a --delete "$PROJECT_DIR/node_modules/" "$RUNTIME_DIR/node_modules/"
  fi
  chmod +x "$RUNTIME_DIR/engine/run_scheduled.sh" "$RUNTIME_DIR/engine/monitor.py"
  echo "✅ Synced launchd runtime mirror: $RUNTIME_DIR"
fi
