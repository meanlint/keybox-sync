# Changelog

## v1.4.9
- **Full-Chain X.509 Validation & Malformed `ATTEST_KEY` Leaf Protection (`sync.sh`)**:
  - Upgraded `inspect_leaf_cert()` to inspect **every certificate across all `<Key>` blocks** instead of exiting after `Cert[0]`
  - **Rejects non-CA / `ATTEST_KEY` leaf keyboxes**: detects and unconditionally blocks keyboxes whose `Cert[0]` carries the Android Key Attestation extension (OID `1.3.6.1.4.1.11129.2.1.17`, `attest_key_leaf`) or lacks `BasicConstraints cA=TRUE` (`non_ca_leaf`), preventing malformed 6-cert chains (e.g. TAKR `#64`) that break even Basic verdict
  - **Full-chain RKP `provisioningInfo` & Google CRL checks**: scans OID `1.3.6.1.4.1.11129.2.1.30` across all certs in the chain (taking worst-case severity so an `orange` / `NOT_APPROVED` RKP batch cert at `Cert[1]` can no longer bypass `STRICT_RKP_FILTER=1`), checks all chain serials against Google CRL via `is_any_serial_revoked()`, and tightens validity window across the chain
  - **Idempotent candidate loop**: avoids redundant download/reinstall when skipping unsuitable upstream entries lands on the already-installed healthy keybox, and raises candidate scan limit from 8 to 12

## v1.4.8
- **Strict Pure-BusyBox RKP `provisioningInfo` Filter (`sync.sh`, `customize.sh`, `webroot/index.html`)**:
  - Parses Google RKP `provisioningInfo` extension (OID `1.3.6.1.4.1.11129.2.1.30`) directly inside `inspect_leaf_cert()` using pure BusyBox `od`/`awk` (zero external binaries)
  - Automatically skips unusable RKP keyboxes marked `orange` / `yellow` / `red` (unlocked bootloader) or `NOT_APPROVED` when `STRICT_RKP_FILTER=1` (default, toggleable in WebUI), accepting only `APPROVED + green`, clean v1 `APPROVED`, or traditional non-RKP keyboxes
  - **Non-destructive guard**: if the locally installed keybox is already valid & clean (e.g. a private keybox or clean `#63`) and all upstream candidates are rejected as `orange` / `NOT_APPROVED`, keeps the local keybox untouched (never downgrading/overwriting it even in `newest` mode) and still refreshes PIF fingerprints normally

## v1.4.7
- **Restored YAAP Native `cert_sdk` Behavior (`pif_sync.sh`)**:
  - Reverted the `v1.4.5` change that overrode YAAP's dynamic RRO `android:string/cert_sdk` with the fetched Pixel's `DEVICE_INITIAL_SDK_INT`
  - Now preserves YAAP's own built-in `cert_sdk` value (`${BUILTIN_SDK:-32}`) so YAAP's native `PixelPropsUtils` behavior remains unmodified (while `PlayIntegrityFork` / `PlayIntegrityFix` module backend continues to use exact Pixel `DEVICE_INITIAL_SDK_INT` mapping + self-healing)

## v1.4.6
- **Smart Boot / Delayed-Proxy PIF Retry (`service.sh`, `pif_sync.sh`)**:
  - Previously, if Keybox boot sync succeeded before a VPN/proxy finished starting, `sync.sh` swallowed the `pif_sync.sh` failure (`flash.android.com` unreachable) and `service.sh` waited a full 6 hours before retrying PIF
  - `pif_sync.sh` now records `.pif_retry_pending` on network failure and clears it immediately on success/skip; `service.sh` automatically runs lightweight PIF-only progressive retries (`15s / 25s / 35s / 45s`) right after boot plus up to 6 wake-safe 5-minute catch-up retries (~30 min window, zero Deep Sleep wakeups) for both failed boot sync and pending PIF sync
- **YAAP 17 `CertifiedPropsOverlay.apk` Path Resolution (`pif_sync.sh`, `sync.sh`, `customize.sh`, `webroot/index.html`)**:
  - Detects both single-level `/system_ext/overlay/CertifiedPropsOverlay.apk` (YAAP 17) and nested `/system_ext/overlay/CertifiedPropsOverlay/CertifiedPropsOverlay.apk` (with SELinux-safe `cmd package path` fallback) so OTA built-in SHA-256 change detection always works even when a dynamic RRO is active
- **Cleaner GMS/Play Store Restart & PIF Permissions (`sync.sh`, `pif_sync.sh`)**:
  - `restart_gms_vending()` now also restarts `com.android.vending:background` and `com.android.vending:quick_launch`
  - Uses `chmod 644` for `custom.pif.prop` / `pif.json` to match `PlayIntegrityFork` defaults

## v1.4.5
- **Fixed YAAP Dynamic RRO `cert_sdk` mismatch (`pif_sync.sh`)**:
  - Previously wrote YAAP's legacy built-in `cert_sdk=32` into `com.android.shell:yaap_pif_dynamic`, which conflicts with Android 13+ Pixel fingerprints (e.g. `akita` Pixel 8a requires `34`, `blazer` Pixel 10 Pro requires `36`) when `PixelPropsUtils` injects `DEVICE_INITIAL_SDK_INT` into `com.android.vending` and `com.google.android.gms.unstable`
  - Now writes the exact matched `DEVICE_INITIAL_SDK_INT` for the fetched Pixel device into `android:string/cert_sdk`, and automatically self-heals cached YAAP overlays with mismatched `cert_sdk`

## v1.4.4
- **Fixed YAAP 17 `cmd overlay fabricate --file` SELinux `{ open }` denial (`pif_sync.sh`)**:
  - Live YAAP 17 `auditd` verified that `OverlayManagerShellCommand.addOverlayValuesFromXml` opens `--file` via `new FileInputStream(file)` directly inside `system_server`, where SELinux denies `{ open }` on `shell_data_file` (`/data/local/tmp`) as well as `adb_data_file` (`/data/adb`)
  - Now stages the transient fabricate XML inside `/data/system/` (`u:object_r:system_data_file:s0`, `chmod 644`, `chown 1000:1000`, immediately deleted after `fabricate`) — the exact directory/label `OverlayManagerService` natively owns and reads

## v1.4.3
- **Fixed YAAP 17 `cmd: Failure calling service settings: Failed transaction (2147483646)` (SELinux `adb_data_file` Binder FD transfer denial)**:
  - Root cause verified via live device `auditd`: Android's `cmd` transfers `stdin`/`stdout`/`stderr` FDs (and `--file`) via Binder to `system_server`, which SELinux strictly blocks from reading/writing `/data/adb/...` (`u:object_r:adb_data_file:s0`, such as `candidates.txt`, `yaap_live.xml`, `sync.log`, or `yaap_pif.xml`)
  - Sanitized **all** `settings` and `cmd overlay` invocations across `sync.sh`, `pif_sync.sh`, `uninstall.sh`, `customize.sh`, and `webroot/index.html` with `</dev/null >/dev/null 2>&1` (for mutating calls) and `/data/local/tmp` (`u:object_r:shell_data_file:s0`) staging for output capture and `cmd overlay fabricate --file`

## v1.4.2
- **Fixed Pixel `DEVICE_INITIAL_SDK_INT` mapping (`pif_sync.sh`)**:
  - Corrected Pixel 9 series (`tokay`/`caiman`/`komodo`/`comet`) from `35` → **`34`** (Android 14) and Pixel 10a (`stallion`) from `36` → **`35`** to match upstream `osm0sis/PlayIntegrityFork` `autopif4.sh`, and explicitly added Pixel 6 (`oriole`/`raven` → `31`) and Pixel 11 series (`cubs`/`grizzly`/`kodiak`/`yogi` → `37`)
  - Added automatic self-healing when an existing `custom.pif.prop` / `pif.json` has a mismatched `DEVICE_INITIAL_SDK_INT`
- **Fixed redundant PIF rewrites & GMS kills (`pif_sync.sh`)**:
  - Added upstream Build ID + security patch deduplication for both module (`prop`/`json`) and YAAP overlay backends: when within `PIF_EXPIRY_MARGIN_DAYS` and Google has not yet published a newer Canary build than the currently installed one, skips rewriting the file/overlay and avoids needlessly restarting `gms.unstable` / `vending`

## v1.4.1
- **Critical YAAP Native Keybox Fixes (verified against live Specter RKP + YAAP 17 `KeyProviderManager.java`)**:
  - **ECDSA-only RKP Keybox Adaptation**: public RKP keyboxes (`TAKR #54..#62`) only carry ECDSA keys, whereas YAAP's `KeyProviderManager.hasKeybox()` requires both `EC` and `RSA` entries. `sync.sh` now automatically appends a valid self-signed RSA-2048 software fallback `<Key algorithm="rsa">` block when adapting ECDSA-only RKP keyboxes for YAAP
  - **Certificate Chain Ordering Guard**: works around upstream YAAP `KeyProviderManager.getCertificateChain()`'s `Arrays.sort(chain)` alphabetical sorting bug by inserting descending newline padding inside each PEM certificate so `[CERT_1, CERT_2, ..., CERT_N]` order is always preserved (`KeyboxUtils.decodePemOrBase64` strips `\s+` cleanly)
- **PIF EOL Pixel Canary Filter (`pif_sync.sh`)**: skips stale/EOL Pixel devices (e.g. Pixel 6 `oriole_beta` frozen on old Canary tracks) during random Google Flash Station selection so a genuinely fresh Canary build is picked on the first run

## v1.4.0
- **YAAP 16/17 Native Dual-Engine Support (Zero Zygisk / Zero TEESimulator / Zero TrickyStore / Zero PIF Module Required)**:
  - **YAAP Native Keybox (`TARGET_ENGINE="yaap"` or `auto`)**: writes validated `keybox.xml` (checking `<NumberOfKeyboxes>`, `ecdsa` & `rsa` PEM keys/certs) directly into `Settings.Secure.keybox_data` with read-back verification, local mirror sync (`/data/adb/keybox_sync/yaap_keybox.xml`), double-hook conflict warnings, and clean `gms.unstable` + `com.android.vending` restart
  - **YAAP Native PIF Dynamic RRO (`PIF_TARGET_ENGINE="auto"|"yaap"`)**:
    - Pure BusyBox parser extracts YAAP's built-in fingerprint (`cert_fp`, `cert_spl`, model, device) directly from `/system_ext/overlay/CertifiedPropsOverlay/CertifiedPropsOverlay.apk` (`resources.arsc`, UTF-8 & UTF-16LE) with SHA-256 hash caching
    - **Smart Lifecycle & Strict Anti-Downgrade Guard**: skips network fetches and disables stale dynamic overlays when the ROM's built-in fingerprint is fresh (or newly updated via YAAP OTA); when built-in is expiring, fetches official Google Pixel Canary and only applies a mountless dynamic RRO (`cmd overlay fabricate --target android --name yaap_pif_dynamic --file ...`) if strictly newer than the built-in fingerprint
    - Offline boot recovery & instant clean rollback via `--pif-restore-builtin`, `AUTO_SYNC_PIF=0`, or module uninstall (`cmd overlay disable --user 0 com.android.shell:yaap_pif_dynamic`)
- **WebUI & Status Upgrades**:
  - Added `YAAP Native (Settings.Secure)` Keybox engine option and `PIF_TARGET_ENGINE` selector
  - Added YAAP PIF comparison card showing ROM built-in fingerprint vs active source, plus one-tap **"还原原生指纹"** restore button when dynamic overlay is active
  - Compact `module.prop` description formatting for YAAP (e.g. `✅ [YAAP] TAKR #62 (exp 12-21) · PIF: Built-in (10-05)`)
- Added CLI flag: `sync.sh --pif-restore-builtin`

## v1.3.0
- **Standalone Official Google PIF Fingerprint Auto-Sync (`pif_sync.sh`, enabled by default: `AUTO_SYNC_PIF=1`)**:
  - Fetches latest official Pixel Canary fingerprints directly from Google (`developer.android.com` + `flash.android.com` + `source.android.com`) using pure BusyBox — zero 3rd-party relays, zero dependency on `autopif4.sh`
  - Auto-detects & supports both **PlayIntegrityFork** (`custom.pif.prop`) and **PlayIntegrityFix / PIF-Inject / PIF-Next** (`pif.json` / `custom.pif.json`), preserving all user `spoof*` advanced settings (`spoofProvider`, `spoofVendingFinger`, etc.)
  - Automatically refreshes when remaining estimated validity is `<= PIF_EXPIRY_MARGIN_DAYS` (default `3` days) and restarts `com.google.android.gms.unstable` + `com.android.vending` cleanly
- **WebUI Enhancements**: displays active PIF fingerprint model/ID & estimated expiry date, adds one-tap **"拉取最新官方指纹"** button, and adds `AUTO_SYNC_PIF` / `PIF_EXPIRY_MARGIN_DAYS` settings
- Added CLI flags: `sync.sh --pif-only` and `sync.sh --pif-force`

## v1.2.1
- Backfills `state.env` when skipping rotation on an already-freshest healthy keybox
- Adds 3s boot retry for Google CRL fetch

## v1.2.0
- Built-in lightweight KSU WebUI (`webroot/index.html`) + wake-safe 5m step watcher + CLI `--set-mode`

## v1.1.0
- Tiered 30m Google CRL watch (`--crl-only`) + `ROTATE_MODE=newest|always|healthy` + `FORCE_ON_ACTION=1`

## v1.0.0
- Initial release of **KeyboxSync**
