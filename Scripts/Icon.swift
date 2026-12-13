import SwiftUI

struct HomeIcon: View {
    var body: some View {
        Canvas { context, size in
            let scale = size.width / 1024
            context.scaleBy(x: scale, y: scale)
            let tile = Path(roundedRect: .init(x: 100, y: 100, width: 824, height: 824),
                            cornerRadius: 181, style: .continuous)
            context.drawLayer { layer in
                layer.addFilter(.shadow(color: .black.opacity(0.26), radius: 17, y: 14))
                layer.fill(tile, with: .linearGradient(Gradient(colors: [
                    Color(red: 0.31, green: 0.80, blue: 1),
                    Color(red: 0.09, green: 0.46, blue: 0.98),
                    Color(red: 0.12, green: 0.16, blue: 0.68)
                ]), startPoint: .init(x: 310,y: 100), endPoint: .init(x: 670,y: 924)))
            }
            context.clip(to: tile)
            context.fill(Path(ellipseIn: CGRect(x: -480, y: 630, width: 1410, height: 900)), with: .color(.white.opacity(0.12)))
            context.fill(Path(ellipseIn: CGRect(x: 370, y: 565, width: 1300, height: 1030)), with: .color(.white.opacity(0.11)))
            let glyph = Path("225 455 m 485 246 l 500 233 524 233 539 246 c 799 455 l 839 489 791 544 752 513 c 741 504 l 741 684 l 741 710 723 729 697 729 c 595 729 l 595 597 l 595 485 429 485 429 597 c 429 729 l 327 729 l 301 729 283 710 283 684 c 283 504 l 272 513 l 233 544 185 489 225 455 c h")!
            context.drawLayer { layer in
                layer.addFilter(.shadow(color: .indigo.opacity(0.48), radius: 14, y: 14))
                layer.fill(glyph, with: .linearGradient(Gradient(colors: [.white, Color(red: 0.88, green: 0.96, blue: 1)]),
                                                       startPoint: .init(x: 512, y: 525), endPoint: .init(x: 512, y: 733)))
            }
            let path = Path("512 670 m 378 756 748 784 533 944 c 294 944 l 683 791 314 762 512 670 c h")!
            context.fill(path, with: .linearGradient(Gradient(colors: [.white, .cyan.opacity(0.55)]),
                                                    startPoint: .init(x: 512, y: 684), endPoint: .init(x: 512, y: 924)))
            context.stroke(tile, with: .color(.white.opacity(0.3)), lineWidth: 9)
        }
    }
}

@main
struct Generate {
    @MainActor static func main() throws {
        for size in [16, 32, 128, 256, 512] {
            for multiplier in 1...2 {
                let pixels = CGFloat(size * multiplier)
                let renderer = ImageRenderer(content: HomeIcon().frame(width: pixels, height: pixels))
                let image = NSBitmapImageRep(cgImage: renderer.cgImage!)
                let name = "icon_\(size)x\(size)" + (multiplier == 2 ? "@2x" : "")
                let url = URL(fileURLWithPath: ".build/HomeTunnel.iconset/\(name).png")
                try image.representation(using: .png, properties: [:])!.write(to: url)
            }
        }
    }
}
