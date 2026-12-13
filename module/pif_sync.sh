#!/system/bin/sh
# KeyboxSync - Standalone Official Google Pixel Canary PIF Fingerprint Syncer (v1.4.6)
# Fetches directly from Google's official developer/flash servers (no 3rd-party relay)
# Supports PlayIntegrityFork (custom.pif.prop), PlayIntegrityFix/Inject (pif.json),
# and YAAP Native PIF (CertifiedPropsOverlay + dynamic fabricated RRO with anti-downgrade)
# License: GPL-3.0

set -eu

MODDIR=${0%/*}
STATE_DIR="${KEYBOX_SYNC_STATE_DIR:-/data/adb/keybox_sync}"
MODULES_DIR="${KEYBOX_SYNC_MODULES_DIR:-/data/adb/modules}"
PIF_JSON_FALLBACK="${KEYBOX_SYNC_PIF_JSON:-/data/adb/pif.json}"
YAAP_OVERLAY_APK="${KEYBOX_SYNC_YAAP_APK:-}"
CONFIG_FILE="$STATE_DIR/config.env"
PIF_STATE_FILE="$STATE_DIR/pif_state.env"
PIF_RETRY_MARKER="$STATE_DIR/.pif_retry_pending"
YAAP_BUILTIN_CACHE="$STATE_DIR/yaap_builtin_pif.env"
TMP_DIR="$STATE_DIR/pif_tmp.$$"
IPC_TMP_DIR="${KEYBOX_SYNC_IPC_TMP_DIR:-/data/local/tmp}"
[ -d "$IPC_TMP_DIR" ] && [ -w "$IPC_TMP_DIR" ] || IPC_TMP_DIR="$TMP_DIR"
SYS_XML_DIR="${KEYBOX_SYNC_SYS_XML_DIR:-/data/system}"
[ -d "$SYS_XML_DIR" ] && [ -w "$SYS_XML_DIR" ] || SYS_XML_DIR="$IPC_TMP_DIR"

YAAP_OVERLAY_NAME="yaap_pif_dynamic"
YAAP_OVERLAY_ID="com.android.shell:${YAAP_OVERLAY_NAME}"

AUTO_SYNC_PIF=1
PIF_EXPIRY_MARGIN_DAYS=3
PIF_TARGET_ENGINE="auto"
MODE="manual"
FORCE=0
RESTORE_BUILTIN=0

for arg in "$@"; do
  case "$arg" in
    --boot) MODE="boot" ;;
    --daemon) MODE="daemon" ;;
    --action) MODE="action" ;;
    --force) FORCE=1 ;;
    --restore-builtin) RESTORE_BUILTIN=1 ;;
  esac
done

# ---- Locate BusyBox ----
BB=""
for cand in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
  if [ -x "$cand" ]; then
    BB="$cand"
    break
  fi
done
[ -n "$BB" ] || BB=$(command -v busybox 2>/dev/null || true)
[ -n "$BB" ] || { echo "[KeyboxSync/PIF] ERROR: busybox not found" >&2; exit 1; }

log() {
  _ts=$("$BB" date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "unknown")
  echo "[$_ts] [$MODE/pif] $*"
}

mkdir -p "$STATE_DIR" "$TMP_DIR"
chmod 700 "$STATE_DIR" "$TMP_DIR"
trap 'rm -rf "$TMP_DIR"; rm -f "$IPC_TMP_DIR"/.kbsync_pif_*."$$" "$SYS_XML_DIR"/.kbsync_pif_xml."$$".xml 2>/dev/null || true' EXIT

# ---- Load relevant config keys ----
if [ -f "$CONFIG_FILE" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ""|\#*) continue ;; esac
    key="${line%%=*}"
    val=$(printf '%s' "${line#*=}" | "$BB" sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/^"\(.*\)"$/\1/; s/^'\''\(.*\)'\''$/\1/')
    case "$key" in
      AUTO_SYNC_PIF)
        case "$val" in 0|1) AUTO_SYNC_PIF="$val" ;; esac ;;
      PIF_EXPIRY_MARGIN_DAYS)
        case "$val" in *[!0-9]*|"") ;; *) PIF_EXPIRY_MARGIN_DAYS="$val" ;; esac ;;
      PIF_TARGET_ENGINE)
        case "$val" in auto|module|yaap) PIF_TARGET_ENGINE="$val" ;; esac ;;
    esac
  done < "$CONFIG_FILE"
fi

# ---- Common Helpers ----
pif_done() {
  rm -f "$PIF_RETRY_MARKER" 2>/dev/null || true
  exit 0
}

pif_net_fail() {
  : > "$PIF_RETRY_MARKER" 2>/dev/null || true
  exit 1
}

restart_gms_vending() {
  for _rgv_proc in com.google.android.gms.unstable com.android.vending com.android.vending:background com.android.vending:quick_launch; do
    _rgv_pids=$(pidof "$_rgv_proc" 2>/dev/null || true)
    [ -n "$_rgv_pids" ] && kill -9 $_rgv_pids 2>/dev/null || true
  done
}

# SELinux-safe cmd output capture: avoids transferring /data/adb (adb_data_file) FDs to system_server
run_cmd_capture() {
  command -v cmd >/dev/null 2>&1 || return 1
  _rcc_ipc="$IPC_TMP_DIR/.kbsync_pif_cmd.$$"
  rm -f "$_rcc_ipc"
  : > "$_rcc_ipc"
  chmod 600 "$_rcc_ipc" 2>/dev/null || true
  chcon u:object_r:shell_data_file:s0 "$_rcc_ipc" 2>/dev/null || true
  _rcc_rc=1
  if cmd "$@" </dev/null >"$_rcc_ipc" 2>/dev/null; then
    _rcc_rc=0
  fi
  [ -s "$_rcc_ipc" ] && cat "$_rcc_ipc"
  rm -f "$_rcc_ipc"
  return "$_rcc_rc"
}

resolve_yaap_overlay_apk() {
  if [ -n "${KEYBOX_SYNC_YAAP_APK:-}" ]; then
    YAAP_OVERLAY_APK="$KEYBOX_SYNC_YAAP_APK"
    return 0
  fi
  for _rya_p in \
    /system_ext/overlay/CertifiedPropsOverlay.apk \
    /system_ext/overlay/CertifiedPropsOverlay/CertifiedPropsOverlay.apk \
    /product/overlay/CertifiedPropsOverlay.apk \
    /product/overlay/CertifiedPropsOverlay/CertifiedPropsOverlay.apk; do
    if [ -f "$_rya_p" ]; then
      YAAP_OVERLAY_APK="$_rya_p"
      return 0
    fi
  done
  _rya_pm=$(run_cmd_capture package path android.yaap.certifiedprops.overlay | "$BB" sed -n 's/^package://p' | "$BB" tr -d '\r' | "$BB" head -n 1 || true)
  if [ -n "$_rya_pm" ] && [ -f "$_rya_pm" ]; then
    YAAP_OVERLAY_APK="$_rya_pm"
    return 0
  fi
  YAAP_OVERLAY_APK="/system_ext/overlay/CertifiedPropsOverlay.apk"
}

resolve_yaap_overlay_apk

detect_yaap_rom() {
  [ -n "$YAAP_OVERLAY_APK" ] && [ -f "$YAAP_OVERLAY_APK" ] && return 0
  run_cmd_capture overlay list android | "$BB" grep -qF -- "android.yaap.certifiedprops.overlay" && return 0
  return 1
}

is_yaap_overlay_enabled() {
  run_cmd_capture overlay list android | "$BB" grep -qE '^\[x\][[:space:]]+com\.android\.shell:yaap_pif_dynamic$'
}

disable_yaap_overlay() {
  _dyo_was_enabled=0
  if is_yaap_overlay_enabled; then
    _dyo_was_enabled=1
  fi
  if command -v cmd >/dev/null 2>&1; then
    cmd overlay disable --user 0 "$YAAP_OVERLAY_ID" </dev/null >/dev/null 2>&1 || true
  fi
  if [ "$_dyo_was_enabled" = "1" ] || [ "${1:-0}" = "1" ]; then
    restart_gms_vending
  fi
}

fetch_url() {
  _fu_u="$1" _fu_o="$2"
  rm -f "$_fu_o"
  "$BB" wget -q -T 20 --no-check-certificate -O "$_fu_o" "$_fu_u" 2>/dev/null && [ -s "$_fu_o" ]
}

fetch_url_referer() {
  _fur_u="$1" _fur_o="$2" _fur_ref="$3"
  rm -f "$_fur_o"
  "$BB" wget -q -T 20 --no-check-certificate --header "Referer: $_fur_ref" -O "$_fur_o" "$_fur_u" 2>/dev/null && [ -s "$_fur_o" ]
}

ymd_to_epoch() {
  _ye_d="$1"
  [ -n "$_ye_d" ] || { echo 0; return 0; }
  "$BB" date -u -D '%Y-%m-%d' -d "$_ye_d" '+%s' 2>/dev/null || \
    "$BB" date -u -d "$_ye_d" '+%s' 2>/dev/null || \
    echo 0
}

epoch_to_ymd() {
  _ey_s="$1"
  "$BB" date -u -d "@$_ey_s" '+%Y-%m-%d' 2>/dev/null || \
    "$BB" date -u -D '%s' -d "$_ey_s" '+%Y-%m-%d' 2>/dev/null || \
    "$BB" date -u '+%Y-%m-%d'
}

date_to_ymd() {
  _dty_hrs="$1"
  _dty_now=$("$BB" date -u +%s)
  _dty_t=$((_dty_now + _dty_hrs * 3600))
  epoch_to_ymd "$_dty_t"
}

ymd_to_int() {
  _yti_v=$(printf '%s' "$1" | "$BB" tr -cd '0-9' | "$BB" sed 's/^0*//')
  echo "${_yti_v:-0}"
}

extract_id_ymd() {
  _eid_raw="$1"
  _eid_ymd=$(printf '%s' "$_eid_raw" | "$BB" sed -n 's/^[A-Za-z0-9][A-Za-z0-9]*\.\([2-9][0-9]\)\([01][0-9]\)\([0-3][0-9]\)\..*/20\1-\2-\3/p')
  case "$_eid_ymd" in
    20[2-9][0-9]-0[1-9]-[0-2][0-9]|20[2-9][0-9]-0[1-9]-3[01]|20[2-9][0-9]-1[0-2]-[0-2][0-9]|20[2-9][0-9]-1[0-2]-3[01])
      echo "$_eid_ymd" ;;
    *)
      echo "" ;;
  esac
}

xml_escape() {
  printf '%s' "$1" | "$BB" sed \
    -e 's/&/\&amp;/g' \
    -e 's/"/\&quot;/g' \
    -e 's/</\&lt;/g' \
    -e 's/>/\&gt;/g' \
    -e "s/'/\\&apos;/g"
}

# Map Pixel codename -> DEVICE_INITIAL_SDK_INT (aligned with osm0sis/PlayIntegrityFork autopif4.sh)
get_pixel_initial_sdk() {
  case "$1" in
    oriole|raven) echo 31 ;;
    bluejay) echo 32 ;;
    panther|cheetah|lynx|tangorpro|felix) echo 33 ;;
    shiba|husky|akita|tokay|caiman|komodo|comet) echo 34 ;;
    tegu|stallion) echo 35 ;;
    frankel|blazer|mustang|rango) echo 36 ;;
    cubs|grizzly|kodiak|yogi) echo 37 ;;
    *) echo 37 ;;
  esac
}

# Returns 0 if candidate (spl, id) is strictly newer than baseline (spl, id), else 1
is_pif_strictly_newer() {
  _ipn_new_spl="$1" _ipn_new_id="$2" _ipn_old_spl="$3" _ipn_old_id="$4"
  _ipn_ni=$(ymd_to_int "$_ipn_new_spl")
  _ipn_oi=$(ymd_to_int "$_ipn_old_spl")
  if [ "$_ipn_ni" -gt "$_ipn_oi" ]; then
    return 0
  fi
  if [ "$_ipn_ni" -lt "$_ipn_oi" ]; then
    return 1
  fi
  if [ -n "$_ipn_old_id" ] && [ "$_ipn_new_id" = "$_ipn_old_id" ]; then
    return 1
  fi
  _ipn_ny=$(extract_id_ymd "$_ipn_new_id")
  _ipn_oy=$(extract_id_ymd "$_ipn_old_id")
  if [ -n "$_ipn_ny" ] && [ -n "$_ipn_oy" ]; then
    [ "$(ymd_to_int "$_ipn_ny")" -gt "$(ymd_to_int "$_ipn_oy")" ] && return 0
    return 1
  fi
  return 1
}

# ---- Detect PIF backend (module vs YAAP native) ----
PIF_MOD="$MODULES_DIR/playintegrityfix"
PIF_TARGET=""
PIF_FORMAT=""
PIF_BACKEND_TYPE=""

detect_pif_module() {
  PIF_TARGET=""
  PIF_FORMAT=""
  if [ -d "$PIF_MOD" ] && [ ! -f "$PIF_MOD/disable" ]; then
    if [ -f "$PIF_MOD/custom.pif.prop" ] || [ -f "$PIF_MOD/example.pif.prop" ]; then
      PIF_TARGET="$PIF_MOD/custom.pif.prop"
      PIF_FORMAT="prop"
    elif [ -f "$PIF_MOD/custom.pif.json" ]; then
      PIF_TARGET="$PIF_MOD/custom.pif.json"
      PIF_FORMAT="json"
    elif [ -f "$PIF_MOD/pif.json" ]; then
      PIF_TARGET="$PIF_MOD/pif.json"
      PIF_FORMAT="json"
    fi
  elif [ -f "$PIF_JSON_FALLBACK" ]; then
    PIF_TARGET="$PIF_JSON_FALLBACK"
    PIF_FORMAT="json"
  fi
  [ -n "$PIF_TARGET" ]
}

case "$PIF_TARGET_ENGINE" in
  module)
    if detect_pif_module; then
      PIF_BACKEND_TYPE="module"
    fi ;;
  yaap)
    if detect_yaap_rom; then
      PIF_BACKEND_TYPE="yaap"
    fi ;;
  auto|*)
    if detect_pif_module; then
      PIF_BACKEND_TYPE="module"
    elif detect_yaap_rom; then
      PIF_BACKEND_TYPE="yaap"
    fi ;;
esac

# ---- Pure BusyBox YAAP Built-in Fingerprint Parser ----
BUILTIN_FP=""
BUILTIN_SPL=""
BUILTIN_ID=""
BUILTIN_DEVICE=""
BUILTIN_MODEL=""
BUILTIN_SDK="32"
BUILTIN_EXPIRY_YMD="unknown"
BUILTIN_REM_DAYS=0
NOW_EPOCH=$("$BB" date -u +%s)

_extract_arsc_fields() {
  _eaf_file="$1"
  [ -s "$_eaf_file" ] || return 0
  if [ -z "$BUILTIN_FP" ]; then
    BUILTIN_FP=$("$BB" grep -oE 'google/[a-z0-9_]+/[a-z0-9_]+:[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/[0-9]+:user/release-keys' "$_eaf_file" 2>/dev/null | "$BB" head -n 1 || true)
  fi
  if [ -z "$BUILTIN_FP" ]; then
    BUILTIN_FP=$("$BB" grep -oE '[a-z0-9_]+/[a-z0-9_]+/[a-z0-9_]+:[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/[0-9]+:user/release-keys' "$_eaf_file" 2>/dev/null | "$BB" head -n 1 || true)
  fi
  if [ -z "$BUILTIN_SPL" ]; then
    BUILTIN_SPL=$("$BB" grep -oE '20[2-9][0-9]-[01][0-9]-[0-3][0-9]' "$_eaf_file" 2>/dev/null | "$BB" head -n 1 || true)
  fi
  if [ -z "$BUILTIN_MODEL" ]; then
    BUILTIN_MODEL=$("$BB" grep -oE 'Pixel [A-Za-z0-9][A-Za-z0-9 ]*' "$_eaf_file" 2>/dev/null | "$BB" sed 's/[[:space:]]*$//' | "$BB" head -n 1 || true)
  fi
}

parse_yaap_builtin_pif() {
  BUILTIN_FP=""
  BUILTIN_SPL=""
  BUILTIN_ID=""
  BUILTIN_DEVICE=""
  BUILTIN_MODEL=""
  BUILTIN_SDK="32"
  BUILTIN_EXPIRY_YMD="unknown"
  BUILTIN_REM_DAYS=0

  _pyb_sig=""
  if [ -f "$YAAP_OVERLAY_APK" ]; then
    _pyb_sig=$("$BB" sha256sum "$YAAP_OVERLAY_APK" 2>/dev/null | "$BB" awk '{print $1}' || true)
    [ -n "$_pyb_sig" ] || _pyb_sig=$("$BB" stat -c '%Y:%s' "$YAAP_OVERLAY_APK" 2>/dev/null || true)
  fi

  _pyb_hit=0
  if [ -n "$_pyb_sig" ] && [ -f "$YAAP_BUILTIN_CACHE" ]; then
    _pyb_csig="" ; _pyb_cfp="" ; _pyb_cspl="" ; _pyb_cid="" ; _pyb_cdev="" ; _pyb_cmod="" ; _pyb_csdk=""
    while IFS= read -r _pyb_line || [ -n "$_pyb_line" ]; do
      case "$_pyb_line" in
        APK_SIG=*) _pyb_csig="${_pyb_line#*=}" ;;
        BUILTIN_FP=*) _pyb_cfp="${_pyb_line#*=}" ;;
        BUILTIN_SPL=*) _pyb_cspl="${_pyb_line#*=}" ;;
        BUILTIN_ID=*) _pyb_cid="${_pyb_line#*=}" ;;
        BUILTIN_DEVICE=*) _pyb_cdev="${_pyb_line#*=}" ;;
        BUILTIN_MODEL=*) _pyb_cmod="${_pyb_line#*=}" ;;
        BUILTIN_SDK=*) _pyb_csdk="${_pyb_line#*=}" ;;
      esac
    done < "$YAAP_BUILTIN_CACHE"
    if [ "$_pyb_csig" = "$_pyb_sig" ] && [ -n "$_pyb_cfp" ] && [ -n "$_pyb_cspl" ]; then
      BUILTIN_FP="$_pyb_cfp"
      BUILTIN_SPL="$_pyb_cspl"
      BUILTIN_ID="$_pyb_cid"
      BUILTIN_DEVICE="$_pyb_cdev"
      BUILTIN_MODEL="${_pyb_cmod:-Pixel}"
      BUILTIN_SDK="${_pyb_csdk:-32}"
      _pyb_hit=1
    fi
  fi

  if [ "$_pyb_hit" = "0" ]; then
    if [ -f "$YAAP_OVERLAY_APK" ]; then
      _pyb_arsc="$TMP_DIR/resources.arsc"
      rm -f "$_pyb_arsc"
      if "$BB" unzip -p "$YAAP_OVERLAY_APK" resources.arsc > "$_pyb_arsc" 2>/dev/null && [ -s "$_pyb_arsc" ]; then
        "$BB" strings "$_pyb_arsc" > "$TMP_DIR/arsc_u8.txt" 2>/dev/null || true
        _extract_arsc_fields "$TMP_DIR/arsc_u8.txt"
        if [ -z "$BUILTIN_FP" ] || [ -z "$BUILTIN_SPL" ]; then
          "$BB" tr -d '\0' < "$_pyb_arsc" | "$BB" strings > "$TMP_DIR/arsc_u16.txt" 2>/dev/null || true
          _extract_arsc_fields "$TMP_DIR/arsc_u16.txt"
        fi
      fi
    fi

    # Cross-check / fallback via cmd overlay lookup when dynamic overlay is disabled
    if ! is_yaap_overlay_enabled && command -v cmd >/dev/null 2>&1; then
      if [ -z "$BUILTIN_FP" ]; then
        _pyb_lfp=$(run_cmd_capture overlay lookup android android:string/cert_fp | "$BB" tr -d '\r' | "$BB" grep -oE '[a-z0-9_]+/[a-z0-9_]+/[a-z0-9_]+:[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/[0-9]+:user/release-keys' | "$BB" head -n 1 || true)
        [ -n "$_pyb_lfp" ] && BUILTIN_FP="$_pyb_lfp"
      fi
      if [ -z "$BUILTIN_SPL" ]; then
        _pyb_lspl=$(run_cmd_capture overlay lookup android android:string/cert_spl | "$BB" tr -d '\r' | "$BB" grep -oE '20[2-9][0-9]-[01][0-9]-[0-3][0-9]' | "$BB" head -n 1 || true)
        [ -n "$_pyb_lspl" ] && BUILTIN_SPL="$_pyb_lspl"
      fi
      if [ -z "$BUILTIN_MODEL" ]; then
        _pyb_lmod=$(run_cmd_capture overlay lookup android android:string/cert_model | "$BB" tr -d '\r\n' || true)
        case "$_pyb_lmod" in
          ""|*"Error"*|*"not found"*|*"string/"*) ;;
          *) BUILTIN_MODEL="$_pyb_lmod" ;;
        esac
      fi
      _pyb_lsdk=$(run_cmd_capture overlay lookup android android:string/cert_sdk | "$BB" tr -d '\r\n' || true)
      case "$_pyb_lsdk" in
        ""|*[!0-9]*) ;;
        *) BUILTIN_SDK="$_pyb_lsdk" ;;
      esac
    fi

    if [ -n "$BUILTIN_FP" ]; then
      BUILTIN_ID=$(printf '%s' "$BUILTIN_FP" | "$BB" awk -F'/' '{print $4}')
      BUILTIN_DEVICE=$(printf '%s' "$BUILTIN_FP" | "$BB" awk -F'/' '{split($3, a, ":"); print a[1]}')
    fi
    [ -n "$BUILTIN_MODEL" ] || BUILTIN_MODEL="Pixel"

    if [ -n "$_pyb_sig" ] && [ -n "$BUILTIN_FP" ] && [ -n "$BUILTIN_SPL" ]; then
      cat > "${YAAP_BUILTIN_CACHE}.tmp" << EOF
APK_SIG=$_pyb_sig
BUILTIN_FP=$BUILTIN_FP
BUILTIN_SPL=$BUILTIN_SPL
BUILTIN_ID=$BUILTIN_ID
BUILTIN_DEVICE=$BUILTIN_DEVICE
BUILTIN_MODEL=$BUILTIN_MODEL
BUILTIN_SDK=$BUILTIN_SDK
EOF
      chmod 600 "${YAAP_BUILTIN_CACHE}.tmp"
      mv -f "${YAAP_BUILTIN_CACHE}.tmp" "$YAAP_BUILTIN_CACHE"
    fi
  fi

  # Compute estimated expiry & remaining days for built-in fingerprint
  if [ -n "$BUILTIN_SPL" ]; then
    _pyb_spl_ep=$(ymd_to_epoch "$BUILTIN_SPL")
    if [ "$_pyb_spl_ep" -gt 0 ]; then
      _pyb_base_ep="$_pyb_spl_ep"
      _pyb_id_ymd=$(extract_id_ymd "$BUILTIN_ID")
      if [ -n "$_pyb_id_ymd" ]; then
        _pyb_id_ep=$(ymd_to_epoch "$_pyb_id_ymd")
        if [ "$_pyb_id_ep" -gt 0 ] && [ "$_pyb_id_ep" -lt "$_pyb_base_ep" ]; then
          _pyb_base_ep="$_pyb_id_ep"
        fi
      fi
      _pyb_exp_ep=$((_pyb_base_ep + 42 * 86400))
      BUILTIN_EXPIRY_YMD=$(epoch_to_ymd "$_pyb_exp_ep")
      BUILTIN_REM_DAYS=$(( (_pyb_exp_ep - NOW_EPOCH) / 86400 ))
    fi
  else
    BUILTIN_SPL="0000-00-00"
  fi
}

# ---- State Persistence ----
save_pif_state_module() {
  cat > "${PIF_STATE_FILE}.tmp" << EOF
PIF_BACKEND=$6
PIF_MODEL=$1
PIF_ID=$2
PIF_PATCH=$3
PIF_RELEASED=$4
PIF_EXPIRY=$5
PIF_FORMAT=$6
PIF_TARGET=$7
PIF_ACTIVE_FP=$8
PIF_ACTIVE_SPL=$3
PIF_SYNCED=$("$BB" date '+%m-%d %H:%M')
EOF
  chmod 600 "${PIF_STATE_FILE}.tmp"
  mv -f "${PIF_STATE_FILE}.tmp" "$PIF_STATE_FILE"
}

save_pif_state_yaap_builtin() {
  _syb_rel=$(extract_id_ymd "$BUILTIN_ID")
  [ -n "$_syb_rel" ] || _syb_rel="$BUILTIN_SPL"
  cat > "${PIF_STATE_FILE}.tmp" << EOF
PIF_BACKEND=yaap_builtin
PIF_MODEL=${BUILTIN_MODEL:-Pixel}
PIF_ID=${BUILTIN_ID:-unknown}
PIF_PATCH=${BUILTIN_SPL:-unknown}
PIF_RELEASED=${_syb_rel:-unknown}
PIF_EXPIRY=${BUILTIN_EXPIRY_YMD:-unknown}
PIF_FORMAT=yaap_rro
PIF_TARGET=android.yaap.certifiedprops.overlay
PIF_BUILTIN_FP=${BUILTIN_FP:-}
PIF_BUILTIN_SPL=${BUILTIN_SPL:-unknown}
PIF_BUILTIN_ID=${BUILTIN_ID:-unknown}
PIF_BUILTIN_MODEL=${BUILTIN_MODEL:-Pixel}
PIF_BUILTIN_DEVICE=${BUILTIN_DEVICE:-unknown}
PIF_BUILTIN_EXPIRY=${BUILTIN_EXPIRY_YMD:-unknown}
PIF_BUILTIN_REM_DAYS=${BUILTIN_REM_DAYS:-0}
PIF_ACTIVE_FP=${BUILTIN_FP:-}
PIF_ACTIVE_SPL=${BUILTIN_SPL:-unknown}
PIF_SYNCED=$("$BB" date '+%m-%d %H:%M')
EOF
  chmod 600 "${PIF_STATE_FILE}.tmp"
  mv -f "${PIF_STATE_FILE}.tmp" "$PIF_STATE_FILE"
}

save_pif_state_yaap_overlay() {
  _syo_dev="$1"
  _syo_fp="$2"
  _syo_mod="$3"
  _syo_id="$4"
  _syo_spl="$5"
  _syo_sdk="$6"
  _syo_rel="$7"
  _syo_exp="$8"
  cat > "${PIF_STATE_FILE}.tmp" << EOF
PIF_BACKEND=yaap_overlay
PIF_MODEL=$_syo_mod
PIF_ID=$_syo_id
PIF_PATCH=$_syo_spl
PIF_RELEASED=$_syo_rel
PIF_EXPIRY=$_syo_exp
PIF_FORMAT=yaap_rro
PIF_TARGET=$YAAP_OVERLAY_ID
PIF_BUILTIN_FP=${BUILTIN_FP:-}
PIF_BUILTIN_SPL=${BUILTIN_SPL:-unknown}
PIF_BUILTIN_ID=${BUILTIN_ID:-unknown}
PIF_BUILTIN_MODEL=${BUILTIN_MODEL:-Pixel}
PIF_BUILTIN_DEVICE=${BUILTIN_DEVICE:-unknown}
PIF_BUILTIN_EXPIRY=${BUILTIN_EXPIRY_YMD:-unknown}
PIF_BUILTIN_REM_DAYS=${BUILTIN_REM_DAYS:-0}
PIF_ACTIVE_FP=$_syo_fp
PIF_ACTIVE_SPL=$_syo_spl
PIF_OVERLAY_DEVICE=$_syo_dev
PIF_OVERLAY_FP=$_syo_fp
PIF_OVERLAY_MODEL=$_syo_mod
PIF_OVERLAY_ID=$_syo_id
PIF_OVERLAY_SPL=$_syo_spl
PIF_OVERLAY_SDK=$_syo_sdk
PIF_OVERLAY_RELEASED=$_syo_rel
PIF_OVERLAY_EXPIRY=$_syo_exp
PIF_SYNCED=$("$BB" date '+%m-%d %H:%M')
EOF
  chmod 600 "${PIF_STATE_FILE}.tmp"
  mv -f "${PIF_STATE_FILE}.tmp" "$PIF_STATE_FILE"
}

# ---- YAAP Anti-Downgrade Comparison ----
# Returns: 0 = candidate strictly newer, 1 = older / not newer (reject), 2 = identical to built-in
compare_with_builtin() {
  _cwb_spl="$1"
  _cwb_id="$2"
  _cwb_fp="$3"
  _cwb_cand_int=$(ymd_to_int "$_cwb_spl")
  _cwb_bi_int=$(ymd_to_int "$BUILTIN_SPL")
  [ -n "$_cwb_cand_int" ] || return 1
  [ -n "$_cwb_bi_int" ] || _cwb_bi_int=0

  if [ "$_cwb_cand_int" -gt "$_cwb_bi_int" ]; then
    return 0
  fi
  if [ "$_cwb_cand_int" -lt "$_cwb_bi_int" ]; then
    return 1
  fi
  if [ -n "$BUILTIN_FP" ] && [ "$_cwb_fp" = "$BUILTIN_FP" ]; then
    return 2
  fi
  if [ -n "$BUILTIN_ID" ] && [ "$_cwb_id" = "$BUILTIN_ID" ]; then
    return 2
  fi
  _cwb_cid_ymd=$(extract_id_ymd "$_cwb_id")
  _cwb_bid_ymd=$(extract_id_ymd "$BUILTIN_ID")
  if [ -n "$_cwb_cid_ymd" ] && [ -n "$_cwb_bid_ymd" ] && \
     [ "$(ymd_to_int "$_cwb_cid_ymd")" -gt "$(ymd_to_int "$_cwb_bid_ymd")" ] && \
     [ "$BUILTIN_REM_DAYS" -le "$PIF_EXPIRY_MARGIN_DAYS" ]; then
    return 0
  fi
  return 1
}

# ---- Apply YAAP Dynamic Fabricated RRO ----
apply_yaap_overlay() {
  _ayo_dev="$1"
  _ayo_fp="$2"
  _ayo_mod="$3"
  _ayo_spl="$4"
  _ayo_sdk="${5:-32}"

  if ! command -v cmd >/dev/null 2>&1; then
    log "ERROR: Android 'cmd' binary not found; cannot fabricate dynamic overlay"
    return 1
  fi

  # Stage XML in /data/system (u:object_r:system_data_file:s0) because OverlayManagerShellCommand
  # opens --file directly via FileInputStream inside system_server (which SELinux denies { open }
  # on both adb_data_file and shell_data_file).
  _ayo_xml="$SYS_XML_DIR/.kbsync_pif_xml.$$.xml"
  _ayo_e_dev=$(xml_escape "$_ayo_dev")
  _ayo_e_fp=$(xml_escape "$_ayo_fp")
  _ayo_e_mod=$(xml_escape "$_ayo_mod")
  _ayo_e_spl=$(xml_escape "$_ayo_spl")
  _ayo_e_sdk=$(xml_escape "$_ayo_sdk")

  # Self-closing <item ... /> tags are strictly required by Android OverlayManagerShellCommand
  cat > "$_ayo_xml" << EOF
<overlay>
    <item target="string/cert_device" value="$_ayo_e_dev" />
    <item target="string/cert_fp" value="$_ayo_e_fp" />
    <item target="string/cert_model" value="$_ayo_e_mod" />
    <item target="string/cert_manufacturer" value="Google" />
    <item target="string/cert_spl" value="$_ayo_e_spl" />
    <item target="string/cert_sdk" value="$_ayo_e_sdk" />
</overlay>
EOF
  chmod 644 "$_ayo_xml" 2>/dev/null || true
  chown 1000:1000 "$_ayo_xml" 2>/dev/null || true
  chcon u:object_r:system_data_file:s0 "$_ayo_xml" 2>/dev/null || true

  if ! cmd overlay fabricate --target android --name "$YAAP_OVERLAY_NAME" --file "$_ayo_xml" </dev/null >/dev/null 2>&1; then
    rm -f "$_ayo_xml"
    log "ERROR: cmd overlay fabricate failed"
    return 1
  fi
  rm -f "$_ayo_xml"
  if ! cmd overlay enable --user 0 "$YAAP_OVERLAY_ID" </dev/null >/dev/null 2>&1; then
    log "ERROR: cmd overlay enable failed for $YAAP_OVERLAY_ID"
    return 1
  fi
  cmd overlay set-priority --user 0 "$YAAP_OVERLAY_ID" highest </dev/null >/dev/null 2>&1 || true

  # Verify overlay took effect in Android resource lookup
  _ayo_active_fp=$(run_cmd_capture overlay lookup android android:string/cert_fp | "$BB" tr -d '\r' || true)
  case "$_ayo_active_fp" in
    *"$_ayo_fp"*) ;;
    *)
      log "ERROR: YAAP overlay lookup verification failed (got: ${_ayo_active_fp:-empty})"
      return 1 ;;
  esac

  restart_gms_vending
  return 0
}

# ---- Handle explicit --restore-builtin ----
if [ "$RESTORE_BUILTIN" = "1" ]; then
  if [ "$PIF_BACKEND_TYPE" != "yaap" ] && ! detect_yaap_rom; then
    log "Not running on YAAP native PIF backend; nothing to restore."
    pif_done
  fi
  disable_yaap_overlay 1
  parse_yaap_builtin_pif
  save_pif_state_yaap_builtin
  log "Restored YAAP built-in fingerprint ($BUILTIN_MODEL / $BUILTIN_ID, SPL=$BUILTIN_SPL, rem=${BUILTIN_REM_DAYS}d)."
  pif_done
fi

# ---- Handle AUTO_SYNC_PIF=0 ----
if [ "$FORCE" = "0" ] && [ "$AUTO_SYNC_PIF" != "1" ]; then
  if [ "$PIF_BACKEND_TYPE" = "yaap" ] && is_yaap_overlay_enabled; then
    disable_yaap_overlay 1
    parse_yaap_builtin_pif
    save_pif_state_yaap_builtin
    log "AUTO_SYNC_PIF=0: disabled YAAP dynamic overlay and restored ROM built-in fingerprint."
  fi
  pif_done
fi

if [ -z "$PIF_BACKEND_TYPE" ]; then
  if [ "$FORCE" = "1" ]; then
    log "WARN: No active PlayIntegrityFork / PlayIntegrityFix module or YAAP native PIF detected"
    exit 1
  fi
  pif_done
fi

# ---- Pre-fetch checks by backend ----
MARGIN_YMD=$(date_to_ymd $((PIF_EXPIRY_MARGIN_DAYS * 24)))
CUR_MOD_EXP="" ; CUR_MOD_MODEL="" ; CUR_MOD_ID="" ; CUR_MOD_PATCH="" ; CUR_MOD_REL="" ; CUR_MOD_FP="" ; CUR_MOD_DEV="" ; CUR_MOD_SDK=""
CUR_MOD_SDK_BAD=0

if [ "$PIF_BACKEND_TYPE" = "module" ]; then
  if [ -s "$PIF_TARGET" ]; then
    if [ "$PIF_FORMAT" = "prop" ]; then
      CUR_MOD_EXP=$("$BB" sed -n 's/^#[[:space:]]*Estimated Expiry:[[:space:]]*\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\).*/\1/p' "$PIF_TARGET" | "$BB" head -n 1)
      CUR_MOD_REL=$("$BB" sed -n 's/^#[[:space:]]*Canary Released:[[:space:]]*\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\).*/\1/p' "$PIF_TARGET" | "$BB" head -n 1)
      CUR_MOD_MODEL=$("$BB" sed -n 's/^MODEL=//p' "$PIF_TARGET" | "$BB" head -n 1)
      CUR_MOD_ID=$("$BB" sed -n 's/^ID=//p' "$PIF_TARGET" | "$BB" head -n 1)
      CUR_MOD_PATCH=$("$BB" sed -n 's/^SECURITY_PATCH=//p' "$PIF_TARGET" | "$BB" head -n 1)
      CUR_MOD_FP=$("$BB" sed -n 's/^FINGERPRINT=//p' "$PIF_TARGET" | "$BB" head -n 1)
      CUR_MOD_DEV=$("$BB" sed -n 's/^DEVICE=//p' "$PIF_TARGET" | "$BB" head -n 1)
      CUR_MOD_SDK=$("$BB" sed -n 's/^DEVICE_INITIAL_SDK_INT=//p' "$PIF_TARGET" | "$BB" head -n 1)
    else
      CUR_MOD_MODEL=$("$BB" sed -n 's/.*"MODEL"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PIF_TARGET" | "$BB" head -n 1)
      CUR_MOD_ID=$("$BB" sed -n 's/.*"ID"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PIF_TARGET" | "$BB" head -n 1)
      CUR_MOD_PATCH=$("$BB" sed -n 's/.*"SECURITY_PATCH"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PIF_TARGET" | "$BB" head -n 1)
      CUR_MOD_FP=$("$BB" sed -n 's/.*"FINGERPRINT"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PIF_TARGET" | "$BB" head -n 1)
      CUR_MOD_DEV=$("$BB" sed -n 's/.*"DEVICE"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PIF_TARGET" | "$BB" head -n 1)
      CUR_MOD_SDK=$("$BB" sed -n 's/.*"DEVICE_INITIAL_SDK_INT"[[:space:]]*:[[:space:]]*["]*\([0-9][0-9]*\).*/\1/p' "$PIF_TARGET" | "$BB" head -n 1)
      if [ -f "$PIF_STATE_FILE" ]; then
        CUR_MOD_EXP=$("$BB" sed -n 's/^PIF_EXPIRY=//p' "$PIF_STATE_FILE" | "$BB" head -n 1)
        CUR_MOD_REL=$("$BB" sed -n 's/^PIF_RELEASED=//p' "$PIF_STATE_FILE" | "$BB" head -n 1)
      fi
    fi

    # Detect previously written wrong DEVICE_INITIAL_SDK_INT (e.g. Pixel 9 tokay=35 -> 34) so we self-heal
    if [ -n "$CUR_MOD_DEV" ] && [ -n "$CUR_MOD_SDK" ]; then
      _exp_sdk=$(get_pixel_initial_sdk "$CUR_MOD_DEV")
      if [ "$CUR_MOD_SDK" != "$_exp_sdk" ]; then
        CUR_MOD_SDK_BAD=1
        log "WARN: Current PIF has mismatched DEVICE_INITIAL_SDK_INT=$CUR_MOD_SDK for $CUR_MOD_DEV (expected $_exp_sdk); refreshing to self-heal"
      fi
    fi

    if [ "$FORCE" = "0" ] && [ "$CUR_MOD_SDK_BAD" = "0" ]; then
      if [ -n "$CUR_MOD_EXP" ] && [ "$CUR_MOD_EXP" \> "$MARGIN_YMD" ]; then
        save_pif_state_module "${CUR_MOD_MODEL:-Pixel}" "${CUR_MOD_ID:-unknown}" "${CUR_MOD_PATCH:-unknown}" "${CUR_MOD_REL:-unknown}" "$CUR_MOD_EXP" "$PIF_FORMAT" "$PIF_TARGET" "${CUR_MOD_FP:-}"
        log "Current PIF fingerprint still fresh (${CUR_MOD_MODEL:-Pixel} ${CUR_MOD_ID:-}, exp $CUR_MOD_EXP > margin $MARGIN_YMD); skipping."
        pif_done
      fi
      log "PIF fingerprint needs refresh (exp=${CUR_MOD_EXP:-unknown}, margin=$MARGIN_YMD)"
    fi
  fi
else
  # ---- YAAP Native PIF Stage 1 & 2 (Built-in inspection + Anti-downgrade + Cache check) ----
  parse_yaap_builtin_pif

  OVERLAY_ACTIVE=0
  if is_yaap_overlay_enabled; then
    OVERLAY_ACTIVE=1
  fi

  # Read cached dynamic overlay fields from pif_state.env
  CACHE_DEV="" ; CACHE_FP="" ; CACHE_MOD="" ; CACHE_ID="" ; CACHE_SPL="" ; CACHE_SDK="32" ; CACHE_REL="" ; CACHE_EXP=""
  if [ -f "$PIF_STATE_FILE" ]; then
    while IFS= read -r _cs_line || [ -n "$_cs_line" ]; do
      case "$_cs_line" in
        PIF_OVERLAY_DEVICE=*) CACHE_DEV="${_cs_line#*=}" ;;
        PIF_OVERLAY_FP=*) CACHE_FP="${_cs_line#*=}" ;;
        PIF_OVERLAY_MODEL=*) CACHE_MOD="${_cs_line#*=}" ;;
        PIF_OVERLAY_ID=*) CACHE_ID="${_cs_line#*=}" ;;
        PIF_OVERLAY_SPL=*) CACHE_SPL="${_cs_line#*=}" ;;
        PIF_OVERLAY_SDK=*) CACHE_SDK="${_cs_line#*=}" ;;
        PIF_OVERLAY_RELEASED=*) CACHE_REL="${_cs_line#*=}" ;;
        PIF_OVERLAY_EXPIRY=*) CACHE_EXP="${_cs_line#*=}" ;;
      esac
    done < "$PIF_STATE_FILE"
  fi

  CACHE_REM_DAYS=-9999
  if [ -n "$CACHE_EXP" ]; then
    _cache_exp_ep=$(ymd_to_epoch "$CACHE_EXP")
    [ "$_cache_exp_ep" -gt 0 ] && CACHE_REM_DAYS=$(( (_cache_exp_ep - NOW_EPOCH) / 86400 ))
  fi

  CACHE_SDK_BAD=0
  if [ -n "$CACHE_DEV" ] && [ -n "$CACHE_SDK" ]; then
    _cexp_sdk=$(get_pixel_initial_sdk "$CACHE_DEV")
    if [ "$CACHE_SDK" != "$_cexp_sdk" ]; then
      CACHE_SDK_BAD=1
      log "WARN: Cached YAAP overlay has mismatched cert_sdk=$CACHE_SDK for $CACHE_DEV (expected $_cexp_sdk); refreshing to self-heal"
    fi
  fi

  if [ "$FORCE" = "0" ]; then
    if [ "$BUILTIN_REM_DAYS" -gt "$PIF_EXPIRY_MARGIN_DAYS" ]; then
      # Stage 1: Built-in fingerprint is fresh
      if [ "$OVERLAY_ACTIVE" = "1" ]; then
        _cache_spl_int=$(ymd_to_int "$CACHE_SPL")
        _bi_spl_int=$(ymd_to_int "$BUILTIN_SPL")
        if [ "$CACHE_SDK_BAD" = "0" ] && [ -n "$_cache_spl_int" ] && [ -n "$_bi_spl_int" ] && \
           [ "$_cache_spl_int" -gt "$_bi_spl_int" ] && \
           [ "$CACHE_REM_DAYS" -gt "$PIF_EXPIRY_MARGIN_DAYS" ]; then
          save_pif_state_yaap_overlay "$CACHE_DEV" "$CACHE_FP" "${CACHE_MOD:-Pixel}" "${CACHE_ID:-unknown}" "$CACHE_SPL" "${CACHE_SDK:-32}" "${CACHE_REL:-unknown}" "$CACHE_EXP"
          log "YAAP dynamic overlay (SPL=$CACHE_SPL, rem=${CACHE_REM_DAYS}d) is newer than built-in (SPL=$BUILTIN_SPL) and healthy; keeping overlay."
          pif_done
        else
          disable_yaap_overlay 0
          save_pif_state_yaap_builtin
          log "YAAP built-in fingerprint (SPL=$BUILTIN_SPL, rem=${BUILTIN_REM_DAYS}d) is fresh (>= dynamic cache), disabled dynamic override and skipped fetch."
          pif_done
        fi
      else
        save_pif_state_yaap_builtin
        log "YAAP built-in fingerprint ($BUILTIN_MODEL, SPL=$BUILTIN_SPL, rem=${BUILTIN_REM_DAYS}d > margin ${PIF_EXPIRY_MARGIN_DAYS}d) is fresh; using built-in (0 network requests)."
        pif_done
      fi
    else
      # Stage 2: Built-in is expiring/expired; check if cached dynamic overlay is fresh and newer
      if [ "$CACHE_SDK_BAD" = "0" ] && [ -n "$CACHE_FP" ] && [ -n "$CACHE_SPL" ] && [ "$CACHE_REM_DAYS" -gt "$PIF_EXPIRY_MARGIN_DAYS" ]; then
        _cache_cmp=0
        compare_with_builtin "$CACHE_SPL" "$CACHE_ID" "$CACHE_FP" || _cache_cmp=$?
        if [ "$_cache_cmp" = "0" ]; then
          if [ "$OVERLAY_ACTIVE" = "1" ]; then
            save_pif_state_yaap_overlay "$CACHE_DEV" "$CACHE_FP" "${CACHE_MOD:-Pixel}" "${CACHE_ID:-unknown}" "$CACHE_SPL" "${CACHE_SDK:-32}" "${CACHE_REL:-unknown}" "$CACHE_EXP"
            log "Cached YAAP dynamic overlay (SPL=$CACHE_SPL, exp=$CACHE_EXP) is fresh and newer than built-in ($BUILTIN_SPL); skipping fetch."
            pif_done
          elif [ -n "$CACHE_DEV" ]; then
            log "YAAP dynamic overlay was disabled (e.g. after reboot); restoring cached overlay offline..."
            if apply_yaap_overlay "$CACHE_DEV" "$CACHE_FP" "${CACHE_MOD:-Pixel}" "$CACHE_SPL" "${CACHE_SDK:-32}"; then
              save_pif_state_yaap_overlay "$CACHE_DEV" "$CACHE_FP" "${CACHE_MOD:-Pixel}" "${CACHE_ID:-unknown}" "$CACHE_SPL" "${CACHE_SDK:-32}" "${CACHE_REL:-unknown}" "$CACHE_EXP"
              log "SUCCESS: Restored cached YAAP dynamic overlay offline ($CACHE_MOD / $CACHE_ID, SPL=$CACHE_SPL)."
              pif_done
            fi
          fi
        fi
      fi
      log "YAAP built-in fingerprint expiring/expired (SPL=$BUILTIN_SPL, rem=${BUILTIN_REM_DAYS}d <= margin ${PIF_EXPIRY_MARGIN_DAYS}d); fetching official Google Canary..."
    fi
  else
    log "Force PIF sync requested on YAAP (built-in SPL=$BUILTIN_SPL, rem=${BUILTIN_REM_DAYS}d); fetching official Google Canary with anti-downgrade guard..."
  fi
fi

# ---- Step 1: Discover active Pixel Beta/Canary devices from Google ----
log "Fetching official Pixel Canary device list from Google..."
DEV_PAIRS="$TMP_DIR/devices.txt"
: > "$DEV_PAIRS"

if fetch_url "https://developer.android.com/about/versions" "$TMP_DIR/versions.html"; then
  _ver_url=$("$BB" grep -o 'https://developer\.android\.com/about/versions/[0-9][0-9]*' "$TMP_DIR/versions.html" | "$BB" sort -ru | "$BB" head -n 1 || true)
  if [ -n "$_ver_url" ] && fetch_url "$_ver_url" "$TMP_DIR/latest.html"; then
    _dl_path=$("$BB" grep -o 'href="/about/versions/[^"]*download[^"]*"' "$TMP_DIR/latest.html" | "$BB" head -n 1 | "$BB" cut -d'"' -f2 || true)
    if [ -n "$_dl_path" ] && fetch_url "https://developer.android.com$_dl_path" "$TMP_DIR/dl.html"; then
      "$BB" awk '
        /<tr id="[^"]+">/ {
          id=$0; sub(/.*<tr id="/, "", id); sub(/">.*/, "", id)
          if (getline > 0 && /<td>/) {
            m=$0; sub(/.*<td>/, "", m); sub(/<\/td>.*/, "", m)
            if (id ~ /^[a-z0-9_]+$/ && index(m, "Pixel") > 0) print id "|" m
          }
        }
      ' "$TMP_DIR/dl.html" > "$DEV_PAIRS"
    fi
  fi
fi

# Curated fallback list of recent Pixel devices if developer.android.com HTML layout changes
if [ ! -s "$DEV_PAIRS" ]; then
  cat > "$DEV_PAIRS" << 'EOF'
mustang|Pixel 10 Pro XL
blazer|Pixel 10 Pro
frankel|Pixel 10
komodo|Pixel 9 Pro XL
caiman|Pixel 9 Pro
tokay|Pixel 9
tegu|Pixel 9a
husky|Pixel 8 Pro
shiba|Pixel 8
EOF
fi

# ---- Step 2: Fetch Google Android Flash Tool API key ----
if ! fetch_url "https://flash.android.com/" "$TMP_DIR/flash.html"; then
  log "ERROR: Failed to reach flash.android.com (will retry when network/proxy is ready)"
  pif_net_fail
fi

API_KEY=$("$BB" grep -o '<body data-client-config=.*' "$TMP_DIR/flash.html" | "$BB" cut -d';' -f2 | "$BB" cut -d'&' -f1 || true)
if [ -z "$API_KEY" ]; then
  log "ERROR: Failed to extract Android Flash Tool API key"
  pif_net_fail
fi

# ---- Step 3: Pick a device and fetch latest active Canary build ----
# Prefer a fresh (non-EOL) Canary build; skip devices whose latest Canary is stale/older than YAAP built-in.
_dev_count=$("$BB" wc -l < "$DEV_PAIRS")
_rand_hex=$("$BB" hexdump -n 2 -e '1/2 "%u"' /dev/urandom 2>/dev/null || echo 1)
_start=$(( (_rand_hex % _dev_count) + 1 ))

DEVICE="" ; MODEL="" ; PRODUCT="" ; ID="" ; INCREMENTAL="" ; FI_URL="" ; CANARY_YM=""
_best_score=0
_min_fresh_ep=$((NOW_EPOCH - 42 * 86400))
_bi_ym_int=0
if [ "$PIF_BACKEND_TYPE" = "yaap" ] && [ -n "$BUILTIN_SPL" ]; then
  _bi_ym_int=$(ymd_to_int "$BUILTIN_SPL")
fi

_idx=0
while [ "$_idx" -lt "$_dev_count" ] && [ "$_idx" -lt 8 ]; do
  _line_no=$(( ((_start - 1 + _idx) % _dev_count) + 1 ))
  _pair=$("$BB" sed -n "${_line_no}p" "$DEV_PAIRS")
  _idx=$((_idx + 1))
  _d="" ; _m=""
  IFS='|' read -r _d _m << EOF
$_pair
EOF
  [ -n "$_d" ] || continue
  _p="${_d}_beta"

  if ! fetch_url_referer "https://content-flashstation-pa.googleapis.com/v1/builds?product=${_p}&key=${API_KEY}" "$TMP_DIR/station.json" "https://flash.android.com"; then
    continue
  fi

  # Extract the LAST "canary": true build block (freshest)
  "$BB" tac "$TMP_DIR/station.json" | "$BB" grep -m1 -A15 '"canary": true' > "$TMP_DIR/canary.json" || true

  _id=$("$BB" sed -n 's/.*"releaseCandidateName"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$TMP_DIR/canary.json" | "$BB" tail -n 1)
  _inc=$("$BB" sed -n 's/.*"buildId"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$TMP_DIR/canary.json" | "$BB" tail -n 1)
  _fi=$("$BB" sed -n 's/.*"factoryImageDownloadUrl"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$TMP_DIR/canary.json" | "$BB" tail -n 1)
  _cym=$("$BB" sed -n 's/.*"id"[[:space:]]*:[[:space:]]*"canary-\([0-9][0-9][0-9][0-9]\)\([0-9][0-9]\).*".*/\1-\2/p' "$TMP_DIR/canary.json" | "$BB" tail -n 1)

  if [ -n "$_id" ] && [ -n "$_inc" ]; then
    _cand_ymd=$(extract_id_ymd "$_id")
    _cand_score=0
    if [ -n "$_cym" ]; then
      _cand_score=$(ymd_to_int "${_cym}-05")
    elif [ -n "$_cand_ymd" ]; then
      _cand_score=$(ymd_to_int "$_cand_ymd")
    fi

    if [ "$_cand_score" -ge "$_best_score" ] || [ -z "$ID" ]; then
      _best_score="$_cand_score"
      DEVICE="$_d"
      MODEL="$_m"
      PRODUCT="$_p"
      ID="$_id"
      INCREMENTAL="$_inc"
      FI_URL="$_fi"
      CANARY_YM="$_cym"
    fi

    # Check if this device's Canary build is genuinely fresh (not an EOL Pixel)
    _is_fresh=1
    if [ -n "$_cym" ]; then
      _cand_ep=$(ymd_to_epoch "${_cym}-05")
      [ "$_cand_ep" -gt 0 ] && [ "$_cand_ep" -lt "$_min_fresh_ep" ] && _is_fresh=0
    elif [ -n "$_cand_ymd" ]; then
      _cand_ep=$(ymd_to_epoch "$_cand_ymd")
      [ "$_cand_ep" -gt 0 ] && [ "$_cand_ep" -lt "$_min_fresh_ep" ] && _is_fresh=0
    fi
    if [ "$PIF_BACKEND_TYPE" = "yaap" ] && [ "$_bi_ym_int" -gt 0 ] && [ "$_cand_score" -le "$_bi_ym_int" ]; then
      _is_fresh=0
    fi

    if [ "$_is_fresh" = "1" ]; then
      break
    fi
    log "Skipping stale/EOL Canary device $_m ($_d: $_id, track=${_cym:-unknown}); trying next device..."
  fi
done

if [ -z "$ID" ] || [ -z "$INCREMENTAL" ]; then
  log "ERROR: Could not extract latest Pixel Canary build from Google Flash Station"
  pif_net_fail
fi

# ---- Step 4: Determine release date & estimated expiry (+42 days) ----
CANARY_REL_DATE=$("$BB" date -u +%Y-%m-%d)
if [ -n "$FI_URL" ]; then
  "$BB" wget -S --spider -T 10 --no-check-certificate "$FI_URL" > "$TMP_DIR/headers.txt" 2>&1 || true
  _lm=$("$BB" grep -i 'Last-Modified:' "$TMP_DIR/headers.txt" | "$BB" head -n 1 | "$BB" sed 's/.*[Ll]ast-[Mm]odified:[[:space:]]*//; s/\r//g' || true)
  if [ -n "$_lm" ]; then
    _parsed=$("$BB" date -D '%a, %d %b %Y %H:%M:%S %Z' -d "$_lm" '+%Y-%m-%d' 2>/dev/null || \
              "$BB" date -u -d "$_lm" '+%Y-%m-%d' 2>/dev/null || true)
    [ -n "$_parsed" ] && CANARY_REL_DATE="$_parsed"
  fi
fi

_rel_epoch=$(ymd_to_epoch "$CANARY_REL_DATE")
[ "$_rel_epoch" -gt 0 ] || _rel_epoch="$NOW_EPOCH"
_exp_epoch=$((_rel_epoch + 60 * 60 * 24 * 42))
CANARY_EXP_DATE=$(epoch_to_ymd "$_exp_epoch")

# ---- Step 5: Fetch official Pixel Security Patch level ----
SECURITY_PATCH=""
if [ -n "$CANARY_YM" ] && fetch_url "https://source.android.com/docs/security/bulletin/pixel" "$TMP_DIR/bulletin.html"; then
  SECURITY_PATCH=$("$BB" grep "<td>${CANARY_YM}" "$TMP_DIR/bulletin.html" | "$BB" head -n 1 | "$BB" sed 's/.*<td>//; s/<\/td>.*//' || true)
fi
if [ -z "$SECURITY_PATCH" ]; then
  if [ -n "$CANARY_YM" ]; then
    SECURITY_PATCH="${CANARY_YM}-05"
  else
    SECURITY_PATCH="$("$BB" date -u +%Y-%m)-05"
  fi
fi

# ---- Step 6: Map Pixel device -> first API level ----
DEVICE_INITIAL_SDK_INT=$(get_pixel_initial_sdk "$DEVICE")

FINGERPRINT="google/${PRODUCT}/${DEVICE}:CANARY/${ID}/${INCREMENTAL}:user/release-keys"
log "Fetched official Google Canary: $MODEL ($PRODUCT) | $ID | patch=$SECURITY_PATCH | sdk=$DEVICE_INITIAL_SDK_INT | exp=$CANARY_EXP_DATE"

# ---- Step 7A: YAAP Native Dynamic RRO Backend (with strict anti-downgrade & dedup gate) ----
if [ "$PIF_BACKEND_TYPE" = "yaap" ]; then
  _cmp_rc=0
  compare_with_builtin "$SECURITY_PATCH" "$ID" "$FINGERPRINT" || _cmp_rc=$?

  if [ "$_cmp_rc" = "2" ]; then
    disable_yaap_overlay 0
    save_pif_state_yaap_builtin
    log "Google Canary matches YAAP built-in ($BUILTIN_ID, SPL=$BUILTIN_SPL); keeping built-in without redundant overlay."
    pif_done
  elif [ "$_cmp_rc" != "0" ]; then
    disable_yaap_overlay 0
    save_pif_state_yaap_builtin
    log "Anti-downgrade: Google Canary SPL ($SECURITY_PATCH, ID=$ID) is not newer than YAAP built-in ($BUILTIN_SPL, ID=$BUILTIN_ID); keeping built-in."
    pif_done
  fi

  # Skip redundant re-fabricate + GMS kill if upstream Canary has not advanced past active overlay
  if [ "$FORCE" = "0" ] && [ "$CACHE_SDK_BAD" = "0" ] && [ "$OVERLAY_ACTIVE" = "1" ] && [ -n "$CACHE_ID" ]; then
    if ! is_pif_strictly_newer "$SECURITY_PATCH" "$ID" "${CACHE_SPL:-0000-00-00}" "$CACHE_ID"; then
      save_pif_state_yaap_overlay "$CACHE_DEV" "$CACHE_FP" "${CACHE_MOD:-Pixel}" "$CACHE_ID" "$CACHE_SPL" "${CACHE_SDK:-$DEVICE_INITIAL_SDK_INT}" "${CACHE_REL:-unknown}" "${CACHE_EXP:-$CANARY_EXP_DATE}"
      log "Upstream Google Canary ($ID, SPL=$SECURITY_PATCH) is not newer than active YAAP overlay ($CACHE_MOD / $CACHE_ID, SPL=$CACHE_SPL); skipping reapply."
      pif_done
    fi
  fi

  _yaap_sdk="$DEVICE_INITIAL_SDK_INT"
  if ! apply_yaap_overlay "$DEVICE" "$FINGERPRINT" "$MODEL" "$SECURITY_PATCH" "$_yaap_sdk"; then
    log "ERROR: Failed to apply YAAP dynamic RRO overlay"
    exit 1
  fi
  save_pif_state_yaap_overlay "$DEVICE" "$FINGERPRINT" "$MODEL" "$ID" "$SECURITY_PATCH" "$_yaap_sdk" "$CANARY_REL_DATE" "$CANARY_EXP_DATE"
  log "SUCCESS: Applied YAAP dynamic RRO overlay ($MODEL / $ID, SPL=$SECURITY_PATCH > built-in $BUILTIN_SPL, sdk=$_yaap_sdk, exp=$CANARY_EXP_DATE)"
  pif_done
fi

# ---- Step 7B: PlayIntegrityFork / PlayIntegrityFix module backend ----
# Skip redundant rewrite + GMS kill when upstream Canary has not advanced past current local PIF
if [ "$FORCE" = "0" ] && [ "$CUR_MOD_SDK_BAD" = "0" ] && [ -n "$CUR_MOD_ID" ]; then
  if ! is_pif_strictly_newer "$SECURITY_PATCH" "$ID" "${CUR_MOD_PATCH:-0000-00-00}" "$CUR_MOD_ID"; then
    save_pif_state_module "${CUR_MOD_MODEL:-Pixel}" "$CUR_MOD_ID" "${CUR_MOD_PATCH:-$SECURITY_PATCH}" "${CUR_MOD_REL:-$CANARY_REL_DATE}" "${CUR_MOD_EXP:-$CANARY_EXP_DATE}" "$PIF_FORMAT" "$PIF_TARGET" "${CUR_MOD_FP:-}"
    log "Upstream Google Canary ($ID, patch=$SECURITY_PATCH) is not newer than current local PIF (${CUR_MOD_MODEL:-Pixel} / $CUR_MOD_ID, patch=${CUR_MOD_PATCH:-unknown}); skipping rewrite."
    pif_done
  fi
fi
read_adv() {
  _ra_k="$1" _ra_def="$2" _ra_v=""
  if [ -f "$PIF_TARGET" ]; then
    if [ "$PIF_FORMAT" = "prop" ]; then
      _ra_v=$("$BB" sed -n "s/^${_ra_k}=\([01]\).*/\1/p" "$PIF_TARGET" | "$BB" head -n 1)
    else
      _ra_v=$("$BB" sed -n "s/.*\"${_ra_k}\"[[:space:]]*:[[:space:]]*\([01truefals]*\).*/\1/p" "$PIF_TARGET" | "$BB" head -n 1)
      case "$_ra_v" in true) _ra_v=1 ;; false) _ra_v=0 ;; 0|1) ;; *) _ra_v="" ;; esac
    fi
  fi
  echo "${_ra_v:-$_ra_def}"
}

spoofBuild=$(read_adv spoofBuild 1)
spoofProps=$(read_adv spoofProps 1)
spoofProvider=$(read_adv spoofProvider 0)
spoofSignature=$(read_adv spoofSignature 0)
spoofVendingFinger=$(read_adv spoofVendingFinger 0)
spoofVendingSdk=$(read_adv spoofVendingSdk 0)
verboseLogs=$(read_adv verboseLogs 0)

# ---- Step 8: Write target file atomically ----
[ -f "$PIF_TARGET" ] && cp -f "$PIF_TARGET" "${PIF_TARGET}.bak" 2>/dev/null || true

if [ "$PIF_FORMAT" = "prop" ]; then
  cat > "${PIF_TARGET}.tmp" << EOF
# Build Fields
MANUFACTURER=Google
MODEL=$MODEL
FINGERPRINT=$FINGERPRINT
BRAND=google
PRODUCT=$PRODUCT
DEVICE=$DEVICE
RELEASE=CANARY
ID=$ID
INCREMENTAL=$INCREMENTAL
TYPE=user
TAGS=release-keys
SECURITY_PATCH=$SECURITY_PATCH
DEVICE_INITIAL_SDK_INT=$DEVICE_INITIAL_SDK_INT

# System Properties
ro.build.fingerprint=$FINGERPRINT
ro.build.id=$ID
ro.product.device=$DEVICE
ro.product.name=$PRODUCT
ro.build.version.security_patch=$SECURITY_PATCH
ro.board.first_api_level=32
ro.product.first_api_level=$DEVICE_INITIAL_SDK_INT

# Advanced Settings
spoofBuild=$spoofBuild
spoofProps=$spoofProps
spoofProvider=$spoofProvider
spoofSignature=$spoofSignature
spoofVendingFinger=$spoofVendingFinger
spoofVendingSdk=$spoofVendingSdk
verboseLogs=$verboseLogs

# Canary Released: $CANARY_REL_DATE
# Estimated Expiry: $CANARY_EXP_DATE
EOF
else
  cat > "${PIF_TARGET}.tmp" << EOF
{
  "MANUFACTURER": "Google",
  "MODEL": "$MODEL",
  "FINGERPRINT": "$FINGERPRINT",
  "BRAND": "google",
  "PRODUCT": "$PRODUCT",
  "DEVICE": "$DEVICE",
  "RELEASE": "CANARY",
  "ID": "$ID",
  "INCREMENTAL": "$INCREMENTAL",
  "TYPE": "user",
  "TAGS": "release-keys",
  "SECURITY_PATCH": "$SECURITY_PATCH",
  "DEVICE_INITIAL_SDK_INT": "$DEVICE_INITIAL_SDK_INT",
  "spoofBuild": $spoofBuild,
  "spoofProps": $spoofProps,
  "spoofProvider": $spoofProvider,
  "spoofSignature": $spoofSignature,
  "spoofVendingFinger": $spoofVendingFinger,
  "spoofVendingSdk": $spoofVendingSdk,
  "verboseLogs": $verboseLogs
}
EOF
fi

chmod 644 "${PIF_TARGET}.tmp"
mv -f "${PIF_TARGET}.tmp" "$PIF_TARGET"
save_pif_state_module "$MODEL" "$ID" "$SECURITY_PATCH" "$CANARY_REL_DATE" "$CANARY_EXP_DATE" "$PIF_FORMAT" "$PIF_TARGET" "$FINGERPRINT"

restart_gms_vending
log "SUCCESS: Updated $PIF_TARGET ($MODEL / $ID, exp $CANARY_EXP_DATE, preserved spoofProvider=$spoofProvider spoofVendingFinger=$spoofVendingFinger)"
pif_done
