# NetBird integration plan

**Next phase proposal** · HomeTunnel 1.0.5 supports Tailscale only.

Keep one menu bar switch. Tailscale stays the default. A user who has set up NetBird on both Macs can opt in to a second route through the same home Mac. A different provider may help on networks where one service is unavailable. Both can fail, and neither guarantees connectivity.

## 1. Prove the route on two Macs

- Install and sign in using the official NetBird clients. Keep login and keys in NetBird. Record the macOS and client versions used for testing.
- Configure the home Mac as a [routing peer](https://docs.netbird.io/manage/networks/how-routing-peers-work). Offer one [exit node](https://docs.netbird.io/use-cases/remote-access/exit-nodes) to a group containing only the laptop. Leave Auto Apply off. Configure an appropriate DNS server for ALL domains and verify behavior with the exit selected and deselected.
- Start on a phone hotspot with both exit nodes off. Record the direct route and compare it with the home Mac's egress. Select the NetBird exit manually. Check public IPv4, IPv6 routing or blocking, a harmless DNS restriction and a normal HTTPS page. Deselect the exit and verify that routes and DNS return to baseline.
- Repeat with Tailscale running but its exit turned off. Check for overlapping peer addresses, competing DNS settings and default routes. Confirm local peer access and test a [relayed connection](https://docs.netbird.io/help/troubleshooting-relayed-connections) separately from a direct one. Stop here if the clients cannot coexist reliably.

## 2. Add manual provider selection

1. Extract an async routing interface in TunnelCore for status, selecting a specific exit, clearing that exit and reporting health. Adapt the current Tailscale client first. Preserve existing preferences, Wi-Fi overrides and CLI launch behavior.
2. Implement a NetBird adapter using the supported [CLI](https://docs.netbird.io/get-started/cli). Verify the installed version and executable path, including Finder launches. Decode `netbird status --json` and correlate the peer with the exit listed by `netbird networks ls`. Capture sanitized test fixtures before choosing a parser. Require stable peer and network IDs and reject ambiguous mappings.
3. Select or deselect only the configured exit. Verify the client supports targeted changes that preserve unrelated networks. Re-read both providers and system routes after changes. Never clear all networks, sign users out, request admin credentials, or take over another active exit.
4. Add a provider choice in Settings. Bind each provider to its own saved exit. Show the active provider alongside the device when a backup is configured. Keep the menu switch, Option-click, shortcut and automatic Wi-Fi policy on one serialized command path.

## 3. Add opt-in fallback after manual switching is reliable

- Preflight the backup and snapshot both clients. Retry a transient status failure once with a bounded timeout. Trigger fallback only for confirmed provider unavailability while the user wants home routing. An IP lookup failure, slow ping, login prompt or intentional disconnect must never trigger it.
- If the primary exit is active, release it only when HomeTunnel owns the selection. Confirm it is inactive before selecting the backup. Warn at opt-in that traffic can use the local network during a transition. HomeTunnel does not provide a kill switch.
- Verify the selected exit, online peer and expected network routes before showing Connected. On a partial failure, undo only changes made by this attempt, restore the prior usable selection when safe, and show the observed state. If ownership is uncertain, stop and offer recovery instructions.
- Cancel pending attempts on manual Off, a network change or sleep. Reconcile from live state on wake and launch. Stay on a healthy backup until the next connection or an explicit user choice. Avoid automatic back-and-forth switching.

## Release checks

| Scenario | Pass condition |
| --- | --- |
| Existing Tailscale-only setup | No extra prompts or NetBird requirement. All current tests pass. |
| Missing client, expired session, malformed CLI output or ambiguous peer | Settings explains the issue. Existing routes stay unchanged. |
| Primary unavailable, backup available | One bounded attempt. The laptop uses home egress and the intended DNS path. |
| Both fail, another VPN owns the route, or a user turns routing off during a switch | No false Connected state, repeated retries or changes to unrelated routes. |
| Reopen, sleep, wake, change Wi-Fi and toggle rapidly | The interface matches live state. Manual overrides survive as documented. |
| Both providers in Settings | Light and dark previews and the window fit check include setup and warning states. |

Ship manual selection first. Enable automatic fallback only after the two-Mac tests pass, including recovery after interruption.
