# Changelog

## v1.1.0
- **Tiered Fast Revocation Watch (`--crl-only`)**: background watcher now checks Google's live CRL (`android.googleapis.com/attestation/status`) + local certificate expiry every **30 minutes** (`CRL_CHECK_INTERVAL=1800`) with **zero hits to Specter's server** while healthy; escalates to immediate full rotation the moment a keybox is revoked or expiring
- **Configurable Rotation Modes (`ROTATE_MODE`)**:
  - `newest` *(default)*: on boot and every 6h catalog check, automatically upgrades whenever upstream publishes a newer / longer-lived valid keybox even if the current one hasn't expired yet
  - `always`: always downloads and installs the freshest valid keybox on every boot / catalog check
  - `healthy`: keeps current keybox until revoked, softbanned, or within `EXPIRY_MARGIN_HOURS`
- **Action Button Force Refresh**: `FORCE_ON_ACTION=1` by default so tapping Action in the root manager always fetches and installs a fresh valid keybox immediately
- Seamless config migration in `customize.sh` (appends new v1.1.0 keys without overwriting user settings)

## v1.0.0
- Initial release of **KeyboxSync**
- Zero-bloat KernelSU / APatch / Magisk module (no system mounts, no prop spoofing, no HMA overrides)
- Automatic upstream source & decode alphabet sync from `dpejoh/specter` (strictly whitelisted regex parsing, never executes remote scripts)
- Smart health check against catalog status (`revoked` / `softbanned` / `expires_at`) and Google live CRL
- Automatic engine detection for `TEESimulator` (`/data/adb/teesim/keybox.xml`) and `TrickyStore` / `TEESimulator-RS` (`/data/adb/tricky_store/keybox.xml`)
