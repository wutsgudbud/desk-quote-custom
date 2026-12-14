import AppKit

func rgb(_ h: Int, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((h >> 16) & 255)/255, green: CGFloat((h >> 8) & 255)/255, blue: CGFloat(h & 255)/255, alpha: a)
}
func poly(_ pts: [(CGFloat, CGFloat)], _ c: NSColor) {
    let p = NSBezierPath(); p.move(to: NSPoint(x: pts[0].0, y: pts[0].1))
    for q in pts.dropFirst() { p.line(to: NSPoint(x: q.0, y: q.1)) }
    p.close(); c.setFill(); p.fill()
}
func quoteMark(_ size: CGFloat, _ color: NSColor, centerX: CGFloat, centerY: CGFloat) {
    let font = NSFont(name: "Georgia-Bold", size: size)!
    var ch: [UniChar] = [0x201C]; var g = CGGlyph(0)
    CTFontGetGlyphsForCharacters(font as CTFont, &ch, &g, 1)
    let path = CTFontCreatePathForGlyph(font as CTFont, g, nil)!
    let b = path.boundingBox
    let c = NSGraphicsContext.current!.cgContext
    c.saveGState(); c.translateBy(x: centerX - b.midX, y: centerY - b.midY)
    c.addPath(path); c.setFillColor(color.cgColor); c.fillPath(); c.restoreGState()
}
func bar(_ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ c: NSColor, x: CGFloat? = nil) {
    c.setFill()
    NSBezierPath(roundedRect: NSRect(x: x ?? (512 - w/2), y: y, width: w, height: h), xRadius: h/2, yRadius: h/2).fill()
}
func mountains(_ far: Int, _ near: Int) {
    poly([(100,330),(260,520),(330,450),(470,610),(560,480),(640,570),(924,320),(924,100),(100,100)], rgb(far))
    poly([(100,300),(300,370),(520,260),(760,350),(924,280),(924,100),(100,100)], rgb(near))
}

// Draws the 1024px app icon: swift icon/make-icon.swift out.png
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185).addClip()
NSGradient(starting: rgb(0xF6C9A0), ending: rgb(0x5B5F97))!.draw(in: NSRect(x: 100, y: 100, width: 824, height: 824), angle: 90)
mountains(0x4A4E7E, 0x262A4D)
quoteMark(430, .white, centerX: 275, centerY: 745)
bar(752, 400, 54, .white, x: 420)
bar(662, 290, 54, .white, x: 420)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
