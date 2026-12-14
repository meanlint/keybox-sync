#!/system/bin/sh
# KeyboxSync - Minimal automatic Keybox synchronization engine (v1.4.9)
# License: GPL-3.0
# Upstream catalog & schema reference: https://github.com/dpejoh/specter

set -eu

MODDIR=${0%/*}
STATE_DIR="${KEYBOX_SYNC_STATE_DIR:-/data/adb/keybox_sync}"
MODULES_DIR="${KEYBOX_SYNC_MODULES_DIR:-/data/adb/modules}"
TEESIM_DIR="${KEYBOX_SYNC_TEESIM_DIR:-/data/adb/teesim}"
TRICKY_DIR="${KEYBOX_SYNC_TRICKY_DIR:-/data/adb/tricky_store}"
YAAP_OVERLAY_APK="${KEYBOX_SYNC_YAAP_APK:-}"
CONFIG_FILE="$STATE_DIR/config.env"
UPSTREAM_CACHE="$STATE_DIR/upstream.env"
STATE_FILE="$STATE_DIR/state.env"
PIF_STATE_FILE="$STATE_DIR/pif_state.env"
YAAP_KEYBOX_MIRROR="$STATE_DIR/yaap_keybox.xml"
LOG_FILE="$STATE_DIR/sync.log"
LOCK_DIR="$STATE_DIR/sync.lock"
TMP_DIR="$STATE_DIR/tmp.$$"
IPC_TMP_DIR="${KEYBOX_SYNC_IPC_TMP_DIR:-/data/local/tmp}"
[ -d "$IPC_TMP_DIR" ] && [ -w "$IPC_TMP_DIR" ] || IPC_TMP_DIR="$TMP_DIR"

# ---- Defaults ----
TARGET_ENGINE="auto"
PIF_TARGET_ENGINE="auto"
ROTATE_MODE="newest"
CRL_CHECK_INTERVAL=1800
CATALOG_CHECK_INTERVAL=21600
EXPIRY_MARGIN_HOURS=24
UPSTREAM_SYNC_INTERVAL=86400
AUTO_SYNC_UPSTREAM=1
PREFERRED_SOURCE="auto"
CUSTOM_KEYBOX_URL=""
FORCE_ON_ACTION=1
STRICT_RKP_FILTER=1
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
PIF_RESTORE_BUILTIN=0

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
    --pif-restore-builtin) PIF_ONLY=1; PIF_RESTORE_BUILTIN=1 ;;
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
trap 'rm -rf "$TMP_DIR"; rm -f "$IPC_TMP_DIR"/.kbsync_*."$$" 2>/dev/null || true; rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT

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
        case "$val" in auto|teesim|tricky_store|both|yaap) TARGET_ENGINE="$val" ;; esac ;;
      PIF_TARGET_ENGINE)
        case "$val" in auto|module|yaap) PIF_TARGET_ENGINE="$val" ;; esac ;;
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
      STRICT_RKP_FILTER)
        case "$val" in 0|1) STRICT_RKP_FILTER="$val" ;; esac ;;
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

# ---- Environment & active keystore engine resolution ----
has_active_teesim() {
  ([ -d "$MODULES_DIR/teesim" ] && [ ! -f "$MODULES_DIR/teesim/disable" ]) || \
  ([ -d "$MODULES_DIR/teesimulator" ] && [ ! -f "$MODULES_DIR/teesimulator/disable" ])
}

has_active_tricky_store() {
  [ -d "$MODULES_DIR/tricky_store" ] && [ ! -f "$MODULES_DIR/tricky_store/disable" ]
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
  YAAP_OVERLAY_APK="/system_ext/overlay/CertifiedPropsOverlay.apk"
}

detect_yaap_rom() {
  resolve_yaap_overlay_apk
  [ -n "$YAAP_OVERLAY_APK" ] && [ -f "$YAAP_OVERLAY_APK" ] && return 0
  if command -v cmd >/dev/null 2>&1; then
    _dyr_ipc="$IPC_TMP_DIR/.kbsync_ov.$$"
    rm -f "$_dyr_ipc"
    : > "$_dyr_ipc"
    chmod 600 "$_dyr_ipc" 2>/dev/null || true
    chcon u:object_r:shell_data_file:s0 "$_dyr_ipc" 2>/dev/null || true
    cmd overlay list android </dev/null >"$_dyr_ipc" 2>/dev/null || true
    if "$BB" grep -qF -- "android.yaap.certifiedprops.overlay" "$_dyr_ipc" 2>/dev/null; then
      rm -f "$_dyr_ipc"
      return 0
    fi
    rm -f "$_dyr_ipc"
  fi
  return 1
}

ACTIVE_ENGINE=""
TARGETS=""

resolve_engine_and_targets() {
  ACTIVE_ENGINE=""
  TARGETS=""
  case "$TARGET_ENGINE" in
    teesim)
      ACTIVE_ENGINE="teesim"
      TARGETS="$TEESIM_DIR/keybox.xml" ;;
    tricky_store)
      ACTIVE_ENGINE="tricky_store"
      TARGETS="$TRICKY_DIR/keybox.xml" ;;
    both)
      ACTIVE_ENGINE="both"
      [ -d "$TEESIM_DIR" ] && TARGETS="$TARGETS $TEESIM_DIR/keybox.xml"
      [ -d "$TRICKY_DIR" ] && TARGETS="$TARGETS $TRICKY_DIR/keybox.xml" ;;
    yaap)
      ACTIVE_ENGINE="yaap"
      TARGETS="yaap:settings.secure" ;;
    auto)
      if has_active_teesim; then
        ACTIVE_ENGINE="teesim"
        TARGETS="$TEESIM_DIR/keybox.xml"
      elif has_active_tricky_store; then
        ACTIVE_ENGINE="tricky_store"
        TARGETS="$TRICKY_DIR/keybox.xml"
      elif detect_yaap_rom; then
        ACTIVE_ENGINE="yaap"
        TARGETS="yaap:settings.secure"
      elif [ -d "$TEESIM_DIR" ]; then
        ACTIVE_ENGINE="teesim"
        TARGETS="$TEESIM_DIR/keybox.xml"
      elif [ -d "$TRICKY_DIR" ]; then
        ACTIVE_ENGINE="tricky_store"
        TARGETS="$TRICKY_DIR/keybox.xml"
      fi ;;
  esac
  TARGETS=$(printf '%s' "$TARGETS" | "$BB" sed 's/^[[:space:]]*//')
}

restart_gms_vending() {
  for _rgv_proc in com.google.android.gms.unstable com.android.vending com.android.vending:background com.android.vending:quick_launch; do
    _rgv_pids=$(pidof "$_rgv_proc" 2>/dev/null || true)
    [ -n "$_rgv_pids" ] && kill -9 $_rgv_pids 2>/dev/null || true
  done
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

# ---- Inspect full X.509 certificate chain(s) in keybox.xml ----
# Prints: "<primary_serial>|<not_before_utc>|<not_after_utc>|<rkp_status>|<all_serials_csv>|<chain_issue>"
# rkp_status values: non_rkp | approved_green | approved | orange | yellow | red | not_approved | unapproved
# chain_issue values: ok | attest_key_leaf | non_ca_leaf
inspect_leaf_cert() {
  _kb="$1"
  [ -f "$_kb" ] || return 1
  _cdir="$TMP_DIR/certs"
  rm -rf "$_cdir"
  mkdir -p "$_cdir"

  "$BB" tr -d '\r' < "$_kb" \
  | "$BB" sed 's/-----BEGIN CERTIFICATE-----/\n-----BEGIN CERTIFICATE-----\n/g; s/-----END CERTIFICATE-----/\n-----END CERTIFICATE-----\n/g' \
  | "$BB" awk -v cdir="$_cdir" '
    BEGIN { kidx=0; cidx=-1; seq=0; inside=0 }
    {
      low = tolower($0)
      if (low ~ /<key[[:space:]>]/) {
        kidx++
        cidx = -1
      }
      if ($0 ~ /-----BEGIN CERTIFICATE-----/) {
        if (kidx == 0) kidx = 1
        cidx++
        seq++
        inside = 1
        out = cdir "/" seq ".b64"
        print seq "|" kidx "|" cidx
        next
      }
      if ($0 ~ /-----END CERTIFICATE-----/) {
        if (inside) {
          close(out)
          inside = 0
        }
        next
      }
      if (inside) {
        gsub(/[[:space:]]/, "")
        if ($0 != "") print > out
      }
    }
  ' > "$_cdir/meta.txt"

  [ -s "$_cdir/meta.txt" ] || { rm -rf "$_cdir"; return 1; }

  _hexlist="$_cdir/certs.hex"
  : > "$_hexlist"
  while IFS='|' read -r _seq _kidx _cidx; do
    [ -n "$_seq" ] || continue
    _bf="$_cdir/${_seq}.b64"
    _df="$_cdir/${_seq}.der"
    [ -s "$_bf" ] || { rm -rf "$_cdir"; return 1; }
    "$BB" base64 -d < "$_bf" > "$_df" 2>/dev/null || { rm -rf "$_cdir"; return 1; }
    _h=$("$BB" od -An -v -tx1 "$_df" | "$BB" tr -d ' \n')
    [ -n "$_h" ] || { rm -rf "$_cdir"; return 1; }
    printf '%s|%s|%s\n' "$_kidx" "$_cidx" "$_h" >> "$_hexlist"
  done < "$_cdir/meta.txt"

  _res=$("$BB" awk -F'|' '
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
    function has_ca_true(tbs_lim,  search_p, off, bc_pos, p, oct_s, oct_e, seq_s, seq_e) {
      search_p = 1
      while (search_p <= tbs_lim) {
        off = index(substr(hex, search_p, tbs_lim - search_p + 1), "0603551d13")
        if (off <= 0) return 0
        bc_pos = search_p + off - 1
        p = bc_pos + 10
        if (tlv(p, tbs_lim) && tag == "01") p = nextpos
        if (tlv(p, tbs_lim) && tag == "04") {
          oct_s = start; oct_e = end
          if (tlv(oct_s, oct_e) && tag == "30") {
            seq_s = start; seq_e = end
            if (seq_s <= seq_e && tlv(seq_s, seq_e) && tag == "01" && substr(hex, start, end - start + 1) != "00") {
              return 1
            }
          }
        }
        search_p = bc_pos + 10
      }
      return 0
    }
    function rkp_rank(st) {
      if (st == "not_approved") return 7
      if (st == "red") return 6
      if (st == "orange") return 5
      if (st == "yellow") return 4
      if (st == "unapproved") return 3
      if (st == "approved_green") return 2
      if (st == "approved") return 1
      return 0
    }
    BEGIN {
      prim_ser = ""; max_before = ""; min_after = ""
      best_rkp = "non_rkp"; all_sers = ""; chain_issue = "ok"
      parsed = 0
    }
    {
      kidx = $1 + 0; cidx = $2 + 0; hex = tolower($3); limit = length(hex)
      if (!tlv(1,limit) || tag!="30") exit 1
      if (!tlv(start,end) || tag!="30") exit 1
      tbsend = end; p = start
      if (!tlv(p,tbsend)) exit 1
      if (tag=="a0") { p=nextpos; if (!tlv(p,tbsend)) exit 1 }
      if (tag!="02") exit 1
      serial = substr(hex, start, end-start+1)
      sub(/^0+/, "", serial); if (serial=="") serial="0"
      p=nextpos; if (!tlv(p,tbsend) || tag!="30") exit 1
      p=nextpos; if (!tlv(p,tbsend) || tag!="30") exit 1
      p=nextpos; if (!tlv(p,tbsend) || tag!="30") exit 1
      vend=end; p=start
      if (!tlv(p,vend)) exit 1; before=xtime(start,end); p=nextpos
      if (!tlv(p,vend)) exit 1; after=xtime(start,end)
      if (before=="" || after=="") exit 1
      parsed++

      if (!(serial in seen_ser)) {
        seen_ser[serial] = 1
        all_sers = (all_sers == "" ? serial : all_sers "," serial)
      }

      if (kidx == 1) {
        if (cidx == 0) {
          prim_ser = serial
          max_before = before
          min_after = after
        } else {
          if (before > max_before) max_before = before
          if (after < min_after) min_after = after
        }
      }

      tbs_hex = substr(hex, 1, tbsend)

      # Cert[0] of any key block must be a signing CA cert, not an ATTEST_KEY / attested leaf
      if (cidx == 0) {
        if (index(tbs_hex, "060a2b06010401d679020111") > 0) {
          chain_issue = "attest_key_leaf"
        } else if (!has_ca_true(tbsend) && chain_issue == "ok") {
          chain_issue = "non_ca_leaf"
        }
      }

      # Inspect Google RKP provisioningInfo extension (OID 1.3.6.1.4.1.11129.2.1.30) across all certs
      oid_pos = index(tbs_hex, "060a2b06010401d67902011e")
      if (oid_pos > 0) {
        c_rkp = "unapproved"
        ext_p = oid_pos + 24
        if (tlv(ext_p, tbsend) && tag=="01") ext_p = nextpos
        if (tlv(ext_p, tbsend) && tag=="04") {
          ext_hex = substr(hex, start, end-start+1)
          if (index(ext_hex, "4e4f545f415050524f564544") > 0) {
            c_rkp = "not_approved"
          } else if (index(ext_hex, "08666f72616e6765") > 0) {
            c_rkp = "orange"
          } else if (index(ext_hex, "086679656c6c6f77") > 0) {
            c_rkp = "yellow"
          } else if (index(ext_hex, "0863726564") > 0) {
            c_rkp = "red"
          } else if (index(ext_hex, "415050524f564544") > 0) {
            if (index(ext_hex, "0865677265656e") > 0) c_rkp = "approved_green"
            else c_rkp = "approved"
          }
        }
        if (rkp_rank(c_rkp) > rkp_rank(best_rkp)) {
          best_rkp = c_rkp
        }
      }
    }
    END {
      if (parsed == 0 || prim_ser == "" || max_before == "" || min_after == "") exit 1
      print prim_ser "|" max_before "|" min_after "|" best_rkp "|" all_sers "|" chain_issue
    }
  ' "$_hexlist") || { rm -rf "$_cdir"; return 1; }

  rm -rf "$_cdir"
  [ -n "$_res" ] || return 1
  printf '%s\n' "$_res"
}

is_rkp_acceptable() {
  [ "$STRICT_RKP_FILTER" = "0" ] && return 0
  case "${1:-non_rkp}" in
    non_rkp|approved|approved_green) return 0 ;;
    *) return 1 ;;
  esac
}

# ---- Validate basic XML structure ----
validate_keybox_xml() {
  _kb="$1"
  [ -s "$_kb" ] || return 1
  "$BB" grep -qF -- '<AndroidAttestation>' "$_kb" || return 1
  "$BB" grep -qE '<Key[[:space:]]+algorithm="(ecdsa|rsa)">' "$_kb" || return 1
  "$BB" grep -qF -- '-----BEGIN CERTIFICATE-----' "$_kb" || return 1
  return 0
}

# ---- Validate YAAP Keybox XML requirements ----
# Accepts both dual-key (ecdsa+rsa) and ECDSA-only RKP keyboxes (prepare_yaap_keybox_xml
# pads a valid software RSA fallback block and normalizes cert order for YAAP KeyProviderManager).
validate_yaap_keybox_xml() {
  _vyk="$1"
  validate_keybox_xml "$_vyk" || return 1
  "$BB" grep -qiE '<Key[[:space:]]+algorithm="ecdsa"' "$_vyk" || return 1
  "$BB" grep -qiE '<PrivateKey[[:space:]]+format="pem"' "$_vyk" || return 1
  "$BB" grep -qiE '<Certificate[[:space:]]+format="pem"' "$_vyk" || return 1
  return 0
}

# ---- Emit clean self-signed RSA-2048 fallback <Key algorithm="rsa"> block for YAAP ----
# YAAP KeyProviderManager.hasKeybox() strictly requires RSA.PRIV + RSA.CERT_1 to exist
# even though Play Integrity attestation only uses ECDSA (and public RKP keyboxes are ECDSA-only).
emit_yaap_rsa_fallback_block() {
  _pb="BEGIN"
  _pe="END"
  cat << EOF
  <Key algorithm="rsa">
    <PrivateKey format="pem">
-----${_pb} PRIVATE KEY-----
MIIEvgIBADANBgkqhkiG9w0BAQEFAASCBKgwggSkAgEAAoIBAQDV0p+8bIAWrJsh
gAV2jkXd1YGvwVeolR+ANzhrio217BObbkiVVbA4mzwxiEMbE54AK+1ah9b52tA3
yl0vL4bwos22sIQ89D3RHeU+uRreLBSZcbWZuv/MgpHTkKXrzgq1xMTbskZByztu
wIMTviV8I5vhjNureDw16dFGeI0uwM/D8oMIA7A4daIJySuEdMqK0WZOe5k8i1qG
BasIU67OoWalqj0lGEFetyJV7RLTCAlH8Bx3MmcwmdOjUNJM4/aCu5Z72VDHYuID
CMdu/PAzAhmjvW23kmezEZvPW8BaEWk2gsq0I6c+S5UwbGINlXoSWpWwNgdVHmP/
dhzpFqD7AgMBAAECggEAIAJ2/Us05bATTTGQH85usSXsUzZbfBZO7+/UV20Xh9t+
l+8rmIeKaP78ROIEQcJvDdGFp97cFO1n7GI0DwNLbSzCJQ5JzaI2ut6B2iD137qz
nsECEbCH6MLHN+fYnvNqcQmy+ry2fdUB4bOaK9N0YyAljt96ZzIJuXx2YtlbMVtP
6yKn9RIU0QlhlY3Wfz6ZmUBQZpTtY5tKPzJbDYDDk3QUBa+VJJAlAFEO3Q+sC7nF
rF61G8/QjFgudP/QeTTfa3xilVhmJsL1KBQ/PWkiJvoM18k+z7O1KSYJ0Et+lpG4
hPParMvnCzw/bZWRKNJdx6mmHysVvbrnvtz2lxg96QKBgQDwpTA4IEdGM0wszHvo
dMJruI0B7d9dAaGOs0LQqk8MBDubFPhpYnSRXCvrGI8apO9jrCxLDwwfPtqvMw4X
6g2sFWCYFScq3ISXRmG6ucRnyocpnXTWLOP5nPZtI2qLarYDBWlH+OC8I0QScfu8
gLKehdCem8D6K6iO6VQbEiZovwKBgQDjd03czJkc8Bl/tFqYH3RZ3hbyZ7mknWxe
xGuXSRHw/HQOQ/cH3VNA8gZ5pMlQXVRjzDxvJwyR42BZ32JkkKx5H+PTEURwg3wA
SswsAKV7sqhlhrzmUX9p6kpixWAAWwkSrRWomg5K6oO5EwISD8gmC1B8z+e1Bipb
yQ+tjqN6xQKBgQDlS6EMecUwIMTekuEl98shNTI2ul9wkZNNE4YAqaa0PnxFItAo
KkYEE51NX5NLwgjQIkf6JRZZ11wsQCuXoc7xP1VQ1CcD8ibstYV9lHCOrS3o+z1O
rmtzdppgF7T3rvBLJKbSi1QoMDo2kSFa1g5cegj0eFiCh4MO2Ujomny6pQKBgQDH
Ekamkrj9xnPKfAE9WWnurJvQkk66brvFRIoU4PI+wfKf+YNc8qpGEIryMvGsz8Fn
hfruHHK3yxMsFIB8GtGXP/2XX2lSPwBrEQsXB4nMdFNEZ2My/uhPvahUQQD/zqxm
F+z4nbscfZnCg4wwWneENCrA0QOsPjUcFx8NeeRBMQKBgGti9UfHXyL9nPCHncmo
u1EOgwXoa8UBeiOC8Xh+d8KogaWGxL2SKcsqV5cwDQMfpKEsOqtzecmlpdtgmjhL
5Xz2lDVIAAhc6e3P/guehFe7aAdd8y14E2Q9rmzcmeWtCVfF8BingoIEkI9ViCEo
RTNuXYPSuCGNAEHjAPhTZ2VF
-----${_pe} PRIVATE KEY-----
    </PrivateKey>
    <CertificateChain>
      <NumberOfCertificates>1</NumberOfCertificates>
      <Certificate format="pem">
-----${_pb} CERTIFICATE-----
MIIDHDCCAgSgAwIBAgIUK7mbItYJiQUvrsgJBOsQatkjyIwwDQYJKoZIhvcNAQEL
BQAwLTErMCkGA1UEAwwiQW5kcm9pZCBLZXlzdG9yZSBTb2Z0d2FyZSBGYWxsYmFj
azAgFw0yNjEyMTIxMzU3NDBaGA8yMTI2MTExODEzNTc0MFowLTErMCkGA1UEAwwi
QW5kcm9pZCBLZXlzdG9yZSBTb2Z0d2FyZSBGYWxsYmFjazCCASIwDQYJKoZIhvcN
AQEBBQADggEPADCCAQoCggEBANXSn7xsgBasmyGABXaORd3Vga/BV6iVH4A3OGuK
jbXsE5tuSJVVsDibPDGIQxsTngAr7VqH1vna0DfKXS8vhvCizbawhDz0PdEd5T65
Gt4sFJlxtZm6/8yCkdOQpevOCrXExNuyRkHLO27AgxO+JXwjm+GM26t4PDXp0UZ4
jS7Az8PygwgDsDh1ognJK4R0yorRZk57mTyLWoYFqwhTrs6hZqWqPSUYQV63IlXt
EtMICUfwHHcyZzCZ06NQ0kzj9oK7lnvZUMdi4gMIx2788DMCGaO9bbeSZ7MRm89b
wFoRaTaCyrQjpz5LlTBsYg2VehJalbA2B1UeY/92HOkWoPsCAwEAAaMyMDAwHQYD
VR0OBBYEFH58CSAIzhuApne8jx11VVYtow9HMA8GA1UdEwEB/wQFMAMBAf8wDQYJ
KoZIhvcNAQELBQADggEBAJf//VtNOyqVmU3NvH7i9jYUbF48ioboC7UJb2ZcpBMM
1w4PEbtEzltQKT5cb7VwVwPANJtRlV0Lyw39WCLk/VGnnKKu8FyCg0g3EKCyHC2Y
tZAqiHICQGYTI+Y4ZxQd9me7+YEou+6ffbkEFlfgDEpHGtZ1boc8T930Gs7xqYk1
VTZVxBUceHDTB156iE9zMoyMISHz+8/eJisODOJoDIKPbLIYGKbSXBrTEqwveGsp
Pn1q1ZLpkGA6xyJlW6PJkSUJl+BcLdkNKNJ3e+o1pdDZZO32zVQwUZoIay7zf+rs
MyluCqA7XC0tpJusc1CWYFD5drxhHhTRxZRHD9524M8=
-----${_pe} CERTIFICATE-----
      </Certificate>
    </CertificateChain>
  </Key>
EOF
}

# ---- Prepare keybox XML for YAAP KeyProviderManager ----
# 1. Ensures <NumberOfKeyboxes>1</NumberOfKeyboxes> is present.
# 2. Inserts descending newline counts after -----BEGIN CERTIFICATE----- per cert (1..N)
#    so YAAP KeyProviderManager.getCertificateChain()'s Arrays.sort(chain) preserves exact
#    chain order [CERT_1, CERT_2, ..., CERT_N] (KeyboxUtils.decodePemOrBase64 strips all \s+).
# 3. Pads a valid software RSA-2048 fallback <Key algorithm="rsa"> if the keybox is ECDSA-only.
prepare_yaap_keybox_xml() {
  _pyk_in="$1"
  _pyk_out="$2"
  _pyk_step1="$TMP_DIR/yaap_prep1.xml"
  _pyk_rsa="$TMP_DIR/yaap_rsa_shim.xml"

  _pyk_has_num=0
  "$BB" grep -qF -- '<NumberOfKeyboxes>' "$_pyk_in" && _pyk_has_num=1
  _pyk_has_rsa=0
  "$BB" grep -qiE '<Key[[:space:]]+algorithm="rsa"' "$_pyk_in" && _pyk_has_rsa=1

  "$BB" tr -d '\r' < "$_pyk_in" \
  | "$BB" sed 's/-----BEGIN CERTIFICATE-----/\n-----BEGIN CERTIFICATE-----\n/g; s/-----END CERTIFICATE-----/\n-----END CERTIFICATE-----\n/g' \
  | "$BB" awk -v add_num="$((1 - _pyk_has_num))" '
    {
      line = $0
      low = tolower(line)
      if (add_num == 1 && index(line, "<AndroidAttestation>") > 0) {
        print line
        print "<NumberOfKeyboxes>1</NumberOfKeyboxes>"
        add_num = 0
        next
      }
      if (low ~ /<key[[:space:]]+algorithm=/) {
        cert_idx = 0
      }
      if (low ~ /<certificate[[:space:]]+format="pem"/) {
        cert_idx++
        in_cert = 1
      }
      if (in_cert) {
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
        if (line == "-----BEGIN CERTIFICATE-----") {
          print line
          pad = 12 - cert_idx
          if (pad < 1) pad = 1
          for (i = 1; i < pad; i++) print ""
          next
        }
        if (low ~ /<\/certificate>/) {
          in_cert = 0
        }
        if (line != "") print line
        next
      }
      print line
    }
  ' > "$_pyk_step1"

  if [ "$_pyk_has_rsa" = "0" ]; then
    emit_yaap_rsa_fallback_block > "$_pyk_rsa"
    "$BB" awk -v rsa_file="$_pyk_rsa" '
      !done && tolower($0) ~ /<\/keybox>/ {
        while ((getline rline < rsa_file) > 0) print rline
        close(rsa_file)
        done = 1
      }
      { print }
    ' "$_pyk_step1" > "$_pyk_out"
    log "NOTE: ECDSA-only RKP keybox adapted with software RSA fallback + cert-chain sort guard for YAAP"
  else
    cp -f "$_pyk_step1" "$_pyk_out"
  fi
}

# ---- YAAP Settings.Secure.keybox_data helpers ----
# Always sanitize stdin/stdout/stderr away from /data/adb (adb_data_file) because
# Android cmd transfers FDs 0/1/2 over Binder to system_server, which SELinux blocks
# from reading/writing adb_data_file (Failed transaction 2147483646).
yaap_settings_get() {
  _ysg_dst="$1"
  _ysg_ipc="$IPC_TMP_DIR/.kbsync_sget.$$"
  rm -f "$_ysg_dst" "$_ysg_ipc"
  : > "$_ysg_ipc"
  chmod 600 "$_ysg_ipc" 2>/dev/null || true
  chcon u:object_r:shell_data_file:s0 "$_ysg_ipc" 2>/dev/null || true
  _ysg_rc=1
  if command -v settings >/dev/null 2>&1; then
    settings get secure keybox_data </dev/null >"$_ysg_ipc" 2>/dev/null && _ysg_rc=0
  elif command -v cmd >/dev/null 2>&1; then
    cmd settings get secure keybox_data </dev/null >"$_ysg_ipc" 2>/dev/null && _ysg_rc=0
  fi
  if [ "$_ysg_rc" = "0" ]; then
    cp -f "$_ysg_ipc" "$_ysg_dst"
  fi
  rm -f "$_ysg_ipc"
  return "$_ysg_rc"
}

yaap_settings_put() {
  _ysp_val="$1"
  if command -v settings >/dev/null 2>&1; then
    settings put secure keybox_data "$_ysp_val" </dev/null >/dev/null 2>&1
  elif command -v cmd >/dev/null 2>&1; then
    cmd settings put secure keybox_data "$_ysp_val" </dev/null >/dev/null 2>&1
  else
    return 1
  fi
}

read_yaap_keybox() {
  _ryk_raw="$TMP_DIR/yaap_live.xml"
  rm -f "$_ryk_raw"
  if yaap_settings_get "$_ryk_raw"; then
    _ryk_head=$("$BB" head -n 1 "$_ryk_raw" 2>/dev/null | "$BB" tr -d '\r\n' || true)
    if [ ! -s "$_ryk_raw" ] || [ "$_ryk_head" = "null" ]; then
      rm -f "$YAAP_KEYBOX_MIRROR"
      return 1
    fi
    _ryk_h1=$("$BB" sha256sum "$_ryk_raw" 2>/dev/null | "$BB" awk '{print $1}' || true)
    _ryk_h2=""
    [ -f "$YAAP_KEYBOX_MIRROR" ] && _ryk_h2=$("$BB" sha256sum "$YAAP_KEYBOX_MIRROR" 2>/dev/null | "$BB" awk '{print $1}' || true)
    if [ -z "$_ryk_h1" ] || [ "$_ryk_h1" != "$_ryk_h2" ]; then
      cp -f "$_ryk_raw" "${YAAP_KEYBOX_MIRROR}.tmp"
      chmod 600 "${YAAP_KEYBOX_MIRROR}.tmp"
      mv -f "${YAAP_KEYBOX_MIRROR}.tmp" "$YAAP_KEYBOX_MIRROR"
    fi
    return 0
  fi
  log "WARN: Could not query Settings.Secure.keybox_data; falling back to local mirror if present"
  [ -s "$YAAP_KEYBOX_MIRROR" ]
}

write_yaap_keybox() {
  _wyk_src="$1"
  if ! validate_yaap_keybox_xml "$_wyk_src"; then
    log "ERROR: Keybox failed YAAP KeyProviderManager XML validation"
    return 1
  fi
  if [ -f "$YAAP_KEYBOX_MIRROR" ] && [ ! -f "$STATE_DIR/keybox.xml.bak" ]; then
    cp -f "$YAAP_KEYBOX_MIRROR" "$STATE_DIR/keybox.xml.bak"
    chmod 600 "$STATE_DIR/keybox.xml.bak"
  fi
  _wyk_clean="$TMP_DIR/yaap_put.xml"
  prepare_yaap_keybox_xml "$_wyk_src" "$_wyk_clean"
  if ! "$BB" grep -qF -- '<NumberOfKeyboxes>' "$_wyk_clean" || \
     ! "$BB" grep -qiE '<Key[[:space:]]+algorithm="rsa"' "$_wyk_clean"; then
    log "ERROR: Prepared YAAP keybox missing NumberOfKeyboxes or RSA block"
    return 1
  fi
  _wyk_xml=$(cat "$_wyk_clean")
  if ! yaap_settings_put "$_wyk_xml"; then
    log "ERROR: Failed to write Settings.Secure.keybox_data"
    return 1
  fi
  _wyk_verify="$TMP_DIR/yaap_verify.xml"
  rm -f "$_wyk_verify"
  if ! yaap_settings_get "$_wyk_verify" || \
     ! "$BB" grep -qF -- '<NumberOfKeyboxes>' "$_wyk_verify" 2>/dev/null || \
     ! "$BB" grep -qF -- '<AndroidAttestation>' "$_wyk_verify" 2>/dev/null; then
    log "ERROR: YAAP Settings.Secure.keybox_data read-back verification failed"
    return 1
  fi
  cp -f "$_wyk_clean" "${YAAP_KEYBOX_MIRROR}.tmp"
  chmod 600 "${YAAP_KEYBOX_MIRROR}.tmp"
  mv -f "${YAAP_KEYBOX_MIRROR}.tmp" "$YAAP_KEYBOX_MIRROR"
  restart_gms_vending
  log "Installed keybox -> Settings.Secure.keybox_data (YAAP Native)"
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

is_any_serial_revoked() {
  _asr_list="${1:-}"
  [ -n "$_asr_list" ] || return 1
  [ -s "$CRL_FILE" ] || return 1
  _asr_old_ifs="$IFS"
  IFS=','
  for _asr_s in $_asr_list; do
    IFS="$_asr_old_ifs"
    [ -n "$_asr_s" ] || { IFS=','; continue; }
    if is_serial_revoked "$_asr_s"; then
      return 0
    fi
    IFS=','
  done
  IFS="$_asr_old_ifs"
  return 1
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

# ---- Install keybox atomically to active engine target(s) ----
install_keybox_file() {
  _ikf_src="$1"
  _ikf_targets="$2"
  if [ "$ACTIVE_ENGINE" = "yaap" ]; then
    write_yaap_keybox "$_ikf_src"
    return $?
  fi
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
  return 0
}

# ---- Format YYYYMMDDHHMMSS as YYYY-MM-DD or MM-DD ----
fmt_date() {
  printf '%s' "$1" | "$BB" sed 's/^\([0-9]\{4\}\)\([0-9]\{2\}\)\([0-9]\{2\}\).*/\1-\2-\3/'
}

fmt_md() {
  printf '%s' "$1" | "$BB" sed 's/^[0-9]\{4\}-\([0-9]\{2\}\)-\([0-9]\{2\}\).*/\1-\2/; s/^[0-9]\{4\}\([0-9]\{2\}\)\([0-9]\{2\}\).*/\1-\2/'
}

read_pif_desc_tag() {
  [ -f "$PIF_STATE_FILE" ] || return 0
  _pdt_backend=""
  _pdt_spl=""
  while IFS= read -r _pdt_line || [ -n "$_pdt_line" ]; do
    case "$_pdt_line" in
      PIF_BACKEND=*) _pdt_backend="${_pdt_line#*=}" ;;
      PIF_ACTIVE_SPL=*) _pdt_spl="${_pdt_line#*=}" ;;
      PIF_PATCH=*) [ -n "$_pdt_spl" ] || _pdt_spl="${_pdt_line#*=}" ;;
    esac
  done < "$PIF_STATE_FILE"
  _pdt_md=""
  [ -n "$_pdt_spl" ] && _pdt_md=$(fmt_md "$_pdt_spl")
  case "$_pdt_backend" in
    yaap_builtin)
      if [ -n "$_pdt_md" ]; then
        echo "PIF: Built-in ($_pdt_md)"
      else
        echo "PIF: Built-in"
      fi ;;
    yaap_overlay)
      if [ -n "$_pdt_md" ]; then
        echo "PIF: Overlay ($_pdt_md)"
      else
        echo "PIF: Overlay"
      fi ;;
  esac
}

update_status_desc() {
  _usd_lbl="$1"
  _usd_exp="$2"
  _usd_verb="$3"
  _usd_pif=$(read_pif_desc_tag)
  if [ "$ACTIVE_ENGINE" = "yaap" ]; then
    _usd_exp_short=$(fmt_md "$_usd_exp")
    if [ -n "$_usd_pif" ]; then
      update_desc "✅ [YAAP] $_usd_lbl (exp $_usd_exp_short) · $_usd_pif"
    else
      update_desc "✅ [YAAP] $_usd_lbl (exp $_usd_exp_short) · $_usd_verb $NOW_HHMM"
    fi
  else
    update_desc "✅ $_usd_lbl (exp $(fmt_date "$_usd_exp")) · $_usd_verb $NOW_HHMM"
  fi
}

refresh_desc_from_state() {
  [ -f "$STATE_FILE" ] || return 0
  _rds_src="" ; _rds_ver="" ; _rds_exp="" ; _rds_eng=""
  while IFS= read -r _rds_line || [ -n "$_rds_line" ]; do
    case "$_rds_line" in
      LAST_SOURCE=*) _rds_src="${_rds_line#*=}" ;;
      LAST_VERSION=*) _rds_ver="${_rds_line#*=}" ;;
      LAST_EXPIRES=*) _rds_exp="${_rds_line#*=}" ;;
      LAST_ENGINE=*) _rds_eng="${_rds_line#*=}" ;;
    esac
  done < "$STATE_FILE"
  [ -n "$_rds_src" ] || return 0
  [ -n "$_rds_eng" ] && ACTIVE_ENGINE="$_rds_eng"
  _rds_lbl="$_rds_src"
  [ -n "$_rds_ver" ] && _rds_lbl="$_rds_src #$_rds_ver"
  NOW_HHMM=$("$BB" date '+%m-%d %H:%M')
  update_status_desc "$_rds_lbl" "${_rds_exp:-unknown}" "checked"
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
  if [ "${1:-0}" = "restore" ]; then
    sh "$MODDIR/pif_sync.sh" "--$MODE" --restore-builtin
  elif [ "${1:-0}" = "1" ]; then
    sh "$MODDIR/pif_sync.sh" "--$MODE" --force
  else
    sh "$MODDIR/pif_sync.sh" "--$MODE" || true
  fi
}

if [ "$PIF_ONLY" = "1" ]; then
  _pif_rc=0
  if [ "$PIF_RESTORE_BUILTIN" = "1" ]; then
    run_pif_sync restore || _pif_rc=$?
  else
    run_pif_sync "$PIF_FORCE" || _pif_rc=$?
  fi
  resolve_engine_and_targets
  refresh_desc_from_state
  exit "$_pif_rc"
fi

load_upstream_cache

resolve_engine_and_targets
if [ -z "$TARGETS" ]; then
  log "ERROR: No TEESimulator, TrickyStore, or YAAP native keybox target detected"
  update_desc "⚠️ No TEESimulator / TrickyStore / YAAP detected"
  exit 1
fi
if [ "$ACTIVE_ENGINE" = "yaap" ]; then
  if has_active_teesim || has_active_tricky_store; then
    log "WARN: TEESimulator/TrickyStore is active alongside YAAP native keybox, disable one to avoid double-hook conflicts"
  fi
  read_yaap_keybox || true
  PRIMARY_TARGET="$YAAP_KEYBOX_MIRROR"
else
  PRIMARY_TARGET=$(printf '%s' "$TARGETS" | "$BB" awk '{print $1}')
fi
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
CUR_RKP="non_rkp"
CUR_ALL_SERS=""
CUR_CHAIN_ISSUE="ok"
CUR_RKP_BAD=0
CUR_LOCAL_REASON=""

if [ -f "$PRIMARY_TARGET" ] && \
   (([ "$ACTIVE_ENGINE" = "yaap" ] && validate_yaap_keybox_xml "$PRIMARY_TARGET") || \
    ([ "$ACTIVE_ENGINE" != "yaap" ] && validate_keybox_xml "$PRIMARY_TARGET")); then
  _cur_info=$(inspect_leaf_cert "$PRIMARY_TARGET" 2>/dev/null || echo "")
  if [ -n "$_cur_info" ]; then
    IFS='|' read -r CUR_SER CUR_BEFORE CUR_AFTER CUR_RKP CUR_ALL_SERS CUR_CHAIN_ISSUE << EOF
$_cur_info
EOF
    if [ "${CUR_CHAIN_ISSUE:-ok}" != "ok" ]; then
      CUR_LOCAL_REASON="invalid cert chain ($CUR_CHAIN_ISSUE, rkp=${CUR_RKP:-non_rkp})"
    elif [ "$CUR_BEFORE" \> "$NOW_UTC" ]; then
      CUR_LOCAL_REASON="not yet valid"
    elif [ "$CUR_AFTER" \< "$MARGIN_UTC" ]; then
      CUR_LOCAL_REASON="expired or expiring within ${EXPIRY_MARGIN_HOURS}h (exp $(fmt_date "$CUR_AFTER"))"
    elif [ "$CRL_FETCHED" = "1" ] && is_any_serial_revoked "${CUR_ALL_SERS:-$CUR_SER}"; then
      CUR_LOCAL_REASON="revoked in Google CRL"
    elif ! is_rkp_acceptable "${CUR_RKP:-non_rkp}"; then
      CUR_RKP_BAD=1
      CUR_LOCAL_REASON="bad RKP state ($CUR_RKP)"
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
      update_status_desc "$_lbl" "$CUR_AFTER" "CRL ok"
    fi
    exit 0
  elif [ "$CUR_RKP_BAD" = "1" ]; then
    # Do not hammer Specter every 30m while waiting for clean APPROVED/green RKP upstream;
    # catalog checks (boot / 6h / manual Action) will upgrade as soon as one appears.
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
  if [ "$ACTIVE_ENGINE" = "yaap" ] && ! validate_yaap_keybox_xml "$_dec"; then
    log "ERROR: Custom keybox does not meet YAAP KeyProviderManager XML requirements"
    exit 1
  fi
  _info=$(inspect_leaf_cert "$_dec" || echo "")
  _ser="" ; _before="" ; _after="" ; _rkp="non_rkp" ; _all_sers="" ; _chain_issue="ok"
  IFS='|' read -r _ser _before _after _rkp _all_sers _chain_issue << EOF
$_info
EOF
  if [ "${_chain_issue:-ok}" != "ok" ]; then
    log "ERROR: Custom keybox has invalid cert chain ($_chain_issue; rkp=$_rkp)"
    exit 1
  fi
  if [ "$CRL_FETCHED" = "1" ] && is_any_serial_revoked "${_all_sers:-$_ser}"; then
    log "ERROR: Custom keybox certificate chain is revoked by Google (serial=${_ser:-unknown})!"
    exit 1
  fi
  if ! is_rkp_acceptable "$_rkp"; then
    log "ERROR: Custom keybox has bad RKP state ($_rkp; orange/NOT_APPROVED); rejected by STRICT_RKP_FILTER=1"
    exit 1
  fi
  if ! install_keybox_file "$_dec" "$TARGETS"; then
    log "ERROR: Failed to install custom keybox"
    exit 1
  fi
  cat > "$STATE_FILE" << EOF
LAST_SOURCE=Custom
LAST_VERSION=
LAST_SERIAL=${_ser:-unknown}
LAST_EXPIRES=${_after:-unknown}
LAST_SYNC=$NOW_UTC
LAST_ENGINE=$ACTIVE_ENGINE
EOF
  chmod 600 "$STATE_FILE"
  run_pif_sync 0
  update_status_desc "Custom keybox" "${_after:-unknown}" "synced"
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
LAST_ENGINE=$ACTIVE_ENGINE
EOF
    chmod 600 "$STATE_FILE"
  fi
  run_pif_sync 0
  update_status_desc "$CUR_LABEL" "$CUR_AFTER" "checked"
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
_rkp_rejected=0
while IFS='|' read -r _exp _src _ver _ser; do
  [ -n "$_src" ] || continue
  [ "$_tried" -ge 12 ] && break

  if [ "$FORCE" = "0" ] && [ "$CUR_VALID_LOCAL" = "1" ] && [ -n "$_ser" ] && [ "$_ser" = "$CUR_SER" ]; then
    log "Reached already-installed keybox $_src #$_ver (serial=$_ser) after skipping $_rkp_rejected unsuitable candidate(s); keeping current."
    break
  fi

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

  if [ "$ACTIVE_ENGINE" = "yaap" ] && ! validate_yaap_keybox_xml "$_dec"; then
    log "WARN: $_src #$_ver does not meet YAAP KeyProviderManager XML requirements (needs NumberOfKeyboxes + ecdsa/rsa PEM)"
    continue
  fi

  _new_info=$(inspect_leaf_cert "$_dec" 2>/dev/null || echo "")
  if [ -z "$_new_info" ]; then
    log "WARN: Could not parse leaf certificate of $_src #$_ver"
    continue
  fi
  _new_ser="" ; _new_before="" ; _new_after="" ; _new_rkp="non_rkp" ; _new_all_sers="" ; _new_chain_issue="ok"
  IFS='|' read -r _new_ser _new_before _new_after _new_rkp _new_all_sers _new_chain_issue << EOF
$_new_info
EOF

  if [ "${_new_chain_issue:-ok}" != "ok" ]; then
    _rkp_rejected=$((_rkp_rejected + 1))
    log "Skip $_src #$_ver (invalid cert chain: $_new_chain_issue, rkp=$_new_rkp)"
    continue
  fi
  if [ "$_new_before" \> "$NOW_UTC" ] || [ "$_new_after" \< "$MARGIN_UTC" ]; then
    log "WARN: $_src #$_ver cert out of validity window (exp=$(fmt_date "$_new_after"))"
    continue
  fi
  if [ "$CRL_FETCHED" = "1" ] && is_any_serial_revoked "${_new_all_sers:-$_new_ser}"; then
    log "WARN: $_src #$_ver certificate chain is revoked by Google (serial=$_new_ser)"
    continue
  fi
  if ! is_rkp_acceptable "$_new_rkp"; then
    _rkp_rejected=$((_rkp_rejected + 1))
    log "Skip $_src #$_ver (RKP state=$_new_rkp; rejected by STRICT_RKP_FILTER=1)"
    continue
  fi

  if ! install_keybox_file "$_dec" "$TARGETS"; then
    log "WARN: Failed to install $_src #$_ver to $ACTIVE_ENGINE"
    continue
  fi
  cat > "$STATE_FILE" << EOF
LAST_SOURCE=$_src
LAST_VERSION=$_ver
LAST_SERIAL=$_new_ser
LAST_EXPIRES=$_new_after
LAST_SYNC=$NOW_UTC
LAST_ENGINE=$ACTIVE_ENGINE
EOF
  chmod 600 "$STATE_FILE"
  _installed_lbl="$_src #$_ver"
  _installed_after="$_new_after"
  log "SUCCESS: Installed $_src #$_ver (engine=$ACTIVE_ENGINE, rkp=$_new_rkp, serial=$_new_ser, exp=$(fmt_date "$_new_after"))"
  _installed=1
  break
done < "$CANDIDATES"

if [ "$_installed" != "1" ]; then
  if [ "$CUR_VALID_LOCAL" = "1" ]; then
    log "NOTE: No better clean keybox upstream (skipped $_rkp_rejected bad-RKP candidate(s)); keeping healthy local keybox ($CUR_LABEL, rkp=$CUR_RKP, exp=$(fmt_date "$CUR_AFTER"))."
    run_pif_sync 0
    update_status_desc "$CUR_LABEL" "$CUR_AFTER" "kept"
    exit 0
  fi
  if [ "$_rkp_rejected" -gt 0 ]; then
    log "WARN: Upstream has no clean APPROVED/green or non-RKP keybox (rejected $_rkp_rejected orange/NOT_APPROVED candidate(s)); existing file untouched."
    run_pif_sync 0
    update_desc "⚠️ Upstream has no clean APPROVED/green keybox · $NOW_HHMM"
    exit 1
  fi
  log "ERROR: All tried candidates failed validation or were revoked"
  update_desc "❌ Keybox sync failed · $NOW_HHMM"
  exit 1
fi

run_pif_sync 0
update_status_desc "$_installed_lbl" "$_installed_after" "synced"
exit 0
