#!/system/bin/sh
STATE_DIR="${KEYBOX_SYNC_STATE_DIR:-/data/adb/keybox_sync}"
PID_FILE="$STATE_DIR/daemon.pid"

if [ -f "$PID_FILE" ]; then
  OLD_PID=$(cat "$PID_FILE" 2>/dev/null || true)
  [ -n "$OLD_PID" ] && kill "$OLD_PID" 2>/dev/null || true
fi

# Disable YAAP dynamic PIF overlay (restores ROM built-in CertifiedPropsOverlay immediately)
if command -v cmd >/dev/null 2>&1; then
  cmd overlay disable --user 0 com.android.shell:yaap_pif_dynamic </dev/null >/dev/null 2>&1 || true
fi

# Remove only KeyboxSync's own state; preserve user's keybox.xml and Settings.Secure.keybox_data
rm -rf "$STATE_DIR"
