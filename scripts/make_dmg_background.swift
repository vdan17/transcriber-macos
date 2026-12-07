// Draws the background of the installer disk image (660x400 points, Retina-ready).
// Usage: swift scripts/make_dmg_background.swift [out.tiff]   (default: Resources/dmg-background.tiff)
// Renders a 1x (660x400) and a 2x (1320x800) bitmap and joins them into one multi-resolution TIFF with
// `tiffutil -cathidpicheck`. The result is committed; run this only when the design changes.
//
// Layout (points, origin at the top left, as in Finder): the app icon sits at (170, 190), the Applications
// shortcut at (490, 190); see scripts/dmg_settings.py. The arrow and the caption live between them.
import AppKit

let width: CGFloat = 660, height: CGFloat = 400
let scriptDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let defaultOut = scriptDir.deletingLastPathComponent().appendingPathComponent("Resources/dmg-background.tiff").path
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : defaultOut

// Brand colours, as in Sources/AppUI/Theme.swift.
let violet = NSColor(calibratedRed: 0.49, green: 0.36, blue: 0.98, alpha: 1)
let pink = NSColor(calibratedRed: 0.93, green: 0.37, blue: 0.62, alpha: 1)
let rgb = CGColorSpaceCreateDeviceRGB()

/// y measured from the top (Finder style) -> CoreGraphics y.
func flipY(_ y: CGFloat) -> CGFloat { height - y }

func render(scale: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width) * scale, pixelsHigh: Int(height) * scale,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    // Same size in points, more pixels: this is what makes the 2x bitmap 144 dpi (the context scales for us).
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    let nsctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = nsctx
    let ctx = nsctx.cgContext
    draw(in: ctx)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func draw(in ctx: CGContext) {
    // 1. Almost white base with a faint vertical shade.
    let base = [NSColor(calibratedRed: 0.995, green: 0.993, blue: 1.0, alpha: 1).cgColor,
                NSColor(calibratedRed: 0.955, green: 0.948, blue: 0.980, alpha: 1).cgColor] as CFArray
    ctx.drawLinearGradient(CGGradient(colorsSpace: rgb, colors: base, locations: [0, 1])!,
                           start: CGPoint(x: 0, y: height), end: CGPoint(x: 0, y: 0), options: [])

    // 2. Faint brand glows in the top corners (like the app window).
    func glow(_ color: NSColor, at center: CGPoint, radius: CGFloat, alpha: CGFloat) {
        let colors = [color.withAlphaComponent(alpha).cgColor, color.withAlphaComponent(0).cgColor] as CFArray
        ctx.drawRadialGradient(CGGradient(colorsSpace: rgb, colors: colors, locations: [0, 1])!,
                               startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
    }
    glow(violet, at: CGPoint(x: 0, y: height), radius: 420, alpha: 0.13)
    glow(pink, at: CGPoint(x: width, y: height), radius: 380, alpha: 0.10)

    // 3. The arrow: a gentle arc from the app icon towards Applications, gradient violet -> pink.
    let start = CGPoint(x: 262, y: flipY(190))
    let end = CGPoint(x: 398, y: flipY(190))
    let control = CGPoint(x: 330, y: flipY(190 - 30))    // bulges up by ~15 pt
    let line = CGMutablePath()
    line.move(to: start)
    line.addQuadCurve(to: end, control: control)

    // Arrow head: two strokes folded back from the tip along the curve's final direction.
    let angle = atan2(end.y - control.y, end.x - control.x)   // direction of travel at the tip
    let headLen: CGFloat = 20, spread: CGFloat = 0.62
    let head = CGMutablePath()
    for sign in [-1.0, 1.0] {
        let a = angle + .pi + CGFloat(sign) * spread
        head.move(to: end)
        head.addLine(to: CGPoint(x: end.x + headLen * cos(a), y: end.y + headLen * sin(a)))
    }

    let all = CGMutablePath()
    all.addPath(line)
    all.addPath(head)
    let stroked = all.copy(strokingWithWidth: 6, lineCap: .round, lineJoin: .round, miterLimit: 10)

    // Soft shadow under the arrow, then the gradient fill clipped to the stroke.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 8, color: violet.withAlphaComponent(0.30).cgColor)
    ctx.addPath(stroked)
    ctx.setFillColor(violet.cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(stroked)
    ctx.clip()
    let grad = [violet.cgColor, pink.cgColor] as CFArray
    ctx.drawLinearGradient(CGGradient(colorsSpace: rgb, colors: grad, locations: [0, 1])!,
                           start: CGPoint(x: start.x - 4, y: 0), end: CGPoint(x: end.x + 4, y: 0), options: [])
    ctx.restoreGState()

    // 4. Caption under the arrow: English first, Russian below. System font, secondary colour.
    func caption(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor, topY: CGFloat) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: color,
            .paragraphStyle: style,
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let box = CGRect(x: 250, y: flipY(topY) - 20, width: 160, height: 20)   // centred on x = 330
        str.draw(in: box)
    }
    caption("Drag to Applications", size: 13, weight: .medium,
            color: NSColor(calibratedWhite: 0.36, alpha: 1), topY: 226)
    caption("Перетащите в Программы", size: 12, weight: .regular,
            color: NSColor(calibratedWhite: 0.52, alpha: 1), topY: 245)

    // 5. First-launch hint near the bottom (kept above y = 330: Finder may show a path bar under it).
    func hint(_ text: String, bold: String, topY: CGFloat) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let color = NSColor(calibratedWhite: 0.45, alpha: 1)
        let str = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .regular), .foregroundColor: color, .paragraphStyle: style,
        ])
        if let r = text.range(of: bold) {
            str.addAttribute(.font, value: NSFont.systemFont(ofSize: 11, weight: .semibold), range: NSRange(r, in: text))
        }
        str.draw(in: CGRect(x: 20, y: flipY(topY) - 16, width: width - 40, height: 16))
    }
    hint("Won’t open? System Settings → Privacy & Security → Open Anyway", bold: "Won’t open?", topY: 302)
    hint("Не открывается? Системные настройки → Конфиденциальность и безопасность → Всё равно открыть",
         bold: "Не открывается?", topY: 320)
}

// Render both resolutions and join them into one TIFF that Finder picks the right half of.
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dmg-bg-\(ProcessInfo.processInfo.processIdentifier)")
try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let one = tmp.appendingPathComponent("bg.tiff"), two = tmp.appendingPathComponent("bg@2x.tiff")
try render(scale: 1).representation(using: .tiff, properties: [:])!.write(to: one)
try render(scale: 2).representation(using: .tiff, properties: [:])!.write(to: two)

let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/tiffutil")
p.arguments = ["-cathidpicheck", one.path, two.path, "-out", outPath]
try p.run()
p.waitUntilExit()
guard p.terminationStatus == 0 else { fatalError("tiffutil failed") }
print(outPath)
