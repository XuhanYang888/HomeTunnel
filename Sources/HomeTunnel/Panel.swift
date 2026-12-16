import SwiftUI
import TunnelCore

enum PanelLayout {
    static let inset: CGFloat = 8
    static let width: CGFloat = 312
    // The native frame supplies the radius at runtime on macOS 26 and later.
    static let previewRadius: CGFloat = 20
    static let fallbackRadius = previewRadius - inset
}

struct Panel: View {
    @ObservedObject var model: TunnelModel
    let settings: () -> Void

    private func openSection(_ section: SettingsSection) {
        model.preferences.section = section
        settings()
    }
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @PanelState private var copied = false

    private var detail: Color { .primary.opacity(contrast == .increased ? 1 : 0.78) }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let issue = model.issue ?? model.automationWarning {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                    Text(issue).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if model.proxyError != nil || model.disconnectPending {
                        Button("Retry") { model.retry() }.disabled(model.busy)
                    } else if model.issue == nil || model.gatewayAlert != nil {
                        Button("Settings…") { openSection(model.automationWarning != nil ? .autoConnect : .connection) }
                    } else if model.needsExitSetup {
                        Link("Set Up", destination: TunnelModel.netBirdPeers)
                    } else if model.failure != nil || model.otherNode || model.status?.nodes.isEmpty == true {
                        Button(model.provider.installed ? "Open" : "Install", action: model.openProvider)
                    } else if model.commandError != nil || model.dnsError != nil {
                        Button("Refresh") { model.retry() }
                    }
                }
                .buttonStyle(.link).font(.callout).padding(.horizontal, 14).padding(.top, 12)
            }
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    symbol("macmini")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(model.deviceName)
                            .lineLimit(1).truncationMode(.middle)
                            .help(model.deviceName)
                        if model.provider == .netBird || model.backupEnabled {
                            Text(model.usingBackup ? "NetBird backup" : model.provider.rawValue)
                                .font(.caption).foregroundStyle(detail)
                        }
                    }
                    Spacer(minLength: 4)
                    if let node = model.node {
                        let detailText = node.online ? model.latency ?? "Online" : (model.onDemand ? "On demand" : "Offline")
                        Text(detailText)
                            .monospacedDigit().foregroundStyle(detail)
                            .fixedSize()
                            .help("Round-trip time to \(node.name)")
                            .accessibilityLabel(node.online && model.latency != nil ? "Latency" : "Device status")
                            .accessibilityValue(detailText)
                    } else if model.status != nil && model.status?.nodes.isEmpty == false && !model.active {
                        Button("Choose…") { openSection(.connection) }.buttonStyle(.link).frame(minHeight: 28)
                    } else {
                        Text(model.status == nil && model.failure == nil ? "Checking…" : "Unavailable")
                            .foregroundStyle(detail)
                    }
                }
                .padding(.trailing, 8).frame(minHeight: 38)
                if model.mode == .smart {
                    HStack(spacing: 10) {
                        symbol("arrow.triangle.branch")
                        Text("TLS replies via home")
                        Spacer()
                        Text(model.active ? String(model.homeConnections) : "—")
                            .monospacedDigit().foregroundStyle(detail)
                    }
                    .padding(.trailing, 8).frame(minHeight: 38)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("TLS replies via home")
                    .accessibilityValue(model.active ? String(model.homeConnections) : "Inactive")
                    .help("Counts initial TLS replies through home across all apps. A reply does not guarantee a page loaded.")
                } else if model.showIP {
                    HStack(spacing: 10) {
                        symbol("globe")
                        Text("Public IP")
                        Spacer(minLength: 2)
                        if model.interrupted || model.reconnecting || model.failure != nil || model.disconnectPending || model.otherNode {
                            Text("Unavailable").foregroundStyle(detail).padding(.trailing, 8)
                        } else if let ip = model.ip {
                            Button {
                                NSPasteboard.general.clearContents()
                                copied = NSPasteboard.general.setString(ip, forType: .string)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(ip).monospacedDigit()
                                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                        .font(.callout).frame(width: 14)
                                        .foregroundStyle(copied ? Color.green : detail)
                                }
                                .foregroundStyle(detail)
                            }
                            .buttonStyle(PanelButtonStyle())
                            .help(copied ? "Copied" : "Copy public IP address")
                            .accessibilityLabel(copied ? "Copied public IP" : "Copy public IP")
                            .accessibilityValue(ip)
                            .task(id: copied) {
                                guard copied else { return }
                                try? await Task.sleep(for: .seconds(1.5))
                                if !Task.isCancelled { copied = false }
                            }
                        } else if model.address.state == .failed {
                            Button("Check Again") { model.checkIP() }.buttonStyle(PanelButtonStyle()).foregroundStyle(.link)
                        } else {
                            Text("Checking…").foregroundStyle(detail).padding(.trailing, 8)
                        }
                    }
                    .frame(minHeight: 38)
                } else {
                    HStack(spacing: 10) {
                        symbol("network")
                        Text(model.active ? "IPv4 route" : "Default mode")
                        Spacer()
                        Text(model.active ? (model.routeVerified ? "Verified" : "Unverified") : model.mode.rawValue)
                            .foregroundStyle(detail)
                    }
                    .padding(.trailing, 8).frame(minHeight: 38)
                    .accessibilityElement(children: .combine)
                }
                HStack(spacing: 10) {
                    symbol(model.awake ? "cup.and.saucer.fill" : "cup.and.saucer")
                    Text("Keep Awake").accessibilityHidden(true)
                    Spacer()
                    Toggle("Keep Awake", isOn: Binding(get: { model.awake }, set: { model.keepAwake($0) }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
                    .tint(.accentColor)
                    .background {
                        if model.awake { Capsule().fill(Color.accentColor).padding(1).allowsHitTesting(false) }
                    }
                    .accessibilityLabel("Keep Awake")
                    .accessibilityHint(model.awakeMode.help)
                    .help(model.awakeMode.help)
                }
                .padding(.trailing, 8).frame(minHeight: 38)
                if let message = model.powerError {
                    Text(message).font(.callout).foregroundStyle(detail)
                        .fixedSize(horizontal: false, vertical: true).padding(.bottom, 6)
                }
            }
            .padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 5)
            Divider().padding(.horizontal, 14)
            HStack(spacing: 0) {
                Button(action: settings) {
                    HStack(spacing: 10) {
                        symbol("gearshape")
                        Text("Settings…")
                    }
                }
                .keyboardShortcut(",")
                Spacer()
                Button("Diagnostics…") { openSection(.diagnostics) }
                Spacer()
                Button { NSApp.terminate(nil) } label: { Text("Quit") }
                    .keyboardShortcut("q")
                    .help(model.mode == .smart ? "Quit HomeTunnel and stop Smart Routing and Keep Awake" : "Quit HomeTunnel, stop Keep Awake and leave routing unchanged")
            }
            .foregroundStyle(detail)
            .buttonStyle(PanelButtonStyle())
            .padding(.horizontal, 6).padding(.top, 5)
        }
        .font(.body)
        .frame(width: PanelLayout.width)
        .padding(PanelLayout.inset)
        .onChange(of: model.ip) { copied = false }
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 15)).foregroundStyle(detail).frame(width: 20).accessibilityHidden(true)
    }

    private var header: some View {
        let connected = model.active && !model.interrupted && !model.busy && !model.reconnecting && !model.disconnectPending
        let dark = connected || scheme == .dark
        let ink: Color = dark ? .white : Color(red: 0.06, green: 0.16, blue: 0.30)
        return ZStack(alignment: .top) {
            Landscape(night: false)
            Landscape(night: true)
                .opacity(connected ? 1 : 0)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: connected)
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("HomeTunnel").font(.system(size: 19, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    HStack(spacing: 6) {
                        Text(model.title).font(.body.weight(.medium))
                        if model.busy || model.reconnecting || model.checkingHomeDNS { ProgressView().controlSize(.mini).tint(ink).accessibilityHidden(true) }
                    }
                    if model.mayGoDirect {
                        Text("Traffic may go direct").font(.caption)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(ink)
                Spacer()
            }
            .padding(.horizontal, 16).padding(.top, 14)
        }
        .frame(height: 180)
        .overlay(alignment: .bottom) {
            RouteControl(model: model)
                .padding(.horizontal, 12).padding(.bottom, 12)
        }
        .clipShape(artworkShape)
    }

    private var artworkShape: AnyShape {
        if #available(macOS 26, *) {
            // Propagate the top corners to the bottom of the landscape as well.
            return AnyShape(ConcentricRectangle(corners: .concentric, isUniform: true))
        }
        return AnyShape(RoundedRectangle(cornerRadius: PanelLayout.fallbackRadius, style: .continuous))
    }
}

private struct RouteControl: View {
    @ObservedObject var model: TunnelModel
    @Namespace private var highlight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 0) {
            ForEach(MenuRoute.allCases, id: \.self) { route in
                let selected = model.menuRoute == route
                let enabled = model.canSelectRoute(route)
                Button {
                    model.selectRoute(route)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: icon(route)).imageScale(.small)
                        Text(route.rawValue)
                    }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(selected ? Color.black : Color.white)
                    .frame(maxWidth: .infinity, minHeight: 30)
                    .background {
                        if selected {
                            Capsule().fill(.white).matchedGeometryEffect(id: "mode", in: highlight)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!selected && !enabled)
                .help(hint(route))
                .accessibilityLabel(route.rawValue)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityHint(hint(route))
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: model.menuRoute)
        .padding(4)
        .modifier(RouteMaterial(opaque: reduceTransparency || contrast == .increased))
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Routing mode")
    }

    private func icon(_ route: MenuRoute) -> String {
        switch route {
        case .off: "power"
        case .full: "house.fill"
        case .smart: "arrow.triangle.branch"
        }
    }

    private func hint(_ route: MenuRoute) -> String {
        switch route {
        case .off: "Stop routing through home or cancel a connection."
        case .full: "Use the home exit for internet traffic."
        case .smart: "Try home for slow or failed HTTPS connections."
        }
    }
}

private struct RouteMaterial: ViewModifier {
    let opaque: Bool

    // AppKit bitmap caching cannot composite a live glass layer.
    private var bitmapPreview: Bool {
        #if DEBUG
        CommandLine.arguments.contains("--preview")
        #else
        false
        #endif
    }

    @ViewBuilder func body(content: Content) -> some View {
        if opaque || bitmapPreview {
            content.background(.black, in: Capsule())
        } else if #available(macOS 26.0, *) {
            content.glassEffect(.regular.tint(.black.opacity(0.26)), in: .capsule)
        } else {
            content.background(.regularMaterial, in: Capsule())
        }
    }
}

private struct PanelButtonStyle: ButtonStyle {
    @PanelState private var over = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 8).frame(minHeight: 30)
            .background(.primary.opacity(configuration.isPressed ? 0.14 : (over ? 0.075 : 0)),
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle()).onHover { over = $0 }
    }
}

// Disambiguate the property wrapper from the newer SDK's State macro.
private typealias PanelState<Value> = State<Value>
