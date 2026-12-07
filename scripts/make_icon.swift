// Draws the app icon (1024x1024 PNG). Usage: swift make_icon.swift <out.png>
// A rounded square with a sound wave on the left that turns into lines of text on the right.
import AppKit

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"
let size: CGFloat = 1024

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = NSSize(width: size, height: size)
NSGraphicsContext.saveGraphicsState()
let nsctx = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = nsctx
let ctx = nsctx.cgContext

// macOS icon grid: 824pt rounded square centred in 1024.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

// Soft drop shadow.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
ctx.addPath(bodyPath)
ctx.setFillColor(NSColor(calibratedRed: 0.20, green: 0.35, blue: 0.85, alpha: 1).cgColor)
ctx.fillPath()
ctx.restoreGState()

// Gradient fill.
ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()
let colors = [NSColor(calibratedRed: 0.30, green: 0.62, blue: 0.98, alpha: 1).cgColor,
              NSColor(calibratedRed: 0.38, green: 0.28, blue: 0.86, alpha: 1).cgColor] as CFArray
let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 100, y: 924), end: CGPoint(x: 924, y: 100), options: [])
// Subtle top highlight.
let hl = [NSColor.white.withAlphaComponent(0.18).cgColor, NSColor.white.withAlphaComponent(0).cgColor] as CFArray
let hlGrad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: hl, locations: [0, 1])!
ctx.drawLinearGradient(hlGrad, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 520), options: [])
ctx.restoreGState()

// Sound wave: vertical rounded bars, tallest in the middle of the left half.
ctx.setFillColor(NSColor.white.cgColor)
let barW: CGFloat = 40, gap: CGFloat = 30
let heights: [CGFloat] = [120, 230, 370, 250, 150]
let waveLeft: CGFloat = 195
for (i, h) in heights.enumerated() {
    let x = waveLeft + CGFloat(i) * (barW + gap)
    let r = CGRect(x: x, y: 512 - h / 2, width: barW, height: h)
    ctx.addPath(CGPath(roundedRect: r, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil))
    ctx.fillPath()
}

// Text lines on the right.
let lineH: CGFloat = 40
let lineLeft: CGFloat = 575
let lineWidths: [CGFloat] = [250, 250, 250, 150]
let lineAlphas: [CGFloat] = [1, 0.9, 0.8, 0.7]
let startY: CGFloat = 512 + 1.5 * (lineH + 38)
for (i, w) in lineWidths.enumerated() {
    let y = startY - CGFloat(i) * (lineH + 38) - lineH / 2
    let r = CGRect(x: lineLeft, y: y, width: w, height: lineH)
    ctx.setFillColor(NSColor.white.withAlphaComponent(lineAlphas[i]).cgColor)
    ctx.addPath(CGPath(roundedRect: r, cornerWidth: lineH / 2, cornerHeight: lineH / 2, transform: nil))
    ctx.fillPath()
}

NSGraphicsContext.restoreGraphicsState()
let png = rep.representation(using: .png, properties: [:])!
try png.write(to: URL(fileURLWithPath: outPath))
