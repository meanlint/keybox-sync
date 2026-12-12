# KeyboxSync

**English** | [简体中文](README_ZH.md)

A **minimal, single-purpose, zero-bloat** KernelSU / BakaSU / SukiSU / APatch / Magisk module for automatic `keybox.xml` and official Google Pixel Canary PIF fingerprint synchronization.

> **Design Philosophy**: Strict separation of concerns — **no system property spoofing (`resetprop`), no `vbmeta.digest` conflicts, no HMA config overrides, and zero system mounts (0 Mount)**. Works cleanly both with module stacks (`TEESimulator` / `TrickyStore` + `PlayIntegrityFork` / `PlayIntegrityFix`) and **standalone on YAAP 16/17 native Keybox + PIF engines (zero Zygisk / zero extra spoofing modules needed)**.

---

## Features

* **YAAP 16/17 Native Dual-Engine Support (v1.4.0, Zero Zygisk / Zero Extra Modules)**:
  * **YAAP Native Keybox (`Settings.Secure.keybox_data`)**: when no active `TEESimulator` / `TrickyStore` module is installed on YAAP (or when `TARGET_ENGINE="yaap"` is set), validates full `KeyProviderManager` XML requirements (`<NumberOfKeyboxes>`, `ecdsa` + `rsa` PEM), writes directly to `Settings.Secure.keybox_data` with read-back verification, mirrors locally for drift detection, and warns if a conflicting Keystore module is also active.
  * **YAAP Native PIF with Smart Built-in Comparison & Anti-Downgrade**:
    * Pure BusyBox `resources.arsc` parser (with SHA-256 cache) reads YAAP's built-in `/system_ext/overlay/CertifiedPropsOverlay/CertifiedPropsOverlay.apk`.
    * While the ROM's built-in fingerprint is fresh, uses it directly with **0 network requests** and automatically disables outdated overlays after a YAAP OTA update.
    * When built-in is expiring, fetches official Google Pixel Canary and — only if strictly newer than built-in — applies a **0-mount runtime dynamic RRO** via `cmd overlay fabricate --file` (`com.android.shell:yaap_pif_dynamic`).
    * Cleanly reverts to built-in anytime via WebUI **"还原原生指纹"**, CLI `--pif-restore-builtin`, `AUTO_SYNC_PIF=0`, or module uninstall.
* **Standalone Official Google PIF Fingerprint Sync (enabled by default: `AUTO_SYNC_PIF=1`)**:
  * Fetches the latest official Pixel Canary fingerprint and security patch level directly from Google (`developer.android.com` + `flash.android.com` + `source.android.com`) using pure BusyBox — **no third-party relays, no dependency on `autopif4.sh`**.
  * Auto-detects and supports **PlayIntegrityFork** (`custom.pif.prop`), **PlayIntegrityFix / PIF-Inject / PIF-Next** (`pif.json` / `custom.pif.json`, preserving all `spoof*` flags), and **YAAP Native Dynamic RRO**.
  * Automatically refreshes when remaining estimated validity is `<= 3` days and restarts `com.google.android.gms.unstable` + `com.android.vending` for immediate effect.
* **Lightweight Built-in WebUI (~15 KB, zero external dependencies)**:
  * Open directly from KernelSU / BakaSU / SukiSU / APatch / MMRL Manager.
  * One-tap switching between `newest`, `always`, and `healthy` rotation modes, live Keybox & PIF status cards (with YAAP built-in vs dynamic overlay comparison + one-tap restore button), configurable intervals, engine selectors, custom URL input, instant sync buttons, and recent log viewer.
* **Zero Standby Drain + Fast Catch-up Watcher**:
  * Background daemon uses a 5-minute `CLOCK_MONOTONIC` step (`sleep 300`) paired with wall-clock elapsed checks — **0 wakeups during overnight Deep Sleep**, while catching up within **≤5 minutes** after waking the phone.
* **Tiered Revocation Watch**:
  * **Every 30 minutes (`--crl-only`)**: checks local leaf certificate validity and Google's live CRL (`android.googleapis.com/attestation/status`) with **zero hits to upstream catalog servers** while healthy; escalates immediately to full rotation if revoked or expiring (`TEESimulator` / `TrickyStore` hot-reload via `inotify` without reboot).
  * **On boot & every 6 hours**: performs full catalog sync to detect `softbanned` status and upgrade according to `ROTATE_MODE`.
* **Three Rotation Modes (`ROTATE_MODE`)**:
  * `newest` *(default)*: automatically upgrades whenever upstream publishes a newer / longer-lived valid keybox, even if the current one hasn't expired; skips redundant downloads when already on the freshest entry.
  * `always`: forces a fresh download and reinstall on every boot / catalog check.
  * `healthy`: keeps the current keybox until revoked, softbanned, or within `EXPIRY_MARGIN_HOURS`.
* **Safe Upstream Self-Healing**:
  * Refreshes catalog/keybox URLs and decode alphabet from [`dpejoh/specter`](https://github.com/dpejoh/specter) `src/lib/constants.sh` every 24h (or on fetch failure) using strict whitelisted regex extraction — **never executes remote shell code**.
* **Pure BusyBox Shell & Multi-Engine Auto-Detection**:
  * Zero dependency on Termux, `curl`, `openssl`, or `jq` (includes pure-`awk` X.509 DER certificate parser and pure BusyBox `resources.arsc` parser).
  * Automatically targets `TEESimulator` (`/data/adb/teesim/keybox.xml`), `TrickyStore` / `TEESimulator-RS` (`/data/adb/tricky_store/keybox.xml`), or **YAAP Native** (`Settings.Secure.keybox_data`).
* **Live Status in Manager**: updates `module.prop` description on every check (e.g. `✅ TAKR #62 (exp 2026-12-21) · CRL ok 12-12 19:00` or `✅ [YAAP] TAKR #62 (exp 12-21) · PIF: Built-in (10-05)`).

---

## Installation & Recommended Stack

1. Download the latest `KeyboxSync-vX.Y.Z.zip` from [Releases](https://github.com/meanlint/keybox-sync/releases).
2. Flash it in KernelSU / BakaSU / SukiSU / APatch / Magisk Manager and reboot.
3. Recommended conflict-free stacks:
   * **YAAP 16/17 (Zero-Zygisk Pure Stack)**: **`KeyboxSync` alone** (automatically drives YAAP native `Settings.Secure.keybox_data` + dynamic RRO PIF)
   * **General ROM Stack**: Upstream **[`JingMatrix/TEESimulator`](https://github.com/JingMatrix/TEESimulator)** + **`KeyboxSync`** + **[`PlayIntegrityFork`](https://github.com/osm0sis/PlayIntegrityFork)**

---

## Configuration

Settings are stored in `/data/adb/keybox_sync/config.env` (preserved across upgrades and editable via the built-in WebUI):

```sh
# Target keystore engine: auto | teesim | tricky_store | both | yaap
TARGET_ENGINE="auto"

# PIF target backend: auto | module | yaap
PIF_TARGET_ENGINE="auto"

# Rotation mode: newest (default) | always | healthy
ROTATE_MODE="newest"

# Fast Google CRL + local expiry check interval in seconds (default: 1800 = 30 min, min: 300)
CRL_CHECK_INTERVAL=1800

# Full catalog sync interval in seconds (default: 21600 = 6 hours, min: 1800)
CATALOG_CHECK_INTERVAL=21600

# Rotate keybox when remaining validity is less than this many hours (default: 24)
EXPIRY_MARGIN_HOURS=24

# Upstream URL/alphabet refresh interval in seconds (default: 86400 = 24 hours)
UPSTREAM_SYNC_INTERVAL=86400

# Automatically sync upstream endpoints/alphabet from dpejoh/specter (1=on, 0=off)
AUTO_SYNC_UPSTREAM=1

# Optional: restrict catalog provider (e.g. "auto", "TAKR", "Yuri")
PREFERRED_SOURCE="auto"

# Optional: custom private keybox URL (plain XML or standard Base64); skips catalog when set
CUSTOM_KEYBOX_URL=""

# Force fresh keybox fetch when tapping manager Action button (1=force, 0=follow ROTATE_MODE)
FORCE_ON_ACTION=1

# Automatically fetch official Google Pixel Canary PIF fingerprint (1=on, 0=off)
AUTO_SYNC_PIF=1

# Refresh PIF fingerprint when remaining estimated validity <= N days (default: 3)
PIF_EXPIRY_MARGIN_DAYS=3
```

### CLI Commands

```sh
# Switch rotation mode via CLI (or use the WebUI)
su -c "sh /data/adb/modules/keybox_sync/sync.sh --set-mode newest"   # newest | always | healthy

# Fast Google CRL check (0 upstream catalog hits; auto-rotates if revoked)
su -c "sh /data/adb/modules/keybox_sync/sync.sh --daemon --crl-only"

# Full check following ROTATE_MODE
su -c "sh /data/adb/modules/keybox_sync/sync.sh --action"

# Force keybox refresh
su -c "sh /data/adb/modules/keybox_sync/sync.sh --action --force"

# Check / force-refresh official Google PIF fingerprint only
su -c "sh /data/adb/modules/keybox_sync/sync.sh --action --pif-only"
su -c "sh /data/adb/modules/keybox_sync/sync.sh --action --pif-force"

# Restore YAAP ROM built-in PIF fingerprint (disables dynamic RRO overlay)
su -c "sh /data/adb/modules/keybox_sync/sync.sh --action --pif-restore-builtin"

# View sync logs
su -c "cat /data/adb/keybox_sync/sync.log"
```

---

## Development & Credits

* **Architecture & Developer Guide (Chinese)**: see [DEV_GUIDE.md](DEV_GUIDE.md) for system architecture, runtime file layout, Android `mksh`/BusyBox shell gotchas, sandbox testing, and release checklist.
* Upstream public keybox catalog, RKP metadata, and decode schema reference [`dpejoh/specter`](https://github.com/dpejoh/specter) (GPL-3.0).
* Licensed under **GNU General Public License v3.0 (GPL-3.0)**. Intended for personal research and device maintenance; please avoid abusive request frequencies against public upstream services.
