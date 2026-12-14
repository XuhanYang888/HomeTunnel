import AppKit
import Network
import TunnelCore

@MainActor
final class TunnelModel: ObservableObject {
    @Published private(set) var status: Status?
    @Published private(set) var provider: Provider
    @Published private(set) var usingBackup: Bool
    @Published private(set) var homeID: String?
    @Published private(set) var peerID: String?
    @Published private(set) var backupEnabled: Bool
    @Published private(set) var routeVerified = false
    @Published private(set) var awake = false
    @Published private(set) var powerError: String?
    @Published private(set) var mode: RoutingMode
    @Published private(set) var sshUser: String
    @Published private(set) var homeConnections = 0
    @Published private var smartConnected = false
    private let smart: any SmartRoutingService
    private let power = KeepAwake()
    private let defaults: UserDefaults
    private let wifi: any WiFiReading
    private let makeRouter: (String?) -> Routing
    private var router: Routing { makeRouter(peerID) }
    private enum Origin { case manual, automatic }
    private var routeOrigin: Origin?
    private var fallbackAttempted = false
    private var transition: Task<Void, Never>?
    private var sleeping = false
    private var stopping = false
    @Published private(set) var dnsError: String?
    private var physicalInterfaces: Set<String> = []
    private var onWiFi = false
    private var lastNetworkName: Data?
    private var resumeSmart: Bool

    init(defaults: UserDefaults = .standard, wifi: (any WiFiReading)? = nil,
         smart: any SmartRoutingService = SmartRouting(), resumeSmart: Bool = false,
         makeRouter: @escaping (String?) -> Routing = { Routing(peerID: $0) }) {
        self.defaults = defaults
        self.smart = smart
        self.resumeSmart = resumeSmart
        mode = RoutingMode(rawValue: defaults.string(forKey: "routingMode") ?? "") ?? .full
        sshUser = defaults.string(forKey: "sshUser") ?? NSUserName()
        self.wifi = wifi ?? WiFi()
        self.makeRouter = makeRouter
        peerID = defaults.string(forKey: "netBirdPeer")
        backupEnabled = defaults.bool(forKey: "backup")
        wifiSettings = WiFiSettings(defaults: defaults)
        showIP = defaults.object(forKey: "showIP") as? Bool ?? true
        // The process might have exited between switching DNS and recording
        // the successful handoff. Inspect that exit before resuming automation.
        let managed = Routing.managedNetBirdExit
        let backup = defaults.bool(forKey: "usingBackup") ||
            (managed != nil && managed == defaults.string(forKey: "netBirdExit") &&
             defaults.string(forKey: "provider") != Provider.netBird.rawValue)
        if backup { mode = .full }
        usingBackup = backup
        let initial = backup ? Provider.netBird : Provider(rawValue: defaults.string(forKey: "provider") ?? "") ?? .tailscale
        provider = initial
        homeID = defaults.string(forKey: Self.nodeKey(initial))
    }

    private static func nodeKey(_ provider: Provider) -> String {
        provider == .tailscale ? "node" : "netBirdExit"
    }

    var backupReady: Bool {
        guard let peerID, let exit = defaults.string(forKey: "netBirdExit") else { return false }
        return defaults.stringArray(forKey: "testedExit") == [exit, peerID]
    }
    private var backupID: String? {
        guard provider == .tailscale, backupEnabled, backupReady else { return nil }
        return defaults.string(forKey: "netBirdExit")
    }

    func changeBackup(_ enabled: Bool) {
        guard !busy, !enabled || backupReady else { return }
        backupEnabled = enabled
        defaults.set(enabled, forKey: "backup")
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
    @Published private(set) var wifiSettings: WiFiSettings
    var automatic: Bool { wifiSettings.enabled }
    private var monitoringWiFi: Bool { automatic || routeOrigin == .automatic }
    @Published private(set) var wifiWarning: String?
    @Published var showIP: Bool {
        didSet {
            defaults.set(showIP, forKey: "showIP")
            if showIP { checkIP() } else { clearIP() }
        }
    }

    let preferences = Preferences()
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
    var active: Bool { mode == .smart ? smartConnected : homeID != nil && status?.activeID == homeID }
    var interrupted: Bool { active && (!routeVerified || node?.online != true || dnsError != nil) }
    var otherNode: Bool { status?.activeID != nil && (mode == .smart || !active) }
    var busy: Bool { switching != nil }
    var canToggle: Bool {
        !busy && !sleeping && (active || (!otherNode && node?.available == true &&
            (node?.online == true || onDemand || backupID != nil)))
    }
    var issue: String? {
        if let dnsError { return dnsError }
        if let failure { return failure }
        guard status != nil else { return nil }
        if mode == .smart && otherNode { return "Disconnect the exit in \(provider.rawValue) before starting Smart Routing." }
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
        if mode == .smart { return interrupted ? "Interrupted" : (active ? "Smart Routing" : "Smart Routing off") }
        if active { return interrupted ? "Interrupted" : "Connected" }
        return "Disconnected"
    }

    func start() {
        if defaults.bool(forKey: "shortcut") { preferences.changeShortcut(true) }
        monitor.pathUpdateHandler = { [weak self] path in
            // macOS may list en0 twice on a direct route and once on a VPN.
            let physical = Set(path.availableInterfaces.filter { $0.type == .wifi || $0.type == .wiredEthernet }
                .map(\.name))
            let wireless = path.status == .satisfied && path.usesInterfaceType(.wifi)
                && !path.usesInterfaceType(.wiredEthernet)
            Task { @MainActor in
                self?.updatePath(interfaces: physical, wireless: wireless, disconnected: path.status == .unsatisfied)
            }
        }
        monitor.start(queue: DispatchQueue(label: "HomeTunnel.network"))
        schedule()
    }

    func updatePath(interfaces: Set<String>, wireless: Bool, disconnected: Bool) {
        guard !stopping else { return }
        let name = monitoringWiFi && wireless ? wifi.current.map { Data($0.utf8) } : nil
        let initial = !receivedInitialPath
        // Changing the exit itself also changes the default path. Cancel only
        // if the underlying connection changed or was lost.
        if !initial && (interfaces != physicalInterfaces || disconnected ||
                         wireless != onWiFi || (monitoringWiFi && name != lastNetworkName)) {
            policy.invalidateSample()
            transition?.cancel()
        }
        physicalInterfaces = interfaces
        onWiFi = wireless
        lastNetworkName = name
        receivedInitialPath = true
        if !initial { networkChanged() }
        else if monitoringWiFi || resumeSmart { schedule() }
    }

    func willSleep() {
        sleeping = true
        policy.invalidateSample()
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
        async let dns: Void = router.suspendDNS()
        try await smart.stop()
        try await dns
    }

    func wake() {
        sleeping = false
        networkChanged()
    }

    func networkChanged() {
        networkChange?.cancel()
        if smartConnected { Task { await smart.clearCache() } }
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
                let monitorRoute = smartConnected || monitoringWiFi || monitorDNS || (routeOrigin != nil && backupEnabled)
                let delay = policy.needsConfirmation ? 1 : (open && smartConnected ? 2 :
                    (open || settingsOpen ? 5 : (monitorRoute ? 10 : 45)))
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    func refresh() async {
        guard !busy, !sleeping, !stopping else { return }
        let version = revision
        let service = router
        do {
            if !smartConnected { try await smart.recover() }
            guard version == revision, !Task.isCancelled else { return }
            let latest = try await service.client(provider).status()
            let count = smartConnected ? await smart.countIfHealthy() : nil
            let verified = mode == .smart ? count != nil : await service.verified(latest)
            guard version == revision, !Task.isCancelled else { return }
            var warning: String?
            do { try await service.refreshDNS(provider, status: latest, verified: verified) }
            catch { warning = error.localizedDescription }
            guard version == revision, !Task.isCancelled else { return }
            if dnsError != warning { dnsError = warning }
            if let count, count != homeConnections { homeConnections = count }
            if mode == .full && usingBackup && latest.activeID == nil {
                display(.tailscale)
                schedule()
                return
            }
            apply(latest, verified: verified)
            // An updater can explicitly resume an active Smart session once.
            // Leave selected networks under the normal Wi-Fi rule's control.
            if resumeSmart && receivedInitialPath {
                resumeSmart = false
                let hasRule = automatic && currentSSID.map(wifiSettings.networks.contains) == true
                if mode == .smart, onWiFi, !hasRule, !active, canToggle {
                    toggle()
                    return
                }
            }
            let selectedWiFi = updateAutomation()
            if !busy, let origin = routeOrigin, active, node?.online == false, node?.available == true,
               origin == .manual || selectedWiFi,
               backupID != nil, !fallbackAttempted {
                fallbackAttempted = true
                change(to: true, origin: origin, replacingOwned: true)
            } else if smartConnected && !busy && commandError == nil && (otherNode || !verified || node?.online != true) {
                change(to: false, afterStop: "Smart Routing stopped. Check Wi-Fi and the home SSH connection.")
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
            if smartConnected && commandError == nil { change(to: false) }
            policy.invalidateSample()
        }
        if open && !busy { measure() }
    }

    private func apply(_ latest: Status, verified: Bool) {
        if provider == .netBird, peerID == nil, latest.peers.count == 1 {
            peerID = latest.peers[0].id
            defaults.set(peerID, forKey: "netBirdPeer")
        }
        if homeID == nil, let single = latest.home(savedID: nil) {
            homeID = single.id
            defaults.set(single.id, forKey: Self.nodeKey(provider))
        }
        let routeChanged = status?.activeID != latest.activeID
        let wasInterrupted = interrupted
        if routeChanged && latest.activeID != nil { commandError = nil }
        if mode == .full && (latest.activeID != homeID || latest.activeID == nil) { routeOrigin = nil }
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
        if mode == .full { defaults.set(backup, forKey: "usingBackup") }
        homeID = defaults.string(forKey: Self.nodeKey(next))
        status = nil
        failure = nil
        commandError = nil
        routeOrigin = nil
        routeVerified = false
        clearIP()
        clearPing()
    }

    func chooseMode(_ next: RoutingMode) {
        guard !busy, !active, next != mode else { return }
        revision += 1
        resumeSmart = false
        mode = next
        defaults.set(next.rawValue, forKey: "routingMode")
        commandError = nil
        routeVerified = false
        policy = WiFiPolicy()
        if automatic && onWiFi { policy.manualChange(on: currentSSID) }
        clearIP()
        schedule()
    }

    func setSSHUser(_ user: String) {
        guard !busy, !active else { return }
        sshUser = user
        defaults.set(user, forKey: "sshUser")
    }

    func chooseProvider(_ next: Provider) {
        guard !busy, !active, next != provider else { return }
        display(next)
        defaults.set(next.rawValue, forKey: "provider")
        policy = WiFiPolicy()
        if automatic && onWiFi { policy.manualChange(on: currentSSID) }
        schedule()
    }

    func choosePeer(_ id: String) {
        guard !busy, !active, status?.peers.contains(where: { $0.id == id }) == true else { return }
        peerID = id
        defaults.set(id, forKey: "netBirdPeer")
        changeBackup(false)
        display(.netBird)
        schedule()
    }

    func select(_ id: String) {
        guard !active, !busy, status?.nodes.contains(where: { $0.id == id }) == true else { return }
        homeID = id
        defaults.set(id, forKey: Self.nodeKey(provider))
        changeBackup(false)
        commandError = nil
        clearPing()
        policy = WiFiPolicy()
    }

    func toggle() {
        resumeSmart = false
        guard canToggle || switching == true else { schedule(); return }
        if automatic && onWiFi { policy.manualChange(on: currentSSID) }
        if switching == true {
            switching = false
            transition?.cancel()
            return
        }
        change(to: !active)
    }

    private func change(to enabled: Bool, origin: Origin = .manual, replacingOwned: Bool = false,
                        afterStop: String? = nil) {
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
                if Task.isCancelled && origin == .automatic && switching == enabled {
                    // A path change interrupted this rule. Recheck the new
                    // network before retrying. A manual Off takes precedence.
                    policy = WiFiPolicy()
                }
                switching = nil
                transition = nil
                schedule()
            }
            if mode == .smart {
                await switchSmart(enabled, origin: origin, replacingOwned: replacingOwned, id: id, afterStop: afterStop)
                return
            }
            do {
                if enabled {
                    let result = try await service.connect(requested, id: id, backupID: backup, replacingOwned: replacingOwned)
                    if result.provider != provider { display(result.provider, backup: true) }
                    apply(result.status, verified: await service.verified(result.status))
                    routeOrigin = active ? origin : nil
                    if !replacingOwned { fallbackAttempted = false }
                    if provider == .netBird, !usingBackup, active, routeVerified, let peerID {
                        defaults.set([id, peerID], forKey: "testedExit")
                    }
                } else {
                    let result = try await service.disconnect(provider, id: id)
                    if usingBackup { display(.tailscale) }
                    else { apply(result, verified: false) }
                    routeOrigin = nil
                }
            } catch TunnelError.dnsRestore {
                // Refresh retries this independently of the route and clears
                // the warning once the original profile is available again.
                dnsError = TunnelError.dnsRestore.localizedDescription
            } catch {
                if !(error is CancellationError) { commandError = error.localizedDescription }
            }
            if enabled && switching == false && routeOrigin != nil {
                // A second click means Off even if cancellation raced a completed command.
                let current = provider
                let currentID = homeID
                let stop = Task.detached {
                    if let currentID {
                        _ = try await service.disconnect(current, id: currentID)
                    }
                }
                do { try await stop.value } catch { commandError = error.localizedDescription }
                routeOrigin = nil
            }
        }
    }

    private func switchSmart(_ enabled: Bool, origin: Origin, replacingOwned: Bool,
                             id: String, afterStop: String?) async {
        do {
            if smartConnected || !enabled {
                try await smart.stop()
                clearSmart()
            }
            guard enabled else { commandError = afterStop; return }
            let primary = backupReady ? defaults.string(forKey: "node") : nil
            let destination = try await router.smartDestination(provider, id: id, backupID: backupID,
                                                                 trustedPrimary: primary)
            try Task.checkCancellation()
            try await smart.start(destination: destination, user: sshUser)
            try Task.checkCancellation()
            if destination.provider != provider { display(destination.provider, backup: true) }
            smartConnected = true
            routeOrigin = origin
            if !replacingOwned { fallbackAttempted = false }
            apply(destination.status, verified: true)
        } catch {
            let original = error
            do {
                try await smart.stop()
                clearSmart()
                if !(original is CancellationError) { commandError = original.localizedDescription }
            } catch {
                // Keep Off available while a system proxy needs cleanup.
                smartConnected = true
                routeVerified = false
                commandError = error.localizedDescription
            }
        }
    }

    private func clearSmart() {
        smartConnected = false
        homeConnections = 0
        routeVerified = false
        routeOrigin = nil
        if usingBackup { display(.tailscale) }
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
        if mode == .full && address.needsRefresh() { checkIP() }
    }

    private func clearIP() {
        ipTask?.cancel()
        ipTask = nil
        if address != AddressReading() { address = AddressReading() }
    }

    func checkIP() {
        guard mode == .full, open, showIP, !interrupted, ipTask == nil, !busy, networkChange == nil else { return }
        address.begin()
        ipTask = Task {
            let result = try? await Tailscale.publicIP()
            guard !Task.isCancelled else { return }
            address.finish(result)
            ipTask = nil
        }
    }

    private var currentSSID: String? { onWiFi ? wifi.current : nil }

    func readCurrentNetwork(_ completion: @escaping (String?) -> Void) {
        wifi.capture(completion)
    }

    func chooseNetworks(_ networks: WiFiNetworks) {
        guard !busy, networks != wifiSettings.networks else { return }
        policy.changeSelection(from: wifiSettings.networks, to: networks)
        wifiSettings = WiFiSettings(networks: networks, enabled: automatic)
        wifiSettings.save(to: defaults)
        wifiWarning = nil
        // Removing the last name turns off the switch. Keep monitoring an
        // automatic connection until a readable Wi-Fi name confirms its release.
        schedule()
    }

    func automate(_ enabled: Bool) {
        guard !busy, !wifiSettings.networks.names.isEmpty else { return }
        wifiSettings = WiFiSettings(networks: wifiSettings.networks, enabled: enabled)
        wifiSettings.save(to: defaults)
        policy = WiFiPolicy()
        wifiWarning = nil
        if enabled {
            // Names can be entered by hand without ever requesting access.
            wifi.capture { [weak self] _ in self?.schedule() }
        } else {
            // Pausing the rule leaves the current connection under manual control.
            if routeOrigin == .automatic { routeOrigin = .manual }
            lastNetworkName = nil
            schedule()
        }
    }

    // Only allow automatic failover on a confirmed, still-selected network.
    private func updateAutomation() -> Bool {
        guard monitoringWiFi else { return false }
        let current = currentSSID
        let name = current.map { Data($0.utf8) }
        if smartConnected && name != lastNetworkName { Task { await smart.clearCache() } }
        lastNetworkName = name
        let warning: String?
        if !wifi.accessGranted {
            warning = "Allow HomeTunnel in System Settings → Privacy & Security → Location Services to read Wi-Fi names."
        } else if current.map(WiFiNetworks.valid) != true {
            warning = "Waiting for a Wi-Fi connection with a readable network name."
        } else {
            warning = nil
        }
        if wifiWarning != warning { wifiWarning = warning }

        let route: WiFiPolicy.Route = active && routeOrigin == .automatic ? .automatic :
            (!active && status?.activeID == nil ? .idle : .other)
        let ready = canToggle && (active || provider != .netBird || backupReady || mode == .smart)
        if let desired = policy.observe(ssid: current, networks: wifiSettings.networks,
                                        route: route, routable: ready) {
            change(to: desired, origin: .automatic)
        }
        return !policy.needsConfirmation && current.map(wifiSettings.networks.contains) == true
    }
}

#if DEBUG
extension TunnelModel {
    func previewSmart() {
        mode = .smart
        sshUser = "alex"
        smartConnected = true
        homeConnections = 4
        routeVerified = true
    }

    func previewNetworks(_ names: [String]) {
        wifiSettings = WiFiSettings(networks: WiFiNetworks(names), enabled: true)
    }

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
        failure = nil
        wifiWarning = nil
        preferences.error = nil
        mode = .full
        smartConnected = false
        provider = .tailscale
        usingBackup = false
        backupEnabled = false
        routeVerified = active
        awake = active
        wifiSettings = WiFiSettings(networks: WiFiNetworks(), enabled: false)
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
