#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
AGENTS_DIR="$HOME/Library/LaunchAgents"
DATA_DIR="${FLIGHT_RUNNER_HOME:-${FLIGHT_WIDGET_HOME:-$HOME/.flight-widget}}"
LOG_DIR="$DATA_DIR/logs"
RUNTIME_DIR="$DATA_DIR/runtime"
APP_BUNDLE="$HOME/Applications/FlightRunner.app"
if [[ ! -d "$APP_BUNDLE" ]]; then
  APP_BUNDLE="$PROJECT_DIR/dist/FlightRunner.app"
fi

# Deploy a TCC-safe runtime mirror outside ~/Desktop (macOS blocks launchd /bin/bash
# from accessing ~/Desktop, ~/Documents, and ~/Downloads unless granted Full Disk Access).
mkdir -p "$AGENTS_DIR" "$LOG_DIR" "$RUNTIME_DIR/engine"
rsync -a --delete --exclude '__pycache__' --exclude '*.pyc' "$PROJECT_DIR/engine/" "$RUNTIME_DIR/engine/"
if [[ -d "$PROJECT_DIR/node_modules" ]]; then
  mkdir -p "$RUNTIME_DIR/node_modules"
  rsync -a --delete "$PROJECT_DIR/node_modules/" "$RUNTIME_DIR/node_modules/"
fi
RUNNER="$RUNTIME_DIR/engine/run_scheduled.sh"
chmod +x "$RUNNER" "$RUNTIME_DIR/engine/monitor.py"

# Check periodically; monitor.py --if-due honors user's exact interval_hours from config.json
EXPLORE_SECONDS="${EXPLORE_INTERVAL_SEC:-3600}"
FIXED_SECONDS="${FIXED_INTERVAL_SEC:-1800}"

EXPLORE_PLIST="$AGENTS_DIR/com.flightrunner.explore.plist"
FIXED_PLIST="$AGENTS_DIR/com.flightrunner.fixed.plist"
APP_PLIST="$AGENTS_DIR/com.flightrunner.app.plist"

cat > "$EXPLORE_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.flightrunner.explore</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$RUNNER</string>
        <string>explore</string>
    </array>
    <key>WorkingDirectory</key>
    <string>$RUNTIME_DIR</string>
    <key>StartInterval</key>
    <integer>$EXPLORE_SECONDS</integer>
    <key>RunAtLoad</key>
    <false/>
    <key>StandardOutPath</key>
    <string>$LOG_DIR/launchd-explore.log</string>
    <key>StandardErrorPath</key>
    <string>$LOG_DIR/launchd-explore.err.log</string>
</dict>
</plist>
EOF

cat > "$FIXED_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.flightrunner.fixed</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$RUNNER</string>
        <string>fixed</string>
    </array>
    <key>WorkingDirectory</key>
    <string>$RUNTIME_DIR</string>
    <key>StartInterval</key>
    <integer>$FIXED_SECONDS</integer>
    <key>RunAtLoad</key>
    <false/>
    <key>StandardOutPath</key>
    <string>$LOG_DIR/launchd-fixed.log</string>
    <key>StandardErrorPath</key>
    <string>$LOG_DIR/launchd-fixed.err.log</string>
</dict>
</plist>
EOF

cat > "$APP_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.flightrunner.app</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/open</string>
        <string>-g</string>
        <string>$APP_BUNDLE</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
EOF

UID_NUM="$(id -u)"

# Clean up any legacy FlightWidget LaunchAgents so no duplicate schedulers remain
for legacy_label in com.flightwidget.explore com.flightwidget.fixed com.flightwidget.app; do
  launchctl bootout "gui/$UID_NUM/$legacy_label" 2>/dev/null || true
  rm -f "$AGENTS_DIR/$legacy_label.plist"
done

for plist in "$EXPLORE_PLIST" "$FIXED_PLIST"; do
  label="$(basename "$plist" .plist)"
  launchctl bootout "gui/$UID_NUM/$label" 2>/dev/null || true
  launchctl bootstrap "gui/$UID_NUM" "$plist"
done

# Register FlightRunner login autostart (does not force-relaunch if already open)
launchctl bootout "gui/$UID_NUM/com.flightrunner.app" 2>/dev/null || true
launchctl bootstrap "gui/$UID_NUM" "$APP_PLIST"

echo "✅ Installed FlightRunner LaunchAgents (TCC-safe runtime at $RUNTIME_DIR):"
echo "   - com.flightrunner.explore (check every ${EXPLORE_SECONDS}s, honors config interval_hours)"
echo "   - com.flightrunner.fixed   (check every ${FIXED_SECONDS}s, honors config interval_hours)"
echo "   - com.flightrunner.app     (auto-start $APP_BUNDLE at login)"
