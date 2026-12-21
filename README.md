# HomeTunnel

Route your Mac's internet traffic through a home Mac from the menu bar. HomeTunnel controls a Tailscale or NetBird exit node. It runs on the laptop. Both Macs use the official client for the chosen provider. Full Tunnel uses the provider’s exit node. Smart Routing uses SSH to retry individual HTTPS connections through home.

<p align="center">
  <img src="Docs/Direct.png" width="328" alt="HomeTunnel disconnected in light mode">
  <img src="Docs/Connected.png" width="328" alt="HomeTunnel connected to a Mac mini in dark mode">
</p>

## Install

Full Tunnel is the default and needs no SSH setup. [Smart Routing](#smart-routing) uses SSH for individual HTTPS connections.

1. Install [Tailscale](https://tailscale.com/download/mac) on both Macs and sign in to the same tailnet. Keep the home Mac awake, advertise it as an [exit node](https://tailscale.com/docs/features/exit-nodes?tab=macos), and approve it in the Tailscale admin console.
2. On the laptop, put Tailscale.app in /Applications. Download the ZIP from the [latest release](https://github.com/XuhanYang888/HomeTunnel/releases/latest), expand it and move HomeTunnel.app to your Applications folder. The prebuilt app requires Apple silicon and macOS 14 or later.
3. Open HomeTunnel and click the house in the menu bar. If you have multiple exit nodes, choose your home Mac in **Settings → Connection**. Select **Full** in the menu to route through home.

The [HomeTunnel 1.5.0 download](https://github.com/XuhanYang888/HomeTunnel/releases/download/v1.5.0/HomeTunnel-1.5.0-macOS-arm64.zip) is ad hoc signed and has no Apple notarization. macOS may block the first launch. You can also [build from source](#build-and-verify). To verify the ZIP, save its [checksum file](https://github.com/XuhanYang888/HomeTunnel/releases/download/v1.5.0/HomeTunnel-1.5.0-macOS-arm64.zip.sha256) in the same folder and run `shasum -a 256 -c HomeTunnel-1.5.0-macOS-arm64.zip.sha256` there.

When updating, turn off Smart Routing and wait for the proxy to clear before quitting HomeTunnel and replacing the app. Reopen HomeTunnel and allow Location Services again if macOS asks.

## Desktop widgets

After installing HomeTunnel in Applications and opening it once, Control-click the desktop, choose **Edit Widgets**, and search for **HomeTunnel**. You can also add widgets in Notification Center.

- **Connection** shows the selected provider and routing status. The medium size also shows when the app updated the status and has a link to **Diagnostics**.
- **Keep Awake** shows the elapsed time and whether HomeTunnel keeps the Mac or both the Mac and display awake.

For desktop widgets that update directly with the running app, open **HomeTunnel → Settings → Widgets**. Choose **Small** or **Medium** for Connection or turn on the Keep Awake widget. Drag these widgets to move them. HomeTunnel saves their positions and hides them when you quit. Control-click one and choose **Remove Widget** to hide it. These are independent of the widgets you place through macOS.

Click a widget to open the menu bar controls. You can change the route or Keep Awake there. Widget clicks never change these settings on their own.

<p align="center">
  <img src="Docs/Widgets.png" width="728" alt="Small and medium Connection widgets with a hillside house, Keep Awake with a coffee cup, and examples in dark and simplified appearances">
</p>

Widgets added through macOS show a snapshot. HomeTunnel requests updates when the state changes, but macOS schedules refreshes. Check the menu bar for current status before relying on a route. After 30 minutes without a fresh snapshot, the timeline prompts you to open the app. A closed app doesn't imply a Full exit was released.

The sandboxed extension has read-only access to a single status file in `~/Library/Application Support/HomeTunnel/Widgets/`. It contains the routing state, provider, Keep Awake mode and timestamps. It excludes usernames, device names, network names, IP addresses, website history and keys.

## Using the app

Choose a mode in the menu bar dropdown. On macOS 26 and later, the control uses Liquid Glass over the landscape. Earlier versions use a system material. Reduce Transparency and Increase Contrast use an opaque control.

| Mode | What happens |
| --- | --- |
| **Off** | Stops home routing or cancels a connection. Your previous mode stays selected for shortcuts and Auto-Connect. |
| **Full** | Selects the home exit through your provider. |
| **Smart** | Keeps the direct route and tries home for slow or failed HTTPS connections. Requires [SSH setup](#smart-routing). |

You can switch directly between Full and Smart. HomeTunnel releases the previous route before starting the next one. Choose Off during a switch to cancel the new connection while cleanup finishes. If the next connection fails, check the warning before retrying. The app does not automatically restore the previous mode.

Use the Settings sidebar to change startup and Keep Awake preferences in **General**, your provider and default mode in **Connection**, SSH and DNS repair in **Smart Routing**, or Wi-Fi rules in **Auto-Connect**. Choose Off before changing the provider, device or SSH settings.

In Full Tunnel, the outline means the selected provider is idle. A filled house means the configured home exit is online and two IPv4 route checks point to its tunnel interface. Option-click the house to toggle directly. Turning it off leaves the provider connected. Quitting leaves a full exit selected, stops Smart Routing, restores any Tailscale DNS preference HomeTunnel changed and releases Keep Awake. Press Escape to dismiss the menu. Command-W closes the menu or Settings.

HomeTunnel remembers the only eligible device by its stable Tailscale ID. Disconnect an active exit before changing providers. HomeTunnel checks for a conflicting route before enabling an exit.

A progress indicator appears while the connection changes. Check the status text for verification and recovery warnings. **Disconnect pending** means the provider has yet to confirm Off. Keep HomeTunnel open while it retries. If you change accounts or select another exit, check the original provider account yourself.

HomeTunnel has no kill switch. Traffic can go direct while connecting, switching providers or recovering. In Full Tunnel, the app warns if an IPv6 probe uses a different external interface from the verified IPv4 tunnel. A missing IPv6 route is inconclusive. These probes cannot verify every app, resolver or split route.

In Full Tunnel, the device row measures round-trip time with a Tailscale ping or shows the NetBird peer latency while the menu or Diagnostics is visible. Public IPv4 lookup defaults to off unless you saved an explicit preference. Enable **Show public IP address** in Settings and click the address to copy it. The address comes from an ephemeral HTTPS request to api.ipify.org while the menu is open. Recent readings can be reused for up to 30 seconds. The app clears the address when routing or the network changes. Turn off **Show public IP address** to disable these requests. A selected exit node and successful ping do not prove that every app is using the same external address.

## Diagnostics

Open **Diagnostics…** from the menu or choose **Diagnostics** in Settings. Check the active provider, home device and latency. Full Tunnel shows IPv4 route verification. Smart Routing checks the SSH forward, local proxy and home DNS. **Repair History…** shows up to 20 recovery events observed since launch, including reconnections, fallback and home DNS repair outcomes. These entries stay in memory, contain no site or device names and clear when you quit.

<p align="center">
  <img src="Docs/Diagnostics.png" width="640" alt="HomeTunnel Settings sidebar and Diagnostics showing Smart Routing health and a website test field">
</p>

Enter a public hostname such as example.com and click **Test**. In Smart mode, HomeTunnel checks direct and home connections separately without changing system settings or warming the browsing cache. Off checks only the direct connection. Full checks the current IPv4 exit. The direct test sends the hostname to the local resolver, and the home test sends it through the SSH relay. Both send an HTTPS HEAD request to the site root without browser credentials, cookies or redirects. HomeTunnel discards the field and results when you close Settings.

A response shows the HTTP status and elapsed milliseconds. A redirect, access denial or unsupported HEAD request can still confirm an HTTPS reply. No response means the request failed or timed out. These checks do not test sign-in, scripts or other domains used by the page.

## Smart Routing

Use this mode to keep normal traffic on Wi-Fi and try home for individual HTTPS connections. A page can use separate hosts for sign-in, pictures and video. HomeTunnel checks each hostname independently. There’s no domain list to maintain.

1. Set up a home device as above. On the home Mac, enable **Remote Login** for your account and make sure `/usr/bin/python3` works. Apple’s Command Line Tools provide Python 3 on the tested Mac.
2. From your laptop, verify the home Mac’s SSH host key before trusting it. Test key-based login to the device address in **Settings → Connection**. Replace `account` and `address` below with the home account name and the provider’s private IPv4 address.

   ```sh
   ssh -F /dev/null -o StrictHostKeyChecking=yes -o BatchMode=yes -o UseKeychain=yes -l account address '/usr/bin/python3 --version'
   ```

3. Choose **Off**, open **Settings → Smart Routing**, and check **Home Mac username**. Select **Smart** in the menu bar. Auto-Connect also works with this mode.

When switching from Full to Smart with the home device online, HomeTunnel checks SSH login and forwarding before releasing Full. If that check fails, Full stays on. A successful check still requires a brief return to direct Wi-Fi while the proxy starts.

**If login fails after restarting the laptop**, check the username and run `ssh-add -l` in Terminal. HomeTunnel uses macOS SSH with Keychain support, strict host verification and no interactive prompts. It ignores custom SSH config files. Without a dedicated key, SSH uses its standard identity files and your agent.

To use a dedicated key, create it once with `ssh-keygen -t ed25519 -f ~/.ssh/hometunnel_ed25519 -C HomeTunnel`. Choose a passphrase and keep the private key on the laptop. Authorize only the **public** file `~/.ssh/hometunnel_ed25519.pub` on the home account. Run `ssh-add --apple-use-keychain ~/.ssh/hometunnel_ed25519` on the laptop to save the passphrase in your login Keychain. HomeTunnel uses this key exclusively when the file exists. To test it with an empty agent, add `-i ~/.ssh/hometunnel_ed25519 -o IdentitiesOnly=yes -o IdentityAgent=none` before `-l` in the command above.

Smart Routing uses a temporary HTTPS proxy on the laptop’s loopback interface. It needs a direct Wi-Fi connection and permission to change this network service’s proxy settings. It refuses to replace an existing proxy. The home helper uses private Unix sockets and runs for the SSH session. A DNS repair already underway can finish restoring the original preference after SSH closes. No service is installed on the home Mac. Both Tailscale and NetBird can carry SSH. A verified NetBird backup must present the same trusted home key as the Tailscale device when the primary address is available.

**How retries work.** After a direct DNS or TCP failure, the home Mac resolves the hostname and tries to connect. If the first connection takes longer than 800 ms, the other path can race it. A TCP connection can also close, reset or stall when the browser starts TLS. If that happens before a reply, HomeTunnel can retry the initial TLS ClientHello once on the other path. It holds back any following data, including TLS early data, until a path replies. It never retries a page request or form submission. The browser still checks the site’s certificate.

**TLS replies via home** counts connections across all apps whose home path returned the beginning of a TLS ServerHello. A healthy SSH forward confirms access to the helper. The helper can still have DNS or internet problems. A page can use several connections, and a reply at this stage doesn’t guarantee the page finished loading.

After a direct failure and a TLS reply through home, that exact hostname prefers home for 15 minutes. Slow connections alone don’t create a preference. The cache holds up to 512 names in memory and clears on network changes and disconnect.

**Limits.** This mode works with apps honoring the macOS Secure Web Proxy and supports HTTPS CONNECT on port 443. Nonstandard CONNECT ports are rejected. Plain HTTP, apps that ignore the proxy and UDP traffic such as QUIC can stay direct. Literal IP addresses, single-label names, known local suffixes and domains found in macOS search or split-DNS settings stay direct. An internal hostname outside those lists can reach home DNS when the direct path fails or takes longer than 800 ms, even if the direct connection eventually wins. Direct DNS lookups may be visible on the current network. A site can see different source addresses for different parts of a page. HomeTunnel cannot read encrypted responses, recognize a block page or a 403, or switch paths after forwarding a server reply. Use Full Tunnel when a site needs one consistent home address.

**Shared Macs.** Smart Routing checks the account that opened each local connection using the macOS `lsof` tool. It accepts only verified loopback clients running as the HomeTunnel user. It tests this check before changing Wi-Fi settings. The check needs no proxy password. Apps running under your account can still use the relay. Because the Wi-Fi proxy setting applies across accounts, turn off Smart Routing before switching users. Other accounts and some system services may otherwise lose HTTPS access.

The helper restricts connections to public addresses on port 443. The proxy rejects unrecognized openings on the home path and closes idle streams after ten minutes.

**Recovery.** Choosing Off or quitting removes HomeTunnel’s proxy. A separate process watches for an unexpected exit, and launch retries unfinished cleanup. If macOS prevents recovery, check **System Settings → Wi-Fi → Details → Proxies → Secure Web Proxy (HTTPS)**. Disable a stale HomeTunnel entry pointing to `127.0.0.1` only after confirming it belongs to HomeTunnel.

### Automatic home DNS repair

A working SSH connection can coexist with a stalled resolver on the home Mac. Smart Routing checks home DNS at startup, about every two minutes and after slow or failed home lookups. It looks up `www.apple.com` and `www.wikipedia.org` on the home Mac. These checks don't open pages or send browsing history. The menu shows a warning if both names repeatedly fail. Direct traffic can continue while the home path recovers.

To allow a repair, disconnect, select **Tailscale** and your home device in **Settings → Connection**, then enable **Automatically repair home DNS** under **Smart Routing**. Reconnect. Permission is off by default and tied to the selected Tailscale device ID. A trusted NetBird backup can carry the SSH session to the same Mac. This setting doesn't change Full Tunnel or repair NetBird DNS.

HomeTunnel only refreshes Tailscale DNS if the home profile matches, no exit is selected there, Tailscale DNS is enabled and is the default, both test queries to its forwarder time out or return server errors, and a DNS server on the physical network still answers. The helper uses the official client in `/Applications/Tailscale.app` and the existing SSH login without sudo. A single broken website or a negative DNS answer won't trigger a refresh.

During repair, HomeTunnel briefly turns off **Use Tailscale DNS settings** on the home Mac and turns it back on. All apps on that Mac may use the physical network’s DNS during this interval and MagicDNS names may briefly stop resolving. The helper checks the original profile before restoring, verifies the preference and tests fresh lookups. Pending home lookups can retry once before connecting. The helper stores a cooldown file under `~/Library/Caches/app.hometunnel.mac` to limit changes to once per ten minutes per home node and SSH account.

If the menu says **Check home DNS**, verify the original account and DNS preference in Tailscale on the home Mac, then reconnect. Avoid switching Tailscale accounts during repair. A power loss or account change can prevent automatic restoration.

## Keep Awake

Open the menu bar house and turn on **Keep Awake**. By default, **Mac and Display** prevents idle sleep and keeps the screen from dimming or turning off due to inactivity. For background work, choose **Settings → General → Keep Awake → Mac Only** to let the display sleep on its usual timer. Changing the mode takes effect immediately. Keeping the display on uses more battery.

HomeTunnel checks the active requests again after wake. Turning the switch off or quitting releases them. A normal launch remembers your mode and starts with the switch off. This feature works independently of routing and affects only the Mac running HomeTunnel. It doesn't override screen locking, closing the lid, choosing Sleep or low-battery sleep.

## NetBird and optional backup

Assign an enabled all-domain nameserver to the laptop in NetBird. With home routing off, choose **Settings → Connection → Provider → NetBird**. Select the home exit network and its peer. Connect once from the menu, check your home public IP and DNS, then disconnect. Switch back to Tailscale to opt into **Use NetBird if Tailscale is offline**. See the [setup guide and limitations](Docs/NetBird.md).

HomeTunnel automatically checks DNS for both manual and backup NetBird connections. If Tailscale DNS takes priority, HomeTunnel temporarily disables **Use Tailscale DNS settings** on the laptop and checks that macOS has switched to NetBird. Disconnecting restores the original preference. Leave HomeTunnel running to keep it managing DNS.

## Auto-Connect on selected Wi-Fi networks

1. Open **Settings → Auto-Connect → Choose Networks…**. Use **Add Current Network** or type a Wi-Fi name and click **Add**. Repeat for each network, then click **Save**.
2. Turn on **Connect on selected Wi-Fi networks**. Allow HomeTunnel to use Location Services so macOS can provide the current Wi-Fi name. After an update, open HomeTunnel once if macOS needs to ask again. You can also click **Allow Access…** in Auto-Connect when permission is pending. If access was denied, open **System Settings → Privacy & Security → Location Services**.
3. Use **Edit Networks…** to change the list. The minus button removes a name. **Cancel** discards edits. Turning off Auto-Connect keeps the list and leaves any current connection under manual control.

On a new installation, the list starts empty and Auto-Connect starts off. The old home network is never added automatically. Names stay on this Mac. Matching includes capitalization and spaces. Different networks with the same name trigger the same rule.

HomeTunnel waits for two matching readings, including after wake. Joining a listed network connects through home. Moving between listed networks keeps an existing connection. Joining an unlisted network or removing the current name ends only a connection that Auto-Connect started during this session, including an automatic NetBird backup. Removing the last name turns off Auto-Connect and releases a connection it started, even if the Wi-Fi name is unreadable. A failed automatic disconnect is retried while you remain on an unlisted network.

- A manual disconnect lasts until you join another Wi-Fi network or restart HomeTunnel. Manual connections and exits already active at launch stay under your control.
- Ethernet or an unreadable name leaves routing unchanged. Traffic may use the direct connection while a switch is pending. For Full Tunnel with NetBird as the primary provider, verify the exit by connecting manually once before using Auto-Connect.
- Keep HomeTunnel running for automatic switching. Enable **Launch at login** in Settings to start it when you log in. The optional Control–Option–H shortcut toggles routing manually.

### Sleep and connection recovery

HomeTunnel checks your connection after wake and while the menu is closed. Clearing the exit in the provider on a steady, healthy connection leaves it off. During recovery after a network interruption, wake or provider outage, the menu shows **Reconnecting…**. HomeTunnel retries after 2, 5, 10, 20 and then every 30 seconds while the session is still wanted. A restored network path can trigger an earlier check. Choose Off to cancel recovery.

Auto-Connect waits for a confirmed match with your saved networks, even when you rejoin the same Wi-Fi. Manual sessions can resume independently of the list. Smart Routing checks the SSH forward after a network change and periodically while connected. Full Tunnel checks the selected exit and the system route. The usual provider and backup checks still apply. Traffic can go direct during recovery.

## Build and verify

Requires macOS 14 or later and Swift with the macOS SDK. This project was built with Swift 6.4.2 on Apple silicon. It has no third-party package dependencies.

```sh
Scripts/build.sh
open dist/HomeTunnel.app
swift test
Scripts/preview.sh
Scripts/preview-widgets.sh
```

Run the packaged app to use desktop widgets, Launch at Login and Location Services. The build script compiles and signs the WidgetKit extension before signing the app. The widget preview script renders sample views to `.build/widgets.png` without reading your settings. The default ad hoc signature changes with the executable. macOS may ask for Location Services access again after an update even if HomeTunnel appears enabled in System Settings. If you have an Apple signing identity, you can use the same identity across builds by setting `HOMETUNNEL_SIGN_IDENTITY` to its name or fingerprint when running `Scripts/build.sh`.

For a Developer ID release, set both `HOMETUNNEL_SIGN_IDENTITY` and `HOMETUNNEL_NOTARY_PROFILE` before running `Scripts/release.sh`. The latter names a saved notarytool Keychain profile. This opts into hardened runtime, secure timestamping and submission to Apple. The script staples the ticket, repackages the app and checks the extracted download with stapler and Gatekeeper. Leave the profile unset for local builds.

The tests simulate network changes and provider commands with isolated preferences. The preview command writes sample layouts to .build using fictional addresses and network names. On macOS 14.4 or later, `.build/debug/HomeTunnel --capture-ui` captures the debug app’s own sample windows with native materials. Run `.build/debug/HomeTunnel --check-panel` for a simulated menu and Settings check. Add `--reduce-motion` to exercise immediate transitions. Leave the popover in focus until Settings opens. Run `.build/debug/HomeTunnel --check-accessibility` to check control labels, open the Wi-Fi editor and test the Settings, Escape and Close shortcuts without changing VoiceOver settings.

For the optional live routing test, quit HomeTunnel, start with both exits off and use a separate network such as a phone hotspot. Set `HOME_TAILSCALE_IPV4` to the private Tailscale address of the single approved exit. Set `HOME_PUBLIC_IPV4` to the home Mac’s independently measured public IPv4 address. The check briefly selects the exit and contacts ipify. It requires the expected home address and increased peer counters, then checks that the direct address, routes and default DNS servers return. If interrupted, check Tailscale manually.

```sh
swift build
swiftc -parse-as-library -I .build/debug Scripts/RouteCheck.swift .build/debug/TunnelCore.o -o .build/route-check
.build/route-check "$HOME_TAILSCALE_IPV4" "$HOME_PUBLIC_IPV4"
```

For an independent check, compare the home public address with the laptop’s address on a phone hotspot before and after connecting. With home routing enabled the address should match home. Keep the home Mac on its usual network.

## License

[MIT](LICENSE). HomeTunnel is an independent project.
