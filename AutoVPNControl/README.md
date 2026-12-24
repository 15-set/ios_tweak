# AutoVPNControl — independent experimental controller

This is an original tweak, not a copy of AutoVPN and not a license workaround. The default selection is `LightXtreme VPN` because that name was reported by the device probe.

## What 0.4.0 adds

- **Real VPN state tracking**: uses `NEVPNConnection.status` and `NEVPNStatusDidChangeNotification`, and only starts a tunnel when the selected profile is not already connecting/connected. Every transition is logged.
- **Manual-connection protection**: automatic rules only disconnect a connection the tweak itself started. A manually opened VPN stays up unless “不主动断开手动连接” is turned off; the manual “断开选中的 VPN” button always works.
- **Swipe-away detection** (`turnOffWhenDeleted`): the need-app must be confirmed not running for two consecutive ticks (~4 s) before an automatic disconnect, avoiding false positives while an app is merely suspended. Works even when the user switched to an app in neither list.
- **Background playback hold** (`holdWhenPlaying`): when audio is playing (`SBMediaController.isPlaying`), returning to Home or locking the screen keeps the tunnel up instead of disconnecting.
- **Dynamic VPN list**: SpringBoard enumerates configured/enabled VPNs through `NEConfigurationManager` and publishes them to Preferences (`availableVPNs`). The picker is no longer a hard-coded title list.
- **Other-VPN guard** (`avoidOtherVPN`): if another configured VPN is already connected/connecting, automatic connect is skipped.
- **Wi-Fi exception diagnostics**: current SSID is published to Preferences (`currentSSID`) so the exception list can be checked from the UI.
- **Preferences additions**: current VPN status row, current Wi-Fi name row, VPN picker, log viewer (log tail is mirrored into prefs so it also works under the Settings sandbox), and the new protection switches.
- **Battery/IO fixes**: `lastForegroundApp` is only written when the bundle actually changes (previously every 2 s); app/VPN lists are refreshed periodically instead of once.

The 2-second poll, lock pause, and cached foreground signature from 0.3.1 are kept.

## Build

The package is built by `.github/workflows/build-autovpn-control.yml` on a macOS runner with roothide Theos. A green build means only that the package was compiled and structurally checked; device behavior still needs testing.

## Not yet verified on device

Everything in 0.4.0 is compiled and statically checked in CI only. In particular these need a real device run: the `NEVPNStatusDidChangeNotification` ownership tracking, `avoidOtherVPN` status probing of other VPNs, the deleted-app debounce timing, and SSID availability from SpringBoard on iOS 15.
