#!/system/bin/sh
# KeyboxSync - Standalone Official Google Pixel Canary PIF Fingerprint Syncer (v1.3.0)
# Fetches directly from Google's official developer/flash servers (no 3rd-party relay)
# Supports both PlayIntegrityFork (custom.pif.prop) and PlayIntegrityFix/Inject (pif.json)
# License: GPL-3.0

set -eu

MODDIR=${0%/*}
STATE_DIR="/data/adb/keybox_sync"
CONFIG_FILE="$STATE_DIR/config.env"
PIF_STATE_FILE="$STATE_DIR/pif_state.env"
TMP_DIR="$STATE_DIR/pif_tmp.$$"

AUTO_SYNC_PIF=1
PIF_EXPIRY_MARGIN_DAYS=3
MODE="manual"
FORCE=0

for arg in "$@"; do
  case "$arg" in
    --boot) MODE="boot" ;;
    --daemon) MODE="daemon" ;;
    --action) MODE="action" ;;
    --force) FORCE=1 ;;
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
trap 'rm -rf "$TMP_DIR"' EXIT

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
    esac
  done < "$CONFIG_FILE"
fi

if [ "$FORCE" = "0" ] && [ "$AUTO_SYNC_PIF" != "1" ]; then
  exit 0
fi

# ---- Detect installed PIF module & target file format ----
PIF_MOD="/data/adb/modules/playintegrityfix"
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
elif [ -f "/data/adb/pif.json" ]; then
  PIF_TARGET="/data/adb/pif.json"
  PIF_FORMAT="json"
fi

if [ -z "$PIF_TARGET" ]; then
  if [ "$FORCE" = "1" ]; then
    log "WARN: No active PlayIntegrityFork / PlayIntegrityFix module detected"
    exit 1
  fi
  exit 0
fi

# ---- Helpers ----
fetch_url() {
  _u="$1" _o="$2"
  rm -f "$_o"
  "$BB" wget -q -T 20 --no-check-certificate -O "$_o" "$_u" 2>/dev/null && [ -s "$_o" ]
}

fetch_url_referer() {
  _u="$1" _o="$2" _ref="$3"
  rm -f "$_o"
  "$BB" wget -q -T 20 --no-check-certificate --header "Referer: $_ref" -O "$_o" "$_u" 2>/dev/null && [ -s "$_o" ]
}

date_to_ymd() {
  _hrs="$1"
  _now=$("$BB" date -u +%s)
  _t=$((_now + _hrs * 3600))
  "$BB" date -u -d "@$_t" +%Y-%m-%d 2>/dev/null || \
    "$BB" date -u -D %s -d "$_t" +%Y-%m-%d 2>/dev/null || \
    "$BB" date -u +%Y-%m-%d
}

save_pif_state() {
  cat > "$PIF_STATE_FILE" << EOF
PIF_MODEL=$1
PIF_ID=$2
PIF_PATCH=$3
PIF_RELEASED=$4
PIF_EXPIRY=$5
PIF_FORMAT=$6
PIF_TARGET=$7
PIF_SYNCED=$("$BB" date '+%m-%d %H:%M')
EOF
  chmod 600 "$PIF_STATE_FILE"
}

# ---- Check current fingerprint expiry (skip if fresh & not forced) ----
MARGIN_YMD=$(date_to_ymd $((PIF_EXPIRY_MARGIN_DAYS * 24)))

if [ "$FORCE" = "0" ] && [ -s "$PIF_TARGET" ]; then
  _cur_exp=""
  _cur_model=""
  _cur_id=""
  _cur_patch=""
  _cur_rel=""

  if [ "$PIF_FORMAT" = "prop" ]; then
    _cur_exp=$("$BB" sed -n 's/^#[[:space:]]*Estimated Expiry:[[:space:]]*\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\).*/\1/p' "$PIF_TARGET" | "$BB" head -n 1)
    _cur_rel=$("$BB" sed -n 's/^#[[:space:]]*Canary Released:[[:space:]]*\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\).*/\1/p' "$PIF_TARGET" | "$BB" head -n 1)
    _cur_model=$("$BB" sed -n 's/^MODEL=//p' "$PIF_TARGET" | "$BB" head -n 1)
    _cur_id=$("$BB" sed -n 's/^ID=//p' "$PIF_TARGET" | "$BB" head -n 1)
    _cur_patch=$("$BB" sed -n 's/^SECURITY_PATCH=//p' "$PIF_TARGET" | "$BB" head -n 1)
  else
    _cur_model=$("$BB" sed -n 's/.*"MODEL"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PIF_TARGET" | "$BB" head -n 1)
    _cur_id=$("$BB" sed -n 's/.*"ID"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PIF_TARGET" | "$BB" head -n 1)
    _cur_patch=$("$BB" sed -n 's/.*"SECURITY_PATCH"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PIF_TARGET" | "$BB" head -n 1)
    if [ -f "$PIF_STATE_FILE" ]; then
      _cur_exp=$("$BB" sed -n 's/^PIF_EXPIRY=//p' "$PIF_STATE_FILE" | "$BB" head -n 1)
      _cur_rel=$("$BB" sed -n 's/^PIF_RELEASED=//p' "$PIF_STATE_FILE" | "$BB" head -n 1)
    fi
  fi

  if [ -n "$_cur_exp" ] && [ "$_cur_exp" \> "$MARGIN_YMD" ]; then
    save_pif_state "${_cur_model:-Pixel}" "${_cur_id:-unknown}" "${_cur_patch:-unknown}" "${_cur_rel:-unknown}" "$_cur_exp" "$PIF_FORMAT" "$PIF_TARGET"
    log "Current PIF fingerprint still fresh (${_cur_model:-Pixel} ${_cur_id:-}, exp $_cur_exp > margin $MARGIN_YMD); skipping."
    exit 0
  fi
  log "PIF fingerprint needs refresh (exp=${_cur_exp:-unknown}, margin=$MARGIN_YMD)"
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
  log "ERROR: Failed to reach flash.android.com"
  exit 1
fi

API_KEY=$("$BB" grep -o '<body data-client-config=.*' "$TMP_DIR/flash.html" | "$BB" cut -d';' -f2 | "$BB" cut -d'&' -f1 || true)
if [ -z "$API_KEY" ]; then
  log "ERROR: Failed to extract Android Flash Tool API key"
  exit 1
fi

# ---- Step 3: Pick a device and fetch latest active Canary build ----
_dev_count=$("$BB" wc -l < "$DEV_PAIRS")
_rand_hex=$("$BB" hexdump -n 2 -e '1/2 "%u"' /dev/urandom 2>/dev/null || echo 1)
_start=$(( (_rand_hex % _dev_count) + 1 ))

DEVICE="" ; MODEL="" ; PRODUCT="" ; ID="" ; INCREMENTAL="" ; FI_URL="" ; CANARY_YM="" ; REL_TRACK=""
_idx=0
while [ "$_idx" -lt "$_dev_count" ] && [ "$_idx" -lt 6 ]; do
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
    DEVICE="$_d"
    MODEL="$_m"
    PRODUCT="$_p"
    ID="$_id"
    INCREMENTAL="$_inc"
    FI_URL="$_fi"
    CANARY_YM="$_cym"
    break
  fi
done

if [ -z "$ID" ] || [ -z "$INCREMENTAL" ]; then
  log "ERROR: Could not extract latest Pixel Canary build from Google Flash Station"
  exit 1
fi

# ---- Step 4: Determine release date & estimated expiry (+42 days) ----
CANARY_REL_DATE=$("$BB" date -u +%Y-%m-%d)
if [ -n "$FI_URL" ]; then
  "$BB" wget -S --spider -T 10 --no-check-certificate "$FI_URL" > "$TMP_DIR/headers.txt" 2>&1 || true
  _lm=$("$BB" grep -i 'Last-Modified:' "$TMP_DIR/headers.txt" | "$BB" head -n 1 | "$BB" sed 's/.*[Ll]ast-[Mm]odified:[[:space:]]*//; s/\r//g' || true)
  if [ -n "$_lm" ]; then
    _parsed=$("$BB" date -D '%a, %d %b %Y %H:%M:%S %Z' -d "$_lm" '+%Y-%m-%d' 2>/dev/null || true)
    [ -n "$_parsed" ] && CANARY_REL_DATE="$_parsed"
  fi
fi

_rel_epoch=$("$BB" date -u -D '%Y-%m-%d' -d "$CANARY_REL_DATE" '+%s' 2>/dev/null || "$BB" date -u +%s)
_exp_epoch=$((_rel_epoch + 60 * 60 * 24 * 42))
CANARY_EXP_DATE=$("$BB" date -u -d "@$_exp_epoch" '+%Y-%m-%d' 2>/dev/null || \
  "$BB" date -u -D %s -d "$_exp_epoch" '+%Y-%m-%d' 2>/dev/null || \
  date_to_ymd $((42 * 24)))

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
case "$DEVICE" in
  bluejay) DEVICE_INITIAL_SDK_INT=32 ;;
  panther|cheetah|lynx|tangorpro|felix) DEVICE_INITIAL_SDK_INT=33 ;;
  shiba|husky|akita) DEVICE_INITIAL_SDK_INT=34 ;;
  tokay|caiman|komodo|comet|tegu) DEVICE_INITIAL_SDK_INT=35 ;;
  frankel|blazer|mustang|rango|stallion) DEVICE_INITIAL_SDK_INT=36 ;;
  *) DEVICE_INITIAL_SDK_INT=37 ;;
esac

FINGERPRINT="google/${PRODUCT}/${DEVICE}:CANARY/${ID}/${INCREMENTAL}:user/release-keys"
log "Fetched official Google Canary: $MODEL ($PRODUCT) | $ID | patch=$SECURITY_PATCH | exp=$CANARY_EXP_DATE"

# ---- Step 7: Preserve existing advanced spoof settings ----
read_adv() {
  _k="$1" _def="$2" _v=""
  if [ -f "$PIF_TARGET" ]; then
    if [ "$PIF_FORMAT" = "prop" ]; then
      _v=$("$BB" sed -n "s/^${_k}=\([01]\).*/\1/p" "$PIF_TARGET" | "$BB" head -n 1)
    else
      _v=$("$BB" sed -n "s/.*\"${_k}\"[[:space:]]*:[[:space:]]*\([01truefals]*\).*/\1/p" "$PIF_TARGET" | "$BB" head -n 1)
      case "$_v" in true) _v=1 ;; false) _v=0 ;; 0|1) ;; *) _v="" ;; esac
    fi
  fi
  echo "${_v:-$_def}"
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

chmod 600 "${PIF_TARGET}.tmp"
mv -f "${PIF_TARGET}.tmp" "$PIF_TARGET"
save_pif_state "$MODEL" "$ID" "$SECURITY_PATCH" "$CANARY_REL_DATE" "$CANARY_EXP_DATE" "$PIF_FORMAT" "$PIF_TARGET"

# Restart GMS unstable & Play Store cleanly so new fingerprint takes effect immediately
for _proc in com.google.android.gms.unstable com.android.vending; do
  _pids=$(pidof "$_proc" 2>/dev/null || true)
  [ -n "$_pids" ] && kill -9 $_pids 2>/dev/null || true
done

log "SUCCESS: Updated $PIF_TARGET ($MODEL / $ID, exp $CANARY_EXP_DATE, preserved spoofProvider=$spoofProvider spoofVendingFinger=$spoofVendingFinger)"
exit 0
