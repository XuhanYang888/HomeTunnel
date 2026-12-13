import SwiftUI
import TunnelCore

struct SettingsView: View {
    @ObservedObject var model: TunnelModel
    @ObservedObject var preferences: Preferences

    @Environment(\.colorSchemeContrast) private var contrast
    private var detail: Color { .primary.opacity(contrast == .increased ? 1 : 0.78) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            settingsGroup("Connection") {
                HStack {
                    Text("Home device").fixedSize()
                    Spacer()
                    Picker("Home device", selection: Binding(get: { model.homeID ?? "" }, set: { model.select($0) })) {
                        if model.node == nil { Text("Choose an exit node").tag(model.homeID ?? "") }
                        ForEach(model.status?.nodes ?? []) { node in
                            Text(node.name + (node.online ? "" : " (Offline)")).tag(node.id)
                        }
                    }
                    .labelsHidden()
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 240, alignment: .trailing)
                    .buttonStyle(.borderless)
                    .disabled(model.busy || model.active || model.status?.nodes.isEmpty != false)
                }
                Divider()
                HStack(spacing: 8) {
                    Text("Tailscale")
                    Spacer()
                    if let address = model.node?.address {
                        Text(address).monospacedDigit().foregroundStyle(detail).textSelection(.enabled)
                    }
                    Button { NSWorkspace.shared.open(Tailscale.app) } label: {
                        Image(systemName: "arrow.up.forward.app").frame(width: 28, height: 28).contentShape(Rectangle())
                    }.buttonStyle(.borderless).help("Open Tailscale").accessibilityLabel("Open Tailscale")
                }
            } footer: {
                if let issue = model.issue { note(issue) }
                else if model.active { note("Disconnect to change your home device.") }
            }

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
