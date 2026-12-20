# VPN Interface Probe (read-only)

This independent jailbreak tweak is an experimental diagnostic for iOS 15. In the Settings process it loads configurations, then records each configuration's display name, identifier, whether an `NEVPNConnection` object can be created, and its numeric status. It never calls `startVPNTunnel` or `stopVPNTunnel`, and it does not alter configurations.

## Build

The GitHub Actions workflow `.github/workflows/build-vpn-probe.yml` builds a `roothide` package on a macOS runner. A successful CI build proves compilation/package creation only; it does not prove the tweak loads in Dopamine Roothide or that any VPN control interface works.

## Device test

Install only if you understand this is a diagnostic package. Open Settings once, then wait a few seconds and inspect `/var/mobile/Library/Preferences/com.15set.vpnprobe.log`. The log includes configuration names and identifiers (needed to select the user's own VPN), connection-creation success, and numeric status. It does not log server addresses, credentials, or tunnel payloads.

## Next gate

Only after a device log confirms a candidate class on iOS 15.3.1 should a separately reviewed experiment be considered. No connect/disconnect implementation is included here. Private APIs may be absent, entitlement-gated, or change across iOS/bootstraps.
