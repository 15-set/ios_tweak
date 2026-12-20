# AutoVPNControl — independent experimental controller

This is an original tweak, not a copy of AutoVPN and not a license workaround. Version 0.2 keeps explicit manual control and adds optional foreground-app, Home screen, and lock rules. The default selection is `LightXtreme VPN` because that name was reported by the device probe.

## Scope of 0.2.1

- Keeps manual and optional foreground/lock/home rules.
- Adds a direct “Add YouTube” action for bundle ID `com.google.ios.youtube`, so it does not depend on foreground-app discovery.
- Adds optional disconnect on Home screen and lock.
- The controller polls only every 1.5 seconds, caches the last foreground bundle, and performs no repeated action while the foreground app is unchanged.
- The Preferences page can remember the last non-Settings foreground app and append it to either rule list.

This build deliberately does not include “kill app then disconnect” or background-player exceptions yet. Those require separate device verification so a suspended/background app is not mistaken for a user leaving it.

## Build

The package is built by `.github/workflows/build-autovpn-control.yml` on a macOS runner with roothide Theos. A green build means only that the package was compiled and structurally checked; device behavior still needs testing.
