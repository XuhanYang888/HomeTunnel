import AppKit
import Network
import TunnelCore

@MainActor
final class TunnelModel: ObservableObject {
    @Published private(set) var status: Status?
    @Published private(set) var provider: Provider
    @Published private(set) var usingBackup: Bool
    @Published private(set) var homeID: String?
    @Published private(set) var peerID = UserDefaults.standard.string(forKey: "netBirdPeer")
    @Published private(set) var backupEnabled = UserDefaults.standard.bool(forKey: "backup")
    @Published private(set) var routeVerified = false
    @Published private(set) var awake = false
    @Published private(set) var powerError: String?
    private let power = KeepAwake()
    private var router: Routing { Routing(peerID: peerID) }
    private var ownsRoute = false
    private var fallbackAttempted = false
    private var transition: Task<Void, Never>?
    private var sleeping = false
    private var stopping = false
    @Published private(set) var dnsError: String?
    private var physicalInterfaces: Set<String> = []
    private var lastNetworkName: String?

    init() {
        let defaults = UserDefaults.standard
        // The process might have exited between switching DNS and recording
        // the successful handoff. Inspect that exit before resuming automation.
        let managed = Routing.managedNetBirdExit
        let backup = defaults.bool(forKey: "usingBackup") ||
            (managed != nil && managed == defaults.string(forKey: "netBirdExit") &&
             defaults.string(forKey: "provider") != Provider.netBird.rawValue)
        usingBackup = backup
        let initial = backup ? Provider.netBird : Provider(rawValue: defaults.string(forKey: "provider") ?? "") ?? .tailscale
        provider = initial
        homeID = defaults.string(forKey: Self.nodeKey(initial))
    }

    private static func nodeKey(_ provider: Provider) -> String {
        provider == .tailscale ? "node" : "netBirdExit"
    }

    var backupReady: Bool {
        let defaults = UserDefaults.standard
        guard let peerID, let exit = defaults.string(forKey: "netBirdExit") else { return false }
        return defaults.stringArray(forKey: "testedExit") == [exit, peerID]
    }
    private var backupID: String? {
        guard provider == .tailscale, backupEnabled, backupReady else { return nil }
        return UserDefaults.standard.string(forKey: "netBirdExit")
    }

    func changeBackup(_ enabled: Bool) {
        guard !busy, !enabled || backupReady else { return }
        backupEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "backup")
    }

    func keepAwake(_ enabled: Bool) {
        powerError = power.set(enabled) ? nil : "macOS couldn’t change Keep Awake. Try again."
        awake = power.enabled
    }

    var needsExitSetup: Bool { provider == .netBird && status?.nodes.isEmpty == true }
    static let netBirdPeers = URL(string: "https://app.netbird.io/peers")!

    func openProvider() {
        let download = provider == .netBird ? "https://netbird.io/download" : "https://tailscale.com/download/mac"
        let app = provider.app
        NSWorkspace.shared.open(FileManager.default.fileExists(atPath: app.path) ? app : URL(string: download)!)
    }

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
    private var lastPing = Date.distantPast
    private var receivedInitialPath = false

    var node: Node? { status?.home(savedID: homeID) }
    var deviceName: String {
        if provider == .netBird, let peer = status?.peers.first(where: { $0.id == peerID }) { return peer.name }
        return node?.name ?? "Home device"
    }
    var onDemand: Bool {
        guard provider == .netBird, !active, let address = node?.address else { return false }
        return status?.peers.contains(where: { $0.address == address && $0.onDemand }) == true
    }
    var active: Bool { homeID != nil && status?.activeID == homeID }
    var interrupted: Bool { active && (!routeVerified || node?.online != true || dnsError != nil) }
    var otherNode: Bool { status?.activeID != nil && !active }
    var busy: Bool { switching != nil }
    var canToggle: Bool {
        !busy && !sleeping && !otherNode && (active || (node?.available == true && (node?.online == true || onDemand || backupID != nil)))
    }
    var issue: String? {
        if let dnsError { return dnsError }
        if let failure { return failure }
        guard status != nil else { return nil }
        if otherNode { return "Another exit is selected. Disconnect it in \(provider.rawValue)." }
        if provider == .netBird && node != nil && node?.address == nil {
            return "Choose the home peer for this NetBird exit in Settings."
        }
        if interrupted {
            if let commandError { return commandError }
            if node?.online != true {
                return provider == .netBird ? "The NetBird peer is offline or doesn’t match the exit." : "Your home device is offline."
            }
            return "The selected exit doesn’t match the current internet route."
        }
        if let commandError { return commandError }
        if needsExitSetup { return "Add the home Mac as an exit node in NetBird and share it with this Mac." }
        if node?.available != true {
            return status?.nodes.isEmpty == true ? "Set up an exit node in \(provider.rawValue)." : "Choose a home device in Settings."
        }
        if node?.online != true && !onDemand { return backupID == nil ? "Your home device is offline." : "Tailscale is offline. Turn on routing to try NetBird." }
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
        monitor.pathUpdateHandler = { [weak self] path in
            // macOS may list en0 twice on a direct route and once on a VPN.
            let physical = Set(path.availableInterfaces.filter { $0.type == .wifi || $0.type == .wiredEthernet }
                .map(\.name))
            Task { @MainActor in
                guard let self else { return }
                let name = self.automatic ? self.wifi.current : nil
                if self.receivedInitialPath {
                    // Changing the exit itself also changes the default path.
                    if physical != self.physicalInterfaces || path.status == .unsatisfied || name != self.lastNetworkName {
                        self.transition?.cancel()
                    }
                    self.networkChanged()
                }
                self.physicalInterfaces = physical
                self.lastNetworkName = name
                self.receivedInitialPath = true
            }
        }
        monitor.start(queue: DispatchQueue(label: "HomeTunnel.network"))
        schedule()
    }

    func willSleep() {
        sleeping = true
        periodic?.cancel()
        transition?.cancel()
    }

    func stop() async throws {
        stopping = true
        monitor.cancel()
        networkChange?.cancel()
        periodic?.cancel()
        transition?.cancel()
        await transition?.value
        await periodic?.value
        try await router.suspendDNS()
    }

    func wake() {
        sleeping = false
        networkChanged()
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
        #if DEBUG
        if CommandLine.arguments.contains("--check-switch-layout") { return }
        #endif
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
        guard !sleeping, !stopping else { return }
        periodic = Task {
            while !Task.isCancelled {
                await refresh()
                let monitorDNS = (provider == .netBird && active) || dnsError != nil
                let delay = open || settingsOpen ? 5 : (automatic || monitorDNS || (ownsRoute && backupEnabled) ? 10 : 45)
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private func refresh() async {
        guard !busy, !sleeping else { return }
        let version = revision
        let service = router
        do {
            let latest = try await service.client(provider).status()
            let verified = await service.verified(latest)
            guard version == revision, !Task.isCancelled else { return }
            var warning: String?
            do { try await service.refreshDNS(provider, status: latest, verified: verified) }
            catch { warning = error.localizedDescription }
            guard version == revision, !Task.isCancelled else { return }
            if dnsError != warning { dnsError = warning }
            if usingBackup && latest.activeID == nil {
                display(.tailscale)
                schedule()
                return
            }
            apply(latest, verified: verified)
            if automatic { updateAutomation() }
            if !busy, ownsRoute, active, node?.online == false, node?.available == true,
               backupID != nil, !fallbackAttempted {
                fallbackAttempted = true
                change(to: true, replacingOwned: true)
            }
        } catch {
            guard version == revision, !Task.isCancelled else { return }
            let problem = error.localizedDescription
            if provider == .netBird {
                do { try await service.suspendDNS() }
                catch { dnsError = error.localizedDescription }
                guard version == revision, !Task.isCancelled else { return }
            }
            if status != nil { clearIP(); clearPing() }
            status = nil
            failure = problem
            ownsRoute = false
        }
        if open && !busy { measure() }
    }

    private func apply(_ latest: Status, verified: Bool) {
        if provider == .netBird, peerID == nil, latest.peers.count == 1 {
            peerID = latest.peers[0].id
            UserDefaults.standard.set(peerID, forKey: "netBirdPeer")
        }
        if homeID == nil, let single = latest.home(savedID: nil) {
            homeID = single.id
            UserDefaults.standard.set(single.id, forKey: Self.nodeKey(provider))
        }
        let routeChanged = status?.activeID != latest.activeID
        let wasInterrupted = interrupted
        if routeChanged {
            if latest.activeID != nil { commandError = nil }
            ownsRoute = false
        }
        if failure != nil { failure = nil }
        if status != latest { status = latest }
        if routeVerified != verified { routeVerified = verified }
        if routeChanged || wasInterrupted != interrupted { clearIP() }
        if node?.online != true { clearPing() }
    }

    private func display(_ next: Provider, backup: Bool = false) {
        revision += 1
        provider = next
        usingBackup = backup
        UserDefaults.standard.set(backup, forKey: "usingBackup")
        homeID = UserDefaults.standard.string(forKey: Self.nodeKey(next))
        status = nil
        failure = nil
        commandError = nil
        ownsRoute = false
        routeVerified = false
        clearIP()
        clearPing()
    }

    func chooseProvider(_ next: Provider) {
        guard !busy, !active, next != provider else { return }
        display(next)
        UserDefaults.standard.set(next.rawValue, forKey: "provider")
        policy = WiFiPolicy()
        if automatic { policy.manualChange(on: wifi.current) }
        schedule()
    }

    func choosePeer(_ id: String) {
        guard !busy, !active, status?.peers.contains(where: { $0.id == id }) == true else { return }
        peerID = id
        UserDefaults.standard.set(id, forKey: "netBirdPeer")
        changeBackup(false)
        display(.netBird)
        schedule()
    }

    func select(_ id: String) {
        guard !active, !busy, status?.nodes.contains(where: { $0.id == id }) == true else { return }
        homeID = id
        UserDefaults.standard.set(id, forKey: Self.nodeKey(provider))
        changeBackup(false)
        commandError = nil
        clearPing()
        policy = WiFiPolicy()
    }

    func toggle() {
        guard canToggle || switching == true else { schedule(); return }
        if automatic { policy.manualChange(on: wifi.current) }
        if switching == true {
            switching = false
            transition?.cancel()
            return
        }
        change(to: !active)
    }

    private func change(to enabled: Bool, replacingOwned: Bool = false) {
        guard !busy, !stopping, let id = homeID else { return }
        revision += 1
        switching = enabled
        commandError = nil
        clearIP()
        clearPing()
        let service = router
        let requested = provider
        let backup = backupID
        transition = Task {
            defer {
                switching = nil
                transition = nil
                schedule()
            }
            do {
                if enabled {
                    let result = try await service.connect(requested, id: id, backupID: backup, replacingOwned: replacingOwned)
                    if result.provider != provider { display(result.provider, backup: true) }
                    apply(result.status, verified: await service.verified(result.status))
                    ownsRoute = active
                    if !replacingOwned { fallbackAttempted = false }
                    if provider == .netBird, !usingBackup, active, routeVerified, let peerID {
                        UserDefaults.standard.set([id, peerID], forKey: "testedExit")
                    }
                } else {
                    let result = try await service.disconnect(provider, id: id)
                    if usingBackup { display(.tailscale) }
                    else { apply(result, verified: false) }
                    ownsRoute = false
                }
            } catch TunnelError.dnsRestore {
                // Refresh retries this independently of the route and clears
                // the warning once the original profile is available again.
                dnsError = TunnelError.dnsRestore.localizedDescription
            } catch {
                if !(error is CancellationError) { commandError = error.localizedDescription }
            }
            if enabled && switching == false && ownsRoute {
                // A second click means Off even if cancellation raced a completed command.
                let current = provider
                let currentID = homeID
                let stop = Task.detached {
                    if let currentID {
                        _ = try await service.disconnect(current, id: currentID)
                    }
                }
                do { try await stop.value } catch { commandError = error.localizedDescription }
                ownsRoute = false
            }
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
            if provider == .netBird {
                latency = status?.peers.first { $0.id == peerID }?.latency
                lastPing = Date()
            } else {
                pingTask = Task {
                    let result = await Tailscale().latency(to: node)
                    guard !Task.isCancelled else { return }
                    if latency != result { latency = result }
                    lastPing = Date()
                    pingTask = nil
                }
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
        if desired && provider == .netBird && !backupReady { return }
        if !desired && usingBackup && !ownsRoute { return }
        change(to: desired)
    }
}

#if DEBUG
extension TunnelModel {
    func previewSetup() {
        periodic?.cancel()
        provider = .netBird
        status = nil
        usingBackup = false
        failure = "Sign in to NetBird to continue."
        wifiWarning = "Connect to Wi-Fi and allow HomeTunnel in System Settings → Privacy & Security → Location Services."
        preferences.error = "Allow HomeTunnel under Login Items in System Settings."
    }

    func preview(active: Bool, switching: Bool? = nil) {
        self.switching = switching
        provider = .tailscale
        usingBackup = false
        backupEnabled = false
        routeVerified = active
        awake = active
        homeWiFi = nil
        homeID = "sample"
        let json = """
        {"BackendState":"Running","Peer":{"sample":{"ID":"sample","HostName":"Mac mini","TailscaleIPs":["100.64.0.1"],"Online":true,"ExitNodeOption":true,"ExitNode":\(active)}}}
        """
        status = try! Status(data: Data(json.utf8))
        address.finish("203.0.113.42")
        latency = "18 ms"
        if switching != nil { clearIP(); clearPing() }
    }

}
#endif
