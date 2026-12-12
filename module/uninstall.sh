#!/system/bin/sh
STATE_DIR="/data/adb/keybox_sync"
PID_FILE="$STATE_DIR/daemon.pid"

if [ -f "$PID_FILE" ]; then
  OLD_PID=$(cat "$PID_FILE" 2>/dev/null || true)
  [ -n "$OLD_PID" ] && kill "$OLD_PID" 2>/dev/null || true
fi

# Remove only KeyboxSync's own state; preserve user's keybox.xml
rm -rf "$STATE_DIR"
