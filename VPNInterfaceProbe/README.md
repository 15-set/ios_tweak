# VPN Interface Probe (read-only)

This independent jailbreak tweak is an experimental, read-only runtime probe for iOS 15. It records whether selected NetworkExtension classes are present and which method names are registered at runtime. It does **not** read VPN profiles, call private methods, change VPN state, alter preferences, or access licensing files.

## Build

The GitHub Actions workflow `.github/workflows/build-vpn-probe.yml` builds a `roothide` package on a macOS runner. A successful CI build proves compilation/package creation only; it does not prove the tweak loads in Dopamine Roothide or that any VPN control interface works.

## Device test

Install only if you understand this is a diagnostic package. Open Settings or return to SpringBoard once, then inspect `/var/mobile/Library/Preferences/com.15set.vpnprobe.log`. The log contains class and selector names only. It does not contain profile names, server addresses, credentials, or VPN state.

## Next gate

Only after a device log confirms a candidate class on iOS 15.3.1 should a separately reviewed experiment be considered. No connect/disconnect implementation is included here. Private APIs may be absent, entitlement-gated, or change across iOS/bootstraps.
