import SwiftUI

// Render the same SwiftUI content at representative Mac sizes. This does
// not start the app, request network access or touch real widget data.
@main struct WidgetPreview {
    @MainActor static func main() throws {
        let now = Date()
        let on = WidgetSnapshot(route: .smart, network: .tailscale, power: .display,
                                awakeSince: now.addingTimeInterval(-1463), updated: now)
        let off = WidgetSnapshot(route: .off, network: .netBird, power: .off, updated: now)
        let issue = WidgetSnapshot(route: .interrupted, network: .netBird, power: .unavailable, updated: now)

        func card(_ snapshot: WidgetSnapshot?, coffee: Bool = false, wide: Bool = false,
                  dark: Bool = false, plain: Bool = false) -> some View {
            let face = WidgetFace(snapshot: snapshot, coffee: coffee, wide: wide)
            return WidgetContent(face: face, illustrated: !plain)
                .padding(14)
                .frame(width: wide ? 340 : 158, height: 158)
                .background {
                    if plain { Color(nsColor: .windowBackgroundColor) }
                    else { WidgetBackdrop(face: face) }
                }
                .environment(\.colorScheme, dark ? .dark : .light)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        let gallery = VStack(spacing: 18) {
            HStack(spacing: 18) { card(on); card(off, wide: true); card(on, coffee: true) }
            HStack(spacing: 18) {
                card(off, dark: true); card(on, wide: true, dark: true); card(off, coffee: true, dark: true)
            }
            HStack(spacing: 18) {
                card(issue); card(nil, wide: true, dark: true, plain: true); card(on, coffee: true, plain: true)
            }
        }.padding(18)
        let renderer = ImageRenderer(content: gallery)
        renderer.scale = 2
        let image = NSBitmapImageRep(cgImage: renderer.cgImage!)
        let data = image.representation(using: .png, properties: [:])!
        try data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
    }
}
