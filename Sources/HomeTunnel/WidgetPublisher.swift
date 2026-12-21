import Foundation
import Combine
import WidgetKit

extension TunnelModel {
    var widgetRoute: WidgetSnapshot.Route {
        if reconnecting || busy { return .changing }
        if disconnectPending || proxyError != nil || dnsError != nil { return .interrupted }
        if failure != nil { return .unavailable }
        if otherNode { return .otherExit }
        if status == nil { return .checking }
        if active {
            if checkingHomeDNS { return .checking }
            guard routeVerified, !interrupted, !mayGoDirect else { return .interrupted }
            return mode == .full ? .full : .smart
        }
        return issue == nil ? .off : .unavailable
    }

    func widgetSnapshot(previous: WidgetSnapshot?, now: Date) -> WidgetSnapshot {
        let power: WidgetSnapshot.Power = powerError != nil ? .unavailable :
            (awake ? (awakeMode == .macOnly ? .mac : .display) : .off)
        let since = previous?.awakeSince.flatMap { $0 <= now ? $0 : nil } ?? now
        return WidgetSnapshot(route: widgetRoute, network: provider == .tailscale ? .tailscale : .netBird,
                              power: power, awakeSince: awake && powerError == nil ? since : nil, updated: now)
    }
}

@MainActor final class WidgetPublisher: ObservableObject {
    @Published private(set) var current: WidgetSnapshot?
    private var previous: WidgetSnapshot?
    private let file = WidgetSnapshot.path(home: FileManager.default.homeDirectoryForCurrentUser)
    private var heartbeat: Timer?
    private var pending: Task<Void, Never>?

    func start(_ model: TunnelModel) {
        publish(model.widgetSnapshot(previous: nil, now: .now))
        // Refresh the file for WidgetKit's next scheduled read, even if there
        // are no model changes. Do not spend reloads on the heartbeat.
        heartbeat = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self, weak model] _ in
            Task { @MainActor in
                guard let self, let model, self.heartbeat != nil else { return }
                self.publish(model.widgetSnapshot(previous: self.previous, now: .now), refresh: true)
            }
        }
        heartbeat?.tolerance = 30
    }

    func changed(_ model: TunnelModel) {
        guard heartbeat != nil, pending == nil else { return }
        pending = Task { [weak self, weak model] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, let model else { return }
            self.pending = nil
            self.publish(model.widgetSnapshot(previous: self.previous, now: .now))
        }
    }

    func close() {
        guard heartbeat != nil else { return }
        heartbeat?.invalidate()
        heartbeat = nil
        pending?.cancel()
        publish(WidgetSnapshot(route: .closed, power: .off, updated: .now))
    }

    private func publish(_ next: WidgetSnapshot, refresh: Bool = false) {
        var prior = previous
        prior?.updated = next.updated
        let changed = prior != next
        guard changed || refresh else { return }
        current = next
        do {
            try next.write(to: file)
            previous = next
            if changed { WidgetCenter.shared.reloadAllTimelines() }
        } catch {
            // Retry on the next model update. A widget write must never
            // interfere with connecting or restoring the network.
            previous = nil
        }
    }
}
