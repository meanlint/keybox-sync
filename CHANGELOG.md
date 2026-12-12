# Changelog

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
