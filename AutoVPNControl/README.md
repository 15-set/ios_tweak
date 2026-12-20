# AutoVPNControl — independent experimental controller

This is an original tweak, not a copy of AutoVPN and not a license workaround. Version 0.1 only validates explicit connect/disconnect of the user-selected configured VPN. The default selection is `LightXtreme VPN` because that name was reported by the device probe.

## Scope of 0.1

- Stores an enabled flag and a selected VPN display name in `com.15set.autovpncontrol`.
- Provides Connect selected VPN and Disconnect selected VPN actions.
- Uses the runtime NetworkExtension objects already confirmed on this device.
- Logs only operation, selected display name, result, and numeric error/status to `/var/mobile/Library/Preferences/com.15set.autovpncontrol.log`.
- Does not touch any license/activation file and does not modify other VPN profiles.

Automatic App/lock/home-screen rules are deliberately not included until manual connect and disconnect are verified on the target phone. This is a safety gate: a wrong profile mapping or permission failure must not cause repeated background VPN transitions.

## Build

The package is built by `.github/workflows/build-autovpn-control.yml` on a macOS runner with roothide Theos. A green build means only that the package was compiled and structurally checked; device behavior still needs testing.
