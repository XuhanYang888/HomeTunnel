import Foundation
import SystemConfiguration
import Darwin

struct ProxyState {
    let id: String
    let name: String
    let config: [String: Any]
    let primary: Bool

    static func read(id: String? = nil) throws -> ProxyState {
        guard let prefs = SCPreferencesCreate(nil, "HomeTunnel" as CFString, nil),
              let current = SCNetworkSetCopyCurrent(prefs),
              let services = SCNetworkSetCopyServices(current) as? [SCNetworkService] else {
            throw WiFiProxy.unavailable
        }
        let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        let primary = global?["PrimaryService"] as? String
        guard let wanted = id ?? primary,
              let service = services.first(where: { SCNetworkServiceGetServiceID($0) as String? == wanted }),
              let interface = SCNetworkServiceGetInterface(service),
              SCNetworkInterfaceGetInterfaceType(interface) as String? == kSCNetworkInterfaceTypeIEEE80211 as String,
              let name = SCNetworkServiceGetName(service) as String?, !name.hasPrefix("-"),
              let proxies = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
              SCNetworkProtocolGetEnabled(proxies),
              let config = SCNetworkProtocolGetConfiguration(proxies) as? [String: Any] else {
            throw WiFiProxy.unavailable
        }
        return ProxyState(id: wanted, name: name, config: config, primary: primary == wanted)
    }

    static func effective() -> [String: Any]? {
        SCDynamicStoreCopyProxies(nil) as? [String: Any]
    }

    static func conflict(_ config: [String: Any]) -> Bool {
        ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable",
         "HTTPSRequiresPassword"].contains { (config[$0] as? NSNumber)?.boolValue == true }
    }

    static func matches(_ config: [String: Any], port: Int) -> Bool {
        config["HTTPSProxy"] as? String == "127.0.0.1" && config["HTTPSPort"] as? Int == port &&
        (config["HTTPSRequiresPassword"] as? NSNumber)?.boolValue != true
    }

    static func pointsToUs(_ config: [String: Any], port: Int) -> Bool {
        (config["HTTPSEnable"] as? NSNumber)?.boolValue == true && matches(config, port: port)
    }

    func available(previous: Int?) -> Bool {
        guard primary, !Self.conflict(config) else { return false }
        let server = config["HTTPSProxy"] as? String ?? ""
        let port = config["HTTPSPort"] as? Int ?? 0
        return (server.isEmpty && port == 0) ||
            (server == "127.0.0.1" && port > 0 && previous == port)
    }
}

/// Commands run serially. Record the exact service and random port before
/// writing, so a restart can undo our own setting without touching a new one.
final class WiFiProxy {
    static let unavailable = TunnelError.message("Smart Routing needs a direct Wi-Fi connection.")
    static let conflict = TunnelError.message("Wi-Fi already has proxy settings. Check System Settings or use Full Tunnel.")
    static let restoreError = TunnelError.message("Check Secure Web Proxy in Wi-Fi settings. HomeTunnel couldn’t restore it.")
    private let defaults: UserDefaults
    private let read: (String?) throws -> ProxyState
    private let effective: () -> [String: Any]?
    private let run: ([String]) async throws -> Void
    private let key = "smartProxyLease"
    private var watchdog: Pipe?
    private let previousKey = "lastSmartProxyPorts"
    private var previous: [String: Int] { defaults.dictionary(forKey: previousKey) as? [String: Int] ?? [:] }
    var needsRestore: Bool { defaults.object(forKey: key) != nil }

    init(defaults: UserDefaults = .standard, read: @escaping (String?) throws -> ProxyState = ProxyState.read,
         effective: @escaping () -> [String: Any]? = ProxyState.effective,
         run: @escaping ([String]) async throws -> Void = { args in
             let command = Process()
             command.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
             command.arguments = args
             _ = try await CommandOutput.read(command, failure: "macOS couldn’t change the Wi-Fi HTTPS proxy.")
         }) {
        self.defaults = defaults
        self.read = read
        self.effective = effective
        self.run = run
    }

    // The watchdog and GUI use separate processes. Hold a kernel lock across
    // the read, networksetup calls and final record update. Never wait on an
    // actor thread. A contended lock leaves the record for the next retry.
    private func lockSettings() throws -> Int32 {
        guard defaults === UserDefaults.standard else { return -1 }
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
            .appendingPathComponent("HomeTunnel", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent("proxy.lock").path,
                      O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw Self.restoreError }
        guard defaults.synchronize() else { close(fd); throw Self.restoreError }
        return fd
    }

    func enable(port: UInt16, isolation: isolated (any Actor)? = #isolation) async throws {
        let fd = try lockSettings()
        defer { if fd >= 0 { close(fd) } }
        let state = try read(nil)
        guard !needsRestore, state.available(previous: previous[state.id]),
              let active = effective(), !ProxyState.conflict(active) else { throw Self.conflict }
        let token = UUID().uuidString
        defaults.set(["id": state.id, "port": Int(port), "token": token], forKey: key)
        guard defaults.synchronize() else { throw Self.restoreError }
        if Bundle.main.bundleIdentifier == "app.hometunnel.mac", let binary = Bundle.main.executableURL {
            let child = Process()
            let pipe = Pipe()
            child.executableURL = binary
            child.arguments = ["--watch-smart-proxy", token]
            child.standardInput = pipe
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            try child.run()
            watchdog = pipe
        }
        try Task.checkCancellation()
        guard let latest = try? read(state.id), latest.id == state.id, latest.name == state.name,
              latest.available(previous: previous[state.id]),
              let current = effective(), !ProxyState.conflict(current),
              defaults.dictionary(forKey: key)?["token"] as? String == token else { throw Self.conflict }
        try await run(["-setsecurewebproxy", state.name, "127.0.0.1", String(port), "off"])
        for _ in 0..<25 {
            if isActive { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw TunnelError.message("macOS didn’t activate the Wi-Fi HTTPS proxy. Check your network permissions.")
    }

    var isActive: Bool {
        guard let lease = defaults.dictionary(forKey: key),
              let id = lease["id"] as? String, let port = lease["port"] as? Int,
              let state = try? read(id), state.primary, let active = effective() else { return false }
        return ProxyState.pointsToUs(state.config, port: port) && ProxyState.pointsToUs(active, port: port)
    }

    func restore(expectedToken: String? = nil, isolation: isolated (any Actor)? = #isolation) async throws {
        guard needsRestore || expectedToken != nil else { return }
        let fd = try lockSettings()
        defer { if fd >= 0 { close(fd) } }
        guard let lease = defaults.dictionary(forKey: key) else { return }
        guard let id = lease["id"] as? String, let port = lease["port"] as? Int,
              let token = lease["token"] as? String else { throw Self.restoreError }
        if let expectedToken, token != expectedToken { return }
        func ownsLease() -> Bool {
            guard let value = defaults.dictionary(forKey: key) else { return false }
            return value["id"] as? String == id && value["port"] as? Int == port && value["token"] as? String == token
        }
        guard let state = try? read(id), state.id == id else { throw Self.restoreError }
        guard ownsLease() else { return }
        if ProxyState.pointsToUs(state.config, port: port) {
            do { try await run(["-setsecurewebproxystate", state.name, "off"]) }
            catch { throw Self.restoreError }
            guard ownsLease() else { return }
            guard let after = try? read(id), after.id == id, !ProxyState.pointsToUs(after.config, port: port) else {
                throw Self.restoreError
            }
        }
        // Turning the proxy off can leave a dormant address. Clear only
        // our own values. Older macOS versions may reject a blank server.
        var ports = previous
        ports[id] = nil
        if let inactive = try? read(id), inactive.id == id, ownsLease(), ProxyState.matches(inactive.config, port: port),
           (inactive.config["HTTPSEnable"] as? NSNumber)?.boolValue != true {
            try? await run(["-setsecurewebproxy", inactive.name, "", "0", "off"])
            guard ownsLease() else { return }
            guard let after = try? read(id), after.id == id else { throw Self.restoreError }
            if ProxyState.matches(after.config, port: port) { ports[id] = port }
            if (after.config["HTTPSEnable"] as? NSNumber)?.boolValue == true,
               (after.config["HTTPSProxy"] as? String ?? "").isEmpty {
                try await run(["-setsecurewebproxystate", after.name, "off"])
            }
        }
        guard ownsLease() else { return }
        guard let final = try? read(id), final.id == id,
              !ProxyState.pointsToUs(final.config, port: port) else { throw Self.restoreError }
        defaults.set(ports, forKey: previousKey)
        defaults.removeObject(forKey: key)
        defaults.synchronize()
        try? watchdog?.fileHandleForWriting.close()
        watchdog = nil
    }

    // A child waits on a pipe, without polling or opening a second GUI.
    // On an abnormal exit only the abandoned session's token may match.
    static func watch(_ token: String) async {
        _ = FileHandle.standardInput.readDataToEndOfFile()
        let settings = WiFiProxy()
        for _ in 0..<3 {
            if (try? await settings.restore(expectedToken: token)) != nil { return }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
