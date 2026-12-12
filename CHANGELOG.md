# Changelog

## v1.2.1
- **WebUI State Backfill**: When a check skips rotation because the installed keybox is already the freshest healthy entry, `sync.sh` now also backfills `state.env` so the WebUI immediately displays the active keybox source, expiry, and serial on first open
- **Boot CRL Retry**: Adds a brief 3s retry for Google CRL fetch during `--boot` while Wi-Fi / mobile data finishes initializing

## v1.2.0
- **Built-in Lightweight WebUI (`webroot/index.html`, ~10 KB, zero external deps)** with one-tap mode switching (`newest` / `always` / `healthy`)
- **Wake-Safe 5-Minute Step + Wall-Clock Watcher (`service.sh`)**: 0 Deep Sleep wakeups overnight + catch-up check within ≤5 minutes of screen on
- Added CLI mode switcher: `sync.sh --set-mode <newest|always|healthy>`

## v1.1.0
- Tiered fast Google CRL watch (`--crl-only`, 30m default, 0 Specter server hits when healthy)
- Configurable rotation modes (`ROTATE_MODE=newest|always|healthy`) & `FORCE_ON_ACTION=1` default

## v1.0.0
- Initial release of **KeyboxSync**
