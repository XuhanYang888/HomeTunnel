# HomeTunnel

Route your Mac's internet traffic through a home Mac with one menu bar switch. HomeTunnel controls a Tailscale exit node. It runs on the laptop and needs no SSH credentials or extra helper on the home Mac.

<p align="center">
  <img src="Docs/Direct.png" width="328" alt="HomeTunnel disconnected in light mode">
  <img src="Docs/Connected.png" width="328" alt="HomeTunnel connected to a Mac mini in dark mode">
</p>

## Install

1. Install [Tailscale](https://tailscale.com/download/mac) on both Macs and sign in to the same tailnet. Keep the home Mac awake, advertise it as an [exit node](https://tailscale.com/docs/features/exit-nodes?tab=macos), and approve it in the Tailscale admin console.
2. On the laptop, put Tailscale.app in /Applications. Download the ZIP from the [latest release](https://github.com/XuhanYang888/HomeTunnel/releases/latest), expand it and move HomeTunnel.app to your Applications folder. The prebuilt app requires Apple silicon and macOS 14 or later.
3. Open HomeTunnel and click the house in the menu bar. If you have multiple exit nodes, choose your home Mac in Settings. Turn the switch on to route through home.

The downloadable app is ad hoc signed and has no Apple notarization. macOS may block the first launch. You can also [build from source](#build-and-verify). To verify a download, save the ZIP and its .sha256 file together, then run `shasum -a 256 -c HomeTunnel-1.0.5-macOS-arm64.zip.sha256` in that folder.

## Using the app

The outline means home routing is off. The filled house means Tailscale has selected your online home device. Option-click the house to toggle directly. The app only changes the exit node setting. Turning it off keeps Tailscale connected, and quitting the app leaves the current route in place. Press Escape to dismiss the menu. Command-W closes the menu or Settings.

HomeTunnel remembers the only eligible device by its stable Tailscale ID. Another active exit node must be turned off in Tailscale first.

An amber switch means the selected home device is offline. Turn the switch off to return to direct routing.

The device row measures round-trip time with a Tailscale ping while the menu is visible. Click the public IPv4 address to copy it. The address comes from an ephemeral HTTPS request to api.ipify.org while the menu is open. Recent readings can be reused for up to 30 seconds. The app clears the address when routing or the network changes. Turn off **Show public IP address** to disable these requests. A selected exit node and successful ping do not prove that every app is using the same external address.

## Optional features

- Enable launch at login or the global Control–Option–H shortcut in Settings.
- On your home Wi-Fi, click **Use Current Wi-Fi** and grant macOS Location Services access to read the network name. Enable **Connect automatically when away**. Only the Wi-Fi name is saved on the Mac for matching.
- Automatic switching compares Wi-Fi names, so a different network with the same name is treated as home. It waits for two matching readings. An unreadable network name or Ethernet alone leaves routing unchanged. Traffic may use the direct connection while a switch is pending. A manual override lasts until the Wi-Fi name changes or the app restarts.

## Build and verify

Requires macOS 14 or later and Swift with the macOS SDK. This project was built with Swift 6.4.2 on Apple silicon. It has no third-party package dependencies.

```sh
Scripts/build.sh
open dist/HomeTunnel.app
swift test
Scripts/preview.sh
```

Run the packaged app to use Launch at Login and Location Services. The build is locally signed for personal use. Rebuilds can require renewed macOS permissions. The preview command writes sample layouts to .build using fictional addresses. Run `.build/debug/HomeTunnel --check-panel` with Tailscale active for an interactive smoke check. Leave the popover in focus until Settings opens.

For an optional live routing test, begin with no exit node selected and a single approved home device. This briefly changes the system route, performs IP lookups, checks peer counters and restores direct routing. Verify the exit node in Tailscale if the test is interrupted.

```sh
swift build
swiftc -parse-as-library -I .build/debug Scripts/RouteCheck.swift .build/debug/TunnelCore.o -o .build/route-check
.build/route-check "$HOME_TAILSCALE_IPV4"
```

For an independent check, compare the home public address with the laptop’s address on a phone hotspot before and after connecting. With home routing enabled the address should match home. Keep the home Mac on its usual network.

## Roadmap

[NetBird integration plan](Docs/NetBird.md) covers manual provider selection and an optional backup route. The current release uses Tailscale only.

## License

[MIT](LICENSE). HomeTunnel is an independent project.
