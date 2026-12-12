#!/system/bin/sh
# KeyboxSync installer

STATE_DIR="/data/adb/keybox_sync"
CONFIG_FILE="$STATE_DIR/config.env"

ui_print " "
ui_print "======================================"
ui_print " KeyboxSync - Minimal Auto Keybox Sync"
ui_print "======================================"
ui_print " "

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"

if [ ! -f "$CONFIG_FILE" ]; then
  cat > "$CONFIG_FILE" << 'EOF'
# KeyboxSync configuration (/data/adb/keybox_sync/config.env)

# Target keystore engine: auto | teesim | tricky_store | both
TARGET_ENGINE="auto"

# Periodic background check interval in seconds (default: 21600 = 6 hours)
CHECK_INTERVAL=21600

# Rotate keybox when remaining validity is less than this many hours (default: 24)
EXPIRY_MARGIN_HOURS=24

# Upstream catalog sync interval in seconds (default: 86400 = 24 hours)
UPSTREAM_SYNC_INTERVAL=86400

# Set to 1 to automatically refresh upstream URLs/alphabet from dpejoh/specter GitHub
AUTO_SYNC_UPSTREAM=1

# Optional: filter catalog provider (e.g. "auto", "TAKR", "Yuri")
PREFERRED_SOURCE="auto"

# Optional: custom keybox URL (plain XML or standard Base64). When set, skips catalog.
CUSTOM_KEYBOX_URL=""

# Set to 1 if tapping Action button should always force-rotate even when healthy
FORCE_ON_ACTION=0
EOF
  chmod 600 "$CONFIG_FILE"
  ui_print "- Created default config: $CONFIG_FILE"
else
  ui_print "- Preserved existing config: $CONFIG_FILE"
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/sync.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755

if [ -d /data/adb/modules/teesim ] && [ ! -f /data/adb/modules/teesim/disable ]; then
  ui_print "- Detected active engine: TEESimulator (/data/adb/teesim/keybox.xml)"
elif [ -d /data/adb/modules/tricky_store ] && [ ! -f /data/adb/modules/tricky_store/disable ]; then
  ui_print "- Detected active engine: TrickyStore / TEESimulator-RS (/data/adb/tricky_store/keybox.xml)"
else
  ui_print "- Note: No active TEESimulator / TrickyStore module detected yet."
  ui_print "  KeyboxSync will auto-detect it on boot or Action tap."
fi

ui_print "- Zero prop spoofing, zero HMA overrides, zero system mounts."
ui_print "- Done! Reboot or tap Action to run initial sync."
ui_print " "
