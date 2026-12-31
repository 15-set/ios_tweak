# AutoVPNControl — independent experimental controller

This is an original tweak, not a copy of AutoVPN and not a license workaround. The default selection is `LightXtreme VPN` because that name was reported by the device probe.

## What 0.4.27-manualvpn changes

- Removes automatic matching of the most recently connected VPN and its settings row.
- Restores the configured VPN picker; selecting a row persists `selectedVPN` and marks it with a checkmark.
- App rules, manual connect/disconnect, and respring recovery use the manually selected VPN; active VPN status scans no longer change the target.

## What 0.4.26-respringlock changes

- Keeps automatic matching of the most recently connected VPN during normal use.
- On respring, snapshots and locks the pre-respring VPN name. Retries only that same configuration up to 8 times, 3 seconds apart, while SpringBoard and the VPN manager initialize.
- Ignores other VPN status changes during the recovery window; matching resumes normally after successful recovery or the retry limit.
- Connection failure does not trigger fallback to a different enabled VPN.

## What 0.4.8 changes

- Recent VPN detection now checks `NEVPNManager.loadedManagers` and each manager connection status (connected/connecting/reasserting), rather than treating `isEnabled` as current connection. Keeps enterprise configuration fallback.
- Removed the incorrect “exactly one enabled config means recent” inference; enabled does not mean connected.

## What 0.4.7 changes

- Fixed VPN configuration property lookup (`NEConfiguration.VPN`, not `vpn`), so `enabled=` diagnostics now reflect real `NEVPN.isEnabled`.
- When exactly one VPN configuration is enabled in the system, it is recorded as `lastConnectedVPN` and auto-match picks it up (iOS keeps only the most recently used VPN enabled).

## What 0.4.6 changes

- Auto-match recent VPN is now the default (`autoMatchRecentVPN`): the picker list is kept, and the active selection follows the last VPN that reached connected/connecting/reasserting (including manual connections). Picking a VPN in the list also updates the recent choice.
- Added 2-second status polling (`NEVPNStatusDidChangeNotification` is unreliable from SpringBoard), so current status, ownership, and `lastVPNWasConnected` stay accurate.
- `vpn-list` log now records `name:enabled` for every configuration; `NEVPNErrorDomain 1` for a profile means its `NEVPN.isEnabled` is false.

## What 0.4.5 changes

- Fixed switching selected VPNs: stop the previously tweak-owned active tunnel, recreate Invalid connection objects, and retry the new selected profile.

## What 0.4.4 changes

- “注销后恢复已连接的 VPN” only reconnects when the VPN was connected/connecting before SpringBoard respring. The last known connection state is persisted (`lastVPNWasConnected`) on every status transition and read at startup; if the VPN was not connected before respring it stays off.

## What 0.4.3 changes

- Fixed app-list search rebuilding: switching to `replaceContiguousSpecifiers:withSpecifiers:` and loading the app list before the controller builds specifiers, so the first app (e.g. “360 智慧生活”) is no longer rendered as a section header.

## What 0.4.2 changes

- Added a search bar above both app lists (需要 VPN / 不需要 VPN): filters by app display name or bundle ID as you type, shows a result count, and keeps the last query per list.

## What 0.4.1 changes

- Removed the “快速加入 YouTube” shortcut button (the app lists cover it).
- Settings icon artwork shrank to match the visual size of other PreferenceLoader icons (~61% of canvas height) across 29/58/87 pt assets.
- Manual “连接选中的 VPN” now works even when “启用控制” is off.
- Current Wi-Fi name refreshes periodically (every ~60 s) and on “立即扫描”, instead of only when a Wi-Fi exception is filled in.
- Battery: when no rule is configured (empty lists, all auto switches off, no Wi-Fi exception), the 2 s timer stops enumerating apps entirely; locked state still pauses all checks.
- VPN picker now filters to configurations that actually carry a VPN payload.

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

Everything in 0.4.x is compiled and statically checked in CI only. In particular these need a real device run: the `NEVPNStatusDidChangeNotification` ownership tracking, `avoidOtherVPN` status probing of other VPNs, the deleted-app debounce timing, and SSID availability from SpringBoard on iOS 15.
