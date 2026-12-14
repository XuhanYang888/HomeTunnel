import AppKit
import Carbon.HIToolbox
import CoreLocation
import CoreWLAN
import ServiceManagement

@MainActor
protocol WiFiReading {
    var current: String? { get }
    var accessGranted: Bool { get }
    func capture(_ completion: @escaping (String?) -> Void)
}

@MainActor
final class WiFi: NSObject, CLLocationManagerDelegate, WiFiReading {
    private lazy var manager: CLLocationManager = {
        let manager = CLLocationManager()
        manager.delegate = self
        return manager
    }()
    private var pending: ((String?) -> Void)?

    var current: String? {
        guard accessGranted,
              let bytes = CWWiFiClient.shared().interface()?.ssidData() else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    var accessGranted: Bool {
        manager.authorizationStatus == .authorizedAlways
    }

    func capture(_ completion: @escaping (String?) -> Void) {
        if manager.authorizationStatus == .notDetermined {
            pending = completion
            manager.requestWhenInUseAuthorization()
        } else {
            completion(current)
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            guard self.manager.authorizationStatus != .notDetermined else { return }
            let completion = pending
            pending = nil
            completion?(current)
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
    @Published var login = Preferences.launchEnabled
    @Published var shortcutEnabled = false
    @Published var error: String?
    let shortcut = Shortcut()

    func changeShortcut(_ enabled: Bool) {
        shortcutEnabled = shortcut.enable(enabled)
        UserDefaults.standard.set(shortcutEnabled, forKey: "shortcut")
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
