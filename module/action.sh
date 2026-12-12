#!/system/bin/sh
MODDIR=${0%/*}
STATE_DIR="/data/adb/keybox_sync"
CONFIG_FILE="$STATE_DIR/config.env"

FORCE_ON_ACTION=0
if [ -f "$CONFIG_FILE" ]; then
  _foa=$(sed -n 's/^FORCE_ON_ACTION=\([01]\).*/\1/p' "$CONFIG_FILE" | tail -n 1)
  [ -n "$_foa" ] && FORCE_ON_ACTION="$_foa"
fi

echo "=== KeyboxSync Action ==="
if [ "$FORCE_ON_ACTION" = "1" ]; then
  sh "$MODDIR/sync.sh" --action --force
else
  sh "$MODDIR/sync.sh" --action
fi
RC=$?
echo "========================="
exit $RC
