import AppKit
import Network
import OSLog
import TunnelCore

@MainActor
final class TunnelModel: ObservableObject {
    private static let log = Logger(subsystem: "app.hometunnel.mac", category: "connection")
    @Published private(set) var status: Status?
    @Published private(set) var homeID = UserDefaults.standard.string(forKey: "node")
    @Published private(set) var switching: Bool?
    @Published private(set) var failure: String?
    @Published private(set) var commandError: String?
    @Published private(set) var latency: String?
    @Published private(set) var address = AddressReading()
    var ip: String? { address.value }
    @Published private(set) var homeWiFi = UserDefaults.standard.string(forKey: "homeWiFi")
    @Published private(set) var automatic = UserDefaults.standard.bool(forKey: "automation")
    @Published private(set) var wifiWarning: String?
    @Published var showIP = UserDefaults.standard.object(forKey: "showIP") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showIP, forKey: "showIP")
            if showIP { checkIP() } else { clearIP() }
        }
    }

    let preferences = Preferences()
    private let client = Tailscale()
    private let wifi = WiFi()
    private let monitor = NWPathMonitor()
    private var policy = WiFiPolicy()
    private var open = false
    private var settingsOpen = false
    private var periodic: Task<Void, Never>?
    private var networkChange: Task<Void, Never>?
    private var ipTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var revision = 0
    private var refreshing = false
    private var lastPing = Date.distantPast
    private var receivedInitialPath = false

    var node: Node? { status?.home(savedID: homeID) }
    var active: Bool { homeID != nil && status?.activeID == homeID }
    var interrupted: Bool { active && node?.online != true }
    var otherNode: Bool { status?.activeID != nil && !active }
    var busy: Bool { switching != nil }
    var canToggle: Bool {
        !busy && !otherNode && (active || (node?.available == true && node?.online == true))
    }
    var issue: String? {
        if let failure { return failure }
        guard status != nil else { return nil }
        if otherNode { return "Another exit node is active. Turn it off in Tailscale to use HomeTunnel." }
        if interrupted { return "Your home device is offline. Turn off the switch to use this network." }
        if let commandError { return commandError }
        if node?.available != true {
            return status?.nodes.isEmpty == true ? "Enable and approve an exit node in Tailscale." : "Choose a home device in Settings."
        }
        if node?.online != true { return "Your home device is offline." }
        return nil
    }
    var title: String {
        if let switching { return switching ? "Connecting…" : "Disconnecting…" }
        if failure != nil { return "Unavailable" }
        if otherNode { return "Other exit node" }
        if status == nil { return "Checking…" }
        if active { return interrupted ? "Interrupted" : "Connected" }
        return "Disconnected"
    }

    func start() {
        if UserDefaults.standard.bool(forKey: "shortcut") { preferences.changeShortcut(true) }
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.receivedInitialPath { self.networkChanged() }
                self.receivedInitialPath = true
            }
        }
        monitor.start(queue: DispatchQueue(label: "HomeTunnel.network"))
        schedule()
    }

    func networkChanged() {
        networkChange?.cancel()
        clearIP()
        clearPing()
        networkChange = Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            networkChange = nil
            schedule()
        }
    }

    func setVisible(_ visible: Bool, settings: Bool = false) {
        if settings { settingsOpen = visible }
        else {
            open = visible
            if visible {
                if address.needsRefresh() || address.state == .failed { clearIP() }
                if Date().timeIntervalSince(lastPing) > 10 { clearPing() }
            } else {
                // Stop work when hidden without flashing empty rows on quick reopens.
                ipTask?.cancel()
                ipTask = nil
                pingTask?.cancel()
                pingTask = nil
            }
        }
        schedule()
    }

    func schedule() {
        periodic?.cancel()
        periodic = Task {
            while !Task.isCancelled {
                await refresh()
                let delay = open || settingsOpen ? 5 : (automatic ? 10 : 45)
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private func refresh() async {
        guard !busy, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let version = revision
        do {
            let latest = try await client.status()
            guard version == revision else { return }
            apply(latest)
            if automatic { updateAutomation() }
        } catch {
            guard version == revision else { return }
            if status != nil { clearIP(); clearPing() }
            status = nil
            failure = error.localizedDescription
        }
        if open && !busy { measure() }
    }

    private func apply(_ latest: Status) {
        let firstReading = status == nil
        if homeID == nil, let single = latest.home(savedID: nil) { select(single.id) }
        let routeChanged = status?.activeID != latest.activeID
        let wasInterrupted = interrupted
        if routeChanged { commandError = nil }
        if failure != nil { failure = nil }
        if status != latest { status = latest }
        if firstReading {
            Self.log.notice("Tailscale status loaded. Home device found: \(self.node != nil, privacy: .public)")
        }
        if routeChanged || wasInterrupted != interrupted { clearIP() }
        if node?.online != true { clearPing() }
    }

    func select(_ id: String) {
        guard !active, !busy else { return }
        homeID = id
        UserDefaults.standard.set(id, forKey: "node")
        commandError = nil
        clearPing()
        policy = WiFiPolicy()
    }

    func toggle() {
        guard canToggle else { schedule(); return }
        if automatic { policy.manualChange(on: wifi.current) }
        change(to: !active)
    }

    private func change(to enabled: Bool) {
        guard !busy, let id = homeID else { return }
        revision += 1
        switching = enabled
        commandError = nil
        clearIP()
        Task {
            do {
                let confirmed = try await client.set(enabled, id: id)
                apply(confirmed)
            } catch {
                commandError = error.localizedDescription
            }
            switching = nil
            if open && commandError == nil { measure() }
            schedule()
        }
    }

    func retry() {
        commandError = nil
        schedule()
    }

    private func clearPing() {
        pingTask?.cancel()
        pingTask = nil
        if latency != nil { latency = nil }
        lastPing = .distantPast
    }

    private func measure() {
        guard networkChange == nil else { return }
        if let node, node.online, pingTask == nil, Date().timeIntervalSince(lastPing) >= 4 {
            pingTask = Task {
                let result = await client.latency(to: node)
                guard !Task.isCancelled else { return }
                if latency != result { latency = result }
                lastPing = Date()
                pingTask = nil
            }
        } else if node?.online != true { clearPing() }
        if address.needsRefresh() { checkIP() }
    }

    private func clearIP() {
        ipTask?.cancel()
        ipTask = nil
        if address != AddressReading() { address = AddressReading() }
    }

    func checkIP() {
        guard open, showIP, !interrupted, ipTask == nil, !busy, networkChange == nil else { return }
        address.begin()
        ipTask = Task {
            let result = try? await Tailscale.publicIP()
            guard !Task.isCancelled else { return }
            address.finish(result)
            ipTask = nil
        }
    }

    func saveWiFi() {
        wifi.capture { [weak self] ssid in
            guard let self else { return }
            guard let ssid, !ssid.isEmpty else {
                wifiWarning = "Connect to Wi-Fi and allow HomeTunnel in System Settings → Privacy & Security → Location Services."
                return
            }
            homeWiFi = ssid
            UserDefaults.standard.set(ssid, forKey: "homeWiFi")
            wifiWarning = nil
            policy = WiFiPolicy()
            schedule()
        }
    }

    func forgetWiFi() {
        automate(false)
        homeWiFi = nil
        UserDefaults.standard.removeObject(forKey: "homeWiFi")
    }

    func automate(_ enabled: Bool) {
        automatic = enabled && homeWiFi != nil
        UserDefaults.standard.set(automatic, forKey: "automation")
        wifiWarning = nil
        policy = WiFiPolicy()
        schedule()
    }

    private func updateAutomation() {
        guard let homeWiFi else { return }
        let current = wifi.current
        wifiWarning = current == nil ? "Waiting for a readable Wi-Fi name. Check Location Services if this persists." : nil
        guard let desired = policy.observe(ssid: current, home: homeWiFi, routable: canToggle),
              active != desired else { return }
        change(to: desired)
    }
}

#if DEBUG
extension TunnelModel {
    func preview(active: Bool) {
        homeID = "sample"
        let json = """
        {"BackendState":"Running","Peer":{"sample":{"ID":"sample","HostName":"Mac mini","TailscaleIPs":["100.64.0.1"],"Online":true,"ExitNodeOption":true,"ExitNode":\(active)}}}
        """
        status = try! Status(data: Data(json.utf8))
        address.finish("203.0.113.42")
        latency = "18 ms"
    }

}
#endif
