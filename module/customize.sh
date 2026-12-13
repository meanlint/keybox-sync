#!/system/bin/sh
# KeyboxSync installer

STATE_DIR="/data/adb/keybox_sync"
CONFIG_FILE="$STATE_DIR/config.env"

ui_print " "
ui_print "======================================"
ui_print " KeyboxSync v1.4.8 - Auto Keybox+PIF  "
ui_print "======================================"
ui_print " "

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"

if [ ! -f "$CONFIG_FILE" ]; then
  cat > "$CONFIG_FILE" << 'EOF'
# KeyboxSync configuration (/data/adb/keybox_sync/config.env)

# Target keystore engine: auto | teesim | tricky_store | both | yaap
TARGET_ENGINE="auto"

# PIF target backend: auto | module | yaap
PIF_TARGET_ENGINE="auto"

# Rotation strategy:
#   newest  - (default) upgrade automatically when upstream publishes a longer-lived keybox
#   always  - always download & reinstall on every catalog check / boot
#   healthy - keep current keybox until revoked, softbanned, or within EXPIRY_MARGIN_HOURS
ROTATE_MODE="newest"

# Fast Google CRL + local expiry check interval in seconds (default: 1800 = 30 min)
# Makes ZERO requests to Specter catalog while current keybox is valid.
CRL_CHECK_INTERVAL=1800

# Full Specter catalog check interval in seconds (default: 21600 = 6 hours)
CATALOG_CHECK_INTERVAL=21600

# Rotate keybox when remaining validity is less than this many hours (default: 24)
EXPIRY_MARGIN_HOURS=24

# Upstream URL/alphabet refresh interval in seconds (default: 86400 = 24 hours)
UPSTREAM_SYNC_INTERVAL=86400

# Set to 1 to automatically refresh upstream URLs/alphabet from dpejoh/specter GitHub
AUTO_SYNC_UPSTREAM=1

# Optional: filter catalog provider (e.g. "auto", "TAKR", "Yuri")
PREFERRED_SOURCE="auto"

# Optional: custom keybox URL (plain XML or standard Base64). When set, skips catalog.
CUSTOM_KEYBOX_URL=""

# Set to 1 (default) so tapping Action always performs an immediate fresh fetch
FORCE_ON_ACTION=1

# Set to 1 (default) to reject bad RKP keyboxes (orange/yellow/red unlocked BL or NOT_APPROVED)
# and never overwrite a healthy local keybox with them
STRICT_RKP_FILTER=1

# Set to 1 (default) to automatically refresh official Google Pixel Canary PIF fingerprint
# Supports PlayIntegrityFork (custom.pif.prop), PlayIntegrityFix/Inject (pif.json), and YAAP Native RRO
AUTO_SYNC_PIF=1

# Refresh PIF fingerprint when remaining estimated validity is <= this many days (default: 3)
PIF_EXPIRY_MARGIN_DAYS=3
EOF
  chmod 600 "$CONFIG_FILE"
  ui_print "- Created default config: $CONFIG_FILE"
else
  # Preserve user config and append any new keys if absent
  grep -q '^ROTATE_MODE=' "$CONFIG_FILE" 2>/dev/null || printf '\nROTATE_MODE="newest"\n' >> "$CONFIG_FILE"
  grep -q '^CRL_CHECK_INTERVAL=' "$CONFIG_FILE" 2>/dev/null || printf 'CRL_CHECK_INTERVAL=1800\n' >> "$CONFIG_FILE"
  grep -q '^CATALOG_CHECK_INTERVAL=' "$CONFIG_FILE" 2>/dev/null || printf 'CATALOG_CHECK_INTERVAL=21600\n' >> "$CONFIG_FILE"
  grep -q '^PIF_TARGET_ENGINE=' "$CONFIG_FILE" 2>/dev/null || printf 'PIF_TARGET_ENGINE="auto"\n' >> "$CONFIG_FILE"
  grep -q '^AUTO_SYNC_PIF=' "$CONFIG_FILE" 2>/dev/null || printf 'AUTO_SYNC_PIF=1\n' >> "$CONFIG_FILE"
  grep -q '^PIF_EXPIRY_MARGIN_DAYS=' "$CONFIG_FILE" 2>/dev/null || printf 'PIF_EXPIRY_MARGIN_DAYS=3\n' >> "$CONFIG_FILE"
  ui_print "- Preserved existing config: $CONFIG_FILE"
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/sync.sh" 0 0 0755
set_perm "$MODPATH/pif_sync.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755

if ([ -d /data/adb/modules/teesim ] && [ ! -f /data/adb/modules/teesim/disable ]) || \
   ([ -d /data/adb/modules/teesimulator ] && [ ! -f /data/adb/modules/teesimulator/disable ]); then
  ui_print "- Detected active engine: TEESimulator (/data/adb/teesim/keybox.xml)"
elif [ -d /data/adb/modules/tricky_store ] && [ ! -f /data/adb/modules/tricky_store/disable ]; then
  ui_print "- Detected active engine: TrickyStore / TEESimulator-RS (/data/adb/tricky_store/keybox.xml)"
elif [ -f /system_ext/overlay/CertifiedPropsOverlay.apk ] || \
     [ -f /system_ext/overlay/CertifiedPropsOverlay/CertifiedPropsOverlay.apk ] || \
     (command -v cmd >/dev/null 2>&1 && cmd overlay list android </dev/null 2>/dev/null | grep -q "android.yaap.certifiedprops.overlay"); then
  ui_print "- Detected active engine: YAAP Native (Settings.Secure keybox + Dynamic RRO PIF)"
else
  ui_print "- Note: No active TEESimulator / TrickyStore / YAAP native engine detected yet."
  ui_print "  KeyboxSync will auto-detect it on boot or Action tap."
fi

ui_print "- Mode: newest (wake-safe 30m CRL watch + 6h catalog sync + WebUI)"
ui_print "- Zero prop spoofing, zero HMA overrides, zero system mounts."
ui_print "- Done! Reboot to activate background watcher."
ui_print " "
