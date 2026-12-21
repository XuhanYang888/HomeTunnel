import SwiftUI

// Only the background is rasterized. WidgetKit owns all text, symbols,
// margins and clipping, including when macOS removes the background.
private func rgb(_ hex: Int) -> Color {
    Color(red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255)
}

private struct Skyline: View {
    let night: Bool
    let wide: Bool
    let dark: Bool

    var body: some View {
        let sky = rgb(night ? 0x13295D : (dark ? 0x273653 : 0xB8D9FF))
        ZStack(alignment: .bottomTrailing) {
            sky
            Landscape(night: night)
                .frame(width: wide ? 340 : 196, height: wide ? 196 : 113)
                .offset(y: wide ? 38 : 5)
            LinearGradient(stops: [
                .init(color: sky, location: 0),
                .init(color: sky.opacity(0.85), location: wide ? 0.14 : 0.43),
                .init(color: sky.opacity(0), location: wide ? 0.37 : 0.54)
            ], startPoint: .top, endPoint: .bottom)
            if wide {
                LinearGradient(colors: [sky.opacity(0.94), sky.opacity(0)],
                               startPoint: .init(x: 0.38, y: 0), endPoint: .init(x: 0.55, y: 0))
                    .mask(LinearGradient(colors: [.white, .clear], startPoint: .init(x: 0, y: 0.515), endPoint: .init(x: 0, y: 0.90)))
            }
        }
        .frame(width: wide ? 340 : 158, height: 158)
        .clipped()
        .environment(\.colorScheme, dark ? .dark : .light)
    }
}

private struct Coffee: View {
    let active: Bool
    let dark: Bool

    var body: some View {
        let top = rgb(dark ? (active ? 0x412537 : 0x202A45) : (active ? 0xFFF1D6 : 0xE0EDFF))
        let horizon = rgb(dark ? (active ? 0xC06A52 : 0x586487) : (active ? 0xFFBE71 : 0xABC1E8))
        let table = rgb(active ? 0xA04636 : 0x435786)
        Canvas { c, size in
            let frame = Path(CGRect(origin: .zero, size: size))
            c.fill(frame, with: .linearGradient(Gradient(colors: [top, horizon]),
                                                startPoint: CGPoint(x: 0, y: 48), endPoint: CGPoint(x: 0, y: 133)))
            func ellipse(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: Color) {
                c.fill(Path(ellipseIn: CGRect(x: x, y: y, width: w, height: h)), with: .color(color))
            }
            func fill(_ path: String, _ color: Color) { c.fill(Path(path)!, with: .color(color)) }
            fill("0 124 m 44 118 103 98 158 116 c 158 158 l 0 158 l h", table.opacity(0.29))
            fill("0 111 m 66 125 100 132 158 120 c 158 158 l 0 158 l h", table)
            c.translateBy(x: 13, y: 6)
            ellipse(26, 131, 82, 10, .black.opacity(0.2))
            ellipse(56, 128, 77, 12, .white.opacity(0.82))
            ellipse(65, 130, 56, 7, table.opacity(0.55))
            c.stroke(Path("115 106 m 143 93 140 124 112 123 c")!, with: .color(.white), lineWidth: 5)
            fill("68 100 m 118 100 l 118 120 112 134 93 134 c 74 134 68 120 68 100 c h", .white)
            fill("68 100 m 82 100 l 82 121 89 133 103 132 c 80 140 68 122 68 100 c h", table.opacity(0.18))
            ellipse(68, 94, 50, 13, .white)
            ellipse(71, 97, 44, 9, rgb(0x552E32))
            ellipse(74, 99, 37, 6, rgb(0xB7633E))
            if active {
                for x in [85.0, 94, 103] {
                    var line = Path()
                    line.move(to: .init(x: x, y: 88))
                    line.addCurve(to: .init(x: x, y: 76), control1: .init(x: x+7, y: 82), control2: .init(x: x-7, y: 81))
                    c.stroke(line, with: .color(.white.opacity(0.88)), style: .init(lineWidth: 2.4, lineCap: .round))
                }
            }
        }
        .frame(width: 158, height: 158)
    }
}

@main struct WidgetArt {
    @MainActor static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        func render(_ view: some View, _ name: String) throws {
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let image = renderer.cgImage,
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
            else { throw CocoaError(.fileWriteUnknown) }
            try png.write(to: directory.appendingPathComponent(name + ".png"))
        }
        for dark in [false, true] {
            let suffix = dark ? "-dark" : ""
            for wide in [false, true] {
                let name = wide ? "wide" : "small"
                try render(Skyline(night: false, wide: wide, dark: dark), name + suffix)
                if !dark { try render(Skyline(night: true, wide: wide, dark: false), name + "-night") }
            }
            for active in [false, true] {
                try render(Coffee(active: active, dark: dark), (active ? "coffee" : "rest") + suffix)
            }
        }
    }
}
