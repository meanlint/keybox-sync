#!/system/bin/sh
# KeyboxSync - Minimal automatic Keybox synchronization engine (v1.3.0)
# License: GPL-3.0
# Upstream catalog & schema reference: https://github.com/dpejoh/specter

set -eu

MODDIR=${0%/*}
STATE_DIR="/data/adb/keybox_sync"
CONFIG_FILE="$STATE_DIR/config.env"
UPSTREAM_CACHE="$STATE_DIR/upstream.env"
STATE_FILE="$STATE_DIR/state.env"
LOG_FILE="$STATE_DIR/sync.log"
LOCK_DIR="$STATE_DIR/sync.lock"
TMP_DIR="$STATE_DIR/tmp.$$"

# ---- Defaults ----
TARGET_ENGINE="auto"
ROTATE_MODE="newest"
CRL_CHECK_INTERVAL=1800
CATALOG_CHECK_INTERVAL=21600
EXPIRY_MARGIN_HOURS=24
UPSTREAM_SYNC_INTERVAL=86400
AUTO_SYNC_UPSTREAM=1
PREFERRED_SOURCE="auto"
CUSTOM_KEYBOX_URL=""
FORCE_ON_ACTION=1
AUTO_SYNC_PIF=1
PIF_EXPIRY_MARGIN_DAYS=3

# Built-in defaults (auto-refreshed from dpejoh/specter constants.sh when enabled)
SPECTER_CONSTANTS_URL="https://raw.githubusercontent.com/dpejoh/specter/main/src/lib/constants.sh"
CATALOG_URL="https://rawbin.dpejoh.com/catalog"
CATALOG_URL_FALLBACK="https://rawbin.dpejoh.workers.dev/catalog"
KEYBOX_URL="https://rawbin.dpejoh.com/key"
KEYBOX_URL_FALLBACK="https://rawbin.dpejoh.workers.dev/key"
GOOGLE_CRL_URL="https://android.googleapis.com/attestation/status?encrypted=0"
STD_ALPHABET="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
SHUFFLED_ALPHABET="1dgWnocayqxU3r6vA5lCIPYfHmkV08b4tz+KMsp2NQ9LRXihODwSj7BEFJ/ZuGTe"

MODE="manual"
FORCE=0
CRL_ONLY=0
SYNC_UPSTREAM_NOW=0
SET_MODE_VAL=""
PIF_ONLY=0
PIF_FORCE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --boot) MODE="boot" ;;
    --daemon) MODE="daemon" ;;
    --action) MODE="action" ;;
    --force) FORCE=1 ;;
    --crl-only) CRL_ONLY=1 ;;
    --sync-upstream) SYNC_UPSTREAM_NOW=1 ;;
    --pif-only) PIF_ONLY=1 ;;
    --pif-force) PIF_ONLY=1; PIF_FORCE=1 ;;
    --set-mode)
      shift
      SET_MODE_VAL="${1:-}" ;;
  esac
  shift
done

# ---- Locate BusyBox ----
BB=""
for cand in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
  if [ -x "$cand" ]; then
    BB="$cand"
    break
  fi
done
if [ -z "$BB" ]; then
  BB=$(command -v busybox 2>/dev/null || true)
fi
if [ -z "$BB" ]; then
  echo "[KeyboxSync] ERROR: busybox not found" >&2
  exit 1
fi

log() {
  _ts=$("$BB" date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "unknown")
  echo "[$_ts] [$MODE] $*"
}

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"

# Rotate log if > 200KB
if [ -f "$LOG_FILE" ]; then
  _logsz=$("$BB" wc -c < "$LOG_FILE" 2>/dev/null || echo 0)
  if [ "$_logsz" -gt 204800 ]; then
    "$BB" tail -n 200 "$LOG_FILE" > "$LOG_FILE.tmp" && mv -f "$LOG_FILE.tmp" "$LOG_FILE"
  fi
fi

# Atomic mkdir lock (avoid overlapping runs)
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  if [ -n "$("$BB" find "$LOCK_DIR" -maxdepth 0 -mmin +5 2>/dev/null || true)" ]; then
    rmdir "$LOCK_DIR" 2>/dev/null || true
    mkdir "$LOCK_DIR" 2>/dev/null || { log "Another sync is running, skipping."; exit 0; }
  else
    log "Another sync is running, skipping."
    exit 0
  fi
fi

mkdir -p "$TMP_DIR"
chmod 700 "$TMP_DIR"
trap 'rm -rf "$TMP_DIR"; rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT

# ---- Load user config safely (whitelisted keys only) ----
load_config() {
  [ -f "$CONFIG_FILE" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ""|\#*) continue ;;
    esac
    key="${line%%=*}"
    val="${line#*=}"
    val=$(printf '%s' "$val" | "$BB" sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/^"\(.*\)"$/\1/; s/^'\''\(.*\)'\''$/\1/')
    case "$key" in
      TARGET_ENGINE)
        case "$val" in auto|teesim|tricky_store|both) TARGET_ENGINE="$val" ;; esac ;;
      ROTATE_MODE)
        case "$val" in newest|always|healthy) ROTATE_MODE="$val" ;; esac ;;
      CRL_CHECK_INTERVAL)
        case "$val" in *[!0-9]*|"") ;; *) [ "$val" -ge 300 ] && CRL_CHECK_INTERVAL="$val" ;; esac ;;
      CATALOG_CHECK_INTERVAL|CHECK_INTERVAL)
        case "$val" in *[!0-9]*|"") ;; *) [ "$val" -ge 1800 ] && CATALOG_CHECK_INTERVAL="$val" ;; esac ;;
      EXPIRY_MARGIN_HOURS)
        case "$val" in *[!0-9]*|"") ;; *) EXPIRY_MARGIN_HOURS="$val" ;; esac ;;
      UPSTREAM_SYNC_INTERVAL)
        case "$val" in *[!0-9]*|"") ;; *) [ "$val" -ge 3600 ] && UPSTREAM_SYNC_INTERVAL="$val" ;; esac ;;
      AUTO_SYNC_UPSTREAM)
        case "$val" in 0|1) AUTO_SYNC_UPSTREAM="$val" ;; esac ;;
      PREFERRED_SOURCE)
        case "$val" in ""|*[!A-Za-z0-9_.-]*) ;; *) PREFERRED_SOURCE="$val" ;; esac ;;
      CUSTOM_KEYBOX_URL)
        case "$val" in ""|https://*) CUSTOM_KEYBOX_URL="$val" ;; esac ;;
      FORCE_ON_ACTION)
        case "$val" in 0|1) FORCE_ON_ACTION="$val" ;; esac ;;
      AUTO_SYNC_PIF)
        case "$val" in 0|1) AUTO_SYNC_PIF="$val" ;; esac ;;
      PIF_EXPIRY_MARGIN_DAYS)
        case "$val" in *[!0-9]*|"") ;; *) PIF_EXPIRY_MARGIN_DAYS="$val" ;; esac ;;
    esac
  done < "$CONFIG_FILE"
}

load_upstream_cache() {
  [ -f "$UPSTREAM_CACHE" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    key="${line%%=*}"
    val="${line#*=}"
    case "$key" in
      CATALOG_URL|CATALOG_URL_FALLBACK|KEYBOX_URL|KEYBOX_URL_FALLBACK)
        printf '%s' "$val" | "$BB" grep -Eq '^https://[A-Za-z0-9._/-]+$' && eval "$key=\"\$val\"" ;;
      STD_ALPHABET|SHUFFLED_ALPHABET)
        printf '%s' "$val" | "$BB" grep -Eq '^[A-Za-z0-9+/]{64}$' && eval "$key=\"\$val\"" ;;
    esac
  done < "$UPSTREAM_CACHE"
}

# Read cached label for a given serial from state.env
read_cached_label() {
  _want_ser="$1"
  [ -f "$STATE_FILE" ] || { echo "local"; return 0; }
  _cs="" ; _cv="" ; _cser=""
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      LAST_SOURCE=*) _cs="${line#*=}" ;;
      LAST_VERSION=*) _cv="${line#*=}" ;;
      LAST_SERIAL=*) _cser="${line#*=}" ;;
    esac
  done < "$STATE_FILE"
  if [ -n "$_cs" ] && [ "$_cser" = "$_want_ser" ]; then
    echo "$_cs #$_cv"
  else
    echo "local"
  fi
}

# ---- HTTP download helper (uses busybox TLS wget, zero external deps) ----
fetch_url() {
  _url="$1"
  _out="$2"
  rm -f "$_out"
  "$BB" wget -q -T 25 -O "$_out" "$_url" 2>/dev/null && [ -s "$_out" ]
}

# ---- Safe upstream sync from dpejoh/specter constants.sh ----
sync_upstream_defs() {
  [ "$AUTO_SYNC_UPSTREAM" = "1" ] || return 0
  _need=0
  if [ "$SYNC_UPSTREAM_NOW" = "1" ] || [ ! -f "$UPSTREAM_CACHE" ]; then
    _need=1
  else
    _now=$("$BB" date -u +%s)
    _mtime=$("$BB" stat -c %Y "$UPSTREAM_CACHE" 2>/dev/null || echo 0)
    [ $((_now - _mtime)) -ge "$UPSTREAM_SYNC_INTERVAL" ] && _need=1
  fi
  [ "$_need" = "1" ] || return 0

  _raw="$TMP_DIR/constants.sh"
  if ! fetch_url "$SPECTER_CONSTANTS_URL" "$_raw"; then
    log "WARN: Could not refresh upstream constants from GitHub; using cached/default URLs"
    return 0
  fi

  _extract_var() {
    "$BB" sed -n "s/^$1=\"\([^\"]*\)\".*/\1/p" "$_raw" | "$BB" head -n 1
  }

  _cu=$(_extract_var CATALOG_URL)
  _cuf=$(_extract_var CATALOG_URL_FALLBACK)
  _ku=$(_extract_var KEYBOX_URL)
  _kuf=$(_extract_var KEYBOX_URL_FALLBACK)
  _sa=$(_extract_var STD_ALPHABET)
  _sha=$(_extract_var SHUFFLED_ALPHABET)

  _tmp_cache="$TMP_DIR/upstream.env"
  : > "$_tmp_cache"
  _ok=0
  for pair in "CATALOG_URL:$_cu" "CATALOG_URL_FALLBACK:$_cuf" "KEYBOX_URL:$_ku" "KEYBOX_URL_FALLBACK:$_kuf"; do
    _k="${pair%%:*}"
    _v="${pair#*:}"
    if printf '%s' "$_v" | "$BB" grep -Eq '^https://[A-Za-z0-9._/-]+$'; then
      printf '%s=%s\n' "$_k" "$_v" >> "$_tmp_cache"
      _ok=$((_ok + 1))
    fi
  done
  if printf '%s' "$_sa" | "$BB" grep -Eq '^[A-Za-z0-9+/]{64}$' && \
     printf '%s' "$_sha" | "$BB" grep -Eq '^[A-Za-z0-9+/]{64}$'; then
    printf 'STD_ALPHABET=%s\n' "$_sa" >> "$_tmp_cache"
    printf 'SHUFFLED_ALPHABET=%s\n' "$_sha" >> "$_tmp_cache"
    _ok=$((_ok + 2))
  fi

  if [ "$_ok" -ge 4 ]; then
    mv -f "$_tmp_cache" "$UPSTREAM_CACHE"
    chmod 600 "$UPSTREAM_CACHE"
    load_upstream_cache
    log "Synced upstream source definitions from dpejoh/specter"
  else
    log "WARN: Upstream constants.sh parse incomplete ($_ok fields); keeping defaults"
  fi
}

# ---- Resolve active keystore target path(s) ----
resolve_targets() {
  _targets=""
  case "$TARGET_ENGINE" in
    teesim)
      _targets="/data/adb/teesim/keybox.xml" ;;
    tricky_store)
      _targets="/data/adb/tricky_store/keybox.xml" ;;
    both)
      [ -d /data/adb/teesim ] && _targets="$_targets /data/adb/teesim/keybox.xml"
      [ -d /data/adb/tricky_store ] && _targets="$_targets /data/adb/tricky_store/keybox.xml" ;;
    auto)
      if [ -d /data/adb/modules/teesim ] && [ ! -f /data/adb/modules/teesim/disable ]; then
        _targets="/data/adb/teesim/keybox.xml"
      elif [ -d /data/adb/modules/tricky_store ] && [ ! -f /data/adb/modules/tricky_store/disable ]; then
        _targets="/data/adb/tricky_store/keybox.xml"
      elif [ -d /data/adb/teesim ]; then
        _targets="/data/adb/teesim/keybox.xml"
      elif [ -d /data/adb/tricky_store ]; then
        _targets="/data/adb/tricky_store/keybox.xml"
      fi ;;
  esac
  printf '%s' "$_targets" | "$BB" sed 's/^[[:space:]]*//'
}

# ---- Update module.prop description ----
update_desc() {
  _msg="$1"
  _prop="$MODDIR/module.prop"
  [ -f "$_prop" ] || return 0
  "$BB" awk -v desc="$_msg" '
    /^description=/ { print "description=" desc; next }
    { print }
  ' "$_prop" > "$TMP_DIR/module.prop" && mv -f "$TMP_DIR/module.prop" "$_prop" && chmod 644 "$_prop"
}

# ---- Compute UTC YYYYMMDDHHMMSS timestamp with offset in hours ----
utc_ts_plus_hours() {
  _hrs="$1"
  _now=$("$BB" date -u +%s)
  _target=$((_now + _hrs * 3600))
  "$BB" date -u -d "@$_target" +%Y%m%d%H%M%S 2>/dev/null || \
    "$BB" date -u -D %s -d "$_target" +%Y%m%d%H%M%S 2>/dev/null || \
    "$BB" date -u +%Y%m%d%H%M%S
}

# ---- Inspect first leaf X.509 certificate in keybox.xml ----
# Prints: "<serial_hex>|<not_before_utc>|<not_after_utc>"
inspect_leaf_cert() {
  _kb="$1"
  [ -f "$_kb" ] || return 1
  _pem="$TMP_DIR/leaf.b64"
  _der="$TMP_DIR/leaf.der"

  "$BB" sed 's/-----BEGIN CERTIFICATE-----/\n-----BEGIN CERTIFICATE-----\n/g; s/-----END CERTIFICATE-----/\n-----END CERTIFICATE-----\n/g' "$_kb" \
  | "$BB" awk '
    /-----BEGIN CERTIFICATE-----/ { inside=1; next }
    /-----END CERTIFICATE-----/ { if (inside) exit }
    inside { gsub(/[[:space:]]/, ""); print }
  ' > "$_pem"

  [ -s "$_pem" ] || return 1
  "$BB" base64 -d < "$_pem" > "$_der" 2>/dev/null || return 1

  "$BB" od -An -v -tx1 "$_der" | "$BB" tr -d ' \n' | "$BB" awk '
    function byte(p) { return index("0123456789abcdef", substr(hex,p,1))-1 }
    function number(p) { return byte(p)*16+byte(p+1) }
    function tlv(p, limit,  len,n,i) {
      if (p+3>limit || byte(p)<0 || byte(p+1)<0) return 0
      tag=substr(hex,p,2); len=number(p+2); p+=4
      if (len>=128) {
        n=len-128; if (n<1 || n>4 || p+n*2-1>limit) return 0
        len=0; for (i=0;i<n;i++) len=len*256+number(p+i*2); p+=n*2
      }
      start=p; end=p+len*2-1; nextpos=end+1
      return end<=limit
    }
    function xtime(p,e,  s,i,c,y) {
      s=""; for (i=p;i<=e;i+=2) { c=number(i); if(c<0 || c>127) return ""; s=s sprintf("%c",c) }
      if (tag=="17" && s ~ /^[0-9]{12}Z$/) {
        y=substr(s,1,2)+0; return (y>=50 ? "19" : "20") substr(s,1,12)
      }
      if (tag=="18" && s ~ /^[0-9]{14}Z$/) return substr(s,1,14)
      return ""
    }
    {
      hex=tolower($0); limit=length(hex)
      if (!tlv(1,limit) || tag!="30") exit 1
      if (!tlv(start,end) || tag!="30") exit 1
      tbsend=end; p=start
      if (!tlv(p,tbsend)) exit 1
      if (tag=="a0") { p=nextpos; if (!tlv(p,tbsend)) exit 1 }
      if (tag!="02") exit 1
      serial=substr(hex, start, end-start+1)
      sub(/^0+/, "", serial); if (serial=="") serial="0"
      p=nextpos; if (!tlv(p,tbsend) || tag!="30") exit 1
      p=nextpos; if (!tlv(p,tbsend) || tag!="30") exit 1
      p=nextpos; if (!tlv(p,tbsend) || tag!="30") exit 1
      vend=end; p=start
      if (!tlv(p,vend)) exit 1; before=xtime(start,end); p=nextpos
      if (!tlv(p,vend)) exit 1; after=xtime(start,end)
      if (before=="" || after=="") exit 1
      print serial "|" before "|" after
    }
  '
}

# ---- Validate basic XML structure ----
validate_keybox_xml() {
  _kb="$1"
  [ -s "$_kb" ] || return 1
  "$BB" grep -qF -- '<AndroidAttestation>' "$_kb" || return 1
  "$BB" grep -qE '<Key algorithm="(ecdsa|rsa)">' "$_kb" || return 1
  "$BB" grep -qF -- '-----BEGIN CERTIFICATE-----' "$_kb" || return 1
  return 0
}

# ---- Check Google revocation status file ----
CRL_FILE="$TMP_DIR/google_crl.json"
fetch_google_crl() {
  [ -s "$CRL_FILE" ] && return 0
  fetch_url "$GOOGLE_CRL_URL" "$CRL_FILE" || return 1
}

is_serial_revoked() {
  _ser=$(printf '%s' "$1" | "$BB" tr 'A-Z' 'a-z' | "$BB" sed 's/^0*//')
  [ -n "$_ser" ] || return 1
  [ -s "$CRL_FILE" ] || return 1
  "$BB" grep -qi "\"0*$_ser\"[[:space:]]*:" "$CRL_FILE"
}

# ---- Decode downloaded blob (Specter substitution OR plain XML OR standard base64) ----
decode_blob() {
  _in="$1"
  _out="$2"
  rm -f "$_out"
  if "$BB" grep -qF -- '<AndroidAttestation>' "$_in" 2>/dev/null; then
    cp -f "$_in" "$_out"
    return 0
  fi
  if "$BB" tr "$SHUFFLED_ALPHABET" "$STD_ALPHABET" < "$_in" | "$BB" base64 -d > "$_out" 2>/dev/null; then
    if validate_keybox_xml "$_out"; then
      return 0
    fi
  fi
  if "$BB" base64 -d < "$_in" > "$_out" 2>/dev/null; then
    if validate_keybox_xml "$_out"; then
      return 0
    fi
  fi
  rm -f "$_out"
  return 1
}

# ---- Install keybox atomically to all resolved target paths ----
install_keybox_file() {
  _ikf_src="$1"
  _ikf_targets="$2"
  for _dst in $_ikf_targets; do
    _dir=$("$BB" dirname "$_dst")
    mkdir -p "$_dir"
    if [ -f "$_dst" ] && [ ! -f "$STATE_DIR/keybox.xml.bak" ]; then
      cp -f "$_dst" "$STATE_DIR/keybox.xml.bak"
      chmod 600 "$STATE_DIR/keybox.xml.bak"
    fi
    cp -f "$_ikf_src" "$_dst.tmp"
    chmod 600 "$_dst.tmp"
    mv -f "$_dst.tmp" "$_dst"
    log "Installed keybox -> $_dst"
  done
}

# ---- Format YYYYMMDDHHMMSS as YYYY-MM-DD ----
fmt_date() {
  printf '%s' "$1" | "$BB" sed 's/^\([0-9]\{4\}\)\([0-9]\{2\}\)\([0-9]\{2\}\).*/\1-\2-\3/'
}

# ======================== MAIN ========================
if [ -n "$SET_MODE_VAL" ]; then
  case "$SET_MODE_VAL" in
    newest|always|healthy)
      [ -f "$CONFIG_FILE" ] || : > "$CONFIG_FILE"
      if "$BB" grep -q '^ROTATE_MODE=' "$CONFIG_FILE" 2>/dev/null; then
        "$BB" sed "s/^ROTATE_MODE=.*/ROTATE_MODE=\"$SET_MODE_VAL\"/" "$CONFIG_FILE" > "$TMP_DIR/config.env"
      else
        cp -f "$CONFIG_FILE" "$TMP_DIR/config.env"
        printf '\nROTATE_MODE="%s"\n' "$SET_MODE_VAL" >> "$TMP_DIR/config.env"
      fi
      chmod 600 "$TMP_DIR/config.env"
      mv -f "$TMP_DIR/config.env" "$CONFIG_FILE"
      log "ROTATE_MODE updated to: $SET_MODE_VAL"
      exit 0 ;;
    *)
      echo "Usage: sync.sh --set-mode <newest|always|healthy>" >&2
      exit 1 ;;
  esac
fi

load_config

# Optional standalone PIF-only invocation
run_pif_sync() {
  [ -x "$MODDIR/pif_sync.sh" ] || return 0
  if [ "${1:-0}" = "1" ]; then
    sh "$MODDIR/pif_sync.sh" "--$MODE" --force
  elif [ "$AUTO_SYNC_PIF" = "1" ]; then
    sh "$MODDIR/pif_sync.sh" "--$MODE" || true
  fi
}

if [ "$PIF_ONLY" = "1" ]; then
  run_pif_sync "$PIF_FORCE"
  exit $?
fi

load_upstream_cache

TARGETS=$(resolve_targets)
if [ -z "$TARGETS" ]; then
  log "ERROR: No TEESimulator or TrickyStore target directory found"
  update_desc "⚠️ No TEESimulator / TrickyStore detected"
  exit 1
fi
PRIMARY_TARGET=$(printf '%s' "$TARGETS" | "$BB" awk '{print $1}')
NOW_UTC=$(utc_ts_plus_hours 0)
MARGIN_UTC=$(utc_ts_plus_hours "$EXPIRY_MARGIN_HOURS")
NOW_HHMM=$("$BB" date '+%m-%d %H:%M')

# Always fetch Google CRL first (lightweight Google CDN JSON; brief retry on boot while Wi-Fi initializes)
CRL_FETCHED=0
if fetch_google_crl; then
  CRL_FETCHED=1
elif [ "$MODE" = "boot" ]; then
  sleep 3
  if fetch_google_crl; then
    CRL_FETCHED=1
  else
    log "WARN: Could not fetch Google CRL (network offline?)"
  fi
else
  log "WARN: Could not fetch Google CRL (network offline?)"
fi

# ---- Inspect currently installed keybox ----
CUR_VALID_LOCAL=0
CUR_SER=""
CUR_BEFORE=""
CUR_AFTER=""
CUR_LOCAL_REASON=""

if [ -f "$PRIMARY_TARGET" ] && validate_keybox_xml "$PRIMARY_TARGET"; then
  _cur_info=$(inspect_leaf_cert "$PRIMARY_TARGET" 2>/dev/null || echo "")
  if [ -n "$_cur_info" ]; then
    IFS='|' read -r CUR_SER CUR_BEFORE CUR_AFTER << EOF
$_cur_info
EOF
    if [ "$CUR_BEFORE" \> "$NOW_UTC" ]; then
      CUR_LOCAL_REASON="not yet valid"
    elif [ "$CUR_AFTER" \< "$MARGIN_UTC" ]; then
      CUR_LOCAL_REASON="expired or expiring within ${EXPIRY_MARGIN_HOURS}h (exp $(fmt_date "$CUR_AFTER"))"
    elif [ "$CRL_FETCHED" = "1" ] && is_serial_revoked "$CUR_SER"; then
      CUR_LOCAL_REASON="revoked in Google CRL"
    else
      CUR_VALID_LOCAL=1
    fi
  else
    CUR_LOCAL_REASON="unreadable leaf certificate"
  fi
else
  CUR_LOCAL_REASON="missing or invalid XML"
fi

# ---- Fast CRL-only path (0 Specter catalog hits when healthy) ----
if [ "$CRL_ONLY" = "1" ] && [ "$FORCE" = "0" ]; then
  if [ "$CUR_VALID_LOCAL" = "1" ]; then
    _lbl=$(read_cached_label "$CUR_SER")
    if [ "$CRL_FETCHED" = "1" ]; then
      update_desc "✅ $_lbl (exp $(fmt_date "$CUR_AFTER")) · CRL ok $NOW_HHMM"
    fi
    exit 0
  fi
  log "Fast CRL check detected issue ($CUR_LOCAL_REASON); escalating to full sync!"
fi

# Refresh upstream URL/alphabet definitions if due
sync_upstream_defs

# ---- Custom URL mode ----
if [ -n "$CUSTOM_KEYBOX_URL" ]; then
  log "Using CUSTOM_KEYBOX_URL"
  _raw="$TMP_DIR/custom.raw"
  _dec="$TMP_DIR/custom.xml"
  if ! fetch_url "$CUSTOM_KEYBOX_URL" "$_raw"; then
    log "ERROR: Failed to download CUSTOM_KEYBOX_URL"
    exit 1
  fi
  if ! decode_blob "$_raw" "$_dec"; then
    log "ERROR: Custom keybox failed XML/Base64 validation"
    exit 1
  fi
  _info=$(inspect_leaf_cert "$_dec" || echo "")
  _ser="" ; _before="" ; _after=""
  IFS='|' read -r _ser _before _after << EOF
$_info
EOF
  if [ -n "$_ser" ] && [ "$CRL_FETCHED" = "1" ] && is_serial_revoked "$_ser"; then
    log "ERROR: Custom keybox serial $_ser is revoked by Google!"
    exit 1
  fi
  install_keybox_file "$_dec" "$TARGETS"
  update_desc "✅ Custom keybox (exp $(fmt_date "${_after:-unknown}")) · $NOW_HHMM"
  exit 0
fi

# ---- Fetch Specter Catalog ----
CATALOG_FILE="$TMP_DIR/catalog.json"
if ! fetch_url "$CATALOG_URL" "$CATALOG_FILE"; then
  log "WARN: Primary catalog failed, trying fallback..."
  if ! fetch_url "$CATALOG_URL_FALLBACK" "$CATALOG_FILE"; then
    SYNC_UPSTREAM_NOW=1
    sync_upstream_defs
    fetch_url "$CATALOG_URL" "$CATALOG_FILE" || fetch_url "$CATALOG_URL_FALLBACK" "$CATALOG_FILE" || {
      log "ERROR: Catalog unavailable (network offline or upstream unreachable)"
      exit 1
    }
  fi
fi

# ---- Build sorted candidate list from catalog ----
# Output format per line: "<sort_exp>|<source>|<version>|<serial>"
CANDIDATES="$TMP_DIR/candidates.txt"
"$BB" grep -o '{[^{}]*}' "$CATALOG_FILE" 2>/dev/null | "$BB" awk -v margin="$MARGIN_UTC" -v pref="$PREFERRED_SOURCE" '
{
  obj = $0
  if (index(obj, "\"id\":\"") == 0) next
  if (index(obj, "\"source\":\"") == 0) next
  if (index(obj, "\"revoked\":false") == 0) next
  if (index(obj, "\"softbanned\":true") > 0) next

  src = ""; ver = ""; ser = ""; expt = ""
  if (match(obj, /"source":"[^"]*"/)) {
    src = substr(obj, RSTART+10, RLENGTH-11)
  }
  if (match(obj, /"version":"[^"]*"/)) {
    ver = substr(obj, RSTART+11, RLENGTH-12)
  }
  if (match(obj, /"serial":"[^"]*"/)) {
    ser = tolower(substr(obj, RSTART+10, RLENGTH-11))
    sub(/^0+/, "", ser)
  }
  if (match(obj, /"expires_at":"[0-9T:Z-]+"/)) {
    expt = substr(obj, RSTART+14, RLENGTH-15)
    gsub(/[^0-9]/, "", expt)
  } else if (index(obj, "\"rkp\":false") > 0) {
    expt = "99991231235959"
  } else {
    next
  }

  if (src == "" || ver == "" || src == "AOSP") next
  if (pref != "auto" && src != pref) next
  if (expt < margin) next
  print expt "|" src "|" ver "|" ser
}
' | "$BB" sort -t'|' -k1,1r > "$CANDIDATES"

# ---- Decide whether current keybox should be kept or rotated ----
NEED_ROTATE=1
CUR_LABEL="local"

if [ "$FORCE" = "0" ] && [ "$ROTATE_MODE" != "always" ] && [ "$CUR_VALID_LOCAL" = "1" ]; then
  _cat_hit=$("$BB" grep -o '{[^{}]*}' "$CATALOG_FILE" 2>/dev/null | "$BB" grep -i "\"serial\":\"0*$CUR_SER\"" | "$BB" head -n 1 || true)
  _cat_bad=""
  if [ -n "$_cat_hit" ]; then
    _cs=$(printf '%s' "$_cat_hit" | "$BB" sed -n 's/.*"source":"\([^"]*\)".*/\1/p')
    _cv=$(printf '%s' "$_cat_hit" | "$BB" sed -n 's/.*"version":"\([^"]*\)".*/\1/p')
    [ -n "$_cs" ] && CUR_LABEL="$_cs #$_cv"
    case "$_cat_hit" in
      *'"revoked":true'*) _cat_bad="revoked in catalog" ;;
      *'"softbanned":true'*) _cat_bad="softbanned in catalog" ;;
    esac
  else
    CUR_LABEL=$(read_cached_label "$CUR_SER")
  fi

  if [ -n "$_cat_bad" ]; then
    log "Current keybox needs refresh: $_cat_bad (serial=$CUR_SER)"
  elif [ "$ROTATE_MODE" = "healthy" ]; then
    NEED_ROTATE=0
    log "Current keybox healthy ($CUR_LABEL, serial=$CUR_SER, exp=$(fmt_date "$CUR_AFTER")); mode=healthy, skipping."
  elif [ "$ROTATE_MODE" = "newest" ]; then
    # Find the top non-CRL-revoked candidate in catalog
    _top_line=""
    while IFS='|' read -r _te _ts _tv _tser; do
      [ -n "$_ts" ] || continue
      if [ -n "$_tser" ] && [ "$CRL_FETCHED" = "1" ] && is_serial_revoked "$_tser"; then
        continue
      fi
      _top_line="$_te|$_ts|$_tv|$_tser"
      break
    done < "$CANDIDATES"

    if [ -n "$_top_line" ]; then
      IFS='|' read -r _top_exp _top_src _top_ver _top_ser << EOF
$_top_line
EOF
      if [ "$_top_ser" = "$CUR_SER" ] || [ ! "$_top_exp" \> "$CUR_AFTER" ]; then
        NEED_ROTATE=0
        log "Already on freshest healthy keybox ($CUR_LABEL, serial=$CUR_SER, exp=$(fmt_date "$CUR_AFTER")); skipping."
      else
        log "Newer keybox available upstream: $_top_src #$_top_ver (exp $(fmt_date "$_top_exp") > current $(fmt_date "$CUR_AFTER")); upgrading!"
      fi
    else
      NEED_ROTATE=0
      log "Current keybox healthy ($CUR_LABEL, exp=$(fmt_date "$CUR_AFTER")); no newer candidate available."
    fi
  fi
elif [ "$FORCE" = "1" ]; then
  log "Force sync requested; rotating to freshest valid keybox..."
elif [ "$ROTATE_MODE" = "always" ]; then
  log "ROTATE_MODE=always; refreshing keybox..."
else
  log "Current keybox needs refresh: $CUR_LOCAL_REASON"
fi

if [ "$NEED_ROTATE" = "0" ]; then
  # Backfill state.env so WebUI always shows active keybox details even when skipping rotation
  if [ -n "$CUR_SER" ]; then
    _st_src="${CUR_LABEL%% *}"
    _st_ver=""
    case "$CUR_LABEL" in
      *" #"*) _st_ver="${CUR_LABEL#*#}" ;;
    esac
    cat > "$STATE_FILE" << EOF
LAST_SOURCE=$_st_src
LAST_VERSION=$_st_ver
LAST_SERIAL=$CUR_SER
LAST_EXPIRES=$CUR_AFTER
LAST_SYNC=$NOW_UTC
EOF
    chmod 600 "$STATE_FILE"
  fi
  run_pif_sync 0
  update_desc "✅ $CUR_LABEL (exp $(fmt_date "$CUR_AFTER")) · checked $NOW_HHMM"
  exit 0
fi

_cand_count=$("$BB" wc -l < "$CANDIDATES" 2>/dev/null || echo 0)
if [ "$_cand_count" -eq 0 ]; then
  log "ERROR: No valid, unrevoked, non-expiring keybox found in catalog"
  update_desc "❌ No valid keybox in catalog · $NOW_HHMM"
  exit 1
fi

log "Found $_cand_count candidate keybox(es); trying best available..."

_tried=0
_installed=0
while IFS='|' read -r _exp _src _ver _ser; do
  [ -n "$_src" ] || continue
  [ "$_tried" -ge 8 ] && break

  if [ -n "$_ser" ] && [ "$CRL_FETCHED" = "1" ] && is_serial_revoked "$_ser"; then
    log "Skip $_src #$_ver (serial $_ser is in Google CRL)"
    continue
  fi

  _tried=$((_tried + 1))
  _raw="$TMP_DIR/kb.raw"
  _dec="$TMP_DIR/kb.xml"
  log "Downloading $_src #$_ver..."
  if ! fetch_url "${KEYBOX_URL}/${_src}/${_ver}" "$_raw"; then
    fetch_url "${KEYBOX_URL_FALLBACK}/${_src}/${_ver}" "$_raw" || {
      log "WARN: Failed to download $_src #$_ver"
      continue
    }
  fi

  if ! decode_blob "$_raw" "$_dec"; then
    if [ "$_tried" -eq 1 ] && [ "$AUTO_SYNC_UPSTREAM" = "1" ]; then
      SYNC_UPSTREAM_NOW=1
      sync_upstream_defs
      decode_blob "$_raw" "$_dec" || { log "WARN: Failed to decode $_src #$_ver"; continue; }
    else
      log "WARN: Failed to decode $_src #$_ver"
      continue
    fi
  fi

  _new_info=$(inspect_leaf_cert "$_dec" 2>/dev/null || echo "")
  if [ -z "$_new_info" ]; then
    log "WARN: Could not parse leaf certificate of $_src #$_ver"
    continue
  fi
  _new_ser="" ; _new_before="" ; _new_after=""
  IFS='|' read -r _new_ser _new_before _new_after << EOF
$_new_info
EOF

  if [ "$_new_before" \> "$NOW_UTC" ] || [ "$_new_after" \< "$MARGIN_UTC" ]; then
    log "WARN: $_src #$_ver cert out of validity window (exp=$(fmt_date "$_new_after"))"
    continue
  fi
  if [ "$CRL_FETCHED" = "1" ] && is_serial_revoked "$_new_ser"; then
    log "WARN: $_src #$_ver leaf serial $_new_ser is revoked by Google"
    continue
  fi

  install_keybox_file "$_dec" "$TARGETS"
  cat > "$STATE_FILE" << EOF
LAST_SOURCE=$_src
LAST_VERSION=$_ver
LAST_SERIAL=$_new_ser
LAST_EXPIRES=$_new_after
LAST_SYNC=$NOW_UTC
EOF
  chmod 600 "$STATE_FILE"
  update_desc "✅ $_src #$_ver (exp $(fmt_date "$_new_after")) · synced $NOW_HHMM"
  log "SUCCESS: Installed $_src #$_ver (serial=$_new_ser, exp=$(fmt_date "$_new_after"))"
  _installed=1
  break
done < "$CANDIDATES"

if [ "$_installed" != "1" ]; then
  log "ERROR: All tried candidates failed validation or were revoked"
  update_desc "❌ Keybox sync failed · $NOW_HHMM"
  exit 1
fi

run_pif_sync 0
exit 0
