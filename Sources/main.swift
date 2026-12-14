import AppKit
import ServiceManagement
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import QuartzCore
import Sparkle

// MARK: - Stored preferences

struct Quote: Codable, Identifiable, Hashable {
    var id = UUID()
    var text: String
    var richRuns: [DeskQuoteRichRun]? = nil
    // nil inherits global opacity; older saved quotes decode without migration.
    var opacityPercent: Double? = nil
    // Optional fields preserve all existing quote records.
    var pinned: Bool? = nil
    var desktopStyle: DeskQuoteDesktopStyle? = nil
    var displayID: String? = nil
    var adaptiveColour: Bool? = nil
    var hidden: Bool? = nil
}

enum RotationInterval: String, CaseIterable, Identifiable {
    case never, quarterHour, hour, day
    var id: String { rawValue }

    var title: String {
        switch self {
        case .never: return "Never"
        case .quarterHour: return "Every 15 minutes"
        case .hour: return "Every hour"
        case .day: return "Every day"
        }
    }

    /// "Every day" means each new calendar day, so you get a fresh quote in the morning.
    func isDue(since last: Date, now: Date = Date()) -> Bool {
        switch self {
        case .never: return false
        case .quarterHour: return now.timeIntervalSince(last) >= 15 * 60
        case .hour: return now.timeIntervalSince(last) >= 60 * 60
        case .day: return !Calendar.current.isDate(last, inSameDayAs: now)
        }
    }
}

enum RotationOrder: String, CaseIterable, Identifiable {
    case sequential, random
    var id: String { rawValue }
}

enum Vertical: String, CaseIterable { case top, middle, bottom }
enum Horizontal: String, CaseIterable { case left, center, right }

/// One of nine spots on the screen, such as "top-left" or "middle-center".
struct Position: Hashable {
    var vertical: Vertical
    var horizontal: Horizontal

    var rawValue: String { "\(vertical.rawValue)-\(horizontal.rawValue)" }

    var title: String {
        if vertical == .middle && horizontal == .center { return "Center" }
        return "\(vertical.rawValue.capitalized) \(horizontal.rawValue)"
    }

    init(_ vertical: Vertical, _ horizontal: Horizontal) {
        self.vertical = vertical
        self.horizontal = horizontal
    }

    init?(rawValue: String) {
        // Values saved by older versions, which only had three positions.
        switch rawValue {
        case "top": self.init(.top, .center); return
        case "center": self.init(.middle, .center); return
        case "bottom": self.init(.bottom, .center); return
        default: break
        }
        let parts = rawValue.split(separator: "-").map(String.init)
        guard parts.count == 2,
              let vertical = Vertical(rawValue: parts[0]),
              let horizontal = Horizontal(rawValue: parts[1]) else { return nil }
        self.init(vertical, horizontal)
    }
}

enum TextAlign: String, CaseIterable, Identifiable {
    case auto, left, center, right
    var id: String { rawValue }

    /// Auto follows the position: text on the left edge aligns left, and so on.
    func resolved(for position: Position) -> NSTextAlignment {
        switch self {
        case .left: return .left
        case .center: return .center
        case .right: return .right
        case .auto:
            switch position.horizontal {
            case .left: return .left
            case .center: return .center
            case .right: return .right
            }
        }
    }
}

enum Prefs {
    private static let defaults = UserDefaults.standard
    // All callers use the app's main thread. Cache only an exact match of the
    // stored bytes, so restores and external preference changes cannot go stale.
    private static var decodedQuoteData: Data?
    private static var decodedQuotes: [Quote]?

    static var corruptQuoteRecord: Any? {
        guard let raw = defaults.object(forKey: "quotes") else { return nil }
        if let data = raw as? Data, let decoded = try? JSONDecoder().decode([Quote].self, from: data),
           Set(decoded.map(\.id)).count == decoded.count { return nil }
        return raw
    }
    static var quotes: [Quote] {
        get {
            if let data = defaults.data(forKey: "quotes") {
                if data == decodedQuoteData, let cached = decodedQuotes { return cached }
                if let quotes = try? JSONDecoder().decode([Quote].self, from: data),
                   Set(quotes.map(\.id)).count == quotes.count {
                    decodedQuoteData = data
                    decodedQuotes = quotes
                    return quotes
                }
            }
            decodedQuoteData = nil
            decodedQuotes = nil
            if defaults.object(forKey: "quotes") != nil,
               let recovered = DeskQuoteBackup.localRecovery() { return recovered.quotes }
            // Older versions stored a single text.
            return [Quote(text: defaults.string(forKey: "text") ?? "Write your quote here.")]
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: "quotes")
                decodedQuoteData = data
                decodedQuotes = newValue
            }
        }
    }

    // Device-specific: importing a quote backup must not hide the app's access point.
    static var hideMenuBarIcon: Bool {
        get { defaults.bool(forKey: "hideMenuBarIcon") }
        set { defaults.set(newValue, forKey: "hideMenuBarIcon") }
    }

    static var hideAll: Bool {
        get { defaults.bool(forKey: "hideAllQuotes") }
        set { defaults.set(newValue, forKey: "hideAllQuotes") }
    }
    static var favouriteFonts: [String] {
        get { defaults.stringArray(forKey: "favouriteFonts") ?? [] }
        set { defaults.set(newValue, forKey: "favouriteFonts") }
    }
    static var editorZoom: Double {
        get { typographyNumber("editorZoom", fallback: 1, limits: 1...4) }
        set { defaults.set(newValue, forKey: "editorZoom") }
    }
    static var showMainQuote: Bool {
        get { defaults.object(forKey: "showMainQuote") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "showMainQuote") }
    }

    static var shownID: UUID? {
        get { defaults.string(forKey: "shownQuote").flatMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue?.uuidString, forKey: "shownQuote") }
    }

    static var rotation: RotationInterval {
        get { RotationInterval(rawValue: defaults.string(forKey: "rotation") ?? "") ?? .never }
        set { defaults.set(newValue.rawValue, forKey: "rotation") }
    }

    static var rotationOrder: RotationOrder {
        get { RotationOrder(rawValue: defaults.string(forKey: "rotationOrder") ?? "") ?? .sequential }
        set { defaults.set(newValue.rawValue, forKey: "rotationOrder") }
    }

    /// When the shown quote last changed, by hand or by rotation.
    static var lastRotation: Date {
        get { defaults.object(forKey: "lastRotation") as? Date ?? .distantPast }
        set { defaults.set(newValue, forKey: "lastRotation") }
    }

    static var font: NSFont {
        get {
            let stored = defaults.double(forKey: "fontSize")
            let size = stored > 0 ? CGFloat(stored) : 48
            let name = defaults.string(forKey: "fontName") ?? "HelveticaNeue-Light"
            return NSFont(name: name, size: size) ?? NSFont.systemFont(ofSize: size, weight: .light)
        }
        set {
            defaults.set(newValue.fontName, forKey: "fontName")
            defaults.set(Double(newValue.pointSize), forKey: "fontSize")
        }
    }

    static var color: NSColor {
        get {
            if let data = defaults.data(forKey: "color"),
               let color = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: data) {
                return color
            }
            return NSColor.white.withAlphaComponent(0.85)
        }
        set {
            let plain = newValue.usingColorSpace(.sRGB) ?? newValue
            if let data = try? NSKeyedArchiver.archivedData(withRootObject: plain, requiringSecureCoding: true) {
                defaults.set(data, forKey: "color")
            }
        }
    }

    static var position: Position {
        get { Position(rawValue: defaults.string(forKey: "position") ?? "") ?? Position(.middle, .center) }
        set { defaults.set(newValue.rawValue, forKey: "position") }
    }

    // Custom positioning preferences
    static var customPosition: Bool {
        get { defaults.object(forKey: "customPosition") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "customPosition") }
    }
    static var positionX: Double {
        get { min(100, max(0, defaults.object(forKey: "positionX") as? Double ?? 50)) }
        set { defaults.set(newValue, forKey: "positionX") }
    }
    static var positionY: Double {
        get { min(100, max(0, defaults.object(forKey: "positionY") as? Double ?? 50)) }
        set { defaults.set(newValue, forKey: "positionY") }
    }

    static var alignment: TextAlign {
        get { TextAlign(rawValue: defaults.string(forKey: "alignment") ?? "") ?? .auto }
        set { defaults.set(newValue.rawValue, forKey: "alignment") }
    }

    // MARK: - Desktop typography preferences
    private static func typographyNumber(_ key: String, fallback: Double,
                                         limits: ClosedRange<Double>) -> Double {
        guard let value = defaults.object(forKey: key) as? NSNumber else { return fallback }
        let number = value.doubleValue
        return number.isFinite ? min(limits.upperBound, max(limits.lowerBound, number)) : fallback
    }

    static var lineHeightPercent: Double {
        get { typographyNumber("lineHeightPercent", fallback: 100, limits: 50...250) }
        set { defaults.set(newValue, forKey: "lineHeightPercent") }
    }

    static var letterSpacing: Double {
        get { typographyNumber("letterSpacing", fallback: 0, limits: -10...30) }
        set { defaults.set(newValue, forKey: "letterSpacing") }
    }

    // MARK: - Desktop opacity preferences
    static var opacityPercent: Double {
        get { typographyNumber("opacityPercent", fallback: 100, limits: 0...100) }
        set { defaults.set(newValue, forKey: "opacityPercent") }
    }

    static var shadow: Bool {
        get { defaults.object(forKey: "shadow") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "shadow") }
    }
}

// MARK: - Per-quote appearance and display

struct DeskQuoteDesktopStyle: Codable, Hashable {
    var fontName: String
    var size: Double
    var rgba: [Double]
    var positionName: String
    var customPosition: Bool
    var positionX: Double
    var positionY: Double
    var alignmentName: String
    var shadow: Bool
    var lineHeightPercent: Double
    var letterSpacing: Double
    // Optional stored values keep older preferences and exported backups compatible.
    var shadowOpacityPercent: Double? = nil
    var shadowBlurPoints: Double? = nil
    var shadowOffsetPoints: Double? = nil
    var shadowHorizontalPoints: Double? = nil
    var shadowRGBA: [Double]? = nil
    // Legacy screen-relative cap is retained for reading older backups.
    var maxWidthPercent: Double? = nil
    var relativeWidthPercent: Double? = nil

    var maximumWidth: Double {
        get { Self.shadowValue(relativeWidthPercent, fallback: 100, limits: 1...100) }
        set { relativeWidthPercent = Self.shadowValue(newValue, fallback: 100, limits: 1...100) }
    }
    var shadowHorizontal: Double {
        get { Self.shadowValue(shadowHorizontalPoints, fallback: 0, limits: -20...20) }
        set { shadowHorizontalPoints = Self.shadowValue(newValue, fallback: 0, limits: -20...20) }
    }
    var shadowColour: NSColor {
        guard let c = shadowRGBA, c.count == 4, c.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return .black }
        return NSColor(srgbRed: CGFloat(c[0]), green: CGFloat(c[1]), blue: CGFloat(c[2]), alpha: CGFloat(c[3]))
    }

    var shadowStrength: Double {
        get { Self.shadowValue(shadowOpacityPercent, fallback: 45, limits: 0...100) }
        set { shadowOpacityPercent = Self.shadowValue(newValue, fallback: 45, limits: 0...100) }
    }
    var shadowBlur: Double {
        get { Self.shadowValue(shadowBlurPoints, fallback: 8, limits: 0...30) }
        set { shadowBlurPoints = Self.shadowValue(newValue, fallback: 8, limits: 0...30) }
    }
    var shadowDistance: Double {
        get { Self.shadowValue(shadowOffsetPoints, fallback: 1, limits: -20...20) }
        set { shadowOffsetPoints = Self.shadowValue(newValue, fallback: 1, limits: -20...20) }
    }
    private static func shadowValue(_ value: Double?, fallback: Double, limits: ClosedRange<Double>) -> Double {
        guard let value = value, value.isFinite else { return fallback }
        return min(limits.upperBound, max(limits.lowerBound, value))
    }

    static func rgba(from color: NSColor) -> [Double] {
        let c = color.usingColorSpace(.sRGB) ?? .white
        return [Double(c.redComponent), Double(c.greenComponent),
                Double(c.blueComponent), Double(c.alphaComponent)]
    }
    static var global: Self {
        Self(fontName: Prefs.font.fontName, size: Double(Prefs.font.pointSize),
             rgba: rgba(from: Prefs.color), positionName: Prefs.position.rawValue,
             customPosition: Prefs.customPosition, positionX: Prefs.positionX,
             positionY: Prefs.positionY, alignmentName: Prefs.alignment.rawValue,
             shadow: Prefs.shadow, lineHeightPercent: Prefs.lineHeightPercent,
             letterSpacing: Prefs.letterSpacing)
    }
    var font: NSFont {
        NSFont(name: fontName, size: CGFloat(size)) ?? NSFont.systemFont(ofSize: CGFloat(size))
    }
    var color: NSColor {
        guard rgba.count == 4, rgba.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) else { return Prefs.color }
        return NSColor(srgbRed: CGFloat(rgba[0]), green: CGFloat(rgba[1]),
                       blue: CGFloat(rgba[2]), alpha: CGFloat(rgba[3]))
    }
    var position: Position { Position(rawValue: positionName) ?? Position(.middle, .center) }
    var alignment: TextAlign { TextAlign(rawValue: alignmentName) ?? .auto }
}

private extension NSScreen {
    var deskQuoteID: String {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.stringValue ?? localizedName
    }
}

// MARK: - Local static wallpaper contrast (no screen capture)
private enum DeskQuoteWallpaperContrast {
    private struct Sample {
        let width: Int
        let height: Int
        let rgba: [UInt8]
    }
    private static var cache: [String: Sample] = [:]
    private static func sample(_ url: URL) -> Sample? {
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let key = url.path + "|" + String(date?.timeIntervalSince1970 ?? 0)
        if let cached = cache[key] { return cached }
        guard url.isFileURL, ["jpg", "jpeg", "png", "tiff", "tif", "bmp", "webp"].contains(url.pathExtension.lowercased()),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 192
              ] as CFDictionary) else { return nil }
        let w = image.width, h = image.height
        guard w > 0, h > 0, w <= 192, h <= 192 else { return nil }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let rendered = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
            return true
        }
        guard rendered else { return nil }
        let result = Sample(width: w, height: h, rgba: bytes)
        if cache.count >= 8 { cache.removeAll() }
        cache[key] = result
        return result
    }
    static func colour(for screen: NSScreen, rect: NSRect) -> NSColor? {
        let workspace = NSWorkspace.shared
        guard let url = workspace.desktopImageURL(for: screen), let image = sample(url),
              screen.frame.width > 0, screen.frame.height > 0 else { return nil }
        let frame = screen.frame
        // Default macOS fill uses a centred aspect-fill crop. For fit / centre
        // modes, do not guess at the background outside the wallpaper image.
        let options = workspace.desktopImageOptions(for: screen) ?? [:]
        let scaling = (options[.imageScaling] as? NSNumber)?.uintValue
        let clipping = (options[.allowClipping] as? NSNumber)?.boolValue
        let iw = CGFloat(image.width), ih = CGFloat(image.height)
        let drawW: CGFloat, drawH: CGFloat
        if scaling == NSImageScaling.scaleAxesIndependently.rawValue {
            drawW = frame.width; drawH = frame.height
        } else {
            if scaling == NSImageScaling.scaleNone.rawValue || clipping == false { return nil }
            let scale = max(frame.width / iw, frame.height / ih)
            drawW = iw * scale; drawH = ih * scale
        }
        let left = frame.midX - drawW / 2, top = frame.midY + drawH / 2
        let region = rect.intersection(frame)
        guard !region.isNull, !region.isEmpty else { return nil }
        func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        var total = 0.0, count = 0.0
        for row in 0..<7 {
            for col in 0..<11 {
                let x = region.minX + region.width * (CGFloat(col) + 0.5) / 11
                let y = region.maxY - region.height * (CGFloat(row) + 0.5) / 7
                let px = min(image.width - 1, max(0, Int((x - left) / drawW * iw)))
                let py = min(image.height - 1, max(0, Int((top - y) / drawH * ih)))
                let i = (py * image.width + px) * 4
                guard image.rgba[i + 3] >= 250 else { continue }
                total += 0.2126 * linear(Double(image.rgba[i]) / 255)
                    + 0.7152 * linear(Double(image.rgba[i + 1]) / 255)
                    + 0.0722 * linear(Double(image.rgba[i + 2]) / 255)
                count += 1
            }
        }
        guard count > 0 else { return nil }
        // Compare WCAG contrast against white and black at average luminance.
        let luminance = total / count
        return luminance > 0.179 ? .black : .white
    }
}

// MARK: - Overlay (the text on the desktop)

final class Overlay {
    private let window: NSWindow
    private let label = NSTextField(wrappingLabelWithString: "")
    // Keep text layout within the usable desktop, but let effects extend outside it.
    private let layoutArea = NSView()
    private let shadowContainer = NSView()
    private var shadowPaddingConstraints: [NSLayoutConstraint] = []
    private var resolvedShadow: NSShadow?
    private var widthConstraint: NSLayoutConstraint?
    private var renderedQuote: Quote?
    private var renderedFrame: NSRect?
    private var renderedVisibleFrame: NSRect?
    private var renderedScreenID: String?
    private var renderedScale: CGFloat?
    // nil means the wallpaper was unsupported or adaptive colour was disabled.
    private var renderedContrastIsBlack: Bool?
    private let leftSpace = NSLayoutGuide()
    private let rightSpace = NSLayoutGuide()
    private let topSpace = NSLayoutGuide()
    private let bottomSpace = NSLayoutGuide()
    private var verticalConstraint: NSLayoutConstraint?
    private var horizontalConstraint: NSLayoutConstraint?

    init() {
        window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // Desktop text should appear and disappear in place, without window motion.
        window.animationBehavior = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        // Above the wallpaper and desktop icons, below every normal window.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]

        let root = NSView()
        root.clipsToBounds = false
        window.contentView = root
        let content = layoutArea
        content.clipsToBounds = false
        root.addSubview(content)

        shadowContainer.translatesAutoresizingMaskIntoConstraints = false
        shadowContainer.clipsToBounds = false
        shadowContainer.wantsLayer = true
        // Flatten the glyphs into a padded backing layer, not a tightly clipped field.
        shadowContainer.canDrawSubviewsIntoLayer = true
        shadowContainer.layerContentsRedrawPolicy = .onSetNeedsDisplay
        content.addSubview(shadowContainer)

        label.translatesAutoresizingMaskIntoConstraints = false
        label.isSelectable = false
        label.isEditable = false
        label.isBordered = false
        label.drawsBackground = false
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.clipsToBounds = false
        shadowContainer.addSubview(label)
        shadowPaddingConstraints = [
            label.leadingAnchor.constraint(equalTo: shadowContainer.leadingAnchor),
            shadowContainer.trailingAnchor.constraint(equalTo: label.trailingAnchor),
            label.topAnchor.constraint(equalTo: shadowContainer.topAnchor),
            shadowContainer.bottomAnchor.constraint(equalTo: label.bottomAnchor)
        ]
        NSLayoutConstraint.activate(shadowPaddingConstraints)
        for guide in [leftSpace, rightSpace, topSpace, bottomSpace] {
            content.addLayoutGuide(guide)
        }
        NSLayoutConstraint.activate([
            leftSpace.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            leftSpace.trailingAnchor.constraint(equalTo: label.leadingAnchor),
            rightSpace.leadingAnchor.constraint(equalTo: label.trailingAnchor),
            rightSpace.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            leftSpace.topAnchor.constraint(equalTo: content.topAnchor),
            leftSpace.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            rightSpace.topAnchor.constraint(equalTo: content.topAnchor),
            rightSpace.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            topSpace.topAnchor.constraint(equalTo: content.topAnchor),
            topSpace.bottomAnchor.constraint(equalTo: label.topAnchor),
            bottomSpace.topAnchor.constraint(equalTo: label.bottomAnchor),
            bottomSpace.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            topSpace.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            topSpace.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bottomSpace.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bottomSpace.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
        widthConstraint = label.widthAnchor.constraint(lessThanOrEqualToConstant: 1)
        widthConstraint?.isActive = true

    }

    private var fadingAfterUnlock = false

    func hide() {
        window.orderOut(nil)
        fadingAfterUnlock = false
        window.alphaValue = 1
    }

    func show(fadeIn: Bool = false) {
        guard !window.isVisible else { return }
        fadingAfterUnlock = fadeIn
        window.alphaValue = fadeIn ? 0 : 1
        window.orderFrontRegardless()
    }

    func advanceUnlockFade(_ progress: CGFloat) {
        guard fadingAfterUnlock else { return }
        window.alphaValue = progress
        if progress >= 1 { fadingAfterUnlock = false }
    }

    private func proportionalSpace(_ before: NSLayoutDimension,
                                   _ after: NSLayoutDimension,
                                   percent: Double) -> NSLayoutConstraint {
        if percent <= 0 { return before.constraint(equalToConstant: 0) }
        if percent >= 100 { return after.constraint(equalToConstant: 0) }
        return before.constraint(equalTo: after, multiplier: CGFloat(percent / (100 - percent)))
    }
    func refresh(quote: Quote, screen: NSScreen, forceAdaptive: Bool = false) {
        guard window.contentView != nil else { return }
        if renderedQuote == quote, renderedFrame == screen.frame,
           renderedVisibleFrame == screen.visibleFrame, renderedScreenID == screen.deskQuoteID,
           renderedScale == screen.backingScaleFactor {
            guard forceAdaptive && quote.adaptiveColour == true else { return }
            // The periodic wallpaper check is not a request to rebuild the
            // entire glyph layout. Redraw only when the effective colour changes.
            let rect = window.convertToScreen(label.convert(label.bounds, to: nil))
            let contrast = DeskQuoteWallpaperContrast.colour(for: screen, rect: rect)
            let isBlack = contrast.map { $0.isEqual(NSColor.black) }
            if isBlack == renderedContrastIsBlack { return }
        }
        renderedQuote = quote
        renderedFrame = screen.frame
        renderedVisibleFrame = screen.visibleFrame
        renderedScreenID = screen.deskQuoteID
        renderedScale = screen.backingScaleFactor
        let content = layoutArea
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let appearance = quote.desktopStyle ?? .global
        let frame = screen.visibleFrame
        let fullFrame = screen.frame
        window.setFrame(fullFrame, display: false)
        content.frame = frame.offsetBy(dx: -fullFrame.minX, dy: -fullFrame.minY)
        // Allow a generous blur falloff plus the signed vertical offset. Padding
        // is transparent, changes only the effect's surface, and never moves text.
        let padding: CGFloat = appearance.shadow && appearance.shadowStrength > 0
            ? ceil(4 * CGFloat(appearance.shadowBlur) + max(abs(CGFloat(appearance.shadowDistance)), abs(CGFloat(appearance.shadowHorizontal))) + 4)
            : 0
        for constraint in shadowPaddingConstraints { constraint.constant = padding }

        let position = appearance.position
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = appearance.customPosition && appearance.alignment == .auto
            ? .center : appearance.alignment.resolved(for: position)
        // Keep Apple's original font metrics at the default of 100%.
        if appearance.lineHeightPercent != 100 {
            paragraph.lineHeightMultiple = CGFloat(appearance.lineHeightPercent / 100)
        }
        var attributes: [NSAttributedString.Key: Any] = [
            .font: quote.desktopStyle?.font ?? Prefs.font,
            .foregroundColor: quote.desktopStyle?.color ?? Prefs.color,
            .paragraphStyle: paragraph,
        ]
        // Omit the attribute at zero so the font's native kerning is preserved.
        if appearance.letterSpacing != 0 {
            attributes[.kern] = NSNumber(value: appearance.letterSpacing)
        }
        if quote.richRuns != nil {
            label.attributedStringValue = DeskQuoteRichFormatting.text(for: quote, base: attributes)
        } else {
            label.attributedStringValue = NSAttributedString(string: quote.text, attributes: attributes)
        }
        // Fade the complete desktop label, including rich colours and its shadow.
        // At 100% the existing per-colour alpha values remain exactly as before.
        let requestedOpacity = quote.opacityPercent ?? Prefs.opacityPercent
        let opacity = requestedOpacity.isFinite ? min(100, max(0, requestedOpacity)) : 100
        shadowContainer.alphaValue = CGFloat(opacity / 100)
        let width = DeskQuoteTextWidth.limit(for: label.attributedStringValue,
            appearance: appearance, screenWidth: frame.width)
        widthConstraint?.constant = width
        label.preferredMaxLayoutWidth = width
        label.invalidateIntrinsicContentSize()

        verticalConstraint?.isActive = false
        horizontalConstraint?.isActive = false
        if appearance.customPosition {
            // Divide the free space around the label proportionally. At the
            // endpoints the entire label, not just its centre, stays on screen.
            horizontalConstraint = proportionalSpace(leftSpace.widthAnchor,
                rightSpace.widthAnchor, percent: appearance.positionX)
            verticalConstraint = proportionalSpace(topSpace.heightAnchor,
                bottomSpace.heightAnchor, percent: appearance.positionY)
            horizontalConstraint?.isActive = true
            verticalConstraint?.isActive = true
            finishAppearance(quote, screen: screen, appearance: appearance)
            return
        }
        let margin: CGFloat = 32
        switch position.vertical {
        case .top: verticalConstraint = label.topAnchor.constraint(equalTo: content.topAnchor, constant: margin)
        case .middle: verticalConstraint = label.centerYAnchor.constraint(equalTo: content.centerYAnchor)
        case .bottom: verticalConstraint = label.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -margin)
        }
        switch position.horizontal {
        case .left: horizontalConstraint = label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: margin)
        case .center: horizontalConstraint = label.centerXAnchor.constraint(equalTo: content.centerXAnchor)
        case .right: horizontalConstraint = label.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin)
        }
        verticalConstraint?.isActive = true
        horizontalConstraint?.isActive = true
        finishAppearance(quote, screen: screen, appearance: appearance)
    }

    private func finishAppearance(_ quote: Quote, screen: NSScreen, appearance: DeskQuoteDesktopStyle) {
        // Choose both colours from the same wallpaper sample. Manual mode and
        // unsupported wallpapers keep the saved shadow colour (black by default).
        window.contentView?.layoutSubtreeIfNeeded()
        var shadowColour = appearance.shadowColour
        renderedContrastIsBlack = nil
        if quote.adaptiveColour == true {
            let rect = window.convertToScreen(label.convert(label.bounds, to: nil))
            if let contrast = DeskQuoteWallpaperContrast.colour(for: screen, rect: rect) {
                // The sampler returns exactly black or white. Use its inverse
                // for the shadow without altering the user's stored settings.
                let isBlack = contrast.isEqual(NSColor.black)
                renderedContrastIsBlack = isBlack
                shadowColour = isBlack ? .white : .black
                let styled = NSMutableAttributedString(attributedString: label.attributedStringValue)
                var colours: [(NSRange, NSColor)] = []
                styled.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: styled.length)) { value, range, _ in
                    let alpha = (value as? NSColor ?? .white).alphaComponent
                    colours.append((range, contrast.withAlphaComponent(alpha)))
                }
                for (range, colour) in colours { styled.addAttribute(.foregroundColor, value: colour, range: range) }
                label.attributedStringValue = styled
            }
        }
        if appearance.shadow && appearance.shadowStrength > 0 {
            let shadow = NSShadow()
            shadow.shadowColor = shadowColour.withAlphaComponent(shadowColour.alphaComponent * CGFloat(appearance.shadowStrength / 100))
            shadow.shadowBlurRadius = CGFloat(appearance.shadowBlur)
            shadow.shadowOffset = NSSize(width: CGFloat(appearance.shadowHorizontal), height: -CGFloat(appearance.shadowDistance))
            resolvedShadow = shadow
        } else {
            resolvedShadow = nil
        }
        // AppKit applies this shadow to the padded, transparent glyph surface.
        // Keep it separate from the attributed text for reliable colour updates.
        shadowContainer.shadow = resolvedShadow
        label.needsDisplay = true
        shadowContainer.needsDisplay = true
    }

    func dragSnapshot() -> (NSRect, NSAttributedString)? {
        window.contentView?.layoutSubtreeIfNeeded()
        let rect = window.convertToScreen(label.convert(label.bounds, to: nil))
        guard rect.width > 0, rect.height > 0 else { return nil }
        let snapshot = NSMutableAttributedString(attributedString: label.attributedStringValue)
        if let shadow = resolvedShadow, snapshot.length > 0 {
            snapshot.addAttribute(.shadow, value: shadow, range: NSRange(location: 0, length: snapshot.length))
        }
        return (rect, snapshot)
    }
}

// One independent click-through overlay per visible quote; reuse windows on edits.
final class DesktopOverlays {
    private var windows: [UUID: Overlay] = [:]
    var draggingID: UUID?
    private var suspendedForLock = false
    private var unlockTimer: Timer?
    private var fadeTimer: Timer?

    func dragSnapshot(_ id: UUID) -> (NSRect, NSAttributedString)? {
        guard !suspendedForLock else { return nil }
        return windows[id]?.dragSnapshot()
    }

    // MARK: - Lock-screen transition

    func suspendForScreenLock() {
        suspendedForLock = true
        unlockTimer?.invalidate()
        unlockTimer = nil
        fadeTimer?.invalidate()
        fadeTimer = nil
        for overlay in windows.values { overlay.hide() }
    }

    func resumeAfterScreenUnlock() {
        // Duplicate unlock notifications must not restart the transition.
        guard suspendedForLock, unlockTimer == nil else { return }
        let delay = Timer(timeInterval: 0.8, repeats: false) { [weak self] _ in
            guard let self = self, self.suspendedForLock else { return }
            self.unlockTimer = nil
            self.suspendedForLock = false
            self.refresh(forceAdaptive: true, fadeIn: true)
            let start = ProcessInfo.processInfo.systemUptime
            // This timer exists only for the 0.2-second transition. It never
            // moves windows or changes stored quote, shadow or colour opacity.
            let fade = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
                guard let self = self, !self.suspendedForLock else {
                    timer.invalidate(); return
                }
                let t = min(1, max(0, (ProcessInfo.processInfo.systemUptime - start) / 0.2))
                let eased = CGFloat(t * t * (3 - 2 * t))
                for overlay in self.windows.values { overlay.advanceUnlockFade(eased) }
                if t >= 1 {
                    timer.invalidate()
                    self.fadeTimer = nil
                }
            }
            self.fadeTimer = fade
            RunLoop.main.add(fade, forMode: .common)
        }
        unlockTimer = delay
        RunLoop.main.add(delay, forMode: .common)
    }
    private var screenObserver: NSObjectProtocol?

    init() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.refresh() }
        refresh()
    }
    deinit {
        unlockTimer?.invalidate()
        fadeTimer?.invalidate()
        if let observer = screenObserver { NotificationCenter.default.removeObserver(observer) }
    }
    func refresh(forceAdaptive: Bool = false, fadeIn: Bool = false) {
        // Screen changes, wake, rotation and preference edits cannot reveal
        // quotes before the lock-to-desktop transition has finished.
        guard !suspendedForLock else { return }
        let all = Prefs.quotes
        let mainID = Prefs.showMainQuote ? (Prefs.shownID ?? all.first?.id) : nil
        let visible = Prefs.hideAll ? [] : all.filter { $0.hidden != true && ($0.pinned == true || $0.id == mainID) && !$0.text.isEmpty }
        let ids = Set(visible.map(\.id))
        for id in Array(windows.keys) where !ids.contains(id) {
            windows.removeValue(forKey: id)?.hide()
        }
        guard let primary = NSScreen.screens.first else {
            for overlay in windows.values { overlay.hide() }
            return
        }
        for quote in visible {
            let screen = NSScreen.screens.first { $0.deskQuoteID == quote.displayID } ?? primary
            let overlay = windows[quote.id] ?? Overlay()
            windows[quote.id] = overlay
            overlay.refresh(quote: quote, screen: screen, forceAdaptive: forceAdaptive)
            if quote.id == draggingID { overlay.hide() } else { overlay.show(fadeIn: fadeIn) }
        }
    }
}

// A small temporary handle, never a full-screen mouse-capturing overlay.
private final class DeskQuoteDragHandle: NSView {
    let text: NSAttributedString
    let margin: CGFloat
    var onDrop: (NSRect) -> Void = { _ in }
    private var startMouse: NSPoint = .zero
    private var startOrigin: NSPoint = .zero
    init(frame: NSRect, text: NSAttributedString, margin: CGFloat) {
        self.text = text
        self.margin = margin
        super.init(frame: frame)
        toolTip = "Drag and release to position the quote"
    }
    required init?(coder: NSCoder) { return nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func draw(_ dirtyRect: NSRect) {
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5)
        NSColor.black.withAlphaComponent(0.60).setFill()
        outline.fill()
        NSColor.controlAccentColor.setStroke()
        outline.lineWidth = 2
        outline.stroke()
        text.draw(with: bounds.insetBy(dx: margin, dy: margin), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
    }
    override func mouseDown(with event: NSEvent) {
        startMouse = NSEvent.mouseLocation
        startOrigin = window?.frame.origin ?? .zero
    }
    override func mouseDragged(with event: NSEvent) {
        let mouse = NSEvent.mouseLocation
        window?.setFrameOrigin(NSPoint(x: startOrigin.x + mouse.x - startMouse.x,
                                       y: startOrigin.y + mouse.y - startMouse.y))
    }
    override func mouseUp(with event: NSEvent) {
        if let frame = window?.frame { onDrop(frame.insetBy(dx: margin, dy: margin)) }
    }
}

// MARK: - Settings model

struct FontStyle: Hashable, Identifiable {
    let postScriptName: String
    let styleName: String
    var id: String { postScriptName }
}

final class SettingsModel: ObservableObject {
    var onMenuBarVisibilityChange: (Bool) -> Void = { _ in }
    @Published var hideMenuBarIcon = Prefs.hideMenuBarIcon {
        didSet {
            Prefs.hideMenuBarIcon = hideMenuBarIcon
            onMenuBarVisibilityChange(hideMenuBarIcon)
        }
    }
    /// Called after any change, so the overlay can redraw.
    var onChange: () -> Void = {}
    var onPositionRequest: (UUID?) -> Void = { _ in }
    @Published var positioningID: UUID? = nil

    func togglePositioning(_ id: UUID) {
        onPositionRequest(positioningID == id ? nil : id)
    }

    func adaptiveColour(_ id: UUID) -> Binding<Bool> {
        Binding(get: { self.quotes.first(where: { $0.id == id })?.adaptiveColour == true },
                set: { enabled in
                    guard let i = self.quotes.firstIndex(where: { $0.id == id }) else { return }
                    self.quotes[i].adaptiveColour = enabled
                })
    }

    func finishPosition(_ id: UUID, x: Double, y: Double, displayID: String?) {
        guard let i = quotes.firstIndex(where: { $0.id == id }) else { return }
        var quote = quotes[i]
        var style = quote.desktopStyle ?? .global
        style.customPosition = true
        style.positionX = (min(100, max(0, x)) * 10).rounded() / 10
        style.positionY = (min(100, max(0, y)) * 10).rounded() / 10
        // Preserve the current automatic alignment when moving from a preset.
        if style.alignment == .auto && !(quote.desktopStyle ?? .global).customPosition {
            switch style.position.horizontal {
            case .left: style.alignmentName = TextAlign.left.rawValue
            case .center: style.alignmentName = TextAlign.center.rawValue
            case .right: style.alignmentName = TextAlign.right.rawValue
            }
        }
        quote.desktopStyle = style
        quote.displayID = displayID
        quotes[i] = quote
    }

    let families: [String] = NSFontManager.shared.availableFontFamilies

    @Published var showMainQuote: Bool = Prefs.showMainQuote {
        didSet { Prefs.showMainQuote = showMainQuote; recoveryDirty = true; onChange() }
    }
    @Published var hideAll = Prefs.hideAll { didSet { Prefs.hideAll = hideAll; recoveryDirty = true; onChange() } }
    @Published var favouriteFonts = Prefs.favouriteFonts { didSet { Prefs.favouriteFonts = favouriteFonts; recoveryDirty = true } }
    @Published var editorZoom = Prefs.editorZoom { didSet { Prefs.editorZoom = editorZoom; recoveryDirty = true } }
    @Published private(set) var canUndoQuote = false
    @Published private(set) var canRedoQuote = false
    @Published private(set) var hasCopiedAppearance = false
    private struct QuoteHistory {
        let quotes: [Quote]
        let shown: UUID?
        let selected: UUID?
    }
    private var undoQuotes: [QuoteHistory] = []
    private var redoQuotes: [QuoteHistory] = []
    private var restoringHistory = false
    private var lastHistoryTime = Date.distantPast
    private var lastHistoryKey: String?
    private var copiedAppearance: Quote?
    private var recoveryDirty = true
    @Published private(set) var recoveryFailed = false
    private(set) var recoveryNotice: String?

    @Published var quotes: [Quote] {
        didSet {
            guard oldValue != quotes else { return }
            if !restoringHistory {
                let key = historyKey(oldValue, quotes)
                let now = Date()
                if key == nil || key != lastHistoryKey || now.timeIntervalSince(lastHistoryTime) > 0.65 || undoQuotes.isEmpty {
                    undoQuotes.append(QuoteHistory(quotes: oldValue, shown: shownID, selected: selectedID))
                    if undoQuotes.count > 60 { undoQuotes.removeFirst() }
                }
                lastHistoryKey = key; lastHistoryTime = now
                redoQuotes.removeAll()
                canUndoQuote = !undoQuotes.isEmpty; canRedoQuote = false
            }
            Prefs.quotes = quotes; recoveryDirty = true; onChange()
        }
    }
    // Coalesce a continuous edit of the same property (e.g. a slider drag).
    private func historyKey(_ old: [Quote], _ new: [Quote]) -> String? {
        guard old.map(\.id) == new.map(\.id) else { return nil }
        let changed = zip(old, new).filter { $0.0 != $0.1 }
        guard changed.count == 1, let pair = changed.first else { return nil }
        let a = pair.0, b = pair.1
        if a.text != b.text { return a.id.uuidString + "text" }
        if a.richRuns != b.richRuns {
            return NSApp.currentEvent?.type == .leftMouseDragged ? a.id.uuidString + "rich-drag" : nil
        }
        if a.opacityPercent != b.opacityPercent { return a.id.uuidString + "opacity" }
        if let x = a.desktopStyle, let y = b.desktopStyle {
            let differences: [(String, Bool)] = [
                ("font", x.fontName != y.fontName), ("size", x.size != y.size),
                ("colour", x.rgba != y.rgba), ("position", x.positionName != y.positionName),
                ("custom", x.customPosition != y.customPosition), ("x", x.positionX != y.positionX),
                ("y", x.positionY != y.positionY), ("alignment", x.alignmentName != y.alignmentName),
                ("shadow", x.shadow != y.shadow), ("line", x.lineHeightPercent != y.lineHeightPercent),
                ("spacing", x.letterSpacing != y.letterSpacing), ("strength", x.shadowOpacityPercent != y.shadowOpacityPercent),
                ("blur", x.shadowBlurPoints != y.shadowBlurPoints), ("shadowY", x.shadowOffsetPoints != y.shadowOffsetPoints),
                ("shadowX", x.shadowHorizontalPoints != y.shadowHorizontalPoints),
                ("shadowColour", x.shadowRGBA != y.shadowRGBA), ("width", x.relativeWidthPercent != y.relativeWidthPercent)
            ]
            let keys = differences.filter { $0.1 }
            if keys.count == 1, let k = keys.first { return a.id.uuidString + k.0 }
        }
        return nil
    }
    private func snapshot() -> QuoteHistory { QuoteHistory(quotes: quotes, shown: shownID, selected: selectedID) }
    private func restoreHistory(_ state: QuoteHistory) {
        restoringHistory = true
        defer { restoringHistory = false }
        onPositionRequest(nil)
        let membershipChanged = Set(quotes.map(\.id)) != Set(state.quotes.map(\.id))
        quotes = state.quotes
        if membershipChanged || shownID == nil || !quotes.contains(where: { $0.id == shownID }) {
            shownID = state.shown.flatMap { id in quotes.contains { $0.id == id } ? id : nil } ?? quotes.first?.id
        }
        if membershipChanged || selectedID == nil || !quotes.contains(where: { $0.id == selectedID }) {
            selectedID = state.selected.flatMap { id in quotes.contains { $0.id == id } ? id : nil } ?? quotes.first?.id
        }
        lastHistoryKey = nil
        canUndoQuote = !undoQuotes.isEmpty; canRedoQuote = !redoQuotes.isEmpty
    }
    func undoQuoteChange() {
        guard let state = undoQuotes.popLast() else { return }
        redoQuotes.append(snapshot()); restoreHistory(state)
    }
    func redoQuoteChange() {
        guard let state = redoQuotes.popLast() else { return }
        undoQuotes.append(snapshot()); restoreHistory(state)
    }
    func duplicateQuote(_ id: UUID) {
        guard let i = quotes.firstIndex(where: { $0.id == id }) else { return }
        var copy = quotes[i]; copy.id = UUID(); copy.pinned = false; copy.hidden = true
        quotes.insert(copy, at: i + 1); selectedID = copy.id
    }
    func copyAppearance(_ id: UUID) {
        copiedAppearance = quotes.first { $0.id == id }; hasCopiedAppearance = copiedAppearance != nil
    }
    func pasteAppearance(_ id: UUID) {
        guard let source = copiedAppearance, let i = quotes.firstIndex(where: { $0.id == id }) else { return }
        var target = quotes[i]
        var style = source.desktopStyle ?? .global
        let old = target.desktopStyle ?? .global
        // Keep placement and monitor; transfer typography and effects only.
        style.positionName = old.positionName; style.customPosition = old.customPosition
        style.positionX = old.positionX; style.positionY = old.positionY
        let first = source.richRuns?.first(where: { $0.location == 0 })
        if target.text != source.text, let first = first { style.fontName = first.fontName; style.size = first.size; style.rgba = first.rgba }
        target.desktopStyle = style; target.opacityPercent = source.opacityPercent ?? Prefs.opacityPercent
        target.adaptiveColour = source.adaptiveColour
        // Character ranges can only be copied verbatim to identical text.
        if target.text == source.text { target.richRuns = source.richRuns }
        else if target.richRuns != nil || source.richRuns != nil {
            let length = target.text.utf16.count
            target.richRuns = length == 0 ? [] : [DeskQuoteRichRun(location: 0, length: length,
                fontName: style.fontName, size: style.size, rgba: style.rgba, underlined: first?.underlined ?? false)]
        }
        quotes[i] = target
    }
    func toggleHidden(_ id: UUID) {
        guard let i = quotes.firstIndex(where: { $0.id == id }) else { return }
        quotes[i].hidden = quotes[i].hidden != true
    }
    func isVisible(_ q: Quote) -> Bool {
        !hideAll && q.hidden != true && !q.text.isEmpty && (q.pinned == true || (showMainQuote && shownID == q.id))
    }
    func toggleFavourite(_ name: String) {
        if favouriteFonts.contains(name) { favouriteFonts.removeAll { $0 == name } }
        else { favouriteFonts.append(name) }
        recoveryDirty = true
    }
    @Published var shownID: UUID? {
        didSet {
            Prefs.shownID = shownID
            Prefs.lastRotation = Date()
            recoveryDirty = true; onChange()
        }
    }
    @Published var rotation: RotationInterval {
        didSet { Prefs.rotation = rotation; Prefs.lastRotation = Date(); recoveryDirty = true }
    }
    @Published var rotationOrder: RotationOrder { didSet { Prefs.rotationOrder = rotationOrder; recoveryDirty = true } }
    /// The quote open in the editor. Not saved, and independent of the shown one.
    @Published var selectedID: UUID?
    @Published private(set) var openAtLogin = SMAppService.mainApp.status == .enabled

    init() {
        let corrupt = Prefs.corruptQuoteRecord
        let recovered = corrupt == nil ? nil : DeskQuoteBackup.localRecovery()
        let storedQuotes = (recovered?.quotes ?? Prefs.quotes).map { original -> Quote in
            var quote = original
            if quote.desktopStyle == nil { quote.desktopStyle = .global }
            if quote.opacityPercent == nil { quote.opacityPercent = Prefs.opacityPercent }
            return DeskQuoteTextWidth.migrate(quote)
        }
        let storedShown = recovered?.shownID ?? Prefs.shownID
        quotes = storedQuotes
        let shown = storedQuotes.contains { $0.id == storedShown } ? storedShown : storedQuotes.first?.id
        shownID = shown
        selectedID = shown
        rotation = Prefs.rotation
        rotationOrder = Prefs.rotationOrder
        // Preserve unreadable records before replacing them with a recovery or fallback.
        if let corrupt = corrupt {
            do {
                let folder = try DeskQuoteBackup.recoveryFolder()
                let raw = try PropertyListSerialization.data(fromPropertyList: ["quotes": corrupt], format: .binary, options: 0)
                let file = folder.appendingPathComponent("Unreadable-quotes-" + UUID().uuidString + ".plist")
                try raw.write(to: file, options: .atomic)
                recoveryNotice = recovered == nil
                    ? "Saved quotes could not be decoded. The unreadable record has been preserved in the recovery folder. Import an earlier backup if you have one."
                    : "Saved quotes could not be decoded. Quotes were recovered from the latest valid local backup; the unreadable record was preserved. Check your settings."
            } catch {
                recoveryNotice = "Saved quotes could not be decoded or archived. Export a backup before editing. The original stored record has not been replaced at startup."
                recoveryDirty = false
                return
            }
        }
        // Property observers don't run in init; save once so migrated data gets stable IDs.
        Prefs.quotes = quotes
        Prefs.shownID = shownID
    }

    /// Show the next quote, in list order or at random. Empty quotes are skipped.
    func showNextQuote() {
        let hasText = { (quote: Quote) in quote.pinned != true && quote.hidden != true && !quote.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let candidates = quotes.filter(hasText)
        guard !candidates.isEmpty else { return }

        switch rotationOrder {
        case .sequential:
            let start = quotes.firstIndex { $0.id == shownID } ?? -1
            for step in 1...quotes.count {
                let quote = quotes[(start + step + quotes.count) % quotes.count]
                if hasText(quote) {
                    shownID = quote.id
                    return
                }
            }
        case .random:
            let others = candidates.filter { $0.id != shownID }
            shownID = (others.randomElement() ?? candidates[0]).id
        }
    }

    func rotateIfDue() {
        if positioningID == nil && !hideAll && showMainQuote && rotation.isDue(since: Prefs.lastRotation) {
            showNextQuote()
        }
    }

    func addQuote() {
        var style = DeskQuoteDesktopStyle.global
        style.maximumWidth = 100
        let quote = Quote(text: "", opacityPercent: Prefs.opacityPercent, desktopStyle: style)
        quotes.append(quote)
        if shownID == nil { shownID = quote.id }
        selectedID = quote.id
    }

    func removeQuote(_ id: UUID) {
        guard let index = quotes.firstIndex(where: { $0.id == id }) else { return }
        quotes.remove(at: index)
        let neighbor = quotes.isEmpty ? nil : quotes[min(index, quotes.count - 1)].id
        if shownID == id { shownID = neighbor }
        if selectedID == id { selectedID = neighbor }
    }

    func text(of id: UUID) -> Binding<String> {
        Binding(
            get: { self.quotes.first { $0.id == id }?.text ?? "" },
            set: { newValue in
                if let index = self.quotes.firstIndex(where: { $0.id == id }) {
                    self.quotes[index].text = newValue
                }
            }
        )
    }

    func pinned(_ id: UUID) -> Binding<Bool> {
        Binding(get: { self.quotes.first(where: { $0.id == id })?.pinned == true },
                set: { value in
                    guard let i = self.quotes.firstIndex(where: { $0.id == id }) else { return }
                    self.quotes[i].pinned = value
                })
    }

    func desktopStyle<V>(_ id: UUID, _ key: WritableKeyPath<DeskQuoteDesktopStyle, V>) -> Binding<V> {
        Binding(get: { (self.quotes.first(where: { $0.id == id })?.desktopStyle ?? .global)[keyPath: key] },
                set: { value in
                    guard let i = self.quotes.firstIndex(where: { $0.id == id }) else { return }
                    var style = self.quotes[i].desktopStyle ?? .global
                    style[keyPath: key] = value
                    self.quotes[i].desktopStyle = style
                })
    }

    func display(of id: UUID) -> Binding<String> {
        Binding(get: { self.quotes.first(where: { $0.id == id })?.displayID ?? "" },
                set: { value in
                    guard let i = self.quotes.firstIndex(where: { $0.id == id }) else { return }
                    self.quotes[i].displayID = value.isEmpty ? nil : value
                })
    }

    func quoteOpacity(of id: UUID) -> Binding<Double> {
        Binding(
            get: { self.quotes.first(where: { $0.id == id })?.opacityPercent ?? Prefs.opacityPercent },
            set: { value in
                guard value.isFinite,
                      let index = self.quotes.firstIndex(where: { $0.id == id }) else { return }
                self.quotes[index].opacityPercent = min(100, max(0, value))
            }
        )
    }

    func saveRecoveryIfNeeded() {
        guard recoveryDirty else { return }
        do {
            let backup = DeskQuoteBackup.capture(self)
            try backup.validate()
            let data = try backup.data()
            guard data.count <= 20_000_000 else { throw DeskQuoteBackup.invalid("Backup exceeds 20 MB.") }
            let folder = try DeskQuoteBackup.recoveryFolder()
            let latest = folder.appendingPathComponent("Automatic-latest.json")
            let previous = folder.appendingPathComponent("Automatic-previous.json")
            if DeskQuoteBackup.readRecovery(latest) != nil, let old = try? Data(contentsOf: latest) {
                if old == data {
                    recoveryDirty = false
                    if recoveryFailed { recoveryFailed = false }
                    return
                }
                try old.write(to: previous, options: .atomic)
            }
            try data.write(to: latest, options: .atomic)
            recoveryDirty = false; if recoveryFailed { recoveryFailed = false }
        } catch {
            if !recoveryFailed { NSLog("Desk Quote automatic recovery backup failed: %@", error.localizedDescription) }
            if !recoveryFailed { recoveryFailed = true }
        }
    }
    func revealRecovery() {
        do { NSWorkspace.shared.activateFileViewerSelecting([try DeskQuoteBackup.recoveryFolder()]) }
        catch { NSAlert(error: error).runModal() }
    }
    func exportSettings() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "DeskQuote-Backup.json"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let backup = DeskQuoteBackup.capture(self)
            try backup.validate()
            let data = try backup.data()
            guard data.count <= 20_000_000 else { throw DeskQuoteBackup.invalid("Backup exceeds 20 MB.") }
            try data.write(to: url, options: .atomic)
        }
        catch { NSAlert(error: error).runModal() }
    }

    func importSettings() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= 20_000_000 else { throw DeskQuoteBackup.invalid("Backup exceeds 20 MB.") }
            let data = try Data(contentsOf: url)
            guard data.count <= 20_000_000 else { throw DeskQuoteBackup.invalid("Backup exceeds 20 MB.") }
            let backup = try JSONDecoder().decode(DeskQuoteBackup.self, from: data)
            try backup.validate()
            let alert = NSAlert()
            alert.messageText = "Replace current quotes and settings?"
            alert.informativeText = "Import \(backup.quotes.count) quotes. Your current settings will first be saved in a recovery file. Open at login stays unchanged on this Mac."
            alert.addButton(withTitle: "Import")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let support = try FileManager.default.url(for: .applicationSupportDirectory,
                in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent(Bundle.main.bundleIdentifier ?? "DeskQuote-Release", isDirectory: true)
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true, attributes: nil)
            let recovery = support.appendingPathComponent("Recovery-" + UUID().uuidString + ".json")
            try DeskQuoteBackup.capture(self).data().write(to: recovery, options: .atomic)
            onPositionRequest(nil)
            backup.restore(self)
            saveRecoveryIfNeeded()
            let done = NSAlert()
            done.messageText = "Backup imported"
            done.informativeText = "Previous settings saved at:\n" + recovery.path
            done.addButton(withTitle: "OK")
            done.runModal()
        } catch { NSAlert(error: error).runModal() }
    }

    func setOpenAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
        openAtLogin = SMAppService.mainApp.status == .enabled
        recoveryDirty = true
    }
}


// MARK: - Portable, versioned local backups
private struct DeskQuoteBackup: Codable {
    var version = 1
    let quotes: [Quote]
    let shownID: UUID?
    let showMainQuote: Bool
    let rotation: String
    let rotationOrder: String
    let lastRotation: Date
    let defaultsStyle: DeskQuoteDesktopStyle
    let defaultsOpacity: Double
    let openAtLogin: Bool
    var hideAll: Bool? = nil
    var favouriteFonts: [String]? = nil
    var editorZoom: Double? = nil

    static func capture(_ model: SettingsModel) -> Self {
        Self(quotes: model.quotes, shownID: model.shownID, showMainQuote: model.showMainQuote,
             rotation: model.rotation.rawValue, rotationOrder: model.rotationOrder.rawValue,
             lastRotation: Prefs.lastRotation, defaultsStyle: .global,
             defaultsOpacity: Prefs.opacityPercent, openAtLogin: model.openAtLogin,
             hideAll: model.hideAll, favouriteFonts: model.favouriteFonts, editorZoom: model.editorZoom)
    }
    static func recoveryFolder() throws -> URL {
        let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true).appendingPathComponent(Bundle.main.bundleIdentifier ?? "DeskQuote-Release", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    static func readRecovery(_ url: URL) -> Self? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 20_000_000, let data = try? Data(contentsOf: url),
              data.count <= 20_000_000, let backup = try? JSONDecoder().decode(Self.self, from: data),
              (try? backup.validate()) != nil else { return nil }
        return backup
    }
    static func localRecovery() -> Self? {
        guard let folder = try? recoveryFolder() else { return nil }
        return readRecovery(folder.appendingPathComponent("Automatic-latest.json"))
            ?? readRecovery(folder.appendingPathComponent("Automatic-previous.json"))
    }
    func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
    static func invalid(_ message: String) -> NSError {
        NSError(domain: "DeskQuoteBackup", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    func validate() throws {
        func valid(_ n: Double, _ range: ClosedRange<Double>) -> Bool { n.isFinite && range.contains(n) }
        func colour(_ rgba: [Double]) -> Bool { rgba.count == 4 && rgba.allSatisfy { valid($0, 0...1) } }
        func style(_ s: DeskQuoteDesktopStyle) -> Bool {
            valid(s.size, 1...160) && !s.fontName.isEmpty && colour(s.rgba)
            && Position(rawValue: s.positionName) != nil && TextAlign(rawValue: s.alignmentName) != nil
            && valid(s.positionX, 0...100) && valid(s.positionY, 0...100)
            && valid(s.lineHeightPercent, 50...250) && valid(s.letterSpacing, -10...30)
            && valid(s.shadowOpacityPercent ?? 45, 0...100)
            && valid(s.shadowBlurPoints ?? 8, 0...30)
            && valid(s.shadowOffsetPoints ?? 1, -20...20)
            && valid(s.shadowHorizontalPoints ?? 0, -20...20)
            && valid(s.maxWidthPercent ?? 70, 10...100)
            && valid(s.relativeWidthPercent ?? 100, 1...100)
            && (s.shadowRGBA.map(colour) ?? true)
        }
        guard version == 1, Set(quotes.map(\.id)).count == quotes.count,
              RotationInterval(rawValue: rotation) != nil, RotationOrder(rawValue: rotationOrder) != nil,
              style(defaultsStyle), valid(defaultsOpacity, 0...100),
              valid(editorZoom ?? 1, 1...4), (favouriteFonts?.count ?? 0) <= 10000,
              shownID == nil || quotes.contains(where: { $0.id == shownID }) else {
            throw Self.invalid("Unsupported or invalid Desk Quote backup.")
        }
        for q in quotes {
            if let s = q.desktopStyle, !style(s) { throw Self.invalid("Invalid quote appearance.") }
            if let opacity = q.opacityPercent, !valid(opacity, 0...100) { throw Self.invalid("Invalid quote opacity.") }
            let length = q.text.utf16.count
            var end = 0
            for run in (q.richRuns ?? []).sorted(by: { $0.location < $1.location }) {
                guard run.location >= end, run.location <= length, run.length > 0,
                      run.length <= length - run.location, valid(run.size, 1...160),
                      !run.fontName.isEmpty, colour(run.rgba) else { throw Self.invalid("Invalid text formatting.") }
                end = run.location + run.length
            }
        }
    }
    func restore(_ model: SettingsModel) {
        let s = defaultsStyle
        // Preserve the original font name even if that custom font isn't installed on this Mac.
        UserDefaults.standard.set(s.fontName, forKey: "fontName")
        UserDefaults.standard.set(s.size, forKey: "fontSize")
        Prefs.color = s.color
        Prefs.position = s.position
        Prefs.customPosition = s.customPosition
        Prefs.positionX = s.positionX
        Prefs.positionY = s.positionY
        Prefs.alignment = s.alignment
        Prefs.shadow = s.shadow
        Prefs.lineHeightPercent = s.lineHeightPercent
        Prefs.letterSpacing = s.letterSpacing
        Prefs.opacityPercent = defaultsOpacity
        model.quotes = quotes.map { original in
            var quote = original
            if quote.desktopStyle == nil { quote.desktopStyle = s }
            if quote.opacityPercent == nil { quote.opacityPercent = defaultsOpacity }
            return DeskQuoteTextWidth.migrate(quote)
        }
        model.shownID = shownID ?? quotes.first?.id
        model.selectedID = model.shownID
        model.showMainQuote = showMainQuote
        if let hideAll = hideAll { model.hideAll = hideAll }
        if let favouriteFonts = favouriteFonts { model.favouriteFonts = favouriteFonts }
        if let editorZoom = editorZoom { model.editorZoom = editorZoom }
        model.rotation = RotationInterval(rawValue: rotation) ?? .never
        model.rotationOrder = RotationOrder(rawValue: rotationOrder) ?? .sequential
        Prefs.lastRotation = lastRotation
        model.onChange()
    }
}

// MARK: - Optional rich quote formatting
// Explicit character styles use UTF-16 ranges and full-precision sizes.
struct DeskQuoteRichRun: Codable, Hashable {
    let location: Int
    let length: Int
    let fontName: String
    let size: Double
    let rgba: [Double]
    let underlined: Bool
}

private enum DeskQuoteRichFormatting {
    static func runs(from text: NSAttributedString) -> [DeskQuoteRichRun] {
        var result: [DeskQuoteRichRun] = []
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attrs, range, _ in
            let font = attrs[.font] as? NSFont ?? Prefs.font
            let color = (attrs[.foregroundColor] as? NSColor ?? Prefs.color).usingColorSpace(.sRGB)
                ?? NSColor.white
            result.append(DeskQuoteRichRun(location: range.location, length: range.length,
                fontName: font.fontName, size: Double(font.pointSize),
                rgba: [Double(color.redComponent), Double(color.greenComponent),
                       Double(color.blueComponent), Double(color.alphaComponent)],
                underlined: (attrs[.underlineStyle] as? Int ?? 0) != 0))
        }
        return result
    }

    static func text(for quote: Quote, base: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let output = NSMutableAttributedString(string: quote.text, attributes: base)
        for run in quote.richRuns ?? [] {
            guard run.location >= 0, run.length > 0, run.location <= output.length,
                  run.length <= output.length - run.location else { continue }
            let range = NSRange(location: run.location, length: run.length)
            if run.size.isFinite, run.size >= 1, run.size <= 160 {
                let font = NSFont(name: run.fontName, size: CGFloat(run.size))
                    ?? NSFont.systemFont(ofSize: CGFloat(run.size))
                output.addAttribute(.font, value: font, range: range)
            }
            if run.rgba.count == 4 && run.rgba.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) {
                let c = run.rgba
                output.addAttribute(.foregroundColor, value: NSColor(srgbRed: CGFloat(c[0]),
                    green: CGFloat(c[1]), blue: CGFloat(c[2]), alpha: CGFloat(c[3])), range: range)
            }
            output.addAttribute(.underlineStyle, value: run.underlined ? NSUnderlineStyle.single.rawValue : 0,
                range: range)
        }
        return output
    }

    static func editorBase(for quote: Quote) -> [NSAttributedString.Key: Any] {
        return [.font: quote.desktopStyle?.font ?? Prefs.font,
                .foregroundColor: quote.desktopStyle?.color ?? Prefs.color]
    }
}

// MARK: - Quote-relative wrapping
private enum DeskQuoteTextWidth {
    // Include the field's small horizontal drawing inset and allow room for
    // italic overhangs. Measure actual attributed glyphs, not the base font.
    private static let padding: CGFloat = 6
    private static func naturalWidth(_ text: NSAttributedString) -> CGFloat {
        let measurement = NSMutableAttributedString(attributedString: text)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = .byWordWrapping
        if measurement.length > 0 {
            measurement.addAttribute(.paragraphStyle, value: paragraph,
                range: NSRange(location: 0, length: measurement.length))
        }
        let rect = measurement.boundingRect(with: NSSize(width: 1_000_000, height: 1_000_000),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        return max(padding + 1, ceil(rect.width) + padding)
    }

    // A display cap still prevents ordinary unwrapped text extending off screen.
    static func referenceWidth(natural: CGFloat, screen: CGFloat) -> CGFloat {
        max(1, min(natural, screen))
    }
    static func migratedPercent(reference: CGFloat, oldLimit: CGFloat) -> Double {
        // Round up so a migration does not accidentally create a new line break.
        min(100, max(1, ceil(Double(oldLimit / max(1, reference)) * 1000) / 10))
    }
    static func requestedWidth(reference: CGFloat, percent: Double) -> CGFloat {
        reference * CGFloat(min(100, max(1, percent)) / 100)
    }

    private static func minimumWidth(_ text: NSAttributedString, requested: CGFloat) -> CGFloat {
        var largestFont: CGFloat = 1
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            if let font = value as? NSFont { largestFont = max(largestFont, font.pointSize) }
        }
        // Only inspect individual glyph clusters when the width is very narrow.
        guard requested < largestFont * 2 + padding else { return requested }
        let string = text.string as NSString
        var index = 0
        var widest: CGFloat = 1
        while index < string.length {
            let range = string.rangeOfComposedCharacterSequence(at: index)
            let cluster = text.attributedSubstring(from: range)
            if !cluster.string.trimmingCharacters(in: .newlines).isEmpty {
                widest = max(widest, cluster.size().width)
            }
            index = NSMaxRange(range)
        }
        // Keep at least one complete glyph cluster visible even at 1%.
        return max(requested, ceil(widest) + padding)
    }

    static func limit(for text: NSAttributedString, appearance: DeskQuoteDesktopStyle,
                      screenWidth: CGFloat) -> CGFloat {
        let reference = referenceWidth(natural: naturalWidth(text), screen: screenWidth)
        let percent = appearance.relativeWidthPercent != nil ? appearance.maximumWidth
            : migratedPercent(reference: reference, oldLimit: screenWidth * CGFloat((appearance.maxWidthPercent ?? 70) / 100))
        let requested = requestedWidth(reference: reference, percent: percent)
        return max(1, min(screenWidth, minimumWidth(text, requested: requested)))
    }

    // Convert the former display-relative cap to its equivalent quote-relative
    // percentage on the assigned display. Also used for older imported backups.
    static func migrate(_ original: Quote) -> Quote {
        guard var style = original.desktopStyle, style.relativeWidthPercent == nil,
              let screen = NSScreen.screens.first(where: { $0.deskQuoteID == original.displayID })
                    ?? NSScreen.screens.first else { return original }
        var attributes: [NSAttributedString.Key: Any] = [.font: style.font]
        if style.letterSpacing != 0 { attributes[.kern] = NSNumber(value: style.letterSpacing) }
        let text = DeskQuoteRichFormatting.text(for: original, base: attributes)
        let displayWidth = screen.visibleFrame.width
        let reference = referenceWidth(natural: naturalWidth(text), screen: displayWidth)
        let oldLimit = displayWidth * CGFloat((style.maxWidthPercent ?? 70) / 100)
        style.maximumWidth = migratedPercent(reference: reference, oldLimit: oldLimit)
        var quote = original
        quote.desktopStyle = style
        return quote
    }
}

private struct DeskQuoteFontBrowser: View {
    @ObservedObject var model: SettingsModel
    let current: String
    let select: (String?) -> Void
    @State private var search = ""
    private var names: [String] {
        let available = Array(Set(model.families + [current]))
        return available.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }
            .sorted { a, b in
                let af = model.favouriteFonts.contains(a), bf = model.favouriteFonts.contains(b)
                if af != bf { return af }
                return a.localizedStandardCompare(b) == .orderedAscending
            }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Search fonts", text: $search).textFieldStyle(.roundedBorder)
            List(names, id: \.self) { name in
                HStack {
                    Button { select(name) } label: {
                        HStack {
                            Text(name).frame(maxWidth: .infinity, alignment: .leading)
                            if name == current { Image(systemName: "checkmark") }
                        }
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Button { model.toggleFavourite(name) } label: {
                        Image(systemName: model.favouriteFonts.contains(name) ? "star.fill" : "star")
                    }.buttonStyle(.borderless).help("Toggle favourite font")
                }
            }
            HStack { Spacer(); Button("Cancel") { select(nil) }.keyboardShortcut(.cancelAction) }
        }.padding(16).frame(width: 380, height: 440)
    }
    static func choose(model: SettingsModel, current: String) -> String? {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 440),
            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Choose font"; panel.isReleasedWhenClosed = false
        var result: String?
        panel.contentView = NSHostingView(rootView: Self(model: model, current: current, select: { name in
            result = name; NSApp.stopModal()
        }))
        panel.center(); NSApp.runModal(for: panel); panel.orderOut(nil)
        panel.contentView = nil
        return result
    }
}

// Keep the editor's document at its unzoomed canvas width. Magnification
// changes the visible viewport, not the text's wrapping or actual font sizes.
private final class DeskQuoteEditorScrollView: NSScrollView {
    private var sizingDocument = false

    override func tile() {
        super.tile()
        guard !sizingDocument, let editor = documentView as? NSTextView else { return }
        let canvas = contentView.frame.size  // physical viewport, not magnified bounds
        guard canvas.width > 1, canvas.height > 1 else { return }
        sizingDocument = true
        defer { sizingDocument = false }
        let size = NSSize(width: canvas.width, height: max(canvas.height, editor.frame.height))
        if editor.minSize != canvas { editor.minSize = canvas }
        if abs(editor.frame.width - size.width) > 0.01 || abs(editor.frame.height - size.height) > 0.01 {
            editor.setFrameSize(size)
        }
    }
}

private struct DeskQuoteRichEditor: NSViewRepresentable {
    @ObservedObject var model: SettingsModel
    let id: UUID

    func makeCoordinator() -> Coordinator { Coordinator(model: model, id: id) }
    func makeNSView(context: Context) -> NSView { context.coordinator.makeView() }
    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.loadIfNeeded() }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let model: SettingsModel
        let id: UUID
        private var lastQuote: Quote?
        private var loading = false
        private let family = NSButton(title: "Font…", target: nil, action: nil)
        private let zoom = NSPopUpButton(frame: .zero, pullsDown: false)
        private weak var editorScroll: NSScrollView?
        private let style = NSPopUpButton(frame: .zero, pullsDown: false)
        private let size = NSTextField(string: "")
        private let color = NSColorWell(frame: .zero)
        private let selectionOpacity = DeskQuoteWholeStepSlider(value: 100, minValue: 0, maxValue: 100, target: nil, action: nil)
        private let selectionOpacityField = NSTextField(string: "100.0")
        private var textView: NSTextView!
        private var boldButton: NSButton!
        private var italicButton: NSButton!
        private var underlineButton: NSButton!
        private var displayedFamily = ""

        init(model: SettingsModel, id: UUID) {
            self.model = model
            self.id = id
            super.init()
        }

        private func button(_ title: String, _ action: Selector, help: String) -> NSButton {
            let b = NSButton(title: title, target: self, action: action)
            b.bezelStyle = .rounded
            b.setButtonType(.pushOnPushOff)
            b.toolTip = help
            b.setAccessibilityLabel(help)
            b.setContentHuggingPriority(.required, for: .horizontal)
            return b
        }

        func makeView() -> NSView {
            let root = NSView()
            family.bezelStyle = .rounded
            family.target = self
            family.action = #selector(changeFamily(_:))
            family.toolTip = "Font family for selected text, or the entire quote"
            style.target = self
            style.action = #selector(changeStyle(_:))
            style.toolTip = "Font style for selected text, or the entire quote"
            family.widthAnchor.constraint(greaterThanOrEqualToConstant: 112).isActive = true
            style.widthAnchor.constraint(greaterThanOrEqualToConstant: 112).isActive = true
            family.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            style.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            family.setAccessibilityLabel("Font family")
            style.setAccessibilityLabel("Font style")
            zoom.addItems(withTitles: ["100%", "150%", "200%", "300%", "400%"])
            zoom.target = self; zoom.action = #selector(changeZoom(_:))
            zoom.toolTip = "Editor zoom only — desktop size is unchanged"
            zoom.setAccessibilityLabel("Editor zoom")
            zoom.selectItem(withTitle: "\(Int(model.editorZoom * 100))%")
            let fonts = NSStackView(views: [family, style, zoom])
            fonts.orientation = .horizontal
            fonts.alignment = .centerY
            fonts.distribution = .fill
            fonts.spacing = 8

            boldButton = button("B", #selector(toggleBold(_:)), help: "Toggle bold")
            boldButton.font = NSFont.boldSystemFont(ofSize: 13)
            italicButton = button("I", #selector(toggleItalic(_:)), help: "Toggle italic")
            italicButton.font = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 13), toHaveTrait: .italicFontMask)
            underlineButton = button("U", #selector(toggleUnderline(_:)), help: "Toggle underline")
            underlineButton.attributedTitle = NSAttributedString(string: "U", attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue])
            size.alignment = .right
            size.setAccessibilityLabel("Font size in points")
            size.target = self
            size.action = #selector(changeSize(_:))
            size.toolTip = "Size of selected text, or the entire quote; press Return"
            size.widthAnchor.constraint(equalToConstant: 55).isActive = true
            color.target = self
            color.action = #selector(changeColour(_:))
            color.toolTip = "Colour of selected text, or the entire quote"
            color.setAccessibilityLabel("Text colour")
            color.colorWellStyle = .minimal
            color.supportsAlpha = true
            color.widthAnchor.constraint(equalToConstant: 36).isActive = true
            color.heightAnchor.constraint(equalToConstant: 24).isActive = true
            let tools = NSStackView(views: [size, NSTextField(labelWithString: "pt"), boldButton,
                                          italicButton, underlineButton, color])
            tools.orientation = .horizontal
            tools.spacing = 5
            tools.alignment = .centerY

            selectionOpacity.target = self
            selectionOpacity.action = #selector(changeSelectionOpacity(_:))
            selectionOpacity.isContinuous = true
            selectionOpacity.numberOfTickMarks = 0
            selectionOpacity.allowsTickMarkValuesOnly = false
            selectionOpacity.toolTip = "Opacity of selected text, or the entire quote"
            selectionOpacity.setAccessibilityLabel("Text colour opacity")
            selectionOpacity.widthAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
            selectionOpacity.setContentHuggingPriority(.defaultLow, for: .horizontal)
            selectionOpacityField.target = self
            selectionOpacityField.action = #selector(changeSelectionOpacityField(_:))
            selectionOpacityField.alignment = .right
            selectionOpacityField.widthAnchor.constraint(equalToConstant: 55).isActive = true
            selectionOpacityField.setAccessibilityLabel("Text colour opacity percent")
            let opacityTools = NSStackView(views: [NSTextField(labelWithString: "Text opacity"),
                selectionOpacity, selectionOpacityField, NSTextField(labelWithString: "%")])
            opacityTools.orientation = .horizontal
            opacityTools.alignment = .centerY
            opacityTools.spacing = 6

            let scroll = DeskQuoteEditorScrollView(frame: .zero)
            editorScroll = scroll
            scroll.borderType = .bezelBorder
            // Keep the actual draggable bars available even with a trackpad or
            // an OS setting that normally hides overlay scrollbars.
            scroll.scrollerStyle = .legacy
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true
            scroll.autohidesScrollers = false
            let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
            editor.isHorizontallyResizable = false
            editor.isVerticallyResizable = true
            editor.autoresizingMask = []
            editor.minSize = NSSize(width: 1, height: 1)
            editor.maxSize = NSSize(width: 1_000_000, height: 1_000_000)
            editor.textContainer?.containerSize = NSSize(width: 100, height: 1_000_000)
            editor.textContainer?.widthTracksTextView = true
            editor.textContainer?.heightTracksTextView = false
            textView = editor
            scroll.documentView = editor
            scroll.allowsMagnification = true
            scroll.minMagnification = 1; scroll.maxMagnification = 4
            scroll.magnification = CGFloat(model.editorZoom)
            textView.isRichText = true
            textView.importsGraphics = false
            textView.allowsDocumentBackgroundColorChange = false
            textView.allowsUndo = true
            textView.usesFontPanel = false
            textView.textContainerInset = NSSize(width: 8, height: 8)
            textView.delegate = self
            scroll.drawsBackground = true
            // Choose an editor-only background that contrasts with the starting colour.
            let c = (model.quotes.first(where: { $0.id == id })?.desktopStyle?.color ?? Prefs.color).usingColorSpace(.sRGB) ?? .white
            let light = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
            let background = NSColor(calibratedWhite: light > 0.55 ? 0.16 : 0.92, alpha: 1)
            scroll.backgroundColor = background
            textView.backgroundColor = background
            textView.insertionPointColor = light > 0.55 ? .white : .black
            for v in [fonts as NSView, tools as NSView, opacityTools as NSView, scroll as NSView] {
                v.translatesAutoresizingMaskIntoConstraints = false
                root.addSubview(v)
            }
            NSLayoutConstraint.activate([
                fonts.topAnchor.constraint(equalTo: root.topAnchor),
                fonts.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                fonts.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                tools.topAnchor.constraint(equalTo: fonts.bottomAnchor, constant: 6),
                tools.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                tools.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor),
                opacityTools.topAnchor.constraint(equalTo: tools.bottomAnchor, constant: 6),
                opacityTools.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                opacityTools.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                scroll.topAnchor.constraint(equalTo: opacityTools.bottomAnchor, constant: 8),
                scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor)
            ])
            loadIfNeeded()
            return root
        }

        func loadIfNeeded() {
            guard let tv = textView, let quote = model.quotes.first(where: { $0.id == id }) else { return }
            if let scroll = editorScroll, abs(Double(scroll.magnification) - model.editorZoom) > 0.001 {
                scroll.magnification = CGFloat(model.editorZoom)
                zoom.selectItem(withTitle: "\(Int(model.editorZoom * 100))%")
            }
            // Opacity changes must not reload text or disrupt its selection/undo history.
            if let previous = lastQuote, previous.text == quote.text,
               previous.richRuns == quote.richRuns,
               (quote.text.isEmpty ? previous.desktopStyle?.fontName == quote.desktopStyle?.fontName
                    && previous.desktopStyle?.size == quote.desktopStyle?.size
                    && previous.desktopStyle?.rgba == quote.desktopStyle?.rgba : true) {
                lastQuote = quote
                return
            }
            loading = true
            defer { loading = false }
            lastQuote = quote
            tv.undoManager?.removeAllActions(withTarget: tv)
            tv.textStorage?.setAttributedString(DeskQuoteRichFormatting.text(for: quote,
                base: DeskQuoteRichFormatting.editorBase(for: quote)))
            tv.setSelectedRange(NSRange(location: 0, length: 0))
            tv.typingAttributes = tv.textStorage.map { $0.length > 0
                ? $0.attributes(at: 0, effectiveRange: nil) : DeskQuoteRichFormatting.editorBase(for: quote) }
                ?? DeskQuoteRichFormatting.editorBase(for: quote)
            syncControls()
        }

        private func save() {
            guard !loading, let storage = textView?.textStorage,
                  let index = model.quotes.firstIndex(where: { $0.id == id }),
                  model.quotes[index].richRuns != nil else { return }
            var quote = model.quotes[index]
            quote.text = storage.string
            quote.richRuns = DeskQuoteRichFormatting.runs(from: storage)
            lastQuote = quote
            if model.quotes[index] != quote { model.quotes[index] = quote }
        }

        func textDidChange(_ notification: Notification) { save(); syncControls() }
        func textViewDidChangeSelection(_ notification: Notification) {
            if !loading { syncControls() }
        }

        private var currentAttributes: [NSAttributedString.Key: Any] {
            let range = textView.selectedRange()
            if let storage = textView.textStorage, storage.length > 0 {
                let start = range.length > 0 ? min(range.location, storage.length - 1) : 0
                return storage.attributes(at: start, effectiveRange: nil)
            }
            return textView.typingAttributes
        }
        private var currentFont: NSFont { currentAttributes[.font] as? NSFont ?? Prefs.font }

        private func syncControls() {
            guard textView != nil else { return }
            let font = currentFont
            let name = font.familyName ?? Prefs.font.familyName ?? "Helvetica Neue"
            family.title = name
            if displayedFamily != name {
                displayedFamily = name
                style.removeAllItems()
                for member in NSFontManager.shared.availableMembers(ofFontFamily: name) ?? [] {
                    guard member.count >= 2, let ps = member[0] as? String, let label = member[1] as? String else { continue }
                    style.addItem(withTitle: label)
                    style.lastItem?.representedObject = ps
                }
            }
            if let item = style.itemArray.first(where: { ($0.representedObject as? String) == font.fontName }) {
                style.select(item)
            } else {
                let face = font.fontDescriptor.object(forKey: .face) as? String ?? font.fontName
                style.addItem(withTitle: face)
                style.lastItem?.representedObject = font.fontName
                style.select(style.lastItem)
            }
            if size.currentEditor() == nil { size.stringValue = String(format: "%.1f", Double(font.pointSize)) }
            let currentColour = currentAttributes[.foregroundColor] as? NSColor ?? Prefs.color
            if !color.isActive { color.color = currentColour }
            let alpha = Double(currentColour.alphaComponent) * 100
            selectionOpacity.doubleValue = alpha
            if selectionOpacityField.currentEditor() == nil {
                selectionOpacityField.stringValue = String(format: "%.1f", alpha)
            }
            let traits = NSFontManager.shared.traits(of: font)
            boldButton.state = traits.contains(.boldFontMask) ? .on : .off
            italicButton.state = traits.contains(.italicFontMask) ? .on : .off
            underlineButton.state = (currentAttributes[.underlineStyle] as? Int ?? 0) != 0 ? .on : .off
        }

        // Apply only the requested attribute; leave all other selected styles intact.
        private func apply(_ key: NSAttributedString.Key, transform: (Any?) -> Any) {
            guard let storage = textView.textStorage else { return }
            let selected = textView.selectedRange()
            let range = selected.length == 0 ? NSRange(location: 0, length: storage.length) : selected
            if range.length == 0 {
                var attrs = textView.typingAttributes
                attrs[key] = transform(attrs[key])
                textView.typingAttributes = attrs
                if let index = model.quotes.firstIndex(where: { $0.id == id }) {
                    var quote = model.quotes[index]
                    var appearance = quote.desktopStyle ?? .global
                    if let font = attrs[.font] as? NSFont {
                        appearance.fontName = font.fontName
                        appearance.size = Double(font.pointSize)
                    }
                    if let colour = attrs[.foregroundColor] as? NSColor {
                        appearance.rgba = DeskQuoteDesktopStyle.rgba(from: colour)
                    }
                    quote.desktopStyle = appearance
                    lastQuote = quote
                    if model.quotes[index] != quote { model.quotes[index] = quote }
                }
            } else {
                guard range.location <= storage.length, range.length <= storage.length - range.location,
                      textView.shouldChangeText(in: range, replacementString: nil) else { return }
                var updates: [(NSRange, Any)] = []
                storage.enumerateAttribute(key, in: range) { value, subrange, _ in
                    updates.append((subrange, transform(value)))
                }
                storage.beginEditing()
                for (subrange, value) in updates { storage.addAttribute(key, value: value, range: subrange) }
                storage.endEditing()
                textView.didChangeText()
                if selected.length == 0, storage.length > 0 {
                    let caret = min(selected.location, storage.length - 1)
                    textView.typingAttributes = storage.attributes(at: caret, effectiveRange: nil)
                }
                save()
            }
            syncControls()
        }

        private func refocus() { textView.window?.makeFirstResponder(textView) }
        @objc private func changeFamily(_ sender: NSButton) {
            guard let name = DeskQuoteFontBrowser.choose(model: model, current: currentFont.familyName ?? family.title) else { return }
            apply(.font) { NSFontManager.shared.convert($0 as? NSFont ?? Prefs.font, toFamily: name) }
            refocus()
        }
        @objc private func changeZoom(_ sender: NSPopUpButton) {
            let values: [Double] = [1, 1.5, 2, 3, 4]
            let i = sender.indexOfSelectedItem
            guard values.indices.contains(i) else { return }
            model.editorZoom = values[i]
            editorScroll?.magnification = CGFloat(values[i])
        }
        @objc private func changeStyle(_ sender: NSPopUpButton) {
            guard let name = sender.selectedItem?.representedObject as? String else { return }
            apply(.font) { value in
                let f = value as? NSFont ?? Prefs.font
                return NSFont(name: name, size: f.pointSize) ?? f
            }
            refocus()
        }
        @objc private func changeSize(_ sender: NSTextField) {
            let raw = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
            guard let n = Double(raw), n.isFinite else {
                sender.stringValue = String(format: "%.1f", Double(currentFont.pointSize)); return
            }
            let points = CGFloat((min(160, max(1, n)) * 10).rounded() / 10)
            apply(.font) { value in
                let f = value as? NSFont ?? Prefs.font
                return NSFont(name: f.fontName, size: points)
                    ?? NSFontManager.shared.convert(f, toSize: points)
            }
            sender.stringValue = String(format: "%.1f", Double(points))
            refocus()
        }
        @objc private func changeColour(_ sender: NSColorWell) {
            let chosen = sender.color
            apply(.foregroundColor) { _ in chosen }
        }
        private func setSelectionOpacity(_ value: Double) {
            guard value.isFinite else { return }
            let percent = (min(100, max(0, value)) * 10).rounded() / 10
            apply(.foregroundColor) { previous in
                (previous as? NSColor ?? Prefs.color).withAlphaComponent(CGFloat(percent / 100))
            }
            selectionOpacity.doubleValue = percent
            selectionOpacityField.stringValue = String(format: "%.1f", percent)
        }
        @objc private func changeSelectionOpacity(_ sender: NSSlider) {
            let snapped = sender.doubleValue.rounded()
            sender.doubleValue = snapped
            setSelectionOpacity(snapped)
        }
        @objc private func changeSelectionOpacityField(_ sender: NSTextField) {
            let raw = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: ",", with: ".")
            if let value = Double(raw), value.isFinite { setSelectionOpacity(value) }
            else { sender.stringValue = String(format: "%.1f", selectionOpacity.doubleValue) }
            refocus()
        }
        private func toggleTrait(_ trait: NSFontTraitMask) {
            let manager = NSFontManager.shared
            let remove = manager.traits(of: currentFont).contains(trait)
            apply(.font) { value in
                let f = value as? NSFont ?? Prefs.font
                return remove ? manager.convert(f, toNotHaveTrait: trait) : manager.convert(f, toHaveTrait: trait)
            }
            refocus()
        }
        @objc private func toggleBold(_ sender: NSButton) { toggleTrait(.boldFontMask) }
        @objc private func toggleItalic(_ sender: NSButton) { toggleTrait(.italicFontMask) }
        @objc private func toggleUnderline(_ sender: NSButton) {
            let on = (currentAttributes[.underlineStyle] as? Int ?? 0) != 0
            apply(.underlineStyle) { _ in on ? 0 : NSUnderlineStyle.single.rawValue }
            refocus()
        }
    }
}

// MARK: - Settings window

// MARK: - Resizable settings workspace

private enum DeskQuoteInspector: String, CaseIterable, Identifiable {
    case text = "Text", layout = "Layout", effects = "Effects"
    var id: Self { self }
}

private struct DeskQuoteSettingsView: View {
    @ObservedObject var model: SettingsModel
    @State private var inspector: DeskQuoteInspector = .text

    var body: some View {
        HSplitView {
            library
                .frame(minWidth: 150, idealWidth: 190, maxWidth: 300, maxHeight: .infinity)
            quoteEditor
                .frame(minWidth: 430, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 610, minHeight: 420)
    }

    private var library: some View {
        VStack(spacing: 0) {
            List(selection: $model.selectedID) {
                ForEach(model.quotes) { quote in row(quote).tag(quote.id) }
                    .onMove { model.quotes.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.sidebar)
            .onDeleteCommand { if let id = model.selectedID { model.removeQuote(id) } }
            Divider()
            HStack(spacing: 10) {
                Button(action: model.addQuote) { Image(systemName: "plus") }
                    .help("Add quote").accessibilityLabel(Text("Add quote"))
                Button { if let id = model.selectedID { model.removeQuote(id) } } label: {
                    Image(systemName: "minus")
                }
                .disabled(model.selectedID == nil).help("Delete selected quote")
                .accessibilityLabel(Text("Delete quote"))
                Spacer(minLength: 0)
                Button(action: model.undoQuoteChange) { Image(systemName: "arrow.uturn.backward") }
                    .disabled(!model.canUndoQuote).help("Undo quote or appearance change")
                    .accessibilityLabel(Text("Undo quote change"))
                Button(action: model.redoQuoteChange) { Image(systemName: "arrow.uturn.forward") }
                    .disabled(!model.canRedoQuote).help("Redo quote or appearance change")
                    .accessibilityLabel(Text("Redo quote change"))
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 10).padding(.vertical, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ quote: Quote) -> some View {
        let shown = quote.id == model.shownID && model.showMainQuote
        let firstLine = quote.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return HStack(spacing: 8) {
            Button {
                if quote.hidden == true { model.toggleHidden(quote.id) }
                model.shownID = quote.id
                model.showMainQuote = true
            } label: {
                Image(systemName: shown ? "circle.fill" : "circle")
                    .foregroundStyle(shown ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
            }
            .buttonStyle(.plain)
            .help(shown ? "Main quote" : "Make this the main quote")
            .accessibilityLabel(Text(shown ? "Main quote" : "Make main quote"))
            Button {
                model.pinned(quote.id).wrappedValue.toggle()
            } label: {
                Image(systemName: quote.pinned == true ? "pin.fill" : "pin")
                    .foregroundStyle(quote.pinned == true ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(quote.pinned == true ? "Unpin from desktop" : "Keep on desktop")
            .accessibilityLabel(Text(quote.pinned == true ? "Unpin quote" : "Pin quote"))
            if quote.hidden == true { Image(systemName: "eye.slash").foregroundStyle(.secondary).help("Hidden temporarily") }
            Text(firstLine.isEmpty ? "New quote" : firstLine)
                .lineLimit(1)
                .foregroundStyle(firstLine.isEmpty ? .secondary : .primary)
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Show on Desktop") {
                if quote.hidden == true { model.toggleHidden(quote.id) }
                model.shownID = quote.id; model.showMainQuote = true
            }
            Button(quote.pinned == true ? "Unpin from Desktop" : "Pin to Desktop") {
                model.pinned(quote.id).wrappedValue.toggle()
            }
            Button(quote.hidden == true ? "Unhide Quote" : "Hide Quote") { model.toggleHidden(quote.id) }
            Divider()
            Button("Duplicate Quote") { model.duplicateQuote(quote.id) }
            Button("Copy Appearance") { model.copyAppearance(quote.id) }
            Button("Paste Appearance…") {
                let alert = NSAlert()
                alert.messageText = "Replace this quote’s appearance?"
                alert.informativeText = "Position and display stay unchanged. For different text, the copied quote’s first character style is applied to all text; mixed formatting is copied exactly only when the text matches."
                alert.addButton(withTitle: "Paste Appearance"); alert.addButton(withTitle: "Cancel")
                if alert.runModal() == .alertFirstButtonReturn { model.pasteAppearance(quote.id) }
            }.disabled(!model.hasCopiedAppearance)
            Divider()
            Button("Delete", role: .destructive) { model.removeQuote(quote.id) }
        }
    }

    @ViewBuilder
    private var quoteEditor: some View {
        if let id = model.selectedID, let quote = model.quotes.first(where: { $0.id == id }) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Picker("Quote settings", selection: $inspector) {
                        ForEach(DeskQuoteInspector.allCases) { pane in Text(pane.rawValue).tag(pane) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    .frame(maxWidth: 250)
                    Spacer(minLength: 0)
                    Label(visibilityTitle(quote), systemImage: model.isVisible(quote) ? "eye" : "eye.slash")
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help("Select the main quote using the circle. Pin a quote to keep it visible while others rotate.")
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                Divider()
                switch inspector {
                case .text: DeskQuoteTextPane(model: model, id: id, quote: quote).id(id)
                case .layout: DeskQuoteLayoutPane(model: model, id: id, effectsOnly: false).id(id)
                case .effects: DeskQuoteLayoutPane(model: model, id: id, effectsOnly: true).id(id)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "quote.bubble").font(.system(size: 34, weight: .light)).foregroundStyle(.secondary)
                Text(model.quotes.isEmpty ? "Your quotes start here" : "Select a quote")
                    .font(.title3.weight(.semibold))
                Text(model.quotes.isEmpty ? "Add text to display on your desktop." : "Choose a quote from the library to edit it.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                if model.quotes.isEmpty {
                    Button("Add Quote", action: model.addQuote).buttonStyle(.borderedProminent)
                }
            }
            .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func visibilityTitle(_ quote: Quote) -> String {
        if model.hideAll { return "All quotes hidden" }
        if quote.hidden == true { return "Hidden" }
        if quote.text.isEmpty { return "Empty quote" }
        if model.isVisible(quote) { return quote.pinned == true ? "Pinned on desktop" : "On desktop" }
        return "Not on desktop"
    }
}

private struct DeskQuoteTextPane: View {
    @ObservedObject var model: SettingsModel
    let id: UUID
    let quote: Quote

    @State private var showingFontBrowser = false
    @State private var pendingFontFamily: String? = nil

    private var appearance: DeskQuoteDesktopStyle { quote.desktopStyle ?? .global }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if quote.richRuns != nil {
                HStack {
                    Text("Individual text styles").font(.subheadline.weight(.medium))
                    Spacer(minLength: 8)
                    Button("Use one style…") { removeFormatting() }
                }
                Text("Select text to style it separately. With no selection, changes apply to the whole quote.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                DeskQuoteRichEditor(model: model, id: id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                plainControls
                TextEditor(text: model.text(of: id))
                    .font(.system(size: 14))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                    .frame(minHeight: 100, maxHeight: .infinity)
                Button("Style individual words") {
                    guard let index = model.quotes.firstIndex(where: { $0.id == id }) else { return }
                    let q = model.quotes[index]
                    let plain = NSAttributedString(string: q.text,
                        attributes: DeskQuoteRichFormatting.editorBase(for: q))
                    model.quotes[index].richRuns = DeskQuoteRichFormatting.runs(from: plain)
                }
                .help("Give words or lines their own font, size, colour and emphasis.")
            }
        }
        .padding(16)
    }

    private var plainControls: some View {
        let family = appearance.font.familyName ?? "Helvetica Neue"
        let options: [FontStyle] = (NSFontManager.shared.availableMembers(ofFontFamily: family) ?? []).compactMap { member in
            guard member.count >= 2, let name = member[0] as? String,
                  let style = member[1] as? String else { return nil }
            return FontStyle(postScriptName: name, styleName: style)
        }
        return VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Family") {
                Button(family + "…") {
                    pendingFontFamily = nil
                    showingFontBrowser = true
                }.help("Search installed fonts and manage favourites")
            }
            Picker("Style", selection: model.desktopStyle(id, \.fontName)) {
                ForEach(options) { Text($0.styleName).tag($0.postScriptName) }
                if !options.contains(where: { $0.postScriptName == appearance.fontName }) {
                    Text(appearance.fontName).tag(appearance.fontName)
                }
            }
            LabeledContent("Size") {
                HStack(spacing: 8) {
                    DeskQuoteNativeSlider(value: model.desktopStyle(id, \.size), limits: 1...160, title: "Font size")
                        .frame(minWidth: 76, idealWidth: 144, maxWidth: 220)
                        .frame(height: 24)
                    DeskQuoteNumericField(value: model.desktopStyle(id, \.size), limits: 1...160, unit: "pt", title: "Font size")
                }
            }
            ColorPicker("Colour", selection: Binding(get: { Color(nsColor: appearance.color) }, set: { value in
                model.desktopStyle(id, \.rgba).wrappedValue = DeskQuoteDesktopStyle.rgba(from: NSColor(value))
            }), supportsOpacity: true)
        }
        // Present from SwiftUI without starting a nested AppKit modal event loop.
        .sheet(isPresented: $showingFontBrowser, onDismiss: applyPendingFontFamily) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Choose font").font(.headline)
                    .padding(.horizontal, 16).padding(.top, 16)
                DeskQuoteFontBrowser(model: model, current: family) { name in
                    pendingFontFamily = name
                    showingFontBrowser = false
                }
            }
        }
    }

    private func applyPendingFontFamily() {
        let selection = pendingFontFamily
        pendingFontFamily = nil
        guard let name = selection,
              let current = model.quotes.first(where: { $0.id == id }),
              current.richRuns == nil else { return }
        let font = (current.desktopStyle ?? .global).font
        guard name != font.familyName else { return }
        let members = NSFontManager.shared.availableMembers(ofFontFamily: name) ?? []
        let face = font.fontDescriptor.object(forKey: .face) as? String
        let match = members.first { $0.count > 1 && ($0[1] as? String) == face }
            ?? members.first { $0.count > 1 && ($0[1] as? String) == "Regular" }
            ?? members.first
        if let fontName = match?.first as? String {
            model.desktopStyle(id, \.fontName).wrappedValue = fontName
        }
    }

    private func removeFormatting() {
        let alert = NSAlert()
        alert.messageText = "Use one style for this quote?"
        alert.informativeText = "The text is kept. The entire quote will use its first character’s font and colour."
        alert.addButton(withTitle: "Use One Style")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn,
              let index = model.quotes.firstIndex(where: { $0.id == id }) else { return }
        var q = model.quotes[index]
        var style = q.desktopStyle ?? .global
        if let first = q.richRuns?.first(where: { $0.location == 0 }) {
            style.fontName = first.fontName
            style.size = first.size
            style.rgba = first.rgba
        }
        q.desktopStyle = style
        q.richRuns = nil
        model.quotes[index] = q
    }
}

// Native slider with no tick-mark strip. Round only user slider actions,
// never the model value received from a numeric field or a saved quote.
private final class DeskQuoteWholeStepSlider: NSSlider {
    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let direction: Double
        switch event.keyCode {
        case 123, 125: direction = -1 // Left, down
        case 124, 126: direction = 1  // Right, up
        default: super.keyDown(with: event); return
        }
        guard modifiers.isEmpty, isEnabled else { super.keyDown(with: event); return }
        let next = direction > 0 ? floor(doubleValue) + 1 : ceil(doubleValue) - 1
        doubleValue = min(maxValue, max(minValue, next))
        _ = sendAction(action, to: target)
    }
}

private struct DeskQuoteNativeSlider: NSViewRepresentable {
    @Binding var value: Double
    let limits: ClosedRange<Double>
    let title: String

    func makeCoordinator() -> Coordinator { Coordinator(value: $value) }

    func makeNSView(context: Context) -> DeskQuoteWholeStepSlider {
        let slider = DeskQuoteWholeStepSlider(value: value, minValue: limits.lowerBound,
            maxValue: limits.upperBound, target: context.coordinator,
            action: #selector(Coordinator.changed(_:)))
        slider.numberOfTickMarks = 0
        slider.allowsTickMarkValuesOnly = false
        slider.isContinuous = true
        slider.controlSize = .regular
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        slider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        slider.setAccessibilityLabel(title)
        slider.toolTip = "Adjust in whole units, or type a precise value in the field."
        return slider
    }

    func updateNSView(_ slider: DeskQuoteWholeStepSlider, context: Context) {
        context.coordinator.value = $value
        slider.isEnabled = context.environment.isEnabled
        slider.minValue = limits.lowerBound
        slider.maxValue = limits.upperBound
        // Keep typed fractional values intact, even when the slider redraws.
        if abs(slider.doubleValue - value) > 0.000001 { slider.doubleValue = value }
    }

    final class Coordinator: NSObject {
        var value: Binding<Double>
        init(value: Binding<Double>) { self.value = value }

        @objc func changed(_ slider: NSSlider) {
            let snapped = min(slider.maxValue, max(slider.minValue, slider.doubleValue.rounded()))
            slider.doubleValue = snapped
            if value.wrappedValue != snapped { value.wrappedValue = snapped }
        }
    }
}

private struct DeskQuoteNumericField: View {
    @Binding var value: Double
    let limits: ClosedRange<Double>
    let unit: String
    let title: String
    @State private var draft = ""
    @FocusState private var focused: Bool

    private func formatted(_ number: Double) -> String {
        String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), number)
    }

    private func commit() {
        let input = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        if let number = Double(input), number.isFinite {
            let bounded = min(limits.upperBound, max(limits.lowerBound, number))
            let rounded = (bounded * 10).rounded() / 10
            if value != rounded { value = rounded }
        }
        draft = formatted(value)
    }

    var body: some View {
        HStack(spacing: 4) {
            TextField("", text: $draft)
                .labelsHidden()
                .accessibilityLabel(Text(title))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 64)
                .fixedSize(horizontal: true, vertical: false)
                .focused($focused)
                .onSubmit {
                    commit()
                    focused = false
                }
                .onChange(of: focused) { _, active in
                    if !active { commit() }
                }
                .onChange(of: value) { _, newValue in
                    draft = formatted(newValue)
                }
                .onAppear { draft = formatted(value) }
                .help("Type a value and press Return")
            Text(unit)
                .foregroundStyle(.secondary)
                .frame(width: 16, alignment: .leading)
        }
    }
}

private struct DeskQuoteLayoutPane: View {
    @ObservedObject var model: SettingsModel
    let id: UUID
    let effectsOnly: Bool
    @State private var screens = NSScreen.screens

    var body: some View {
        Form {
            if let quote = model.quotes.first(where: { $0.id == id }) {
                let appearance = quote.desktopStyle ?? .global
                if !effectsOnly {
                    Section("Position") {
                        if screens.count > 1 || quote.displayID != nil {
                            Picker("Display", selection: model.display(of: id)) {
                                Text("Primary display").tag("")
                                ForEach(screens, id: \.deskQuoteID) { screen in
                                    Text(screen.localizedName + " — \(Int(screen.frame.width)) × \(Int(screen.frame.height))")
                                        .tag(screen.deskQuoteID)
                                }
                                if let saved = quote.displayID, !screens.contains(where: { $0.deskQuoteID == saved }) {
                                    Text("Disconnected display (using primary)").tag(saved)
                                }
                            }
                        }
                        Button(model.positioningID == id ? "Cancel positioning" : "Move on Desktop") {
                            model.togglePositioning(id)
                        }
                        .disabled(model.positioningID != id && !model.isVisible(quote))
                        .help("Drag the highlighted quote on your desktop and release to save its position.")
                        if model.positioningID == id {
                            Text("Drag the highlighted quote, then release. Or cancel here.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Picker("Position", selection: model.desktopStyle(id, \.customPosition)) {
                            Text("Custom").tag(true)
                            Text("Preset").tag(false)
                        }
                        .pickerStyle(.segmented)
                        if appearance.customPosition {
                            number("Horizontal", model.desktopStyle(id, \.positionX), 0...100, "%")
                            number("Vertical", model.desktopStyle(id, \.positionY), 0...100, "%")
                            Button("Centre quote") {
                                model.desktopStyle(id, \.positionX).wrappedValue = 50
                                model.desktopStyle(id, \.positionY).wrappedValue = 50
                            }
                        } else {
                            LabeledContent("Preset") {
                                PositionGrid(selection: Binding(get: { appearance.position }, set: { pos in
                                    model.desktopStyle(id, \.positionName).wrappedValue = pos.rawValue
                                }))
                            }
                        }
                        Picker("Alignment", selection: model.desktopStyle(id, \.alignmentName)) {
                            Text("Auto").tag(TextAlign.auto.rawValue)
                            Image(systemName: "text.alignleft").accessibilityLabel(Text("Left")).tag(TextAlign.left.rawValue)
                            Image(systemName: "text.aligncenter").accessibilityLabel(Text("Centre")).tag(TextAlign.center.rawValue)
                            Image(systemName: "text.alignright").accessibilityLabel(Text("Right")).tag(TextAlign.right.rawValue)
                        }
                        .pickerStyle(.segmented)
                    }
                    Section("Text spacing") {
                        number("Text width", model.desktopStyle(id, \.maximumWidth), 1...100, "%")
                            .help("100% is the quote's natural width, capped by the display. Lower values wrap even short text. The minimum accommodates one complete character.")
                        number("Line height", model.desktopStyle(id, \.lineHeightPercent), 50...250, "%")
                        number("Letter spacing", model.desktopStyle(id, \.letterSpacing), -10...30, "pt")
                        Button("Reset spacing") {
                            model.desktopStyle(id, \.lineHeightPercent).wrappedValue = 100
                            model.desktopStyle(id, \.letterSpacing).wrappedValue = 0
                        }
                    }
                } else {
                    Section("Text") {
                        number("Quote opacity", model.quoteOpacity(of: id), 0...100, "%")
                            .help("Fade the entire quote, including its shadow, without changing individual text colours.")
                        Toggle("Automatic contrast", isOn: model.adaptiveColour(id))
                            .help("Choose black or white for supported static wallpapers. The shadow uses the opposite colour. Turning this off restores your chosen colours.")
                        if quote.adaptiveColour == true {
                            Text("Text and shadow adapt to supported static wallpapers.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Section("Shadow") {
                        Toggle("Text shadow", isOn: model.desktopStyle(id, \.shadow))
                        if appearance.shadow {
                            number("Opacity", model.desktopStyle(id, \.shadowStrength), 0...100, "%")
                            number("Blur", model.desktopStyle(id, \.shadowBlur), 0...30, "pt")
                            if quote.adaptiveColour != true {
                                ColorPicker("Colour", selection: Binding(get: { Color(nsColor: appearance.shadowColour) }, set: { value in
                                    model.desktopStyle(id, \.shadowRGBA).wrappedValue = DeskQuoteDesktopStyle.rgba(from: NSColor(value).withAlphaComponent(1))
                                }), supportsOpacity: false)
                            }
                            number("Horizontal offset", model.desktopStyle(id, \.shadowHorizontal), -20...20, "pt")
                                .help("Positive values shift the shadow right.")
                            number("Vertical offset", model.desktopStyle(id, \.shadowDistance), -20...20, "pt")
                                .help("Zero centres the shadow behind the text; positive values shift it down.")
                            Button("Reset shadow") {
                                model.desktopStyle(id, \.shadowStrength).wrappedValue = 45
                                model.desktopStyle(id, \.shadowBlur).wrappedValue = 8
                                model.desktopStyle(id, \.shadowDistance).wrappedValue = 1
                                model.desktopStyle(id, \.shadowHorizontal).wrappedValue = 0
                                model.desktopStyle(id, \.shadowRGBA).wrappedValue = nil
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { screens = NSScreen.screens }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            screens = NSScreen.screens
        }
    }

    private func number(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ unit: String) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                DeskQuoteNativeSlider(value: value, limits: range, title: title)
                    .frame(minWidth: 76, idealWidth: 144, maxWidth: 220)
                    .frame(height: 24)
                DeskQuoteNumericField(value: value, limits: range, unit: unit, title: title)
            }
        }
    }
}

// MARK: - General settings (including Sparkle updates)
private struct DeskQuoteGeneralTab: View {
    @ObservedObject var model: SettingsModel
    let updater: SPUUpdater
    @State private var canCheck: Bool
    @State private var automatic: Bool

    init(model: SettingsModel, updater: SPUUpdater) {
        self.model = model
        self.updater = updater
        _canCheck = State(initialValue: updater.canCheckForUpdates)
        _automatic = State(initialValue: updater.automaticallyChecksForUpdates)
    }

    private var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "—"
        let build = info["CFBundleVersion"] as? String ?? "—"
        return "v\(version) (\(build))"
    }

    var body: some View {
        Form {
            Section("Application") {
                Toggle("Launch at login", isOn: Binding(
                    get: { model.openAtLogin }, set: { model.setOpenAtLogin($0) }
                ))
                Toggle("Hide menu bar icon", isOn: $model.hideMenuBarIcon)
                if model.hideMenuBarIcon {
                    Text("To open Settings again, open Desk Quote from Applications or Spotlight while it is running.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Section("Updates") {
                HStack {
                    Button("Check for Updates…", action: updater.checkForUpdates)
                        .disabled(!canCheck)
                    Spacer()
                    Text(version)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Check for updates automatically", isOn: Binding(
                    get: { automatic },
                    set: { value in
                        automatic = value
                        updater.automaticallyChecksForUpdates = value
                    }
                ))
            }
            Section("Desktop") {
                Toggle("Hide all quotes", isOn: $model.hideAll)
                Toggle("Show main quote", isOn: $model.showMainQuote)
                    .help("Pinned quotes remain visible independently. Use the circle in the Quotes list to select the main quote.")
                Text("Use the pin beside a quote to keep it visible while other quotes rotate.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Rotation") {
                Picker("Change quote", selection: $model.rotation) {
                    ForEach(RotationInterval.allCases) { Text($0.title).tag($0) }
                }
                .disabled(!model.showMainQuote)
                Picker("Order", selection: $model.rotationOrder) {
                    Text("In order").tag(RotationOrder.sequential)
                    Text("Random").tag(RotationOrder.random)
                }
                .disabled(!model.showMainQuote || model.rotation == .never)
                Button("Next quote", action: model.showNextQuote)
                    .disabled(!model.showMainQuote || !model.quotes.contains { $0.pinned != true && $0.hidden != true && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.id != model.shownID })
            }
            Section("Backup") {
                HStack(spacing: 10) {
                    Button(action: model.importSettings) { Label("Import…", systemImage: "square.and.arrow.down") }
                        .help("Import quotes and settings")
                    Button(action: model.exportSettings) { Label("Export…", systemImage: "square.and.arrow.up") }
                        .help("Export quotes and settings")
                    Spacer(minLength: 0)
                }
                Button("Open recovery folder", action: model.revealRecovery)
                if model.recoveryFailed {
                    Text("Automatic recovery could not be saved. Export a backup manually.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                HStack {
                    Button("About Desk Quote") { NSApp.orderFrontStandardAboutPanel(nil) }
                    Spacer()
                    Button("Quit Desk Quote") { NSApp.terminate(nil) }
                        .help("Save recovery data and stop Desk Quote completely.")
                }
                Text("Closing Settings keeps your desktop quotes running.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onReceive(updater.publisher(for: \.canCheckForUpdates)) { canCheck = $0 }
        .onReceive(updater.publisher(for: \.automaticallyChecksForUpdates)) { automatic = $0 }
        .frame(maxWidth: 570, maxHeight: .infinity)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A small screen with a 3×3 grid of spots to place the text.
struct PositionGrid: View {
    @Binding var selection: Position

    var body: some View {
        Grid(horizontalSpacing: 4, verticalSpacing: 4) {
            ForEach(Vertical.allCases, id: \.self) { vertical in
                GridRow {
                    ForEach(Horizontal.allCases, id: \.self) { horizontal in
                        cell(Position(vertical, horizontal))
                    }
                }
            }
        }
        .padding(5)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.12)))
    }

    private func cell(_ position: Position) -> some View {
        let selected = position == selection
        return Button {
            selection = position
        } label: {
            RoundedRectangle(cornerRadius: 4)
                .fill(selected ? Color.accentColor : Color.secondary.opacity(0.18))
                .frame(width: 40, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(position.title)
    }
}

// MARK: - App and menu bar item

// MARK: - Menu bar identity

// MARK: - Menu bar identity

// MARK: - Menu bar identity

private enum DeskQuoteMenuMark {
    static func image() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 16), flipped: true) { _ in
            NSColor.black.setFill()
            // Compact body-first geometry: 5.2-point body, 4.2-point stem.
            // The stem is 55% of the body width; the second mark reflects vertically.
            let points: [NSPoint] = [
                NSPoint(x: 4.09, y: 3.3), NSPoint(x: 7.5, y: 3.3),
                NSPoint(x: 8.7, y: 7.5), NSPoint(x: 7.2, y: 12.7),
                NSPoint(x: 1.0, y: 12.7), NSPoint(x: 2.5, y: 7.5),
                NSPoint(x: 5.29, y: 7.5)
            ]
            for mark in [points, points.map({ NSPoint(x: $0.x + 8.3, y: 16.0 - $0.y) })] {
                let path = NSBezierPath()
                path.move(to: mark[0])
                for point in mark.dropFirst() { path.line(to: point) }
                path.close()
                path.fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Desk Quote"
        return image
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var overlay: DesktopOverlays!
    private var model: SettingsModel!
    private var settingsWindow: NSWindow?
    private var settingsTabs: NSTabViewController?
    private var statusItem: NSStatusItem!
    private var dragPanel: NSPanel?
    private var cancelPositionItem: NSMenuItem?
    private var visibilityItem: NSMenuItem?
    private var screenLockObservers: [NSObjectProtocol] = []
    private var isReleasePreview: Bool {
        Bundle.main.bundleIdentifier?.hasSuffix(".preview") == true
    }
    private lazy var updaterController = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)

    func applicationDidFinishLaunching(_ notification: Notification) {
        model = SettingsModel()
        overlay = DesktopOverlays()
        // These system notification names are undocumented; they control only
        // visual presentation and are not used as a security boundary.
        let lockCenter = DistributedNotificationCenter.default()
        screenLockObservers = [
            lockCenter.addObserver(forName: Notification.Name("com.apple.screenIsLocked"),
                object: nil, queue: .main) { [weak self] _ in
                guard let self = self else { return }
                self.overlay.suspendForScreenLock()
                self.cancelPositioning()
            },
            lockCenter.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"),
                object: nil, queue: .main) { [weak self] _ in
                self?.overlay.resumeAfterScreenUnlock()
            }
        ]
        model.onChange = { [weak self] in
            guard let self = self else { return }
            if let id = self.model.positioningID, !self.model.quotes.contains(where: {
                $0.id == id && self.model.isVisible($0)
            }) { self.cancelPositioning() }
            self.visibilityItem?.title = self.model.hideAll ? "Show All Quotes" : "Hide All Quotes"
            self.overlay.refresh()
        }
        model.onPositionRequest = { [weak self] id in
            if let id = id { self?.startPositioning(id) } else { self?.cancelPositioning() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in self?.cancelPositioning() }
        installEditMenu()

        // Rotation: check twice a minute, after waking from sleep, and now.
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.model.rotateIfDue()
            self.model.saveRecoveryIfNeeded()
            if self.model.quotes.contains(where: { $0.adaptiveColour == true && self.model.isVisible($0) }) {
                self.overlay.refresh(forceAdaptive: true)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.model.rotateIfDue()
            self?.overlay.refresh(forceAdaptive: true)
        }
        model.rotateIfDue()
        model.saveRecoveryIfNeeded()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.isVisible = !model.hideMenuBarIcon
        if let button = statusItem.button {
            button.image = DeskQuoteMenuMark.image()
            button.imagePosition = .imageOnly
            button.toolTip = "Desk Quote — Settings and desktop quotes"
            button.setAccessibilityLabel("Desk Quote")
        }
        let menu = NSMenu(title: "Desk Quote")
        func item(_ title: String, _ action: Selector, key: String = "", symbol: String? = nil) -> NSMenuItem {
            let result = NSMenuItem(title: title, action: action, keyEquivalent: key)
            result.target = self
            if let symbol = symbol { result.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            return result
        }
        menu.addItem(item(isReleasePreview ? "Settings (Preview)…" : "Settings…", #selector(showSettings), key: ",", symbol: "gearshape"))
        menu.addItem(item("New Quote", #selector(newQuote), key: "n", symbol: "plus"))
        menu.addItem(item("Next Quote", #selector(showNextQuote), symbol: "arrow.right"))
        let visibility = item(model.hideAll ? "Show All Quotes" : "Hide All Quotes", #selector(toggleAllQuotes))
        visibilityItem = visibility
        menu.addItem(visibility)
        let cancel = item("Cancel Positioning", #selector(cancelPositioning))
        cancel.isHidden = true
        cancelPositionItem = cancel
        menu.addItem(cancel)
        menu.addItem(.separator())
        menu.addItem(item("Import Backup…", #selector(importBackup), symbol: "square.and.arrow.down"))
        menu.addItem(item("Export Backup…", #selector(exportBackup), symbol: "square.and.arrow.up"))
        menu.addItem(.separator())
        menu.addItem(item("About Desk Quote", #selector(showAbout)))
        let quit = NSMenuItem(title: "Quit Desk Quote", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        statusItem.menu = menu
        model.onMenuBarVisibilityChange = { [weak self] hidden in
            self?.statusItem?.isVisible = !hidden
        }
        updaterController.startUpdater()
        if isReleasePreview && CommandLine.arguments.contains("--deskquote-preview-settings") {
            DispatchQueue.main.async { [weak self] in
                self?.showSettings()
                self?.settingsTabs?.selectedTabViewItemIndex = 1
            }
        }
        if let notice = model.recoveryNotice {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Desk Quote recovery"
            alert.informativeText = notice
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    @objc private func cancelPositioning() {
        guard dragPanel != nil || model.positioningID != nil else { return }
        dragPanel?.orderOut(nil)
        dragPanel = nil
        overlay.draggingID = nil
        model.positioningID = nil
        cancelPositionItem?.isHidden = true
        overlay.refresh()
    }

    private func startPositioning(_ id: UUID) {
        cancelPositioning()
        guard let (rect, text) = overlay.dragSnapshot(id) else { NSSound.beep(); return }
        let margin: CGFloat = 10
        let panelRect = rect.insetBy(dx: -margin, dy: -margin)
        let panel = NSPanel(contentRect: panelRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let handle = DeskQuoteDragHandle(frame: NSRect(origin: .zero, size: panelRect.size), text: text, margin: margin)
        handle.onDrop = { [weak self] rect in
            guard let self = self else { return }
            let mouse = NSEvent.mouseLocation
            let centre = NSPoint(x: rect.midX, y: rect.midY)
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(centre) })
                    ?? NSScreen.screens.first(where: { $0.frame.contains(mouse) })
                    ?? NSScreen.screens.first else { self.cancelPositioning(); return }
            let area = screen.visibleFrame
            let freeX = max(0, area.width - rect.width)
            let freeY = max(0, area.height - rect.height)
            let x = freeX > 0 ? Double((rect.minX - area.minX) / freeX * 100) : 50
            let y = freeY > 0 ? Double((area.maxY - rect.maxY) / freeY * 100) : 50
            let oldDisplay = self.model.quotes.first(where: { $0.id == id })?.displayID
            let oldScreen = NSScreen.screens.first(where: { $0.deskQuoteID == oldDisplay }) ?? NSScreen.screens.first
            let displayID = oldScreen?.deskQuoteID == screen.deskQuoteID ? oldDisplay : screen.deskQuoteID
            self.cancelPositioning()
            self.model.finishPosition(id, x: x, y: y, displayID: displayID)
        }
        panel.contentView = handle
        dragPanel = panel
        overlay.draggingID = id
        model.positioningID = id
        cancelPositionItem?.isHidden = false
        overlay.refresh()
        panel.setFrame(panelRect, display: true)
        panel.orderFrontRegardless()
    }

    @objc private func toggleAllQuotes() { model.hideAll.toggle() }
    func applicationWillTerminate(_ notification: Notification) {
        let center = DistributedNotificationCenter.default()
        for observer in screenLockObservers { center.removeObserver(observer) }
        screenLockObservers.removeAll()
        model?.saveRecoveryIfNeeded()
    }

    @objc private func showNextQuote() {
        model.showNextQuote()
    }
    @objc private func newQuote() {
        model.addQuote()
        showSettings()
        settingsTabs?.selectedTabViewItemIndex = 0
    }
    @objc private func importBackup() {
        NSApp.activate(ignoringOtherApps: true)
        model.importSettings()
    }
    @objc private func exportBackup() {
        NSApp.activate(ignoringOtherApps: true)
        model.exportSettings()
    }
    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    // Opening the app again while it runs (Finder, Spotlight, `open`) shows the settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    @objc private func showSettings() {
        if settingsWindow == nil {
            let tabs = NSTabViewController()
            tabs.tabStyle = .toolbar
            for (title, symbol, view) in [
                ("Quotes", "quote.bubble", AnyView(DeskQuoteSettingsView(model: model))),
                (isReleasePreview ? "General (Preview)" : "General", "gearshape", AnyView(DeskQuoteGeneralTab(model: model, updater: updaterController.updater)))
            ] {
                let page = NSHostingController(rootView: view)
                page.sizingOptions = []
                page.title = title
                let item = NSTabViewItem(viewController: page)
                item.label = title
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
                tabs.addTabViewItem(item)
            }
            tabs.selectedTabViewItemIndex = 0
            let window = NSWindow(contentViewController: tabs)
            window.styleMask = [.titled, .closable, .resizable]
            // Use native full-screen and window tiling, even as a menu-bar app.
            window.collectionBehavior.remove([.fullScreenAuxiliary, .fullScreenNone, .fullScreenDisallowsTiling])
            window.collectionBehavior.insert([.fullScreenPrimary, .fullScreenAllowsTiling])
            window.toolbarStyle = .preference
            window.title = "Desk Quote"
            window.contentMinSize = NSSize(width: 630, height: 450)
            window.setContentSize(NSSize(width: 740, height: 570))
            settingsTabs = tabs
            window.isReleasedWhenClosed = false
            window.tabbingMode = .disallowed
            window.center()
            // Native AppKit frame persistence, independent of quote preferences.
            _ = window.setFrameUsingName("DeskQuote.SettingsWindow.v2")
            window.setFrameAutosaveName("DeskQuote.SettingsWindow.v2")
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        if settingsWindow?.isMiniaturized == true { settingsWindow?.deminiaturize(nil) }
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    // Menu-bar-only apps have no Edit menu, so ⌘C/⌘V/⌘Z would not work in text fields without this.
    private func installEditMenu() {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let editItem = NSMenuItem()
        editItem.submenu = edit
        let main = NSMenu()
        let applicationMenu = NSMenu(title: "Desk Quote")
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        applicationMenu.addItem(settings)
        applicationMenu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Desk Quote",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        applicationMenu.addItem(quit)
        let applicationItem = NSMenuItem()
        applicationItem.submenu = applicationMenu
        main.addItem(applicationItem)
        main.addItem(editItem)
        NSApp.mainMenu = main
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
