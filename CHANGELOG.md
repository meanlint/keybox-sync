# Changelog

## v1.2.0
- **Built-in Lightweight WebUI (`webroot/index.html`, ~10 KB, zero external deps)**:
  - Open directly from KernelSU / BakaSU / SukiSU / APatch / MMRL Manager
  - One-tap switching between `newest`, `always`, and `healthy` rotation modes
  - Live keybox status, expiry, target engine, CRL/Catalog interval settings, custom URL, instant sync buttons, and recent log viewer
- **Wake-Safe 5-Minute Step + Wall-Clock Watcher (`service.sh`)**:
  - Uses `sleep 300` (`CLOCK_MONOTONIC`) so Deep Sleep overnight still has **0 wakeups and 0 standby drain**
  - Compares wall-clock elapsed time on wakeup so picking up the phone after overnight sleep triggers a catch-up check within **≤5 minutes** instead of waiting for 30 minutes of active screen time
- Added CLI mode switcher: `sync.sh --set-mode <newest|always|healthy>`

## v1.1.0
- Tiered fast Google CRL watch (`--crl-only`, 30m default, 0 Specter server hits when healthy)
- Configurable rotation modes (`ROTATE_MODE=newest|always|healthy`)
- `FORCE_ON_ACTION=1` by default for immediate fresh fetch via Action button

## v1.0.0
- Initial release of **KeyboxSync**
