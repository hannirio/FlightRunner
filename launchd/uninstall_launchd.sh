#!/usr/bin/env bash
set -euo pipefail

AGENTS_DIR="$HOME/Library/LaunchAgents"
UID_NUM="$(id -u)"

for label in \
  com.flightrunner.explore com.flightrunner.fixed com.flightrunner.app \
  com.flightwidget.explore com.flightwidget.fixed com.flightwidget.app; do
  launchctl bootout "gui/$UID_NUM/$label" 2>/dev/null || true
  rm -f "$AGENTS_DIR/$label.plist"
done

rm -rf "${FLIGHT_RUNNER_HOME:-${FLIGHT_WIDGET_HOME:-$HOME/.flight-widget}}/runtime"
echo "✅ Removed all FlightRunner LaunchAgents and runtime mirror."
