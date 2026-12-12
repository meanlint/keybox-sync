#!/system/bin/sh
MODDIR=${0%/*}
STATE_DIR="/data/adb/keybox_sync"
PID_FILE="$STATE_DIR/daemon.pid"
LOG_FILE="$STATE_DIR/sync.log"

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"

# Prevent duplicate daemon instances
if [ -f "$PID_FILE" ]; then
  OLD_PID=$(cat "$PID_FILE" 2>/dev/null || true)
  if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
    exit 0
  fi
fi

(
  echo $$ > "$PID_FILE"
  trap 'rm -f "$PID_FILE"' EXIT

  # Wait for Android boot completion
  _wait=0
  while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$_wait" -lt 120 ]; do
    sleep 2
    _wait=$((_wait + 2))
  done
  sleep 10

  # Initial boot sync (with retries for network readiness)
  _try=0
  while [ "$_try" -lt 6 ]; do
    if sh "$MODDIR/sync.sh" --boot >> "$LOG_FILE" 2>&1; then
      break
    fi
    _try=$((_try + 1))
    sleep 15
  done

  # Lightweight periodic check loop
  while true; do
    CHECK_INTERVAL=21600
    if [ -f "$STATE_DIR/config.env" ]; then
      # Safely extract numeric CHECK_INTERVAL
      _ci=$(sed -n 's/^CHECK_INTERVAL=\([0-9][0-9]*\).*/\1/p' "$STATE_DIR/config.env" | tail -n 1)
      [ -n "$_ci" ] && [ "$_ci" -ge 300 ] && CHECK_INTERVAL="$_ci"
    fi
    sleep "$CHECK_INTERVAL"
    sh "$MODDIR/sync.sh" --daemon >> "$LOG_FILE" 2>&1 || true
  done
) &
