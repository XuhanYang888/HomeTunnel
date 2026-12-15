# HomeTunnel

Route your Mac's internet traffic through a home Mac with one menu bar switch. HomeTunnel controls a Tailscale or NetBird exit node. It runs on the laptop. Both Macs use the official client for the chosen provider. Full Tunnel uses the provider’s exit node. Smart Routing uses SSH to retry individual HTTPS connections through home.

<p align="center">
  <img src="Docs/Direct.png" width="328" alt="HomeTunnel disconnected in light mode">
  <img src="Docs/Connected.png" width="328" alt="HomeTunnel connected to a Mac mini in dark mode">
</p>

## Install

HomeTunnel 1.3.0 adds [Smart Routing](#smart-routing). Full Tunnel remains the default and needs no SSH setup.

1. Install [Tailscale](https://tailscale.com/download/mac) on both Macs and sign in to the same tailnet. Keep the home Mac awake, advertise it as an [exit node](https://tailscale.com/docs/features/exit-nodes?tab=macos), and approve it in the Tailscale admin console.
2. On the laptop, put Tailscale.app in /Applications. Download the ZIP from the [latest release](https://github.com/XuhanYang888/HomeTunnel/releases/latest), expand it and move HomeTunnel.app to your Applications folder. The prebuilt app requires Apple silicon and macOS 14 or later.
3. Open HomeTunnel and click the house in the menu bar. If you have multiple exit nodes, choose your home Mac in Settings. Turn the switch on to route through home.

The downloadable app is ad hoc signed and has no Apple notarization. macOS may block the first launch. You can also [build from source](#build-and-verify). To verify a download, save the ZIP and its .sha256 file together, then run `shasum -a 256 -c HomeTunnel-1.3.2-macOS-arm64.zip.sha256` in that folder.

## Using the app

In Full Tunnel, the outline means the selected provider is idle. A filled house means the configured home exit is online and two IPv4 route checks point to its tunnel interface. Option-click the house to toggle directly. Turning it off leaves the provider connected. Quitting leaves a full exit selected, stops Smart Routing, restores any Tailscale DNS preference HomeTunnel changed and releases Keep Awake. Press Escape to dismiss the menu. Command-W closes the menu or Settings.

HomeTunnel remembers the only eligible device by its stable Tailscale ID. Disconnect an active exit before changing providers. HomeTunnel checks for a conflicting route before enabling an exit.

An amber switch means the selected exit could not be verified. Check the provider or turn off the switch to return to direct routing.

In Full Tunnel, the device row measures round-trip time with a Tailscale ping or shows the NetBird peer latency while the menu is visible. Click the public IPv4 address to copy it. The address comes from an ephemeral HTTPS request to api.ipify.org while the menu is open. Recent readings can be reused for up to 30 seconds. The app clears the address when routing or the network changes. Turn off **Show public IP address** to disable these requests. A selected exit node and successful ping do not prove that every app is using the same external address.

## Smart Routing

Use this mode to keep normal traffic on Wi-Fi and try home for individual HTTPS connections. A page can use separate hosts for sign-in, pictures and video. HomeTunnel checks each hostname independently. There’s no domain list to maintain.

1. Set up a home device as above. On the home Mac, enable **Remote Login** for your account and make sure `/usr/bin/python3` works. Apple’s Command Line Tools provide Python 3 on the tested Mac.
2. From your laptop, verify the home Mac’s SSH host key before trusting it. Test key-based login to the device address shown in Full Tunnel settings. Replace `account` and `address` below with the home account name and the provider’s private IPv4 address.

   ```sh
   ssh -F /dev/null -o StrictHostKeyChecking=yes -o BatchMode=yes -l account address '/usr/bin/python3 --version'
   ```

3. Disconnect any active exit, open **Settings → Routing → Smart Routing**, and check **Home Mac username**. Turn on the menu bar switch. The selected Wi-Fi Auto-Connect rule also works with this mode. Disconnect before changing modes.

Smart Routing uses a temporary HTTPS proxy on the laptop’s loopback interface. It needs a direct Wi-Fi connection and permission to change this network service’s proxy settings. It refuses to replace an existing proxy. The home helper runs inside the SSH session and uses private Unix sockets. No service is installed on the home Mac. Both Tailscale and NetBird can carry SSH. A verified NetBird backup must present the same trusted home key as the Tailscale device when the primary address is available.

**How retries work.** After a direct DNS or TCP failure, the home Mac resolves the hostname and tries to connect. If the first connection takes longer than 800 ms, the other path can race it. A TCP connection can also close, reset or stall when the browser starts TLS. If that happens before a reply, HomeTunnel can retry the initial TLS ClientHello once on the other path. It holds back any following data, including TLS early data, until a path replies. It never retries a page request or form submission. The browser still checks the site’s certificate.

**Connections via home** counts connections across all apps in this session where the home path returned a TLS ServerHello to the browser or app. A page can use several connections, and a reply at this stage doesn’t guarantee the page finished loading.

After a direct failure and a TLS reply through home, that exact hostname prefers home for 15 minutes. Slow connections alone don’t create a preference. The cache holds up to 512 names in memory and clears on network changes and disconnect.

**Limits.** This mode works with apps honoring the macOS Secure Web Proxy and supports HTTPS CONNECT on port 443. Nonstandard CONNECT ports are rejected. Plain HTTP, apps that ignore the proxy and UDP traffic such as QUIC can stay direct. Local names and literal IP addresses never use the home relay. Direct DNS lookups may be visible on the current network. A site can see different source addresses for different parts of a page. HomeTunnel cannot read encrypted responses, recognize a block page or a 403, or switch paths after forwarding a server reply. Use Full Tunnel when a site needs one consistent home address.

**Recovery.** Turning the switch off or quitting removes HomeTunnel’s proxy. A separate process watches for an unexpected exit, and launch retries unfinished cleanup. If macOS prevents recovery, check **System Settings → Wi-Fi → Details → Proxies → Secure Web Proxy (HTTPS)**. Disable a stale HomeTunnel entry pointing to `127.0.0.1` only after confirming it belongs to HomeTunnel.

## Keep Awake

Open the menu bar house and turn on **Keep Awake**. The Mac running HomeTunnel stays awake during inactivity until you turn it off or quit. The display can still sleep, and the Mac can still lock. Closing the lid, choosing Sleep or running out of power can put it to sleep. The switch starts off on each launch, works even when routing is unavailable, and never changes the home Mac.

## NetBird and optional backup

Assign an enabled all-domain nameserver to the laptop in NetBird. With home routing off, choose **Settings → Provider → NetBird**. Select the home exit network and its peer. Connect once from the menu, check your home public IP and DNS, then disconnect. Switch back to Tailscale to opt into **Use NetBird if Tailscale is offline**. See the [setup guide and limitations](Docs/NetBird.md).

HomeTunnel automatically checks DNS for both manual and backup NetBird connections. If Tailscale DNS takes priority, HomeTunnel temporarily disables **Use Tailscale DNS settings** on the laptop and checks that macOS has switched to NetBird. Disconnecting restores the original preference. Leave HomeTunnel running to keep it managing DNS.

## Auto-Connect on selected Wi-Fi networks

1. Open **Settings → Auto-Connect → Choose Networks…**. Use **Add Current Network** or type a Wi-Fi name and click **Add**. Repeat for each network, then click **Save**.
2. Turn on **Connect on selected Wi-Fi networks**. Allow HomeTunnel to use Location Services so macOS can provide the current Wi-Fi name. After an update, open HomeTunnel once if macOS needs to ask again. You can also click **Allow Access…** in Auto-Connect when permission is pending. If access was denied, open **System Settings → Privacy & Security → Location Services**.
3. Use **Edit Networks…** to change the list. The minus button removes a name. **Cancel** discards edits. Turning off Auto-Connect keeps the list and leaves any current connection under manual control.

The list starts empty and Auto-Connect starts off, including on upgrade. The old home network is never added automatically. Names stay on this Mac. Matching includes capitalization and spaces. Different networks with the same name trigger the same rule.

HomeTunnel waits for two matching readings, including after wake. Joining a listed network connects through home. Moving between listed networks keeps an existing connection. Joining an unlisted network or removing the current name ends only a connection that Auto-Connect started during this session, including an automatic NetBird backup. Removing the last name also turns off Auto-Connect.

- A manual disconnect lasts until you join another Wi-Fi network or restart HomeTunnel. Manual connections and exits already active at launch stay under your control.
- Ethernet or an unreadable name leaves routing unchanged. Traffic may use the direct connection while a switch is pending. For Full Tunnel with NetBird as the primary provider, verify the exit by connecting manually once before using Auto-Connect.
- Keep HomeTunnel running for automatic switching. Enable **Launch at login** in Settings to start it when you log in. The optional Control–Option–H shortcut toggles routing manually.

### Sleep and connection recovery

HomeTunnel 1.3.2 checks your connection after wake and while the menu is closed. If a session started by HomeTunnel drops, the menu shows **Reconnecting…**. HomeTunnel retries after 2, 5, 10, 20 and then every 30 seconds while the session is still wanted. A restored network path can trigger an earlier check. Turn the switch off to cancel recovery.

Auto-Connect waits for a confirmed match with your saved networks, even when you rejoin the same Wi-Fi. Manual sessions can resume independently of the list. Smart Routing checks the SSH forward after a network change and periodically while connected. Full Tunnel checks the selected exit and the system route. The usual provider and backup checks still apply. Traffic can go direct during recovery.

## Build and verify

Requires macOS 14 or later and Swift with the macOS SDK. This project was built with Swift 6.4.2 on Apple silicon. It has no third-party package dependencies.

```sh
Scripts/build.sh
open dist/HomeTunnel.app
swift test
Scripts/preview.sh
```

Run the packaged app to use Launch at Login and Location Services. The default ad hoc signature changes with the executable. macOS may ask for Location Services access again after an update even if HomeTunnel appears enabled in System Settings. If you have an Apple signing identity, you can use the same identity across builds by setting `HOMETUNNEL_SIGN_IDENTITY` to its name or fingerprint when running `Scripts/build.sh`.

The tests simulate network changes and provider commands with isolated preferences. The preview command writes sample layouts to .build using fictional addresses and network names. Run `.build/debug/HomeTunnel --check-panel` with Tailscale active for an interactive smoke check. Leave the popover in focus until Settings opens.

For an optional live routing test, begin with no exit node selected and a single approved home device. This briefly changes the system route, performs IP lookups, checks peer counters and restores direct routing. Verify the exit node in Tailscale if the test is interrupted.

```sh
swift build
swiftc -parse-as-library -I .build/debug Scripts/RouteCheck.swift .build/debug/TunnelCore.o -o .build/route-check
.build/route-check "$HOME_TAILSCALE_IPV4"
```

For an independent check, compare the home public address with the laptop’s address on a phone hotspot before and after connecting. With home routing enabled the address should match home. Keep the home Mac on its usual network.

## License

[MIT](LICENSE). HomeTunnel is an independent project.
