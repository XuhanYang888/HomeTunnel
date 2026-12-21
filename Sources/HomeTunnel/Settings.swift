import SwiftUI
import TunnelCore

// Disambiguate SwiftUI's property wrapper from the State macro in newer SDKs.
private typealias SettingsState<Value> = State<Value>

enum SettingsSection: String, CaseIterable, Identifiable {
    case general = "General"
    case connection = "Connection"
    case smart = "Smart Routing"
    case autoConnect = "Auto-Connect"
    case widgets = "Widgets"
    case diagnostics = "Diagnostics"

    var id: Self { self }
    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .connection: "house.fill"
        case .smart: "arrow.triangle.branch"
        case .autoConnect: "wifi"
        case .widgets: "rectangle.3.group.fill"
        case .diagnostics: "waveform.path.ecg"
        }
    }

    var color: Color {
        switch self {
        case .general: .gray
        case .connection: .blue
        case .smart: .indigo
        case .autoConnect: .teal
        case .widgets: .purple
        case .diagnostics: .green
        }
    }
}

struct SettingsView: View {
    static let size = NSSize(width: 720, height: 480)
    @SettingsState private var editingNetworks = false
    @ObservedObject var model: TunnelModel
    @ObservedObject var preferences: Preferences
    var heightLimit: CGFloat? = nil

    @Environment(\.colorSchemeContrast) private var contrast
    private var detail: Color { .primary.opacity(contrast == .increased ? 1 : 0.78) }

    var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: $preferences.section) { section in
                Label {
                    Text(section.rawValue)
                } icon: {
                    Image(systemName: section.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 23, height: 23)
                        .background(section.color.gradient, in: RoundedRectangle(cornerRadius: 6))
                }
                .fixedSize(horizontal: true, vertical: false)
                .padding(.vertical, 3)
                .tag(section)
            }
            .listStyle(.sidebar)
            .frame(minWidth: 196, idealWidth: 196)
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(min: 196, ideal: 196, max: 216)
        } detail: {
            ViewThatFits(in: .vertical) {
                contents
                ScrollView { contents }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .navigationTitle(preferences.section.rawValue)
        }
        .navigationSplitViewStyle(.automatic)
        .frame(width: Self.size.width, height: heightLimit ?? Self.size.height)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            preferences.login = Preferences.launchEnabled
        }
    }

    private var contents: some View {
        VStack(alignment: .leading, spacing: 18) {
            switch preferences.section {
            case .general: general
            case .connection: connection
            case .smart: smart
            case .autoConnect: autoConnect
            case .widgets: widgets
            case .diagnostics: DiagnosticsView(model: model)
            }
        }
        .toggleStyle(.switch)
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var general: some View {
        settingsGroup("Startup and shortcuts") {
            Toggle(isOn: Binding(get: { preferences.login }, set: { preferences.changeLogin($0) })) {
                Text("Launch at login").frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityLabel("Launch at login")
            .disabled(!Preferences.bundled)
            .help(Preferences.bundled ? "Launch HomeTunnel when you log in" : "Open HomeTunnel.app to manage login items")
            Divider()
            Toggle(isOn: Binding(get: { preferences.shortcutEnabled }, set: { preferences.changeShortcut($0) })) {
                HStack(spacing: 6) {
                    Text("Keyboard shortcut")
                    Text("⌃ ⌥ H").font(.body.weight(.medium)).foregroundStyle(detail)
                    Spacer()
                }
            }
            .accessibilityLabel("Toggle home routing with Control Option H")
        } footer: {
            if let error = preferences.error { warning(error) }
            note("Option-click the menu bar icon or use the shortcut to toggle the last routing mode.")
        }
        settingsGroup("Menu bar") {
            HStack {
                Text("Keep Awake").accessibilityHidden(true)
                Spacer()
                Picker("Keep Awake", selection: Binding(get: { model.awakeMode }, set: { model.chooseAwakeMode($0) })) {
                    ForEach(KeepAwake.Mode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 232)
                .help("Choose what stays awake when you turn on Keep Awake in the menu bar")
            }
            Divider()
            Toggle(isOn: $model.showIP) {
                Text("Show public IP address").frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityLabel("Show public IP address")
        } footer: {
            if let error = model.powerError { warning(error) }
            note("With Full Tunnel selected, showing your address checks ipify.org when you open the menu.")
        }
    }

    private var widgets: some View {
        VStack(spacing: 18) {
            HStack(spacing: 18) {
                ForEach([false, true], id: \.self) { coffee in
                    let sample = WidgetSnapshot(route: .smart, network: .tailscale,
                                                power: .off, updated: .now)
                    DesktopFace(face: WidgetFace(snapshot: sample, coffee: coffee, wide: false))
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity)
            settingsGroup("Show on Desktop") {
                HStack {
                    Text("Connection").accessibilityHidden(true)
                    Spacer()
                    Picker("Connection widget", selection: $preferences.connectionWidget) {
                        ForEach(DesktopSize.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 232)
                }
                Divider()
                Toggle(isOn: $preferences.awakeWidget) {
                    Text("Keep Awake").frame(maxWidth: .infinity, alignment: .leading)
                }.accessibilityLabel("Keep Awake widget")
            } footer: {
                note("Drag a widget to move it. Click to open the menu bar controls. These widgets stay on the desktop while HomeTunnel is running.")
            }
        }
    }

    private var autoConnect: some View {
        let names = model.wifiSettings.networks.names
        return settingsGroup("Wi-Fi networks") {
            Toggle(isOn: Binding(get: { model.automatic }, set: { model.automate($0) })) {
                Text("Connect on selected Wi-Fi networks").frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityLabel("Connect on selected Wi-Fi networks")
            .disabled(names.isEmpty || model.busy)
            Divider()
            HStack {
                Image(systemName: "wifi").foregroundStyle(detail).accessibilityHidden(true)
                Text(names.isEmpty ? "No networks selected" : names.count == 1 ? names[0] : "\(names.count) networks selected")
                    .lineLimit(1).truncationMode(.middle)
                    .help(names.count == 1 ? names[0] : "Choose which Wi-Fi networks connect through home")
                Spacer()
                Button(names.isEmpty ? "Choose Networks…" : "Edit Networks…") {
                    editingNetworks = true
                }
                .fixedSize()
                .disabled(model.busy)
                .sheet(isPresented: $editingNetworks) {
                    WiFiNetworksSheet(model: model)
                }
            }
        } footer: {
            if let message = model.wifiWarning {
                HStack(alignment: .firstTextBaseline) {
                    warning(message)
                    if model.automatic && model.wifiAccess == .undetermined {
                        Button("Allow Access…", action: model.requestWiFiAccess)
                            .buttonStyle(.link).fixedSize()
                    }
                }
            } else if model.wifiSettings.previouslyUsedAwayRule {
                note("The “when away” rule is off. Choose the Wi-Fi networks where you want HomeTunnel to connect.")
            } else if model.automatic {
                note("Automatic connections end when you join an unlisted Wi-Fi network. Manual connections stay on.")
            } else {
                note("Choose networks, then turn on Auto-Connect. macOS requires Location Services to read Wi-Fi names.")
            }
        }
    }

    private var connection: some View {
        settingsGroup("Routing preferences") {
            HStack {
                Text("Default mode").accessibilityHidden(true)
                Spacer()
                Picker("Routing", selection: Binding(get: { model.mode }, set: { model.chooseMode($0) })) {
                    ForEach(RoutingMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 232)
                .disabled(model.configurationLocked)
                .help(model.active ? "Choose Off to change the default here, or switch modes in the menu bar" : "Route all traffic or retry individual HTTPS connections")
            }
            Divider()
            HStack {
                Text("Provider").accessibilityHidden(true)
                Spacer()
                Picker("Provider", selection: Binding(get: { model.provider }, set: { model.chooseProvider($0) })) {
                    ForEach(Provider.allCases, id: \.self) { provider in
                        Text(provider.rawValue).tag(provider)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 196)
                .disabled(model.configurationLocked)
                Button(action: model.openProvider) {
                    Image(systemName: "arrow.up.forward.app").frame(width: 28, height: 28).contentShape(Rectangle())
                }.buttonStyle(.borderless)
                    .help("Open \(model.provider.rawValue)").accessibilityLabel("Open \(model.provider.rawValue)")
            }
            Divider()
            let label = model.provider == .tailscale ? "Home device" : "Exit network"
            HStack {
                Text(label).accessibilityHidden(true).fixedSize()
                Spacer()
                Picker(label, selection: Binding(get: { model.homeID ?? "" }, set: { model.select($0) })) {
                    if model.node == nil { Text("Choose an exit").tag(model.homeID ?? "") }
                    ForEach(model.status?.nodes ?? []) { node in
                        Text(node.name).tag(node.id)
                    }
                }
                .labelsHidden().frame(maxWidth: 240, alignment: .trailing).buttonStyle(.borderless)
                .disabled(model.configurationLocked || model.status?.nodes.isEmpty != false)
            }
            if model.provider == .netBird, let peers = model.status?.peers, !peers.isEmpty {
                Divider()
                HStack {
                    Text("Home peer").accessibilityHidden(true)
                    Spacer()
                    Picker("Home peer", selection: Binding(get: { model.peerID ?? "" }, set: { model.choosePeer($0) })) {
                        if !peers.contains(where: { $0.id == model.peerID }) {
                            Text("Choose a peer").tag(model.peerID ?? "")
                        }
                        ForEach(peers) { peer in
                            Text("\(peer.name) · \(peer.address)").tag(peer.id)
                        }
                    }
                    .labelsHidden().frame(maxWidth: 275, alignment: .trailing).buttonStyle(.borderless)
                    .disabled(model.configurationLocked)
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
                Toggle(isOn: Binding(get: { model.backupEnabled }, set: { model.changeBackup($0) })) {
                    Text("Use NetBird if Tailscale is offline").frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityLabel("Use NetBird if Tailscale is offline")
                .disabled(model.busy)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let issue = model.issue { note(issue) }
                note("Auto-Connect and the shortcut use your last mode. Switch modes anytime in the menu bar.")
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
                    note(model.active ? "Choose Off in the menu bar to change providers or home devices." : "During a switch, traffic may briefly use the local network. Verify home internet and DNS before enabling backup.")
                } else if model.active {
                    note("Choose Off in the menu bar to change providers or home devices.")
                }
            }
        }
    }

    private var smart: some View {
        settingsGroup("Home Mac") {
            HStack {
                Text("Home Mac username").accessibilityHidden(true).fixedSize()
                Spacer()
                TextField("Account name", text: Binding(get: { model.sshUser }, set: { model.setSSHUser($0) }))
                    .frame(width: 196).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Home Mac SSH username")
                    .autocorrectionDisabled()
                    .disabled(model.configurationLocked)
            }
            if model.provider == .tailscale {
                Divider()
                Toggle(isOn: Binding(get: { model.repairsHomeDNS }, set: { model.setHomeDNSRepair($0) })) {
                    Text("Automatically repair home DNS").frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityLabel("Automatically repair home DNS")
                .disabled(model.configurationLocked || model.homeID == nil)
                .help("Disconnect to change DNS repair for this home Mac")
            }
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                if model.configurationLocked { note("Choose Off in the menu bar to change these settings.") }
                note("Smart Routing tries Wi-Fi first. Slow or failed HTTPS connections can retry through your home Mac using a temporary Wi-Fi proxy.")
                note("Enable Remote Login on your home Mac and set up a trusted SSH key and Python 3.")
                if model.provider == .tailscale {
                    note("Automatic repair briefly turns Tailscale DNS off and back on over SSH. This affects all apps on the home Mac.")
                }
            }
        }
    }

    private func settingsGroup<Rows: View, Footer: View>(
        _ title: LocalizedStringKey,
        @ViewBuilder rows: () -> Rows,
        @ViewBuilder footer: () -> Footer
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 10)
            VStack(alignment: .leading, spacing: 10, content: rows)
                .padding(14)
                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 5, content: footer).padding(.horizontal, 10)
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
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            note(message)
        }
    }
}

struct WiFiNetworksSheet: View {
    @ObservedObject var model: TunnelModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var contrast
    @SettingsState private var draft: WiFiNetworks
    @SettingsState private var name = ""
    @SettingsState private var captureError: String?
    @SettingsState private var reading = false

    init(model: TunnelModel) {
        self.model = model
        _draft = SettingsState(initialValue: model.wifiSettings.networks)
    }

    private var detail: Color { .primary.opacity(contrast == .increased ? 1 : 0.78) }
    private var nameError: String? {
        if name.isEmpty { return nil }
        if name.utf8.count > 32 { return "Wi-Fi names can contain up to 32 bytes. Try a shorter name." }
        if !WiFiNetworks.valid(name) { return "Enter a valid Wi-Fi name." }
        return draft.contains(name) ? "This network is already in the list." : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Wi-Fi Networks").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Add Current Network", action: addCurrent)
                    .disabled(reading)
                    .help("Use Location Services to read the current Wi-Fi name")
            }
            Text("Add the Wi-Fi you’re using or enter its exact name. Network names stay on this Mac.")
                .foregroundStyle(detail).fixedSize(horizontal: false, vertical: true)
            networkList
            HStack {
                TextField("Network name", text: $name)
                    .accessibilityLabel("Wi-Fi network name")
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .onChange(of: name) { captureError = nil }
                Button("Add") {
                    if draft.add(name) { name = "" }
                }
                .keyboardShortcut(name.isEmpty ? nil : .defaultAction)
                .disabled(name.isEmpty || nameError != nil)
            }
            if let error = captureError ?? nameError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            } else if model.automatic && draft.names.isEmpty {
                Text("Removing all networks turns off Auto-Connect.")
                    .font(.callout).foregroundStyle(detail)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    model.chooseNetworks(draft)
                    dismiss()
                }
                .keyboardShortcut(name.isEmpty ? .defaultAction : nil)
                .disabled(reading || model.busy || !name.isEmpty || draft == model.wifiSettings.networks)
            }
        }
        .padding(20)
        .frame(width: 424)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var networkList: some View {
        ScrollViewReader { scroll in
            List {
                ForEach(draft.names, id: \.networkID) { network in
                    HStack {
                        Image(systemName: "wifi").foregroundStyle(detail).accessibilityHidden(true)
                        Text(network).lineLimit(1).truncationMode(.middle).help(network)
                        Spacer()
                        Button {
                            draft.remove(network)
                            captureError = nil
                        } label: {
                            Image(systemName: "minus.circle").frame(width: 28, height: 28).contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(network)")
                        .help("Remove \(network)")
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .overlay {
                if draft.names.isEmpty {
                    Text("No networks selected").foregroundStyle(detail)
                }
            }
            .onChange(of: draft) { old, new in
                if new.names.count > old.names.count, let added = new.names.last {
                    scroll.scrollTo(added.networkID)
                }
            }
        }
        .frame(height: 164)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
        .accessibilityLabel("Selected Wi-Fi networks")
    }

    private func addCurrent() {
        reading = true
        captureError = nil
        model.readCurrentNetwork { current in
            reading = false
            guard let current, WiFiNetworks.valid(current) else {
                captureError = model.wifiAccess.message
                return
            }
            if !draft.add(current) { captureError = "The current network is already in the list." }
            if name.utf8.elementsEqual(current.utf8) { name = "" }
        }
    }
}

private extension String {
    var networkID: Data { Data(utf8) }
}
