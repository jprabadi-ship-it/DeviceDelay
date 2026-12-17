// アプリのアイコンを描く（濃紺の角丸に、縦線でそろった2本の音の波）：swift scripts/make-icon.swift <出力.png>
// icns にするのは scripts/make-icon.sh
import AppKit
let out = CommandLine.arguments[1]
let S: CGFloat = 1024
func rgb(_ h: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((h >> 16) & 255) / 255, green: CGFloat((h >> 8) & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a)
}
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S), bitsPerSample: 8, samplesPerPixel: 4,
                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
// macOS のアイコン枠（1024 の中に 824 の角丸、影つき）
let r = NSRect(x: 100, y: 100, width: 824, height: 824)
let frame = NSBezierPath(roundedRect: r, xRadius: 185, yRadius: 185)
let sh = NSShadow(); sh.shadowColor = rgb(0, 0.35); sh.shadowBlurRadius = 28; sh.shadowOffset = NSSize(width: 0, height: -12)
NSGraphicsContext.saveGraphicsState(); sh.set(); rgb(0).setFill(); frame.fill(); NSGraphicsContext.restoreGraphicsState()
NSGradient(colors: [rgb(0x2A3346), rgb(0x0E121B)])!.draw(in: frame, angle: -90)
NSGraphicsContext.saveGraphicsState(); frame.addClip()

// 減衰する波（x0 から幅 w、中心の高さ y）
func burst(_ x0: CGFloat, _ y: CGFloat, _ w: CGFloat, _ amp: CGFloat, _ color: NSColor) {
    let p = NSBezierPath()
    var i: CGFloat = 0
    while i <= w {
        let t = i / w
        let env = sin(.pi * min(1, t * 1.6)) * exp(-2.2 * t) * 1.6
        let pt = NSPoint(x: x0 + i, y: y + amp * env * sin(i * 0.11))
        if i == 0 { p.move(to: pt) } else { p.line(to: pt) }
        i += 2
    }
    p.lineWidth = 26; p.lineCapStyle = .round; p.lineJoinStyle = .round
    color.setStroke(); p.stroke()
}
// 基準線
for y: CGFloat in [640, 384] {
    let l = NSBezierPath(); l.move(to: NSPoint(x: 170, y: y)); l.line(to: NSPoint(x: 854, y: y))
    l.lineWidth = 10; l.lineCapStyle = .round; rgb(0x3A4256).setStroke(); l.stroke()
}
let x: CGFloat = 330
burst(x, 640, 470, 95, rgb(0x64A0FF))
burst(x, 384, 470, 95, rgb(0xFF8C42))
// そろえる縦線
let v = NSBezierPath(); v.move(to: NSPoint(x: x, y: 250)); v.line(to: NSPoint(x: x, y: 774))
v.lineWidth = 14; v.lineCapStyle = .round; rgb(0xF6F7FB).setStroke(); v.stroke()
NSGraphicsContext.restoreGraphicsState()
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
