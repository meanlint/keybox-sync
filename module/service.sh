#!/system/bin/sh
MODDIR=${0%/*}
STATE_DIR="/data/adb/keybox_sync"
CONFIG_FILE="$STATE_DIR/config.env"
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

read_num_cfg() {
  _key="$1" _def="$2" _min="$3" _val=""
  if [ -f "$CONFIG_FILE" ]; then
    _val=$(sed -n "s/^${_key}=\([0-9][0-9]*\).*/\1/p" "$CONFIG_FILE" | tail -n 1)
  fi
  if [ -n "$_val" ] && [ "$_val" -ge "$_min" ]; then
    echo "$_val"
  else
    echo "$_def"
  fi
}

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

  # Initial full boot sync (with retries for delayed network/proxy startup)
  _try=0
  _boot_ok=0
  while [ "$_try" -lt 6 ]; do
    if sh "$MODDIR/sync.sh" --boot >> "$LOG_FILE" 2>&1; then
      _boot_ok=1
      break
    fi
    _try=$((_try + 1))
    sleep 15
  done

  # Ensure offline PIF boot check still runs (e.g., YAAP OTA anti-downgrade / overlay restore)
  if [ "$_boot_ok" = "0" ] && [ -x "$MODDIR/pif_sync.sh" ]; then
    sh "$MODDIR/pif_sync.sh" --boot >> "$LOG_FILE" 2>&1 || true
  fi

  # If Keybox boot sync succeeded but Google PIF failed because proxy/VPN starts later after boot,
  # run lightweight PIF-only progressive retries (~2 min window) before entering main loop
  if [ "$_boot_ok" = "1" ] && [ -f "$STATE_DIR/.pif_retry_pending" ] && [ -x "$MODDIR/pif_sync.sh" ]; then
    for _pwait in 15 25 35 45; do
      [ -f "$STATE_DIR/.pif_retry_pending" ] || break
      sleep "$_pwait"
      sh "$MODDIR/pif_sync.sh" --boot >> "$LOG_FILE" 2>&1 || true
    done
  fi

  _now_boot=$(date -u +%s 2>/dev/null || echo 0)
  _last_catalog="$_now_boot"
  _last_crl="$_now_boot"
  _boot_catchup_left=0
  _pif_catchup_left=0
  [ "$_boot_ok" = "0" ] && _boot_catchup_left=6
  [ -f "$STATE_DIR/.pif_retry_pending" ] && _pif_catchup_left=6

  # Wake-safe 5-minute step + wall-clock watcher:
  # - sleep 300 uses CLOCK_MONOTONIC -> pauses in Deep Sleep (0 overnight wakeups).
  # - Once screen is on, wakes within <=5 minutes and checks wall-clock elapsed time
  #   so overnight gaps or delayed VPN/proxy startup trigger an immediate catch-up check!
  while true; do
    sleep 300

    _crl_int=$(read_num_cfg CRL_CHECK_INTERVAL 1800 300)
    _cat_int=$(read_num_cfg CATALOG_CHECK_INTERVAL 21600 1800)
    _now=$(date -u +%s 2>/dev/null || echo 0)

    if [ "$_boot_catchup_left" -gt 0 ]; then
      _boot_catchup_left=$((_boot_catchup_left - 1))
      if sh "$MODDIR/sync.sh" --daemon >> "$LOG_FILE" 2>&1; then
        _boot_catchup_left=0
        _last_catalog="$_now"
        _last_crl="$_now"
        if [ -f "$STATE_DIR/.pif_retry_pending" ]; then
          _pif_catchup_left=6
        else
          _pif_catchup_left=0
        fi
      fi
    elif [ "$_pif_catchup_left" -gt 0 ] && [ -f "$STATE_DIR/.pif_retry_pending" ] && [ -x "$MODDIR/pif_sync.sh" ]; then
      _pif_catchup_left=$((_pif_catchup_left - 1))
      if sh "$MODDIR/pif_sync.sh" --daemon >> "$LOG_FILE" 2>&1; then
        _pif_catchup_left=0
      fi
    elif [ $((_now - _last_catalog)) -ge "$_cat_int" ]; then
      if sh "$MODDIR/sync.sh" --daemon >> "$LOG_FILE" 2>&1; then
        _last_catalog="$_now"
        _last_crl="$_now"
        if [ -f "$STATE_DIR/.pif_retry_pending" ]; then
          _pif_catchup_left=6
        else
          _pif_catchup_left=0
        fi
      fi
    elif [ $((_now - _last_crl)) -ge "$_crl_int" ]; then
      if sh "$MODDIR/sync.sh" --daemon --crl-only >> "$LOG_FILE" 2>&1; then
        _last_crl="$_now"
      fi
    fi
  done
) &
