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
                        Button("Settings…", action: settings)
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
                        Button("Choose…", action: settings).buttonStyle(.link).frame(minHeight: 28)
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
                    .accessibilityHint("Prevents idle sleep until switched off or HomeTunnel quits. The display can still sleep.")
                    .help("Prevent idle sleep until switched off or HomeTunnel quits. The display can still sleep.")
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
        let switchColor: Color = connected ? .green : .orange
        let requested = model.reconnecting || (model.switching ?? model.active)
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
                Toggle("Route internet through home", isOn: Binding(get: { requested }, set: { value in
                    if value != requested { model.toggle() }
                }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.regular)
                    .tint(switchColor)
                    // AppKit desaturates a switch before the menu becomes key.
                    // Keep the on track legible while preserving native keyboard and drag handling.
                    .background {
                        if requested {
                            Capsule().fill(switchColor).padding(1).allowsHitTesting(false)
                        }
                    }
                    .frame(height: 44)
                    .contentShape(Rectangle())
                    .disabled(!model.canToggle && model.switching != true)
                    .help(model.switching == true || model.reconnecting ? "Cancel connection" : (model.mode == .smart ?
                        "Toggle Smart Routing for HTTPS connections" : (model.active ? "Stop routing through home" : "Route internet through home")))
                    .accessibilityLabel(model.mode == .smart ? "Smart Routing" : "Route internet through home")
                    .accessibilityValue(model.mayGoDirect ? "\(model.title). Traffic may go direct." : model.title)
                    .accessibilityHint(model.switching == true || model.reconnecting ? "Cancels the connection attempt." :
                        (model.mode == .smart ? "Tries home when a direct HTTPS connection fails." : "Changes the internet route for this Mac."))
            }
            .padding(.horizontal, 16).padding(.top, 14)
        }
        .frame(height: 144)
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
