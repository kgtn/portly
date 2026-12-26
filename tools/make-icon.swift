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
rgb(0x1467E8).setFill()
platePath.fill()
NSGraphicsContext.restoreGraphicsState()
NSGradient(starting: rgb(0x3FA9FF), ending: rgb(0x0B55DB))!.draw(in: platePath, angle: -90)
// тонкий светлый кант сверху
rgb(0xFFFFFF, 0.18).setStroke()
let rim = NSBezierPath(roundedRect: plate.insetBy(dx: 2, dy: 2), xRadius: 183, yRadius: 183)
rim.lineWidth = 4
rim.stroke()

// Знак — буква «P», у которой чаша — открытый порт. Та же геометрия, что у PortMark в main.swift (сетка 24×24)
let k: CGFloat = 25
func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: 512 + (x - 12) * k, y: 512 - (y - 12) * k) }
func disc(_ r: CGFloat) -> NSBezierPath {
    let c = pt(12, 9.3)
    return NSBezierPath(ovalIn: NSRect(x: c.x - r * k, y: c.y - r * k, width: 2 * r * k, height: 2 * r * k))
}
rgb(0x07327F).setFill()
disc(5.75).fill()
let mark = disc(5.75)
mark.move(to: pt(6.25, 9.3))
mark.line(to: pt(6.25, 20.5))
mark.lineWidth = 2.7 * k
mark.lineCapStyle = .round
rgb(0xFFFFFF).setStroke()
mark.stroke()

// Зелёная точка внутри порта — «сервер жив»
NSGradient(starting: rgb(0x6BF096), ending: rgb(0x2BCB5C))!.draw(in: disc(2.2), angle: -90)

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("Иконка: \(out)")
