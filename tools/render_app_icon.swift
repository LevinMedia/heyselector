import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size = 1024
let space = CGColorSpace(name: CGColorSpace.displayP3)!
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
let s = CGFloat(size)

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [r, g, b, a])!
}
let violet = (0.353, 0.247, 0.949), pink = (0.949, 0.302, 0.702), gold = (1.0, 0.8, 0.451)
func brand(_ t: CGFloat) -> (CGFloat, CGFloat, CGFloat) {
    let stops = [violet, pink, gold].map { (CGFloat($0.0), CGFloat($0.1), CGFloat($0.2)) }
    let scaled = min(max(t, 0), 1) * 2
    let i = min(Int(scaled), 1)
    let f = scaled - CGFloat(i)
    let (a, b) = (stops[i], stops[i + 1])
    return (a.0 + (b.0 - a.0) * f, a.1 + (b.1 - a.1) * f, a.2 + (b.2 - a.2) * f)
}

// The stage: a soft deep violet, lighter at the top, with gentle glows (low contrast, so the
// LEDs carry the icon rather than a black void).
let base = CGGradient(colorsSpace: space, colors: [color(0.17, 0.12, 0.30), color(0.10, 0.07, 0.18)] as CFArray,
                      locations: [0, 1])!
ctx.drawLinearGradient(base, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])
func glow(_ center: CGPoint, _ radius: CGFloat, _ c: (Double, Double, Double), _ alpha: CGFloat) {
    let gradient = CGGradient(colorsSpace: space, colors: [
        color(CGFloat(c.0), CGFloat(c.1), CGFloat(c.2), alpha), color(CGFloat(c.0), CGFloat(c.1), CGFloat(c.2), 0)] as CFArray,
        locations: [0, 1])!
    ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
}
glow(CGPoint(x: s * 0.15, y: s * 0.9), s * 0.8, violet, 0.22)
glow(CGPoint(x: s * 0.9, y: s * 0.1), s * 0.7, pink, 0.12)

// The meter: 7 columns by 7 rows, lit like a level meter mid-song, with two peak caps hanging.
let columns = 7, rows = 7
let heights = [3, 5, 6, 7, 5, 4, 2]          // lit rows per column, from the bottom
let caps: [Int: Int] = [1: 6, 5: 5]           // column: row of a floating peak cap
// A square panel of square LEDs with even gaps.
let panel = s * 0.64
let gap = panel / CGFloat(columns) * 0.2
let cell = (panel - gap * CGFloat(columns - 1)) / CGFloat(columns)
let rowGap = gap
let led = cell
let originX = (s - panel) / 2
let originY = (s - panel) / 2

func ledRect(_ column: Int, _ row: Int) -> CGRect {
    CGRect(x: originX + CGFloat(column) * (cell + gap), y: originY + CGFloat(row) * (led + rowGap), width: cell, height: led)
}
func roundRect(_ r: CGRect) -> CGPath { CGPath(roundedRect: r, cornerWidth: led * 0.26, cornerHeight: led * 0.26, transform: nil) }

// Unlit segments, faintly there.
for c in 0..<columns {
    let (r, g, b) = brand(CGFloat(c) / CGFloat(columns - 1))
    for row in 0..<rows {
        ctx.addPath(roundRect(ledRect(c, row)))
        ctx.setFillColor(color(r, g, b, 0.16))
        ctx.fillPath()
    }
}
// Lit segments with their glow.
func lit(_ c: Int, _ row: Int) {
    let (r, g, b) = brand(CGFloat(c) / CGFloat(columns - 1))
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: led * 0.9, color: color(r, g, b, 0.85))
    ctx.addPath(roundRect(ledRect(c, row)))
    ctx.setFillColor(color(r, g, b, 1))
    ctx.fillPath()
    ctx.restoreGState()
    // A little highlight on the top edge of each LED, like a lens.
    let rect = ledRect(c, row)
    let shine = CGRect(x: rect.minX + led * 0.12, y: rect.maxY - led * 0.32, width: rect.width - led * 0.24, height: led * 0.16)
    ctx.addPath(CGPath(roundedRect: shine, cornerWidth: led * 0.08, cornerHeight: led * 0.08, transform: nil))
    ctx.setFillColor(color(1, 1, 1, 0.18))
    ctx.fillPath()
}
for c in 0..<columns {
    for row in 0..<heights[c] { lit(c, row) }
    if let cap = caps[c] { lit(c, cap) }
}

let image = ctx.makeImage()!
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, image, nil)
CGImageDestinationFinalize(dest)
print("wrote", url.path)
