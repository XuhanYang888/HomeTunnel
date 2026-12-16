import SwiftUI
import TunnelCore

private typealias DiagnosticState<Value> = State<Value>

struct DiagnosticsView: View {
    @ObservedObject var model: TunnelModel
    @DiagnosticState private var showingHistory = false
    @DiagnosticState private var name = ""
    @DiagnosticState private var running = false
    @DiagnosticState private var responses: [Website.Response] = []
    @DiagnosticState private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Connection health").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Repair History…") { showingHistory = true }
                    .sheet(isPresented: $showingHistory) { RepairHistory(model: model) }
            }
            .padding(.horizontal, 10)
            VStack(spacing: 9) {
                row("network", model.provider.rawValue + (model.usingBackup ? " backup" : ""), model.title)
                Divider()
                row("macmini", model.deviceName, deviceState)
                if model.active {
                    Divider()
                    row(model.mode == .smart ? "lock.shield" : "point.3.connected.trianglepath.dotted",
                        model.mode == .smart ? "SSH relay and proxy" : "IPv4 exit",
                        model.routeVerified ? "Verified" : "Unverified")
                    if model.mode == .smart {
                        Divider()
                        row("globe", "Home DNS", model.routeVerified ? resolver : "Unknown")
                    }
                }
            }
            .padding(14)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
            if let issue = model.issue ?? model.automationWarning {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
            }
        }
        VStack(alignment: .leading, spacing: 8) {
            Text("Test a website").font(.headline).accessibilityAddTraits(.isHeader).padding(.horizontal, 10)
            VStack(spacing: 9) {
                HStack {
                    TextField("example.com", text: $name)
                        .accessibilityLabel("Website hostname")
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .disabled(running)
                        .onSubmit(test)
                    if running { ProgressView().controlSize(.small) }
                    Button("Test", action: test)
                        .disabled(running || name.isEmpty || !model.canTestWebsite)
                }
                if let error {
                    Text(error).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(responses, id: \.path) { response in
                    Divider()
                    if let code = response.code, let ms = response.milliseconds {
                        row(code < 400 ? "checkmark.circle" : "exclamationmark.circle",
                            response.path.rawValue, "HTTP \(code) · \(ms) ms")
                    } else {
                        row("xmark.circle", response.path.rawValue, "No HTTPS response")
                    }
                }
            }
            .padding(14)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
            Text(explanation).foregroundStyle(.secondary).font(.callout)
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 10)
        }
        .onDisappear { reset() }
        .onChange(of: name) { reset() }
        .onChange(of: model.menuRoute) { reset() }
        .onChange(of: model.networkRevision) { reset() }
        .task(id: running) {
            guard running else { return }
            defer { if !Task.isCancelled { running = false } }
            guard let site = Website(name) else {
                error = "Enter a public hostname without a URL, port or path."
                return
            }
            do {
                let results = try await model.testWebsite(site)
                if !Task.isCancelled { responses = results }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private var explanation: String {
        let path = switch model.menuRoute {
        case .smart: "Compares direct and home HTTPS replies."
        case .full: "Checks HTTPS through the current IPv4 exit."
        case .off: "Checks direct HTTPS. Choose Smart to compare it with home."
        }
        return path + " Tests one host without cookies or redirects. A reply doesn’t guarantee the full page loads."
    }

    private func reset() {
        running = false
        responses = []
        error = nil
    }

    private func test() {
        guard !running, !name.isEmpty, model.canTestWebsite else { return }
        reset()
        running = true
    }

    private var deviceState: String {
        guard let node = model.node else { return model.failure != nil ? "Unavailable" : "Unknown" }
        return node.online ? model.latency ?? "Online" : model.onDemand ? "On demand" : "Offline"
    }

    private var resolver: String {
        switch model.homeDNS {
        case .ready: "Responding"
        case .checking: "Checking…"
        case .repairing: "Repairing…"
        case .unavailable: "Unavailable"
        case .restoreFailed: "Restore failed"
        }
    }

    private func row(_ icon: String, _ name: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 18).accessibilityHidden(true)
            Text(name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Text(value).monospacedDigit().foregroundStyle(.secondary).fixedSize()
        }
        .accessibilityElement(children: .combine)
    }
}

private struct RepairHistory: View {
    @ObservedObject var model: TunnelModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Repair History").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text("The last 20 recovery events since launch. Closing HomeTunnel clears this history.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List(model.history) { entry in
                HStack {
                    Text(entry.action.rawValue)
                    Spacer()
                    Text(entry.date, style: .time).foregroundStyle(.secondary).monospacedDigit()
                        .help(entry.date.formatted())
                }
                .accessibilityElement(children: .combine)
            }
            .overlay {
                if model.history.isEmpty { Text("No repairs this session").foregroundStyle(.secondary) }
            }
            HStack {
                Button("Clear History") { model.clearHistory() }.disabled(model.history.isEmpty)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: 414, height: 295)
        .padding(20)
    }
}
