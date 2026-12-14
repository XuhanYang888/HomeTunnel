import SwiftUI
import TunnelCore

struct SettingsView: View {
    @ObservedObject var model: TunnelModel
    @ObservedObject var preferences: Preferences

    @Environment(\.colorSchemeContrast) private var contrast
    private var detail: Color { .primary.opacity(contrast == .increased ? 1 : 0.78) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            connection
            settingsGroup("General") {
                Toggle(isOn: Binding(get: { preferences.login }, set: preferences.changeLogin)) {
                    Text("Launch at login").frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(!Preferences.bundled)
                .help(Preferences.bundled ? "Launch HomeTunnel when you log in" : "Open HomeTunnel.app to manage login items")
                Divider()
                Toggle(isOn: Binding(get: { preferences.shortcutEnabled }, set: preferences.changeShortcut)) {
                    HStack(spacing: 6) {
                        Text("Keyboard shortcut")
                        Text("⌃ ⌥ H").font(.body.weight(.medium)).foregroundStyle(detail)
                        Spacer()
                    }
                }
                .accessibilityLabel("Toggle home routing with Control Option H")
                Divider()
                Toggle(isOn: $model.showIP) {
                    Text("Show public IP address").frame(maxWidth: .infinity, alignment: .leading)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 5) {
                    if let error = preferences.error { warning(error) }
                    note("HomeTunnel checks your IP via ipify.org while the menu is open.")
                }
            }
            settingsGroup("Automatic Switching") {
                HStack {
                    Text("Home Wi-Fi").fixedSize()
                    Spacer()
                    if let ssid = model.homeWiFi {
                        Text(ssid).lineLimit(1).truncationMode(.middle)
                        Button("Forget") { model.forgetWiFi() }
                    } else {
                        Button("Use Current Wi-Fi") { model.saveWiFi() }
                    }
                }
                Divider()
                Toggle(isOn: Binding(get: { model.automatic }, set: model.automate)) {
                    Text("Connect automatically when away").frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(model.homeWiFi == nil)
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if let message = model.wifiWarning { warning(message) }
                    if model.homeWiFi == nil {
                        note("Choose your network at home. macOS requires Location Services to read the Wi-Fi name. The name stays on this Mac.")
                    } else {
                        note("Connect on other Wi-Fi networks and disconnect at home. Manual changes last until you switch networks or restart HomeTunnel.")
                    }
                }
            }
        }
        .toggleStyle(.switch)
        .padding(20)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            preferences.login = Preferences.launchEnabled
        }
    }

    private var connection: some View {
        settingsGroup("Connection") {
            HStack {
                Text("Provider")
                Spacer()
                Picker("Provider", selection: Binding(get: { model.provider }, set: model.chooseProvider)) {
                    ForEach(Provider.allCases, id: \.self) { provider in
                        Text(provider.rawValue).tag(provider)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 196)
                .disabled(model.busy || model.active)
                Button(action: model.openProvider) {
                    Image(systemName: "arrow.up.forward.app").frame(width: 28, height: 28).contentShape(Rectangle())
                }.buttonStyle(.borderless)
                    .help("Open \(model.provider.rawValue)").accessibilityLabel("Open \(model.provider.rawValue)")
            }
            Divider()
            let label = model.provider == .tailscale ? "Home device" : "Exit network"
            HStack {
                Text(label).fixedSize()
                Spacer()
                Picker(label, selection: Binding(get: { model.homeID ?? "" }, set: model.select)) {
                    if model.node == nil { Text("Choose an exit").tag(model.homeID ?? "") }
                    ForEach(model.status?.nodes ?? []) { node in
                        Text(node.name).tag(node.id)
                    }
                }
                .labelsHidden().frame(maxWidth: 240, alignment: .trailing).buttonStyle(.borderless)
                .disabled(model.busy || model.active || model.status?.nodes.isEmpty != false)
            }
            if model.provider == .netBird, let peers = model.status?.peers, !peers.isEmpty {
                Divider()
                HStack {
                    Text("Home peer")
                    Spacer()
                    Picker("Home peer", selection: Binding(get: { model.peerID ?? "" }, set: model.choosePeer)) {
                        if !peers.contains(where: { $0.id == model.peerID }) {
                            Text("Choose a peer").tag(model.peerID ?? "")
                        }
                        ForEach(peers) { peer in
                            Text("\(peer.name) · \(peer.address)").tag(peer.id)
                        }
                    }
                    .labelsHidden().frame(maxWidth: 275, alignment: .trailing).buttonStyle(.borderless)
                    .disabled(model.active || model.busy)
                }
            } else if let address = model.node?.address {
                Divider()
                HStack {
                    Text("Device address")
                    Spacer()
                    Text(address).monospacedDigit().foregroundStyle(detail).textSelection(.enabled)
                }
            }
            if model.provider == .tailscale && (model.backupReady || model.backupEnabled) {
                Divider()
                Toggle(isOn: Binding(get: { model.backupEnabled }, set: model.changeBackup)) {
                    Text("Use NetBird if Tailscale is offline").frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(model.busy)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let issue = model.issue { note(issue) }
                if model.usingBackup {
                    note("Using the NetBird backup. Disconnect to return to Tailscale.")
                } else if model.provider == .netBird {
                    if model.needsExitSetup {
                        Link("Open NetBird Peers", destination: TunnelModel.netBirdPeers).font(.callout)
                    } else if model.backupReady {
                        note("Switch back to Tailscale while disconnected to enable NetBird as a backup.")
                    } else if model.failure == nil {
                        note("Connect once through your home peer to make NetBird available as a backup.")
                    }
                    Link("Set up a NetBird exit node", destination: URL(string: "https://docs.netbird.io/use-cases/remote-access/exit-nodes")!)
                        .font(.callout)
                } else if model.backupReady || model.backupEnabled {
                    note("During a switch, traffic may briefly use the local network. Verify home internet and DNS before enabling backup.")
                } else if model.active {
                    note("Disconnect to change providers or home devices.")
                }
            }
        }
    }

    // A grouped Form owns a scroll view. Give AppKit the actual height of
    // all rows and help text, including warnings that can change at runtime.
    private func settingsGroup<Rows: View, Footer: View>(
        _ title: LocalizedStringKey,
        @ViewBuilder rows: () -> Rows,
        @ViewBuilder footer: () -> Footer
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 10)
            VStack(alignment: .leading, spacing: 8, content: rows)
                .padding(10)
                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
            footer().padding(.horizontal, 10)
        }
    }

    private func note(_ message: String) -> some View {
        Text(message)
            .font(.callout)
            .foregroundStyle(detail)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func warning(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            note(message)
        }
    }
}
