// The app icon, drawn to Apple's macOS icon grid: an 824 pt squircle on a 1024 pt canvas with a soft shadow, a glassy
// top highlight and a phone with a lit screen and the "mirroring" waves.
import AppKit

// Apple's icon corner is a superellipse, not a plain rounded rectangle.
func squircle(_ r: NSRect, n: CGFloat = 5) -> NSBezierPath {
    let p = NSBezierPath()
    let cx = r.midX, cy = r.midY, a = r.width / 2, b = r.height / 2
    let steps = 720
    for i in 0 ... steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = cx + a * (c < 0 ? -1 : 1) * pow(abs(c), 2 / n)
        let y = cy + b * (s < 0 ? -1 : 1) * pow(abs(s), 2 / n)
        i == 0 ? p.move(to: NSPoint(x: x, y: y)) : p.line(to: NSPoint(x: x, y: y))
    }
    p.close()
    return p
}
func rounded(_ r: NSRect, _ c: CGFloat) -> NSBezierPath { NSBezierPath(roundedRect: r, xRadius: c, yRadius: c) }
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }

let img = NSImage(size: NSSize(width: 1024, height: 1024), flipped: false) { _ in
    let ctx = NSGraphicsContext.current!.cgContext
    let body = NSRect(x: 100, y: 100, width: 824, height: 824)
    let shape = squircle(body)

    // Shadow under the icon.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: NSColor.black.withAlphaComponent(0.32).cgColor)
    rgb(0.1, 0.3, 0.9).setFill(); shape.fill()
    ctx.restoreGState()

    // Body: indigo at the top corner through blue to teal.
    ctx.saveGState()
    shape.addClip()
    NSGradient(colorsAndLocations: (rgb(0.43, 0.42, 1.0), 0.0), (rgb(0.10, 0.50, 1.0), 0.5), (rgb(0.0, 0.78, 0.86), 1.0))!
        .draw(in: body, angle: -62)
    // Glass: a soft light from the top.
    NSGradient(colors: [NSColor.white.withAlphaColor(0.34), NSColor.white.withAlphaColor(0.0)])!
        .draw(in: NSRect(x: 100, y: 470, width: 824, height: 454), angle: -90)
    ctx.restoreGState()
    // A fine inner edge, lit from above.
    ctx.saveGState()
    shape.addClip()
    shape.lineWidth = 5
    NSColor.white.withAlphaComponent(0.28).setStroke(); shape.stroke()
    ctx.restoreGState()

    // The phone.
    let phone = NSRect(x: 352, y: 228, width: 320, height: 568)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -16), blur: 26, color: NSColor.black.withAlphaComponent(0.30).cgColor)
    NSGradient(colors: [rgb(1, 1, 1), rgb(0.86, 0.90, 0.97)])!.draw(in: rounded(phone, 72), angle: -90)
    ctx.restoreGState()
    // Its screen, lit.
    let screen = phone.insetBy(dx: 20, dy: 20)
    ctx.saveGState()
    rounded(screen, 54).addClip()
    NSGradient(colorsAndLocations: (rgb(0.22, 0.36, 0.95), 0.0), (rgb(0.50, 0.34, 0.95), 0.55), (rgb(0.98, 0.52, 0.70), 1.0))!.draw(in: screen, angle: -70)
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.30), NSColor.white.withAlphaComponent(0)])!
        .draw(in: NSRect(x: screen.minX, y: screen.midY, width: screen.width, height: screen.height / 2), angle: -90)
    ctx.restoreGState()
    // The Dynamic-Island-style pill.
    NSColor.black.setFill(); rounded(NSRect(x: phone.midX - 44, y: screen.maxY - 44, width: 88, height: 26), 13).fill()

    // Mirroring waves, either side.
    NSColor.white.withAlphaComponent(0.95).setStroke()
    for (i, radius) in [CGFloat(40), 76].enumerated() {
        for side in [-1.0, 1.0] {
            let arc = NSBezierPath()
            let cx = phone.midX + CGFloat(side) * (phone.width / 2 + 38)
            let start: CGFloat = side < 0 ? 140 : -40
            arc.appendArc(withCenter: NSPoint(x: cx - CGFloat(side) * 22, y: phone.midY + 20), radius: radius + CGFloat(i) * 8,
                          startAngle: start, endAngle: start + 80, clockwise: false)
            arc.lineWidth = 22; arc.lineCapStyle = .round
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 8, color: NSColor.black.withAlphaComponent(0.18).cgColor)
            arc.stroke()
            ctx.restoreGState()
        }
    }
    return true
}
extension NSColor { func withAlphaColor(_ a: CGFloat) -> NSColor { withAlphaComponent(a) } }
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "build/icon.png"))
