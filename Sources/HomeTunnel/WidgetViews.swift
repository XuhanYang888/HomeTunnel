import SwiftUI
import WidgetKit

struct WidgetFace {
    let snapshot: WidgetSnapshot?
    let coffee: Bool
    let wide: Bool

    var connected: Bool { snapshot?.route == .smart || snapshot?.route == .full }
    var awake: Bool { snapshot?.power == .mac || snapshot?.power == .display }
    var stopped: Bool { snapshot == nil || snapshot?.route == .closed }

    var background: String {
        if coffee { return awake ? "coffee" : "rest" }
        return (wide ? "wide" : "small") + (connected ? "-night" : "")
    }

    var symbol: String {
        if coffee { return awake ? "cup.and.saucer.fill" : "cup.and.saucer" }
        switch snapshot?.route {
        case .interrupted, .unavailable: return "exclamationmark.triangle.fill"
        case .checking, .changing: return "arrow.triangle.2.circlepath"
        default: return connected ? "house.fill" : "house"
        }
    }

    var headline: String {
        guard !stopped, let snapshot else { return "Open App" }
        if coffee { return snapshot.power == .unavailable ? "Check" : "Off" }
        switch snapshot.route {
        case .smart: return "Smart"
        case .full: return "Full"
        case .off: return "Off"
        case .checking: return "Checking"
        case .changing: return "Switching"
        case .otherExit: return "Other Exit"
        case .interrupted: return "Interrupted"
        case .unavailable: return "Check Setup"
        case .closed: return "Open App"
        }
    }

    var detail: String {
        guard let snapshot else { return "Check status" }
        if stopped { return "App closed" }
        if coffee {
            switch snapshot.power {
            case .mac: return "Mac Only"
            case .display: return "Mac + Display"
            case .off: return "Idle sleep allowed"
            case .unavailable: return "Power settings"
            }
        }
        switch snapshot.route {
        case .interrupted, .unavailable: return "Check routing"
        case .otherExit: return "Check provider"
        default: return snapshot.network?.rawValue ?? "HomeTunnel"
        }
    }
}

struct WidgetBackdrop: View {
    let face: WidgetFace
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let dark = scheme == .dark && (face.coffee || !face.connected)
        let name = face.background + (dark ? "-dark" : "")
        if let url = Bundle.main.url(forResource: name, withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            Image(nsImage: image).resizable().accessibilityHidden(true)
        } else {
            Color(nsColor: dark || face.connected && !face.coffee ? .black : .white)
        }
    }
}

struct WidgetContent: View {
    let face: WidgetFace
    let illustrated: Bool
    @Environment(\.colorScheme) private var scheme

    private var ink: Color {
        guard illustrated else { return .primary }
        if scheme == .dark || (!face.coffee && face.connected) { return .white }
        return face.coffee && face.awake ? Color(red: 0.31, green: 0.14, blue: 0.11) :
            Color(red: 0.06, green: 0.14, blue: 0.28)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Image(systemName: face.symbol).widgetAccentable().accessibilityHidden(true)
                Text(face.coffee ? "Keep Awake" : "HomeTunnel")
                Spacer(minLength: 0)
                if face.wide {
                    Link(destination: WidgetDestination.diagnostics.url) {
                        Label("Diagnostics", systemImage: "waveform.path.ecg")
                            .labelStyle(.titleAndIcon)
                            .font(.subheadline.weight(.medium))
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .font(.headline)
            if !illustrated { Spacer(minLength: 0) }
            Group {
                if face.coffee, let start = face.snapshot?.awakeSince, face.awake {
                    Text(start, style: .timer)
                        .monospacedDigit()
                        .accessibilityLabel("Time awake").accessibilityValue(Text(start, style: .timer))
                } else {
                    Text(face.headline)
                }
            }
            .font(face.wide ? .largeTitle.bold() : .title.bold())
            .padding(.top, face.wide ? 3 : 1)
            .minimumScaleFactor(0.68)
            HStack(spacing: 5) {
                Text(face.detail)
                if face.wide, !face.stopped, let date = face.snapshot?.updated {
                    Text("·").accessibilityHidden(true)
                    Text(date, style: .time)
                        .accessibilityLabel("Updated at \(date.formatted(date: .omitted, time: .shortened))")
                }
            }
            .font(.subheadline.weight(.medium))
            if illustrated { Spacer(minLength: 0) }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .foregroundStyle(ink)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct WidgetView: View {
    let snapshot: WidgetSnapshot?
    let coffee: Bool
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var rendering
    @Environment(\.showsWidgetContainerBackground) private var showsBackground
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        let face = WidgetFace(snapshot: snapshot, coffee: coffee, wide: family == .systemMedium)
        let illustrated = rendering == .fullColor && showsBackground && contrast != .increased
        WidgetContent(face: face, illustrated: illustrated)
            .containerBackground(for: .widget) {
                if illustrated { WidgetBackdrop(face: face) }
                else { Color(nsColor: .windowBackgroundColor) }
            }
            .widgetURL(WidgetDestination.controls.url)
    }
}
