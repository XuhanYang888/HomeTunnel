import AppKit
import Carbon.HIToolbox
import CoreLocation
import CoreWLAN
import ServiceManagement

enum WiFiAccess {
    case undetermined, denied, granted

    init(_ status: CLAuthorizationStatus) {
        // Native macOS uses a single granted state for both request APIs.
        switch status {
        case .authorizedAlways: self = .granted
        case .notDetermined: self = .undetermined
        default: self = .denied
        }
    }

    var message: String {
        switch self {
        case .undetermined: "HomeTunnel needs permission to read Wi-Fi names."
        case .denied: "Allow HomeTunnel in System Settings → Privacy & Security → Location Services."
        case .granted: "Waiting for a Wi-Fi network with a readable name."
        }
    }
}

@MainActor
protocol WiFiReading: AnyObject {
    var current: String? { get }
    var access: WiFiAccess { get }
    var authorizationChanged: (() -> Void)? { get set }
    func capture(_ completion: @escaping (String?) -> Void)
}

@MainActor
final class WiFi: NSObject, CLLocationManagerDelegate, WiFiReading {
    private lazy var manager: CLLocationManager = {
        let manager = CLLocationManager()
        manager.delegate = self
        return manager
    }()
    private var pending: [(String?) -> Void] = []
    private var promptTimeout: Task<Void, Never>?
    var authorizationChanged: (() -> Void)?
    var access: WiFiAccess { WiFiAccess(manager.authorizationStatus) }

    var current: String? {
        guard access == .granted, let interface = CWWiFiClient.shared().interface() else { return nil }
        // Prefer the original bytes so saved names keep their exact spelling.
        if let bytes = interface.ssidData(), !bytes.isEmpty {
            return String(data: bytes, encoding: .utf8)
        }
        return interface.ssid()
    }

    func capture(_ completion: @escaping (String?) -> Void) {
        guard access == .undetermined else { completion(current); return }
        pending.append(completion)
        guard pending.count == 1 else { return }
        manager.requestWhenInUseAuthorization()
        // macOS may skip a prompt if the app lost focus during the request.
        // Leave Add Current Network usable even if no callback arrives.
        promptTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            self?.finishCapture()
        }
    }

    private func finishCapture() {
        promptTimeout?.cancel()
        promptTimeout = nil
        guard !pending.isEmpty else { return }
        let callbacks = pending
        pending.removeAll()
        let name = current
        callbacks.forEach { $0(name) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // A change in System Settings also matters with no sheet open.
            authorizationChanged?()
            if access != .undetermined { finishCapture() }
        }
    }
}

@MainActor
final class Shortcut {
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?
    var action: (() -> Void)?

    func enable(_ enabled: Bool) -> Bool {
        if let key { UnregisterEventHotKey(key); self.key = nil }
        guard enabled else { return false }
        if handler == nil {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var hotKey = EventHotKeyID()
                let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKey)
                guard result == noErr, hotKey.signature == 0x48544E4C else { return OSStatus(eventNotHandledErr) }
                let shortcut = Unmanaged<Shortcut>.fromOpaque(context).takeUnretainedValue()
                DispatchQueue.main.async { shortcut.action?() }
                return noErr
            }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
            if result != noErr { return false }
        }
        let id = EventHotKeyID(signature: 0x48544E4C, id: 1)
        return RegisterEventHotKey(UInt32(kVK_ANSI_H), UInt32(controlKey | optionKey), id,
                                   GetApplicationEventTarget(), 0, &key) == noErr
    }
}

@MainActor
final class Preferences: ObservableObject {
    static var bundled: Bool { Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil }
    static var launchEnabled: Bool { bundled && SMAppService.mainApp.status == .enabled }
    @Published var connectionWidget = DesktopSize(rawValue: UserDefaults.standard.string(forKey: "desktopConnection") ?? "") ?? .off {
        didSet { UserDefaults.standard.set(connectionWidget.rawValue, forKey: "desktopConnection") }
    }
    @Published var awakeWidget = UserDefaults.standard.bool(forKey: "desktopAwake") {
        didSet { UserDefaults.standard.set(awakeWidget, forKey: "desktopAwake") }
    }
    @Published var section: SettingsSection = .general
    @Published var login = Preferences.launchEnabled
    @Published var shortcutEnabled = false
    @Published var error: String?
    let shortcut = Shortcut()

    func changeShortcut(_ enabled: Bool) {
        shortcutEnabled = shortcut.enable(enabled)
        UserDefaults.standard.set(enabled, forKey: "shortcut")
        error = enabled && !shortcutEnabled ? "Control–Option–H is already in use." : nil
    }

    func changeLogin(_ enabled: Bool) {
        guard Self.bundled else { return }
        error = nil
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            if SMAppService.mainApp.status == .requiresApproval {
                error = "Allow HomeTunnel under Login Items in System Settings."
            }
        } catch {
            self.error = error.localizedDescription
        }
        login = SMAppService.mainApp.status == .enabled
    }
}
