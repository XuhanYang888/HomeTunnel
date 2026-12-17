import AppKit
import Network
import TunnelCore

enum MenuRoute: String, CaseIterable {
    case off = "Off", full = "Full", smart = "Smart"

    var mode: RoutingMode? {
        switch self {
        case .off: nil
        case .full: .full
        case .smart: .smart
        }
    }
}

struct RepairEvent: Identifiable {
    enum Action: String {
        case reconnecting = "Reconnecting"
        case reconnected = "Connection restored"
        case backup = "Switched to NetBird backup"
        case proxy = "Wi-Fi proxy restored"
        case dns = "Home DNS repaired"
        case unresolved = "Home DNS still unavailable"
        case restoreFailed = "Check home DNS settings"
        case localDNS = "Provider DNS recovered"
    }
    let id = UUID()
    let date = Date()
    let action: Action
}

@MainActor
final class TunnelModel: ObservableObject {
    @Published private(set) var status: Status?
    @Published private(set) var provider: Provider
    @Published private(set) var usingBackup: Bool
    @Published private(set) var homeID: String?
    @Published private(set) var peerID: String?
    @Published private(set) var backupEnabled: Bool
    @Published private(set) var routeVerified = false
    @Published private(set) var ipv6Warning = false
    @Published private(set) var awake = false
    @Published private(set) var powerError: String?
    @Published private(set) var awakeMode: KeepAwake.Mode
    private var wantsAwake = false
    private var nextPowerCheck = ContinuousClock.now
    @Published private(set) var mode: RoutingMode
    @Published private(set) var sshUser: String
    @Published private(set) var homeConnections = 0
    @Published private(set) var homeDNS = HomeDNS.ready
    @Published private var dnsRepairNode: String?
    var repairsHomeDNS: Bool {
        guard let dnsRepairNode else { return false }
        return dnsRepairNode == (usingBackup ? defaults.string(forKey: "node") :
                                 (provider == .tailscale ? homeID : nil))
    }

    func setHomeDNSRepair(_ enabled: Bool) {
        guard !configurationLocked, provider == .tailscale, let homeID else { return }
        dnsRepairNode = enabled ? homeID : nil
        defaults.set(dnsRepairNode, forKey: "dnsRepairNode")
    }

    var checkingHomeDNS: Bool { homeDNS == .checking || homeDNS == .repairing }

    @Published private var smartConnected = false
    private let smart: any SmartRoutingService
    private let power: KeepAwake
    private let defaults: UserDefaults
    private let wifi: any WiFiReading
    private let makeRouter: (String?) -> Routing
    private var router: Routing { makeRouter(peerID) }
    private enum Origin { case manual, automatic }
    private var routeOrigin: Origin?
    private var ownedProfile: String?
    private var pathInterrupted = false
    @Published private(set) var gatewayAlert: String?
    private var missingGatewaySince: ContinuousClock.Instant?
    private struct Release {
        let provider: Provider
        let id: String
        let profile: String?
        let followsWiFi: Bool
        var retryAfter: ContinuousClock.Instant = .now
        var delay = 2
    }
    @Published private var release: Release?
    @Published private(set) var proxyError: String?
    private var cleanupPending = false
    private var retryCleanupAt = ContinuousClock.now
    private var cleanupDelay = 1
    var disconnectPending: Bool { release != nil }
    var configurationLocked: Bool { busy || active || disconnectPending || reconnecting }
    var automationWarning: String? {
        automatic && onWiFi && !active ? wifiWarning : nil
    }
    // A session can disappear while its Wi-Fi rule remains applied. Keep
    // the intent separate from both the live route and manual overrides.
    @Published private var recoveryOrigin: Origin?
    private var retryTask: Task<Void, Never>?
    private var retryIndex = 0
    private var pathAvailable = false
    var reconnecting: Bool { recoveryOrigin != nil }

    private func cancelRecovery() {
        retryTask?.cancel()
        retryTask = nil
        retryIndex = 0
        if reconnecting { recoveryOrigin = nil }
    }

    private func retryLater(_ origin: Origin) {
        guard !stopping, retryTask == nil else { return }
        if !reconnecting {
            record(.reconnecting)
            recoveryOrigin = origin
        }
        guard !sleeping else { return }
        let delays = [2, 5, 10, 20, 30]
        let delay = delays[retryIndex]
        retryIndex = min(retryIndex + 1, delays.count - 1)
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            retryTask = nil
            schedule()
        }
    }

    @Published private(set) var history: [RepairEvent] = []
    private var lastRepairID: UUID?
    private func record(_ action: RepairEvent.Action) {
        history.insert(RepairEvent(action: action), at: 0)
        if history.count > 20 { history.removeLast() }
    }

    func clearHistory() { history.removeAll() }

    private func observeRepair(_ report: DNSRepairReport?) {
        guard let report, report.id != lastRepairID else { return }
        lastRepairID = report.id
        switch report.outcome {
        case .recovered: record(.dns)
        case .unresolved: record(.unresolved)
        case .restoreFailed: record(.restoreFailed)
        }
    }

    @Published private(set) var networkRevision = 0
    var canTestWebsite: Bool {
        !sleeping && !stopping && !busy && !reconnecting && !disconnectPending &&
            !otherNode && proxyError == nil && (!active || routeVerified)
    }

    func testWebsite(_ site: Website) async throws -> [Website.Response] {
        let unavailable = TunnelError.message("Check your connection and test again.")
        guard canTestWebsite else { throw unavailable }
        let version = revision
        let network = networkRevision
        let route = menuRoute
        let result: [Website.Response]
        if route == .smart {
            result = try await smart.compareWebsite(site)
        } else if route == .full {
            guard let local = status?.localAddress else { throw unavailable }
            result = try await site.checkCurrentRoute(tunnelAddress: local)
        } else {
            result = try await site.checkCurrentRoute(tunnelAddress: nil)
        }
        guard version == revision, network == networkRevision, menuRoute == route, canTestWebsite else { throw unavailable }
        return result
    }

    private var transition: Task<Void, Never>?
    private var sleeping = false
    private var stopping = false
    @Published private(set) var dnsError: String?
    private var physicalInterfaces: Set<String> = []
    private var onWiFi = false
    private var lastNetworkName: Data?
    private var resumeSmart: Bool
    private let readPublicIP: @Sendable () async throws -> String

    init(defaults: UserDefaults = .standard, wifi: (any WiFiReading)? = nil,
         smart: any SmartRoutingService = SmartRouting(), resumeSmart: Bool = false,
         power: KeepAwake = KeepAwake(),
         readPublicIP: @escaping @Sendable () async throws -> String = { try await Tailscale.publicIP() },
         makeRouter: @escaping (String?) -> Routing = { Routing(peerID: $0) }) {
        self.defaults = defaults
        self.power = power
        awakeMode = KeepAwake.Mode(rawValue: defaults.string(forKey: "awakeMode") ?? "") ?? .macAndDisplay
        self.smart = smart
        self.readPublicIP = readPublicIP
        // Only a recent manual session may bypass Wi-Fi automation. Consume
        // the handoff even on ordinary launches so it cannot be replayed.
        let handoff = defaults.dictionary(forKey: "smartHandoff")
        let age = -(handoff?["date"] as? Date ?? .distantPast).timeIntervalSinceNow
        self.resumeSmart = resumeSmart && age >= 0 && age < 60 &&
            handoff?["manual"] as? Bool == true &&
            handoff?["provider"] as? String == defaults.string(forKey: "provider") &&
            handoff?["node"] as? String == defaults.string(forKey: "node") &&
            handoff?["netBirdPeer"] as? String == defaults.string(forKey: "netBirdPeer") &&
            handoff?["netBirdExit"] as? String == defaults.string(forKey: "netBirdExit")
        if handoff != nil { defaults.removeObject(forKey: "smartHandoff") }
        mode = RoutingMode(rawValue: defaults.string(forKey: "routingMode") ?? "") ?? .full
        dnsRepairNode = defaults.string(forKey: "dnsRepairNode")
        sshUser = defaults.string(forKey: "sshUser") ?? NSUserName()
        self.wifi = wifi ?? WiFi()
        self.makeRouter = makeRouter
        peerID = defaults.string(forKey: "netBirdPeer")
        backupEnabled = defaults.bool(forKey: "backup")
        wifiSettings = WiFiSettings(defaults: defaults)
        showIP = defaults.object(forKey: "showIP") as? Bool ?? false
        // The process might have exited between switching DNS and recording
        // the successful handoff. Inspect that exit before resuming automation.
        let managed = defaults === UserDefaults.standard ? Routing.managedNetBirdExit : nil
        let backup = defaults.bool(forKey: "usingBackup") ||
            (managed != nil && managed == defaults.string(forKey: "netBirdExit") &&
             defaults.string(forKey: "provider") != Provider.netBird.rawValue)
        if backup { mode = .full }
        usingBackup = backup
        let initial = backup ? Provider.netBird : Provider(rawValue: defaults.string(forKey: "provider") ?? "") ?? .tailscale
        provider = initial
        homeID = defaults.string(forKey: Self.nodeKey(initial))
        self.wifi.authorizationChanged = { [weak self] in
            guard let self, monitoringWiFi, !stopping else { return }
            policy.invalidateSample()
            refreshWiFiWarning(currentSSID)
            schedule()
        }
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
        wantsAwake = enabled
        updatePower()
        // An unsuccessful start mustn't silently activate on a later refresh.
        if !awake { wantsAwake = false }
    }

    func chooseAwakeMode(_ mode: KeepAwake.Mode) {
        guard mode != awakeMode else { return }
        awakeMode = mode
        defaults.set(mode.rawValue, forKey: "awakeMode")
        if awake { updatePower() }
    }

    private func updatePower() {
        let success = power.set(wantsAwake ? awakeMode : nil)
        let message: String?
        if success { message = nil }
        else if !wantsAwake { message = "Keep Awake is still active. Try turning it off again." }
        else if awakeMode == .macAndDisplay {
            message = "macOS couldn’t keep both the Mac and display awake. Try again."
        } else { message = "macOS couldn’t apply Mac Only. Try again." }
        if awake != power.enabled { awake = power.enabled }
        if powerError != message { powerError = message }
        nextPowerCheck = .now + .seconds(30)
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
            #if DEBUG
            if previewing { return }
            #endif
            defaults.set(showIP, forKey: "showIP")
            if showIP { checkIP() } else { clearIP() }
        }
    }

    #if DEBUG
    private var previewing = false
    #endif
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
    var interrupted: Bool { active && (!routeVerified || homeDNS != .ready || ipv6Warning || node?.online != true || dnsError != nil || proxyError != nil) }
    var otherNode: Bool { status?.activeID != nil && (mode == .smart || !active) }
    var busy: Bool { switching != nil }
    @Published private var pendingMode: RoutingMode?
    var menuRoute: MenuRoute {
        if let pendingMode { return pendingMode == .full ? .full : .smart }
        guard switching ?? (active || reconnecting) else { return .off }
        return mode == .full ? .full : .smart
    }

    func canSelectRoute(_ target: MenuRoute) -> Bool {
        guard !sleeping, !stopping, target != menuRoute else { return false }
        if target == .off { return pendingMode != nil || switching == true || canToggle }
        return canRoute && !reconnecting && !otherNode && !cleanupPending && proxyError == nil
            && dnsError == nil && status != nil
    }

    func selectRoute(_ target: MenuRoute) {
        guard canSelectRoute(target) else { return }
        guard let next = target.mode else { toggle(); return }
        if active {
            // Manual Off suppresses the Wi-Fi rule while we release the old
            // route. Only the successful release may start its replacement.
            toggle()
            if switching == false { pendingMode = next }
        } else {
            chooseMode(next)
            toggle()
        }
    }

    var canToggle: Bool {
        if pendingMode != nil { return true }
        if let release { return release.followsWiFi && active && !busy && !sleeping }
        return canRoute || (reconnecting && !busy && !sleeping)
    }
    private var canRoute: Bool {
        !busy && !sleeping && !disconnectPending && (active || (proxyError == nil && !otherNode && node?.available == true &&
            (node?.online == true || onDemand || backupID != nil)))
    }
    var issue: String? {
        if let dnsError { return dnsError }
        if let proxyError { return proxyError }
        if ipv6Warning { return "IPv6 may use a different route. Check your VPN settings." }
        if disconnectPending && !busy { return commandError ?? "Waiting for the provider to confirm Off." }
        if reconnecting && mode == .full, let problem = failure ?? commandError { return problem }
        if let failure { return failure }
        if let gatewayAlert { return gatewayAlert }
        guard status != nil else { return nil }
        if mode == .smart && otherNode { return "Disconnect the exit in \(provider.rawValue) before starting Smart Routing." }
        if otherNode { return "Another exit is selected. Disconnect it in \(provider.rawValue)." }
        if provider == .netBird && node != nil && node?.address == nil {
            return "Choose the home peer for this NetBird exit in Settings."
        }
        if smartConnected && routeVerified && node?.online == true {
            switch homeDNS {
            case .restoreFailed:
                return "Couldn’t confirm DNS restoration. Check Tailscale DNS on your home Mac."
            case .unavailable:
                return "Your home Mac can’t resolve websites. Check its internet and DNS settings."
            case .checking, .repairing: return nil
            case .ready: break
            }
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
    var mayGoDirect: Bool { pendingMode != nil || mode == .full && (reconnecting || busy || interrupted || disconnectPending) }

    var title: String {
        if pendingMode != nil { return "Switching…" }
        if disconnectPending && !busy { return "Disconnect pending" }
        if reconnecting { return "Reconnecting…" }
        if let switching { return switching ? "Connecting…" : "Disconnecting…" }
        if failure != nil { return "Unavailable" }
        if otherNode { return "Other exit node" }
        if status == nil { return "Checking…" }
        if smartConnected && routeVerified && node?.online == true {
            switch homeDNS {
            case .checking: return "Checking home DNS…"
            case .repairing: return "Repairing home DNS…"
            case .restoreFailed: return "Check home DNS"
            case .unavailable: return "Home DNS unavailable"
            case .ready: break
            }
        }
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
            pathInterrupted = true
            policy.invalidateSample()
            transition?.cancel()
        }
        if !pathAvailable && !disconnected && reconnecting {
            retryTask?.cancel()
            retryTask = nil
            retryIndex = 0
        }
        pathAvailable = !disconnected
        physicalInterfaces = interfaces
        onWiFi = wireless
        lastNetworkName = name
        receivedInitialPath = true
        if !initial { networkChanged() }
        else if monitoringWiFi || resumeSmart { schedule() }
    }

    func willSleep() {
        networkRevision &+= 1
        sleeping = true
        pathInterrupted = true
        retryTask?.cancel()
        retryTask = nil
        retryIndex = 0
        policy.invalidateSample()
        periodic?.cancel()
        transition?.cancel()
    }

    func stop() async throws {
        stopping = true
        keepAwake(false)
        cancelRecovery()
        monitor.cancel()
        networkChange?.cancel()
        periodic?.cancel()
        transition?.cancel()
        await transition?.value
        await periodic?.value
        if smartConnected && !cleanupPending {
            var record: [String: Any] = ["date": Date(), "manual": routeOrigin == .manual]
            record["provider"] = defaults.string(forKey: "provider")
            record["node"] = defaults.string(forKey: "node")
            record["netBirdPeer"] = defaults.string(forKey: "netBirdPeer")
            record["netBirdExit"] = defaults.string(forKey: "netBirdExit")
            defaults.set(record, forKey: "smartHandoff")
        }
        async let dns: Void = router.suspendDNS()
        try await smart.stop()
        try await dns
    }

    func wake() {
        sleeping = false
        if awake { updatePower() }
        networkChanged()
    }

    func networkChanged() {
        networkRevision &+= 1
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
        if previewing { return }
        #endif
        if visible && awake { updatePower() }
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
        #if DEBUG
        if previewing { return }
        #endif
        periodic?.cancel()
        guard !sleeping, !stopping else { return }
        periodic = Task {
            while !Task.isCancelled {
                await refresh()
                let monitorDNS = (provider == .netBird && active) || dnsError != nil
                let monitorRoute = smartConnected || monitoringWiFi || monitorDNS || routeOrigin != nil || reconnecting
                let delay = policy.needsConfirmation || disconnectPending || cleanupPending || missingGatewaySince != nil ? 1 : (open && smartConnected ? 2 :
                    (open || settingsOpen ? 5 : (monitorRoute ? 10 : 45)))
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    func refresh() async {
        guard !busy, !sleeping, !stopping else { return }
        if awake && ContinuousClock.now >= nextPowerCheck { updatePower() }
        let version = revision
        let service = router
        do {
            // Cleanup failures must never hide Full Tunnel status or prevent Off.
            if cleanupPending && ContinuousClock.now >= retryCleanupAt {
                change(to: false)
                return
            }
            if !smartConnected {
                do {
                    try await smart.recover()
                    if proxyError != nil { proxyError = nil }
                } catch { proxyError = error.localizedDescription }
            }
            guard version == revision, !Task.isCancelled else { return }
            let latest = try await service.client(provider).status()
            let count = smartConnected ? await smart.countIfHealthy() : nil
            let homeState = count == nil ? HomeDNS.ready : await smart.homeDNS
            let repair = smartConnected ? await smart.lastRepair : nil
            let verified = mode == .smart ? count != nil && !cleanupPending : await service.verified(latest)
            guard version == revision, !Task.isCancelled else { return }
            let split = mode == .full && verified && latest.activeID == homeID
                ? await service.ipv6OutsideTunnel() : false
            guard version == revision, !Task.isCancelled else { return }
            var warning: String?
            do { try await service.refreshDNS(provider, status: latest, verified: verified) }
            catch { warning = error.localizedDescription }
            guard version == revision, !Task.isCancelled else { return }
            observeRepair(repair)
            if dnsError != nil && warning == nil { record(.localDNS) }
            if dnsError != warning { dnsError = warning }
            if homeDNS != homeState { homeDNS = homeState }
            if let count, count != homeConnections { homeConnections = count }
            if mode == .full {
                if ownedProfile != nil && latest.profileID == nil {
                    throw TunnelError.message("Waiting for the provider account identity.")
                }
                if let original = ownedProfile, original != latest.profileID {
                    cancelRecovery()
                    release = nil
                    routeOrigin = nil
                    ownedProfile = nil
                    policy.manualChange(on: currentSSID)
                    commandError = "The provider account changed. Check the original account."
                }
                if latest.activeID == nil, let origin = routeOrigin, !reconnecting, release == nil {
                    if pathInterrupted || !pathAvailable || latest.home(savedID: homeID)?.online == false {
                        retryLater(origin)
                    } else {
                        // On an otherwise steady connection, respect provider-side Off.
                        policy.manualChange(on: currentSSID)
                    }
                }
                pathInterrupted = false
                if let pending = release, latest.activeID != pending.id {
                    release = nil
                    if latest.activeID == nil { commandError = nil }
                }
            }
            if mode == .full && usingBackup && latest.activeID == nil {
                display(.tailscale)
                schedule()
                return
            }
            apply(latest, verified: verified, split: split)
            if mode == .full && reconcileRelease(latest) { return }
            if cleanupPending { return }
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
            if !busy { checkSession(selectedWiFi: selectedWiFi) }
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
            ipv6Warning = false
            failure = problem
            if release == nil, let origin = recoveryOrigin ?? routeOrigin { retryLater(origin) }
            if smartConnected && commandError == nil { change(to: false) }
            policy.invalidateSample()
        }
        if (open || (settingsOpen && preferences.section == .diagnostics)) && !busy { measure() }
    }

    private func requestRelease(followsWiFi: Bool = false) {
        guard let id = homeID else { return }
        cancelRecovery()
        release = Release(provider: provider, id: id, profile: ownedProfile ?? status?.profileID,
                          followsWiFi: followsWiFi)
        if status?.activeID == id { change(to: false) }
        else { schedule() }
    }

    private func invalidateGateway() {
        cancelRecovery()
        defaults.removeObject(forKey: "testedExit")
        changeBackup(false)
        policy.manualChange(on: currentSSID)
        gatewayAlert = TunnelError.gatewayMismatch.localizedDescription
    }

    private func reconcileRelease(_ latest: Status) -> Bool {
        if provider == .netBird, active, routeOrigin != nil {
            let missing = latest.gateway == .missing
            if missing && missingGatewaySince == nil { missingGatewaySince = .now }
            if !missing { missingGatewaySince = nil }
            let timedOut = missingGatewaySince.map { $0.duration(to: .now) >= .seconds(2) } ?? false
            if (release == nil || release?.followsWiFi == true) && (latest.gateway == .multiple || latest.gateway == .wrongPeer || timedOut) {
                missingGatewaySince = nil
                invalidateGateway()
                requestRelease()
                return true
            }
        } else { missingGatewaySince = nil }
        guard let pending = release else { return false }
        guard pending.provider == provider, pending.profile == latest.profileID,
              pending.id == homeID, latest.activeID == pending.id else {
            release = nil
            routeOrigin = nil
            commandError = "The provider or exit changed. Check the previous connection."
            return true
        }
        if pending.followsWiFi && !wifiSettings.networks.names.isEmpty {
            guard automatic, let name = currentSSID, WiFiNetworks.valid(name) else { return true }
            if wifiSettings.networks.contains(name) {
                release = nil
                commandError = nil
                policy = WiFiPolicy()
                return false
            }
        }
        if ContinuousClock.now >= pending.retryAfter { change(to: false) }
        return true
    }

    private func checkSession(selectedWiFi: Bool) {
        if otherNode {
            cancelRecovery()
            if smartConnected && commandError == nil { change(to: false) }
            return
        }
        if active && routeVerified && node?.online == true {
            if reconnecting { record(.reconnected); commandError = nil; cancelRecovery() }
            return
        }
        guard let origin = recoveryOrigin ?? routeOrigin else { return }
        if smartConnected {
            // Remove a dead proxy immediately, even while Wi-Fi is down.
            guard commandError == nil else { return }
            retryLater(origin)
            change(to: false, afterStop: "The home connection was interrupted.")
            return
        }
        if !reconnecting { retryLater(origin); return }
        if origin == .automatic && !selectedWiFi {
            if !automatic || (!policy.needsConfirmation && currentSSID.map(WiFiNetworks.valid) == true) {
                commandError = nil
                cancelRecovery()
            } else if !policy.needsConfirmation { retryLater(origin) }
            return
        }
        guard retryTask == nil else { return }
        guard receivedInitialPath, pathAvailable, mode != .smart || onWiFi,
              canRoute, node?.available == true,
              node?.online == true || onDemand || backupID != nil else {
            retryLater(origin)
            return
        }
        change(to: true, origin: origin, replacingOwned: active)
    }

    private func apply(_ latest: Status, verified: Bool, split: Bool = false) {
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
        if ipv6Warning != split { ipv6Warning = split }
        if routeChanged && latest.activeID != nil { commandError = nil }
        if mode == .full && (latest.activeID != homeID || latest.activeID == nil) {
            routeOrigin = nil
            if !reconnecting { ownedProfile = nil }
        }
        if failure != nil { failure = nil }
        if status != latest { status = latest }
        if routeVerified != verified { routeVerified = verified }
        if routeChanged || wasInterrupted != interrupted { clearIP() }
        if node?.online != true { clearPing() }
    }

    private func display(_ next: Provider, backup: Bool = false) {
        revision += 1
        ownedProfile = nil
        ipv6Warning = false
        provider = next
        usingBackup = backup
        if backup { record(.backup) }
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
        guard !configurationLocked, next != mode else { return }
        revision += 1
        resumeSmart = false
        cancelRecovery()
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
        guard !configurationLocked else { return }
        cancelRecovery()
        sshUser = user
        defaults.set(user, forKey: "sshUser")
    }

    func chooseProvider(_ next: Provider) {
        guard !configurationLocked, next != provider else { return }
        cancelRecovery()
        display(next)
        defaults.set(next.rawValue, forKey: "provider")
        policy = WiFiPolicy()
        if automatic && onWiFi { policy.manualChange(on: currentSSID) }
        schedule()
    }

    func choosePeer(_ id: String) {
        guard !configurationLocked, status?.peers.contains(where: { $0.id == id }) == true else { return }
        cancelRecovery()
        peerID = id
        defaults.set(id, forKey: "netBirdPeer")
        changeBackup(false)
        display(.netBird)
        schedule()
    }

    func select(_ id: String) {
        guard !configurationLocked, status?.nodes.contains(where: { $0.id == id }) == true else { return }
        cancelRecovery()
        homeID = id
        defaults.set(id, forKey: Self.nodeKey(provider))
        changeBackup(false)
        commandError = nil
        clearPing()
        policy = WiFiPolicy()
    }

    func toggle() {
        // Cancelling a handoff must still finish removing the old route.
        if pendingMode != nil { pendingMode = nil; return }
        resumeSmart = false
        guard canToggle || switching == true else { schedule(); return }
        if automatic && (onWiFi || reconnecting) { policy.manualChange(on: currentSSID) }
        gatewayAlert = nil
        let wasRecovering = reconnecting
        cancelRecovery()
        if switching == true {
            switching = false
            transition?.cancel()
            return
        }
        if mode == .full && (active || (wasRecovering && status == nil && routeOrigin != nil)) {
            requestRelease()
            return
        }
        if wasRecovering && !active {
            routeOrigin = nil
            commandError = nil
            schedule()
            return
        }
        // Even a provider that cannot confirm Off must not be restarted.
        if active { routeOrigin = nil }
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
        let profile = release?.profile ?? ownedProfile ?? status?.profileID
        transition = Task {
            defer {
                if enabled && switching == true && gatewayAlert == nil && (reconnecting || origin == .automatic) {
                    if active && routeVerified && routeOrigin != nil && !Task.isCancelled {
                        if reconnecting { record(.reconnected) }
                        cancelRecovery()
                    } else {
                        retryLater(origin)
                    }
                }
                if Task.isCancelled && origin == .automatic && switching == enabled && !reconnecting {
                    // A path change interrupted this rule. Recheck the new
                    // network before retrying. A manual Off takes precedence.
                    policy = WiFiPolicy()
                }
                if !enabled, var pending = release {
                    pending.retryAfter = .now + .seconds(pending.delay)
                    pending.delay = min(30, pending.delay * 2)
                    release = pending
                }
                switching = nil
                transition = nil
                if !enabled, let next = pendingMode {
                    pendingMode = nil
                    if !Task.isCancelled, !sleeping, !stopping, !cleanupPending, !otherNode,
                       !configurationLocked, commandError == nil, dnsError == nil,
                       proxyError == nil, gatewayAlert == nil, homeID != nil {
                        chooseMode(next)
                        change(to: true)
                    }
                }
                schedule()
            }
            if mode == .smart {
                await switchSmart(enabled, origin: origin, id: id, afterStop: afterStop)
                return
            }
            // Do not release a working Full exit just to discover that
            // the SSH key is locked or forwarding is unavailable. A later
            // Off click still requests the original release.
            if !enabled, pendingMode == .smart, let address = node?.address, node?.online == true {
                do {
                    let primary = backupReady ? defaults.string(forKey: "node") : nil
                    let alias = await service.smartHostAlias(requested, trustedPrimary: primary)
                    try await smart.checkAccess(address: address, user: sshUser, alias: alias)
                    try Task.checkCancellation()
                } catch {
                    if pendingMode != nil {
                        pendingMode = nil
                        release = nil
                        if !(error is CancellationError) { commandError = error.localizedDescription }
                        return
                    }
                }
            }
            do {
                if enabled {
                    let result = try await service.connect(requested, id: id, backupID: backup,
                                                           replacingOwned: replacingOwned, profile: profile)
                    if result.provider != provider { display(result.provider, backup: true) }
                    let verified = await service.verified(result.status)
                    let split = verified ? await service.ipv6OutsideTunnel() : false
                    apply(result.status, verified: verified, split: split)
                    routeOrigin = active ? origin : nil
                    ownedProfile = active ? result.status.profileID : nil
                    if provider == .netBird, !usingBackup, active, !interrupted, let peerID {
                        defaults.set([id, peerID], forKey: "testedExit")
                    }
                } else {
                    let result = try await service.disconnect(provider, id: id, profile: profile)
                    release = nil
                    ownedProfile = nil
                    if usingBackup { display(.tailscale) }
                    else { apply(result, verified: false) }
                    routeOrigin = nil
                }
            } catch TunnelError.gatewayMismatch {
                routeOrigin = nil
                ownedProfile = nil
                invalidateGateway()
            } catch TunnelError.dnsRestore {
                // Refresh retries this independently of the route and clears
                // the warning once the original profile is available again.
                dnsError = TunnelError.dnsRestore.localizedDescription
            } catch {
                if !(error is CancellationError) { commandError = error.localizedDescription }
            }
            if enabled && switching == false && routeOrigin != nil {
                // A second click means Off even if cancellation raced a completed command.
                if let homeID {
                    release = Release(provider: provider, id: homeID, profile: ownedProfile, followsWiFi: false)
                }
            }
        }
    }

    private func switchSmart(_ enabled: Bool, origin: Origin,
                             id: String, afterStop: String?) async {
        do {
            if smartConnected || !enabled {
                try await smart.stop()
                clearSmart()
            }
            guard enabled else { commandError = afterStop; return }
            let primary = backupReady ? defaults.string(forKey: "node") : nil
            var destination = try await router.smartDestination(provider, id: id, backupID: backupID,
                                                                  trustedPrimary: primary, profile: status?.profileID)
            if repairsHomeDNS { destination.dnsRepairNode = dnsRepairNode }
            try Task.checkCancellation()
            try await smart.start(destination: destination, user: sshUser)
            let initialDNS = await smart.homeDNS
            try Task.checkCancellation()
            homeDNS = initialDNS
            if destination.provider != provider { display(destination.provider, backup: true) }
            smartConnected = true
            routeOrigin = origin
            apply(destination.status, verified: true)
        } catch {
            let original = error
            do {
                try await smart.stop()
                clearSmart()
                if !(original is CancellationError) { commandError = original.localizedDescription }
            } catch {
                // Keep Off available while a system proxy needs cleanup.
                cleanupPending = true
                retryCleanupAt = .now + .seconds(cleanupDelay)
                cleanupDelay = min(30, cleanupDelay * 2)
                proxyError = error.localizedDescription
                smartConnected = true
                routeVerified = false
                commandError = error.localizedDescription
            }
        }
    }

    private func clearSmart() {
        if cleanupPending { record(.proxy) }
        cleanupPending = false
        cleanupDelay = 1
        proxyError = nil
        smartConnected = false
        homeConnections = 0
        homeDNS = .ready
        routeVerified = false
        routeOrigin = nil
        if usingBackup { display(.tailscale) }
    }

    func retry() {
        gatewayAlert = nil
        retryCleanupAt = .now
        release?.retryAfter = .now
        retryTask?.cancel()
        retryTask = nil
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
        guard mode == .full, open, showIP, status != nil, !reconnecting, !disconnectPending,
              !interrupted, !otherNode, ipTask == nil, !busy, networkChange == nil else { return }
        address.begin()
        ipTask = Task {
            let result = try? await readPublicIP()
            guard !Task.isCancelled else { return }
            address.finish(result)
            ipTask = nil
        }
    }

    private var currentSSID: String? { onWiFi && wifi.access == .granted ? wifi.current : nil }

    var wifiAccess: WiFiAccess { wifi.access }
    private var requestedWiFiAccess = false

    func requestWiFiAccess() {
        requestedWiFiAccess = true
        wifi.capture { [weak self] _ in self?.schedule() }
    }

    func readCurrentNetwork(_ completion: @escaping (String?) -> Void) {
        wifi.capture { [weak self] name in
            guard let self, name == nil, wifi.access == .granted else {
                completion(name)
                return
            }
            // Core WLAN may need a moment after the authorization callback.
            Task {
                for _ in 0..<5 {
                    try? await Task.sleep(for: .milliseconds(200))
                    if let name = self.wifi.current { completion(name); return }
                }
                completion(nil)
            }
        }
    }

    func refreshWiFiAccess() {
        #if DEBUG
        if previewing { return }
        #endif
        guard monitoringWiFi, !stopping else { return }
        refreshWiFiWarning(currentSSID)
        // An updated app may have saved rules but no permission decision
        // for this build. Only ask when the user brings the app forward.
        if automatic && !requestedWiFiAccess && wifi.access == .undetermined {
            requestWiFiAccess()
        }
        schedule()
    }

    private func refreshWiFiWarning(_ name: String?) {
        let warning = name.map(WiFiNetworks.valid) == true ? nil : wifi.access.message
        if wifiWarning != warning { wifiWarning = warning }
    }

    func chooseNetworks(_ networks: WiFiNetworks) {
        guard !busy, networks != wifiSettings.networks else { return }
        policy.changeSelection(from: wifiSettings.networks, to: networks)
        wifiSettings = WiFiSettings(networks: networks, enabled: automatic)
        wifiSettings.save(to: defaults)
        wifiWarning = nil
        if networks.names.isEmpty && recoveryOrigin == .automatic { cancelRecovery() }
        if networks.names.isEmpty && routeOrigin == .automatic {
            cancelRecovery()
            if mode == .full { requestRelease() }
            else { change(to: false) }
            return
        }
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
            requestWiFiAccess()
        } else {
            // Pausing the rule leaves the current connection under manual control.
            if recoveryOrigin == .automatic { cancelRecovery() }
            if release?.followsWiFi == true { release = nil }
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
        refreshWiFiWarning(current)

        let route: WiFiPolicy.Route = active && routeOrigin == .automatic ? .automatic :
            (!active && status?.activeID == nil ? .idle : .other)
        let ready = canRoute && gatewayAlert == nil && (active || provider != .netBird || backupReady || mode == .smart)
        if let desired = policy.observe(ssid: current, networks: wifiSettings.networks,
                                        route: route, routable: ready) {
            if !desired { cancelRecovery() }
            if !desired && mode == .full { requestRelease(followsWiFi: true) }
            else if !reconnecting { change(to: desired, origin: .automatic) }
        }
        return !policy.needsConfirmation && current.map(wifiSettings.networks.contains) == true
    }
}

#if DEBUG
extension TunnelModel {
    func previewSmart(dns: HomeDNS = .ready) {
        homeDNS = dns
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

    func preview(active: Bool, switching: Bool? = nil, warning: Bool = false, recovering: Bool = false) {
        recoveryOrigin = recovering ? .manual : nil
        commandError = warning ? "Check your connection." : nil
        self.switching = switching
        failure = nil
        wifiWarning = nil
        preferences.error = nil
        mode = .full
        smartConnected = false
        provider = .tailscale
        usingBackup = false
        backupEnabled = false
        homeDNS = .ready
        previewing = true
        showIP = true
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
