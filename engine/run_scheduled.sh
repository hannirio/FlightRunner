#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-all}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
LOG_DIR="${FLIGHT_RUNNER_HOME:-${FLIGHT_WIDGET_HOME:-$HOME/.flight-widget}}/logs"
mkdir -p "$LOG_DIR"

export PATH="$PROJECT_DIR/node_modules/.bin:/usr/local/bin:/opt/homebrew/bin:$HOME/.local/bin:/usr/bin:/bin"

# Load optional FlyAI API key if present
if [[ -f "$HOME/.flyai/env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$HOME/.flyai/env"
  set +a
fi

LOG_FILE="$LOG_DIR/scheduler.log"
# Trim scheduler.log if it exceeds ~512KB so it never grows unbounded
if [[ -f "$LOG_FILE" ]] && [[ $(wc -c < "$LOG_FILE") -gt 524288 ]]; then
  tail -n 400 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
fi

# Skip gracefully if macOS is in Low Power Mode (optional power friendliness)
if pmset -g 2>/dev/null | grep -qi "lowpowermode[[:space:]]*1"; then
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] Low Power Mode active, skipping $MODE run." >> "$LOG_FILE"
  exit 0
fi

# Quick network reachability check (skip silently if offline)
if ! /usr/bin/curl -sS -m 5 --head https://m.ctrip.com >/dev/null 2>&1; then
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] Network unreachable, skipping $MODE run." >> "$LOG_FILE"
  exit 0
fi

echo "[$(date '+%Y-%m-%d %H:%M:%S')] Checking scheduled fetch mode=$MODE (--if-due)" >> "$LOG_FILE"
/usr/bin/python3 "$SCRIPT_DIR/monitor.py" fetch --mode "$MODE" --notify --if-due >> "$LOG_FILE" 2>&1
