# Changelog

## v1.0.0
- Initial release of **KeyboxSync**
- Zero-bloat KernelSU / APatch / Magisk module (no system mounts, no prop spoofing, no HMA overrides)
- Automatic upstream source & decode alphabet sync from `dpejoh/specter` (strictly whitelisted regex parsing, never executes remote scripts)
- Smart health check against catalog status (`revoked` / `softbanned` / `expires_at`) and Google live CRL (`android.googleapis.com/attestation/status`)
- Automatic engine detection for `TEESimulator` (`/data/adb/teesim/keybox.xml`) and `TrickyStore` / `TEESimulator-RS` (`/data/adb/tricky_store/keybox.xml`)
- Periodic background check (`service.sh`, default 6h) + on-demand manager button (`action.sh`) + custom keybox URL support
