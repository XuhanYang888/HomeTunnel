import SwiftUI
import WidgetKit
import Darwin

struct StatusEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
}

struct StatusProvider: TimelineProvider {
    // The sandbox's home URL points into the extension's own container.
    // Resolve the signed-in user's home for the single read-only exception.
    static func read(now: Date) -> WidgetSnapshot? {
        var record = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16_384)
        let home: URL? = buffer.withUnsafeMutableBufferPointer { bytes in
            guard getpwuid_r(getuid(), &record, bytes.baseAddress!, bytes.count, &result) == 0,
                  result != nil, let directory = record.pw_dir else { return nil }
            return URL(fileURLWithFileSystemRepresentation: directory, isDirectory: true, relativeTo: nil)
        }
        guard let home else { return nil }
        return WidgetSnapshot.read(from: WidgetSnapshot.path(home: home), now: now)
    }

    func placeholder(in context: Context) -> StatusEntry {
        let now = Date()
        return StatusEntry(date: now, snapshot: WidgetSnapshot(route: .smart, network: .tailscale,
            power: .display, awakeSince: now.addingTimeInterval(-1480), updated: now))
    }

    func getSnapshot(in context: Context, completion: @escaping (StatusEntry) -> Void) {
        let now = Date()
        completion(context.isPreview ? placeholder(in: context) : StatusEntry(date: now, snapshot: Self.read(now: now)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StatusEntry>) -> Void) {
        let now = Date()
        let value = Self.read(now: now)
        var entries = [StatusEntry(date: now, snapshot: value)]
        if let value {
            // If refresh is delayed, stop claiming a live connection.
            entries.append(StatusEntry(date: value.updated.addingTimeInterval(WidgetSnapshot.lifetime), snapshot: nil))
        }
        completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(15 * 60))))
    }
}

struct ConnectionWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "HomeTunnelConnection", provider: StatusProvider()) { entry in
            WidgetView(snapshot: entry.snapshot, coffee: false)
        }
        .configurationDisplayName("Connection")
        .description("Check your routing mode and open HomeTunnel’s controls.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct AwakeWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "HomeTunnelAwake", provider: StatusProvider()) { entry in
            WidgetView(snapshot: entry.snapshot, coffee: true)
        }
        .configurationDisplayName("Keep Awake")
        .description("See how long Keep Awake has been on and whether it includes the display.")
        .supportedFamilies([.systemSmall])
    }
}

@main struct HomeTunnelWidgets: WidgetBundle {
    var body: some Widget {
        ConnectionWidget()
        AwakeWidget()
    }
}
