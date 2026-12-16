# NetBird setup and backup

HomeTunnel uses Tailscale by default. NetBird is optional and works as a manually selected provider or as a backup for Tailscale. Keep the home Mac awake and connected. The Keep Awake switch in HomeTunnel affects only the Mac running HomeTunnel.

## Set up the two Macs

1. Install the [official NetBird client](https://netbird.io/download) on each Mac. Choose **Connect** and use the same NetBird account. Check that each Mac sees the other as connected. Keep sign-in and keys in NetBird.
2. Open [NetBird Peers](https://app.netbird.io/peers), select the home Mac and click **Add Exit Node**. This makes it the [routing peer](https://docs.netbird.io/manage/networks/how-routing-peers-work) for an [exit node](https://docs.netbird.io/use-cases/remote-access/exit-nodes). Offer the exit to a group containing the laptop. Leave **Auto Apply** off. Grant access to the routing peer and follow the NetBird DNS guidance for an ALL-domain resolver. Check whether the DNS configuration also affects the direct connection.
3. Disconnect existing exit nodes. In **HomeTunnel → Settings → Connection**, select **NetBird**. Choose the exit network and the matching home peer. HomeTunnel can pick a single available exit and peer automatically. Select explicitly if there are multiple options.
4. Choose **Full** in the menu bar. For a meaningful test, connect the laptop to an independent network such as a phone hotspot and leave the home Mac on home internet. Compare the laptop’s public address with the home Mac's. Check DNS and IPv6 separately. Confirm ordinary browsing works and that choosing **Off** restores direct access.

If HomeTunnel shows **On demand**, the peer is idle. When you request the exit, HomeTunnel sends two pings to the configured NetBird address, then confirms the peer identity and connection before switching routes. Opening the menu does not wake idle NetBird peers.

The CLI exposes network IDs separately from peer identity. HomeTunnel saves both locally and checks that exactly one peer carries the selected IPv4 exit and that its key matches. It checks two IPv4 routes against the local tunnel address. The app also warns about a separate IPv6 route. If the active gateway changes, multiple peers carry the exit, or no carrier is confirmed after a grace period, HomeTunnel attempts to release its own selection. Manually verify the home peer again before relying on backup. External selections remain under your control.

## Automatic DNS switching

In the NetBird dashboard, assign an enabled [nameserver for all domains](https://docs.netbird.io/use-cases/remote-access/exit-nodes) to a group containing the laptop. Leave match domains empty. This assignment can affect the laptop even when its exit is off. HomeTunnel checks for it before connecting or releasing a Tailscale exit for backup.

If HomeTunnel reports **NetBird DNS is unavailable**, an all-domain group is already assigned but NetBird reports it disabled or unhealthy. Check nameserver reachability from the laptop’s current network. A working SSH connection to the home Mac can support Smart Routing even when Full Tunnel cannot use the assigned DNS servers.

After verifying the NetBird route, HomeTunnel checks the default macOS resolver. If Tailscale takes priority, HomeTunnel temporarily turns off [Use Tailscale DNS settings](https://tailscale.com/docs/features/client/manage-preferences) on the laptop. MagicDNS names may stop resolving during that time. HomeTunnel checks that macOS actually selected NetBird DNS before showing Connected. If the check fails during connection, HomeTunnel attempts to undo both changes. It leaves Wi-Fi settings and any existing Tailscale DNS opt-out alone.

Disconnecting, losing the verified route or quitting restores the preference for the original Tailscale account. Quitting keeps the exit selected, so DNS may change while HomeTunnel is closed. On launch, HomeTunnel checks the saved exit again, resumes DNS management for a verified connection and retries pending restoration. HomeTunnel checks the Tailscale account around each preference write. The CLI cannot lock an account across commands. Avoid switching accounts during a transition. If an account changes, inspect the DNS preference on each affected profile and return to the original account to finish recovery.

The DNS check covers the default macOS resolver. Apps with their own encrypted DNS and domain-specific rules can use other resolvers.

## Opt into backup

After a successful NetBird connection through HomeTunnel, turn home routing off. Choose **Tailscale** in **Settings → Connection** and enable **Use NetBird if Tailscale is offline**. Leave both provider clients connected and keep their exit selections under HomeTunnel’s control.

- If Tailscale reports the saved exit offline twice, HomeTunnel checks the saved NetBird peer before attempting a switch. It releases an active Tailscale exit for fallback only if it selected that route in this session. A restart leaves an existing selection in place.
- Fallback is one-way. After a successful switch, the menu identifies the NetBird backup. Turn it off to return to Tailscale for the next connection. Changing the home peer or exit disables automatic fallback.
- Login errors, unreadable provider status, an IP lookup failure and slow pings never trigger fallback. If a network blocks access to the Tailscale client completely, HomeTunnel may be unable to confirm that switching is safe. Check both clients manually.
- Traffic may briefly use the local network during a transition or after a failed connection. HomeTunnel has no kill switch.

## Compatibility and testing

The adapter targets the [NetBird CLI](https://docs.netbird.io/get-started/cli) supplied with the macOS app. It also recognizes Homebrew and /usr/local/bin installations. The adapter appends one selected exit, preserves unrelated networks and refuses ambiguous route listings.

On two Macs running NetBird 0.85.1, HomeTunnel activated an idle peer and selected a paired IPv4 and IPv6 exit. Both routes pointed to the NetBird interface, an HTTPS request succeeded and traffic counters increased on the home peer. A simulated offline report from Tailscale triggered a switch between the two live tunnels. Both Macs shared a home network, so this test did not establish connectivity from a restricted network.

A temporary Wi-Fi DNS filter blocked a harmless test domain before connection. The page loaded after both manual NetBird selection and a simulated Tailscale outage with live NetBird backup. Disconnecting restored the filtered result. The check also covered quitting, relaunching and removing the exit in NetBird.

Before relying on automatic backup, test both providers on your own Macs, including a network change, recovery after sleep and disconnection. If the networks overlap or either client reports a different active exit, resolve that conflict in the provider apps first.
