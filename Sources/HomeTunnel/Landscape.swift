import SwiftUI

// Draw at the popover's logical size so that the landscape stays sharp on any display.
struct Landscape: View {
    let night: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 312, y: size.height / 180)
            let dark = scheme == .dark
            func color(_ day: UInt32, _ evening: UInt32, _ dusk: UInt32) -> Color {
                let n = night ? evening : (dark ? dusk : day)
                return Color(red: Double(n >> 16) / 255, green: Double(n >> 8 & 255) / 255, blue: Double(n & 255) / 255)
            }
            func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ tint: Color) {
                context.fill(Path(CGRect(x: x, y: y, width: w, height: h)), with: .color(tint))
            }
            func disk(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ tint: Color) {
                context.fill(Path(ellipseIn: CGRect(x: x-r, y: y-r, width: r*2, height: r*2)), with: .color(tint))
            }
            func shape(_ path: String, _ tint: Color) {
                if let outline = Path(path) { context.fill(outline, with: .color(tint)) }
            }
            let sky = [color(0xB8D9FF, 0x13295D, 0x273653), color(0xE0EDFF, 0x425ABD, 0x475F82),
                       color(0xFFF1D8, 0xFAAC94, 0xD39994)]
            let frame = Path(CGRect(x: 0, y: 0, width: 312, height: 144))
            context.fill(frame, with: .linearGradient(Gradient(colors: sky), startPoint: .zero, endPoint: CGPoint(x: 0, y: 114)))
            let sun = CGPoint(x: 189, y: 61)
            context.fill(frame, with: .radialGradient(Gradient(colors: [.white.opacity(night ? 0.16 : 0.5), .white.opacity(0)]),
                                                       center: sun, startRadius: 6, endRadius: 52))
            if night {
                for (x, y, r) in [(147.0,18.0,0.7),(168,39,1.0),(222,15,0.8),(294,69,1.1),(242,45,0.6),
                                  (130,56,0.8),(198,28,0.7),(217,55,1.1),(154,64,0.5),(233,30,0.55)] {
                    disk(x, y, r, .white.opacity(0.8))
                }
                shape("194 52 m 183 56 185 70 198 68 c 189 78 174 65 182 55 c 185 52 189 50 194 52 c h", .white)
            } else {
                disk(sun.x, sun.y, 11, color(0xFFFEF6, 0xFFFFFF, 0xFFEAC7))
                shape("93 77 m 105 77 103 69 117 72 c 128 59 145 69 146 73 c 157 72 161 76 165 77 c h", .white.opacity(0.34))
                shape("211 65 m 220 65 218 60 228 61 c 235 55 243 59 245 62 c 252 62 254 64 259 65 c h", .white.opacity(0.28))
            }
            shape("0 78 m 26 68 49 94 76 90 c 123 80 119 77 147 84 c 182 94 200 72 231 76 c 273 83 282 54 312 60 c 312 144 l 0 144 l h",
                  color(0xB0CFF2, 0x7C78C3, 0x8084AC))
            shape("0 92 m 47 72 73 115 137 96 c 209 73 233 112 312 72 c 312 144 l 0 144 l h",
                  color(0x81AFDF, 0x4957A2, 0x50618B))
            let forest = color(0x518DC0, 0x324794, 0x354C77)
            shape("0 89 m 48 92 70 124 132 110 c 202 96 236 121 312 87 c 312 144 l 0 144 l h", forest)
            func pine(_ x: CGFloat, _ base: CGFloat, _ height: CGFloat, _ tint: Color) {
                var path = Path()
                for (u, v) in [(0.0,1.0),(0.122,0.56),(0.071,0.58),(0.184,0.27),(0.104,0.29),
                               (0.22,0.0),(-0.22,0),(-0.104,0.29),(-0.184,0.27),(-0.071,0.58),(-0.122,0.56)] {
                    let p = CGPoint(x: x + height * u, y: base - height * v)
                    if path.isEmpty { path.move(to: p) } else { path.addLine(to: p) }
                }
                context.fill(path, with: .color(tint))
            }
            for (x, y, h) in [(9.0,96.0,19.0),(17,97,12),(26,100,19),(43,106,13),(51,108,10),
                              (166,110,14),(174,110,19),(182,109,11),(253,109,20),(267,107,29),(296,100,37)] {
                pine(x, y, h, forest)
            }
            let lawn = color(0x387CAE, 0x23367C, 0x293E64)
            shape("0 123 m 76 142 125 106 199 104 c 257 101 273 114 312 117 c 312 144 l 0 144 l h", lawn)
            let shadow = color(0x224D7C, 0x142359, 0x162847)
            // Extend the foreground beneath the floating mode selector.
            rect(0, 143.5, 312, 37, shadow)
            shape("93 143.5 m 139 143.5 l 115 161 106 169 102 180 c 14 180 l 38 167 75 157 94 144 c h",
                  color(0xA6D9F6, 0x8296EF, 0x8298BF))
            // A small gabled house above the trail.
            rect(230, 69, 5, 17, shadow)
            rect(211, 89, 32, 16, color(0x92BEE3, 0x394A89, 0x617394))
            shape("199 105 m 199 88 l 211 77 l 223 88 l 223 105 l h", color(0xF3FAFF, 0x748BCC, 0x99A7C2))
            shape("195 90 m 210 74 l 233 74 l 247 90 l 222 90 l 211 79 l 200 90 l h", shadow)
            let light = color(0x3E70A3, 0xFFDF92, 0xFFDA96)
            rect(208, 95, 6, 10, shadow)
            rect(209, 86, 4, 5, light)
            for x: CGFloat in [227, 235] { rect(x, 94, 4, 6, light) }
            if night {
                context.fill(frame, with: .radialGradient(Gradient(colors: [.orange.opacity(0.35), .orange.opacity(0)]),
                                                           center: CGPoint(x: 233, y: 97), startRadius: 1, endRadius: 17))
            }
            shape("209 105 m 177 112 239 116 189 124 c 166 128 146 132 138 144 c 94 144 l 117 125 159 125 184 121 c 225 116 169 110 212 105 c h",
                  color(0xA6D9F6, 0x8296EF, 0x8298BF))
            shape("0 102 m 49 103 66 128 132 132 c 109 135 102 137 92 144 c 0 144 l h", shadow)
            shape("154 144 m 207 120 256 126 312 93 c 312 144 l h", shadow)
            for (x,y,h) in [(2.0,119.0,41.0),(18,116,28),(32,122,39),(49,126,25),(66,130,17),
                            (246,128,21),(259,121,32),(274,120,54),(289,116,37),(306,110,52)] {
                pine(x, y, h, shadow)
            }
        }
        .accessibilityHidden(true)
    }
}
