# VPN Interface Probe (read-only)

This independent jailbreak tweak is an experimental diagnostic for iOS 15. It checks selected NetworkExtension classes and selectors in the Settings process, then requests a read-only load through the private configuration manager and records only callback success/failure plus configuration count. It never logs profile names, addresses, credentials, or VPN state; it does not alter a configuration or start/stop a tunnel.

## Build

The GitHub Actions workflow `.github/workflows/build-vpn-probe.yml` builds a `roothide` package on a macOS runner. A successful CI build proves compilation/package creation only; it does not prove the tweak loads in Dopamine Roothide or that any VPN control interface works.

## Device test

Install only if you understand this is a diagnostic package. Open Settings once, then wait a few seconds and inspect `/var/mobile/Library/Preferences/com.15set.vpnprobe.log`. The log includes selected class/selector names plus a configuration count/error flag; it omits profile names, server addresses, credentials, and active state.

## Next gate

Only after a device log confirms a candidate class on iOS 15.3.1 should a separately reviewed experiment be considered. No connect/disconnect implementation is included here. Private APIs may be absent, entitlement-gated, or change across iOS/bootstraps.
