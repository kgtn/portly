// Рисует иконку Portly (1024×1024 PNG). Запуск: swift tools/make-icon.swift out.png
// build.sh сам превращает PNG в AppIcon.icns, если его ещё нет.
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png"
let S: CGFloat = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

// Подложка в стиле macOS: скруглённый квадрат 824×824 с мягкой тенью
let plate = NSRect(x: 100, y: 100, width: 824, height: 824)
let platePath = NSBezierPath(roundedRect: plate, xRadius: 185, yRadius: 185)
NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
shadow.shadowOffset = NSSize(width: 0, height: -12)
shadow.shadowBlurRadius = 28
shadow.set()
rgb(0x161B2B).setFill()
platePath.fill()
NSGraphicsContext.restoreGraphicsState()
NSGradient(starting: rgb(0x232A40), ending: rgb(0x0F1320))!.draw(in: platePath, angle: -90)
// тонкий светлый кант сверху
rgb(0xFFFFFF, 0.06).setStroke()
let rim = NSBezierPath(roundedRect: plate.insetBy(dx: 2, dy: 2), xRadius: 183, yRadius: 183)
rim.lineWidth = 4
rim.stroke()

let c = NSPoint(x: 512, y: 512)

// Волны: по две дуги с каждой стороны, внешняя бледнее
func arc(_ r: CGFloat, from a0: CGFloat, to a1: CGFloat, alpha: CGFloat) {
    let p = NSBezierPath()
    p.appendArc(withCenter: c, radius: r, startAngle: a0, endAngle: a1)
    p.lineWidth = 46
    p.lineCapStyle = .round
    rgb(0xF2F5FA, alpha).setStroke()
    p.stroke()
}
for (r, a) in [(CGFloat(180), CGFloat(0.95)), (290, 0.5)] {
    arc(r, from: -38, to: 38, alpha: a)
    arc(r, from: 142, to: 218, alpha: a)
}

// Центральная точка — «сервер жив»: зелёная с ореолом
rgb(0x34C759, 0.22).setFill()
NSBezierPath(ovalIn: NSRect(x: c.x - 108, y: c.y - 108, width: 216, height: 216)).fill()
NSGradient(starting: rgb(0x5BE07F), ending: rgb(0x24A848))!
    .draw(in: NSBezierPath(ovalIn: NSRect(x: c.x - 72, y: c.y - 72, width: 144, height: 144)), angle: -90)

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("Иконка: \(out)")
