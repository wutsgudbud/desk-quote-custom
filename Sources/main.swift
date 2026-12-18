import AppKit
import ServiceManagement
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import QuartzCore
import CoreImage
import Sparkle

// MARK: - Stored preferences

enum DeskQuoteAdaptiveScope: String, CaseIterable {
    case both, text, effect
    var title: String {
        switch self {
        case .both: return "Text & shadow/glow"
        case .text: return "Text only"
        case .effect: return "Shadow/glow only"
        }
    }
}

enum DeskQuoteEffectColourMode: String, CaseIterable {
    case textColours = "Text colours", custom = "Custom", adaptive = "Adaptive"
}

struct Quote: Codable, Identifiable, Hashable {
    var id = UUID()
    var text: String
    var richRuns: [DeskQuoteRichRun]? = nil
    // Literal display-only content. Never part of stored text or rich-run ranges.
    var prefix: String? = nil
    var suffix: String? = nil
    // nil inherits global opacity; older saved quotes decode without migration.
    var opacityPercent: Double? = nil
    // Optional fields preserve all existing quote records.
    var pinned: Bool? = nil
    var desktopStyle: DeskQuoteDesktopStyle? = nil
    var displayID: String? = nil
    var adaptiveColour: Bool? = nil
    // The legacy switch remains authoritative. Missing scope means both.
    var adaptiveScopeName: String? = nil
    var hidden: Bool? = nil

    var adaptiveScope: DeskQuoteAdaptiveScope {
        get { DeskQuoteAdaptiveScope(rawValue: adaptiveScopeName ?? "both") ?? .both }
        set { adaptiveScopeName = newValue == .both ? nil : newValue.rawValue }
    }
    var adaptsTextColour: Bool { adaptiveColour == true && adaptiveScope != .effect }
    var adaptsEffectColour: Bool { adaptiveColour == true && adaptiveScope != .text }
    mutating func setAdaptiveColours(text: Bool, effect: Bool) {
        adaptiveColour = text || effect
        if text || effect { adaptiveScope = text && effect ? .both : (text ? .text : .effect) }
    }
    var adaptsBackgroundColour: Bool {
        let style = desktopStyle ?? .global
        return adaptsTextColour && style.showsBackground && style.backgroundColourMode != .custom
    }
}

enum DeskQuoteRotationUnit: String, CaseIterable, Codable {
    case seconds, minutes, hours, days
    var title: String { rawValue }
    var seconds: Int {
        switch self {
        case .seconds: return 1
        case .minutes: return 60
        case .hours: return 3_600
        case .days: return 86_400
        }
    }
    var maxAmount: Int { 365 * 86_400 / seconds }
}

struct DeskQuoteRotationDuration: Codable, Equatable {
    var amount: Int = 15
    var unit: DeskQuoteRotationUnit = .minutes

    var isValid: Bool { (1...unit.maxAmount).contains(amount) }
    var seconds: TimeInterval {
        TimeInterval(min(unit.maxAmount, max(1, amount))) * TimeInterval(unit.seconds)
    }
}

enum RotationInterval: String, CaseIterable, Identifiable {
    case never, quarterHour, hour, day, custom
    var id: String { rawValue }

    var title: String {
        switch self {
        case .never: return "Manually"
        case .quarterHour: return "Every 15 minutes"
        case .hour: return "Every hour"
        case .day: return "Each new day"
        case .custom: return "Custom interval"
        }
    }

    // A calendar day is deliberately different from a 24-hour interval.
    // Return the delay to the next change rather than polling for it.
    func delay(since last: Date, custom: DeskQuoteRotationDuration, now: Date = Date()) -> TimeInterval? {
        let elapsed = now.timeIntervalSince(last)
        switch self {
        case .never: return nil
        case .quarterHour: return max(0, 15 * 60 - elapsed)
        case .hour: return max(0, 60 * 60 - elapsed)
        case .custom: return max(0, custom.seconds - elapsed)
        case .day:
            let calendar = Calendar.current
            guard calendar.isDate(last, inSameDayAs: now) else { return 0 }
            return max(0, calendar.dateInterval(of: .day, for: now)?.end.timeIntervalSince(now) ?? 86_400)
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

enum DeskQuoteVerticalAnchor: String, CaseIterable {
    case auto, top, centre, bottom

    var title: String { self == .auto ? "Proportional" : rawValue.capitalized }
    var fraction: CGFloat? {
        switch self {
        case .auto: return nil
        case .top: return 0
        case .centre: return 0.5
        case .bottom: return 1
        }
    }

    // Distances are measured down from the usable screen's top edge; padding
    // and effects never participate. Auto uses the historical free-space model.
    func topOffset(percent: Double, labelHeight: CGFloat, screenHeight: CGFloat) -> CGFloat {
        let free = max(0, screenHeight - labelHeight)
        let p = CGFloat(min(100, max(0, percent))) / 100
        guard let fraction = fraction else { return free * p }
        return min(free, max(0, screenHeight * p - labelHeight * fraction))
    }

    func percent(topOffset: CGFloat, labelHeight: CGFloat, screenHeight: CGFloat) -> Double {
        let distance: CGFloat
        let extent: CGFloat
        if let fraction = fraction {
            distance = topOffset + labelHeight * fraction
            extent = screenHeight
        } else {
            distance = topOffset
            extent = max(0, screenHeight - labelHeight)
        }
        guard extent > 0 else { return 50 }
        return Double(min(1, max(0, distance / extent))) * 100
    }
}

// A snapshot of actual text layout, independent of shadow and background insets.
struct DeskQuoteAnchorGeometry {
    let topOffset: CGFloat
    let labelHeight: CGFloat
    let screenHeight: CGFloat

    func percent(for anchor: DeskQuoteVerticalAnchor) -> Double {
        anchor.percent(topOffset: topOffset, labelHeight: labelHeight, screenHeight: screenHeight)
    }
}

enum TextAlign: String, CaseIterable, Identifiable {
    case auto, left, center, right, justified
    var id: String { rawValue }

    /// Auto follows the position: text on the left edge aligns left, and so on.
    func resolved(for position: Position) -> NSTextAlignment {
        switch self {
        case .left: return .left
        case .center: return .center
        case .right: return .right
        case .justified: return .justified
        case .auto:
            switch position.horizontal {
            case .left: return .left
            case .center: return .center
            case .right: return .right
            }
        }
    }
}

// Locale-independent display casing. Map original UTF-16 grapheme ranges to
// rendered ranges so expansions (e.g. ß -> SS) never shift later rich styles.
enum DeskQuoteTextCase: String, CaseIterable, Identifiable {
    case original, uppercase, lowercase, titleCase
    var id: String { rawValue }
    var title: String {
        switch self {
        case .original: return "Original"
        case .uppercase: return "Uppercase"
        case .lowercase: return "Lowercase"
        case .titleCase: return "Title Case"
        }
    }

    struct Piece {
        let source: NSRange
        let rendered: NSRange
    }

    func mapping(_ input: String) -> (text: String, pieces: [Piece]) {
        var output = ""
        var pieces: [Piece] = []
        var sourceOffset = 0, renderedOffset = 0
        var inWord = false
        for character in input {
            let original = String(character)
            let replacement: String
            switch self {
            case .original: replacement = original
            case .uppercase: replacement = original.uppercased()
            case .lowercase: replacement = original.lowercased()
            case .titleCase:
                // Simple word capitalization, not editorial title-casing rules.
                if character.isLetter || character.isNumber {
                    replacement = inWord ? original.lowercased() : original.capitalized
                    inWord = true
                } else {
                    replacement = original
                    if character != "'" && character != "’" { inWord = false }
                }
            }
            let sourceLength = original.utf16.count, renderedLength = replacement.utf16.count
            pieces.append(Piece(source: NSRange(location: sourceOffset, length: sourceLength),
                                rendered: NSRange(location: renderedOffset, length: renderedLength)))
            output.append(replacement)
            sourceOffset += sourceLength; renderedOffset += renderedLength
        }
        // Use whole-string casing when its UTF-16 mapping is compatible. This
        // preserves context-sensitive forms (e.g. Greek final sigma).
        let whole: String
        switch self {
        case .uppercase: whole = input.uppercased()
        case .lowercase: whole = input.lowercased()
        default: whole = output
        }
        if whole.utf16.count == renderedOffset { output = whole }
        return (output, pieces)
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
            // A clean installation starts fully opaque. Retain the legacy
            // fallback for migrated or unreadable older preferences.
            if defaults.object(forKey: "quotes") == nil,
               defaults.object(forKey: "text") == nil,
               defaults.object(forKey: "color") == nil {
                var style = DeskQuoteDesktopStyle.global
                style.rgba = DeskQuoteDesktopStyle.rgba(from: style.color.withAlphaComponent(1))
                return [Quote(text: "Write your quote here.", desktopStyle: style)]
            }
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
    // Separate from the legacy global appearance. Changing this preference
    // never changes existing quotes, including legacy quotes without a style.
    static var defaultQuoteFontName: String {
        get {
            let name = defaults.string(forKey: "defaultQuoteFontName") ?? "ArialMT"
            return name.isEmpty || name.count > 512 ? "ArialMT" : name
        }
        set { defaults.set(newValue, forKey: "defaultQuoteFontName") }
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

    static var rotationDuration: DeskQuoteRotationDuration {
        get {
            guard let data = defaults.data(forKey: "rotationDuration"),
                  let value = try? JSONDecoder().decode(DeskQuoteRotationDuration.self, from: data),
                  value.isValid else { return DeskQuoteRotationDuration() }
            return value
        }
        set {
            if newValue.isValid, let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: "rotationDuration")
            }
        }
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

    static var verticalAnchor: DeskQuoteVerticalAnchor {
        get { DeskQuoteVerticalAnchor(rawValue: defaults.string(forKey: "verticalAnchor") ?? "") ?? .auto }
        set {
            if newValue == .auto { defaults.removeObject(forKey: "verticalAnchor") }
            else { defaults.set(newValue.rawValue, forKey: "verticalAnchor") }
        }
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

    static var wordSpacing: Double {
        get { typographyNumber("wordSpacing", fallback: 0, limits: 0...30) }
        set { defaults.set(newValue, forKey: "wordSpacing") }
    }

    static var paragraphSpacing: Double {
        get { typographyNumber("paragraphSpacing", fallback: 0, limits: 0...60) }
        set { defaults.set(newValue, forKey: "paragraphSpacing") }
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

// One stored level represents normal, subscript or superscript.
// Rendering uses explicit size and baseline offsets, never a reduced saved size.
enum DeskQuoteScript: Int, CaseIterable, Hashable {
    case normal = 0, subscripted = -1, superscripted = 1

    static func resolved(_ value: Int?) -> Self { Self(rawValue: value ?? 0) ?? .normal }
    var storedValue: Int? { self == .normal ? nil : rawValue }
    var title: String {
        switch self {
        case .normal: return "Normal"
        case .subscripted: return "Subscript"
        case .superscripted: return "Superscript"
        }
    }
    static func valid(_ value: Int?) -> Bool { Self(rawValue: value ?? 0) != nil }
}

enum DeskQuoteOutlineMode: String, CaseIterable {
    case off, outline, hollow
    var title: String {
        switch self {
        case .off: return "Off"
        case .outline: return "Outline"
        case .hollow: return "Hollow"
        }
    }
    // Apple's stroke width is a percentage of the rendered font size.
    func strokeWidth(_ width: Double) -> Double {
        switch self {
        case .off: return 0
        case .outline: return -width
        case .hollow: return width
        }
    }
}

// A glow is a centred shadow, not a second rendering system.
enum DeskQuoteShadowMode: String, CaseIterable {
    case off, shadow, glow
    var title: String { rawValue.capitalized }
}

enum DeskQuoteBackgroundColourMode: String, CaseIterable {
    case custom, matchWallpaper, contrastWallpaper
    var title: String {
        switch self {
        case .custom: return "Custom"
        case .matchWallpaper: return "Match wallpaper"
        case .contrastWallpaper: return "Contrast wallpaper"
        }
    }
}

struct DeskQuoteDesktopStyle: Codable, Hashable {
    // Uniform padding is intended for ordinary quote backgrounds. Individual
    // sides allow twice the extension without widening the ordinary slider.
    static let uniformBackgroundPaddingLimit: ClosedRange<Double> = 0...40
    static let individualBackgroundPaddingLimit: ClosedRange<Double> = 0...80
    // Build 34 previews permitted 200 pt. Accept those backups without
    // rewriting their stored values; the new getters clamp the display.
    static let storedBackgroundPaddingLimit: ClosedRange<Double> = 0...200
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
    // Missing on older records means the original custom positioning behaviour.
    var verticalAnchorName: String? = nil
    var verticalAnchor: DeskQuoteVerticalAnchor {
        get { DeskQuoteVerticalAnchor(rawValue: verticalAnchorName ?? "") ?? .auto }
        set { verticalAnchorName = newValue == .auto ? nil : newValue.rawValue }
    }
    // Optional fields keep existing quote data and backup version 1 readable.
    var wordSpacingPoints: Double? = nil
    var paragraphSpacingPoints: Double? = nil
    // nil means original case for all older appearances.
    var displayCaseName: String? = nil
    // Optional stored values keep older preferences and exported backups compatible.
    var shadowOpacityPercent: Double? = nil
    var shadowBlurPoints: Double? = nil
    var shadowOffsetPoints: Double? = nil
    var shadowHorizontalPoints: Double? = nil
    var shadowRGBA: [Double]? = nil
    // Legacy shadow remains the master enable flag. Missing fields are ordinary
    // shadows; the two modes preserve their own settings when switched off.
    var shadowGlowEnabled: Bool? = nil
    var glowOpacityPercent: Double? = nil
    var glowBlurPoints: Double? = nil
    var glowRGBA: [Double]? = nil
    // Missing fields preserve custom shadow/glow colours on older quotes.
    var shadowInheritsTextColour: Bool? = nil
    var glowInheritsTextColour: Bool? = nil
    // Desktop-only outline effects. Missing fields retain the original fill.
    var outlineModeName: String? = nil
    var outlineWidthPercent: Double? = nil
    var outlineRGBA: [Double]? = nil
    // nil keeps the original custom Outline behaviour for older quotes.
    var outlineInheritsTextColour: Bool? = nil
    // Hollow follows the existing text colours unless a custom stroke is chosen.
    var hollowCustomColourEnabled: Bool? = nil
    var hollowRGBA: [Double]? = nil
    // A separate quote-wide background, disabled for legacy appearances.
    var backgroundEnabled: Bool? = nil
    var backgroundRGBA: [Double]? = nil
    // nil retains existing custom backgrounds and their contrast behaviour.
    var backgroundColourModeName: String? = nil
    var backgroundColourMode: DeskQuoteBackgroundColourMode {
        get { DeskQuoteBackgroundColourMode(rawValue: backgroundColourModeName ?? "custom") ?? .custom }
        set { backgroundColourModeName = newValue == .custom ? nil : newValue.rawValue }
    }
    var backgroundOpacityPercent: Double? = nil
    var backgroundPaddingPoints: Double? = nil
    // Uniform padding is the legacy/default mode. Individual values remain
    // saved independently when switching back to uniform padding.
    var backgroundIndividualPaddingEnabled: Bool? = nil
    var backgroundTopPaddingPoints: Double? = nil
    var backgroundRightPaddingPoints: Double? = nil
    var backgroundBottomPaddingPoints: Double? = nil
    var backgroundLeftPaddingPoints: Double? = nil
    var backgroundCornerPoints: Double? = nil

    var showsBackground: Bool {
        get { backgroundEnabled == true }
        set { backgroundEnabled = newValue ? true : nil }
    }
    var backgroundOpacity: Double {
        get { Self.shadowValue(backgroundOpacityPercent, fallback: 60, limits: 0...100) }
        set { backgroundOpacityPercent = Self.shadowValue(newValue, fallback: 60, limits: 0...100) }
    }
    var backgroundPadding: Double {
        get { Self.shadowValue(backgroundPaddingPoints, fallback: 12, limits: Self.uniformBackgroundPaddingLimit) }
        set { backgroundPaddingPoints = Self.shadowValue(newValue, fallback: 12, limits: Self.uniformBackgroundPaddingLimit) }
    }
    var backgroundUsesIndividualPadding: Bool {
        get { backgroundIndividualPaddingEnabled == true }
        set {
            if newValue {
                // Snapshot the uniform value on first use, not on every switch.
                if backgroundTopPaddingPoints == nil { backgroundTopPaddingPoints = backgroundPadding }
                if backgroundRightPaddingPoints == nil { backgroundRightPaddingPoints = backgroundPadding }
                if backgroundBottomPaddingPoints == nil { backgroundBottomPaddingPoints = backgroundPadding }
                if backgroundLeftPaddingPoints == nil { backgroundLeftPaddingPoints = backgroundPadding }
            }
            backgroundIndividualPaddingEnabled = newValue ? true : nil
        }
    }
    var backgroundTopPadding: Double {
        get { Self.shadowValue(backgroundTopPaddingPoints, fallback: backgroundPadding, limits: Self.individualBackgroundPaddingLimit) }
        set { backgroundTopPaddingPoints = Self.shadowValue(newValue, fallback: backgroundPadding, limits: Self.individualBackgroundPaddingLimit) }
    }
    var backgroundRightPadding: Double {
        get { Self.shadowValue(backgroundRightPaddingPoints, fallback: backgroundPadding, limits: Self.individualBackgroundPaddingLimit) }
        set { backgroundRightPaddingPoints = Self.shadowValue(newValue, fallback: backgroundPadding, limits: Self.individualBackgroundPaddingLimit) }
    }
    var backgroundBottomPadding: Double {
        get { Self.shadowValue(backgroundBottomPaddingPoints, fallback: backgroundPadding, limits: Self.individualBackgroundPaddingLimit) }
        set { backgroundBottomPaddingPoints = Self.shadowValue(newValue, fallback: backgroundPadding, limits: Self.individualBackgroundPaddingLimit) }
    }
    var backgroundLeftPadding: Double {
        get { Self.shadowValue(backgroundLeftPaddingPoints, fallback: backgroundPadding, limits: Self.individualBackgroundPaddingLimit) }
        set { backgroundLeftPaddingPoints = Self.shadowValue(newValue, fallback: backgroundPadding, limits: Self.individualBackgroundPaddingLimit) }
    }
    var activeBackgroundInsets: (top: CGFloat, right: CGFloat, bottom: CGFloat, left: CGFloat) {
        guard showsBackground else { return (0, 0, 0, 0) }
        if backgroundUsesIndividualPadding {
            return (CGFloat(backgroundTopPadding), CGFloat(backgroundRightPadding),
                    CGFloat(backgroundBottomPadding), CGFloat(backgroundLeftPadding))
        }
        let padding = CGFloat(backgroundPadding)
        return (padding, padding, padding, padding)
    }
    var maximumBackgroundPadding: CGFloat {
        let insets = activeBackgroundInsets
        return max(max(insets.top, insets.bottom), max(insets.left, insets.right))
    }
    func backgroundRect(around rect: CGRect, flipped: Bool) -> CGRect {
        let insets = activeBackgroundInsets
        return CGRect(x: rect.minX - insets.left,
                      y: rect.minY - (flipped ? insets.top : insets.bottom),
                      width: rect.width + insets.left + insets.right,
                      height: rect.height + insets.top + insets.bottom)
    }
    var backgroundCornerRadius: Double {
        get { Self.shadowValue(backgroundCornerPoints, fallback: 8, limits: 0...40) }
        set { backgroundCornerPoints = Self.shadowValue(newValue, fallback: 8, limits: 0...40) }
    }
    var backgroundColour: NSColor {
        guard let c = backgroundRGBA, c.count == 4,
              c.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return .black }
        return NSColor(srgbRed: CGFloat(c[0]), green: CGFloat(c[1]), blue: CGFloat(c[2]), alpha: 1)
    }
    var resolvedBackgroundColour: NSColor {
        backgroundColour.withAlphaComponent(CGFloat(backgroundOpacity / 100))
    }

    var outlineMode: DeskQuoteOutlineMode {
        get { DeskQuoteOutlineMode(rawValue: outlineModeName ?? "off") ?? .off }
        set { outlineModeName = newValue == .off ? nil : newValue.rawValue }
    }
    var outlineWidth: Double {
        get { Self.shadowValue(outlineWidthPercent, fallback: 3, limits: 1...30) }
        set { outlineWidthPercent = Self.shadowValue(newValue, fallback: 3, limits: 1...30) }
    }
    var outlineUsesCustomColour: Bool {
        get { outlineInheritsTextColour != true }
        set { outlineInheritsTextColour = newValue ? nil : true }
    }
    var outlineColour: NSColor {
        guard let c = outlineRGBA, c.count == 4, c.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return .black }
        return NSColor(srgbRed: CGFloat(c[0]), green: CGFloat(c[1]), blue: CGFloat(c[2]), alpha: CGFloat(c[3]))
    }
    var hollowUsesCustomColour: Bool {
        get { hollowCustomColourEnabled == true }
        set { hollowCustomColourEnabled = newValue ? true : nil }
    }
    var hollowColour: NSColor {
        guard let c = hollowRGBA, c.count == 4, c.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return .white }
        return NSColor(srgbRed: CGFloat(c[0]), green: CGFloat(c[1]), blue: CGFloat(c[2]), alpha: CGFloat(c[3]))
    }
    // Uniform text formatting; nil preserves legacy quotes and backups.
    var textUnderlined: Bool? = nil
    var textStruckThrough: Bool? = nil
    var textHighlightEnabled: Bool? = nil
    var textHighlightRGBA: [Double]? = nil
    var textScriptLevel: Int? = nil
    var script: DeskQuoteScript {
        get { DeskQuoteScript.resolved(textScriptLevel) }
        set { textScriptLevel = newValue.storedValue }
    }
    // Legacy screen-relative cap is retained for reading older backups.
    var maxWidthPercent: Double? = nil
    var relativeWidthPercent: Double? = nil

    var displayCase: DeskQuoteTextCase {
        get { DeskQuoteTextCase(rawValue: displayCaseName ?? "original") ?? .original }
        set { displayCaseName = newValue == .original ? nil : newValue.rawValue }
    }

    var wordSpacing: Double {
        get { Self.shadowValue(wordSpacingPoints, fallback: 0, limits: 0...30) }
        set { wordSpacingPoints = Self.shadowValue(newValue, fallback: 0, limits: 0...30) }
    }
    var paragraphSpacing: Double {
        get { Self.shadowValue(paragraphSpacingPoints, fallback: 0, limits: 0...60) }
        set { paragraphSpacingPoints = Self.shadowValue(newValue, fallback: 0, limits: 0...60) }
    }

    var maximumWidth: Double {
        get { Self.shadowValue(relativeWidthPercent, fallback: 100, limits: 1...100) }
        set { relativeWidthPercent = Self.shadowValue(newValue, fallback: 100, limits: 1...100) }
    }
    var shadowMode: DeskQuoteShadowMode {
        get { shadow ? (shadowGlowEnabled == true ? .glow : .shadow) : .off }
        set {
            shadow = newValue != .off
            if newValue != .off { shadowGlowEnabled = newValue == .glow ? true : nil }
        }
    }
    var glowStrength: Double {
        get { Self.shadowValue(glowOpacityPercent, fallback: 80, limits: 0...100) }
        set { glowOpacityPercent = Self.shadowValue(newValue, fallback: 80, limits: 0...100) }
    }
    var glowBlur: Double {
        get { Self.shadowValue(glowBlurPoints, fallback: 12, limits: 0...30) }
        set { glowBlurPoints = Self.shadowValue(newValue, fallback: 12, limits: 0...30) }
    }
    var glowColour: NSColor {
        guard let c = glowRGBA, c.count == 4, c.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return .white }
        return NSColor(srgbRed: CGFloat(c[0]), green: CGFloat(c[1]), blue: CGFloat(c[2]), alpha: CGFloat(c[3]))
    }
    var activeEffectStrength: Double { shadowMode == .glow ? glowStrength : shadowStrength }
    var activeEffectBlur: Double { shadowMode == .glow ? glowBlur : shadowBlur }
    var activeEffectHorizontal: Double { shadowMode == .glow ? 0 : shadowHorizontal }
    var activeEffectDistance: Double { shadowMode == .glow ? 0 : shadowDistance }
    var activeEffectColour: NSColor { shadowMode == .glow ? glowColour : shadowColour }
    var shadowUsesCustomColour: Bool {
        get { shadowInheritsTextColour != true }
        set { shadowInheritsTextColour = newValue ? nil : true }
    }
    var glowUsesCustomColour: Bool {
        get { glowInheritsTextColour != true }
        set { glowInheritsTextColour = newValue ? nil : true }
    }
    var activeEffectInheritsTextColour: Bool {
        shadowMode == .glow ? !glowUsesCustomColour : !shadowUsesCustomColour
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
             letterSpacing: Prefs.letterSpacing,
             verticalAnchorName: Prefs.verticalAnchor == .auto ? nil : Prefs.verticalAnchor.rawValue,
             wordSpacingPoints: Prefs.wordSpacing == 0 ? nil : Prefs.wordSpacing,
             paragraphSpacingPoints: Prefs.paragraphSpacing == 0 ? nil : Prefs.paragraphSpacing)
    }
    var font: NSFont {
        NSFont(name: fontName, size: CGFloat(size)) ?? NSFont.systemFont(ofSize: CGFloat(size))
    }
    var color: NSColor {
        guard rgba.count == 4, rgba.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) else { return Prefs.color }
        return NSColor(srgbRed: CGFloat(rgba[0]), green: CGFloat(rgba[1]),
                       blue: CGFloat(rgba[2]), alpha: CGFloat(rgba[3]))
    }
    var savedHighlightRGBA: [Double] {
        guard let c = textHighlightRGBA, c.count == 4,
              c.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
            return [1, 0.82, 0.2, 0.45]
        }
        return c
    }
    var highlightColour: NSColor {
        let c = savedHighlightRGBA
        return NSColor(srgbRed: CGFloat(c[0]), green: CGFloat(c[1]), blue: CGFloat(c[2]), alpha: CGFloat(c[3]))
    }
    var activeHighlightRGBA: [Double]? {
        let c = savedHighlightRGBA
        return textHighlightEnabled == true && c[3] > 0 ? c : nil
    }
    mutating func clearTextEmphasis() {
        textUnderlined = nil; textStruckThrough = nil
        textHighlightEnabled = nil; textHighlightRGBA = nil
        textScriptLevel = nil
    }
    mutating func takeTextEmphasis(from run: DeskQuoteRichRun?) {
        clearTextEmphasis()
        textUnderlined = run?.underlined == true ? true : nil
        textStruckThrough = run?.struckThrough == true ? true : nil
        script = DeskQuoteScript.resolved(run?.scriptLevel)
        if let c = run?.highlightRGBA, c.count == 4,
           c.allSatisfy({ $0.isFinite && (0...1).contains($0) }), c[3] > 0 {
            textHighlightEnabled = true; textHighlightRGBA = c
        }
    }
    var position: Position { Position(rawValue: positionName) ?? Position(.middle, .center) }
    var alignment: TextAlign { TextAlign(rawValue: alignmentName) ?? .auto }
}

private extension NSScreen {
    var deskQuoteID: String {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.stringValue ?? localizedName
    }
}

// Approximate visible sRGB backing: composite the quote background over
// each opaque wallpaper sample before calculating relative luminance.
// Whole-quote opacity is deliberately not used to choose contrast; it fades
// the finished quote without causing the selected colours to jump.
private enum DeskQuoteContrastMath {
    struct RGB {
        let r: Double, g: Double, b: Double
        func over(_ base: RGB, alpha: Double) -> RGB {
            RGB(r: r * alpha + base.r * (1 - alpha),
                g: g * alpha + base.g * (1 - alpha),
                b: b * alpha + base.b * (1 - alpha))
        }
        var luminance: Double {
            func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }
    }
    static func prefersBlack(_ luminance: Double) -> Bool { luminance > 0.179 }
}

// MARK: - Local static wallpaper contrast (no screen capture)
private enum DeskQuoteWallpaperContrast {
    private struct Sample {
        let width: Int
        let height: Int
        let rgba: [UInt8]
    }
    // Cache bookkeeping stays on the main thread; ImageIO decoding does not.
    static let sampleDidLoad = Notification.Name("DeskQuoteWallpaperSampleDidLoad")
    private static let decodeQueue = DispatchQueue(label: "DeskQuote.wallpaper-sample", qos: .userInitiated)
    private static var cache: [String: Sample] = [:]
    private static var pending: Set<String> = []
    private static var deliveringSample = false
    private static var failedUntil: [String: Date] = [:]
    private struct WallpaperInfo {
        let url: URL
        let sampleKey: String
        let scaling: UInt?
        let clipping: Bool?
    }
    private struct WallpaperLookup {
        let checkedAt: TimeInterval
        let info: WallpaperInfo?
    }
    // On the main thread, share one wallpaper lookup per display during
    // bursts of edits and refreshes. Never cache quote rectangles or colours.
    private static let lookupLifetime: TimeInterval = 5
    private static var lookups: [String: WallpaperLookup] = [:]

    static func invalidateLookups() {
        lookups.removeAll()
    }

    private static func wallpaperInfo(for screen: NSScreen) -> WallpaperInfo? {
        let id = screen.deskQuoteID
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = lookups[id], now - cached.checkedAt < lookupLifetime {
            return cached.info
        }
        let workspace = NSWorkspace.shared
        let info: WallpaperInfo?
        if let url = workspace.desktopImageURL(for: screen), url.isFileURL,
           ["jpg", "jpeg", "png", "tiff", "tif", "bmp", "webp"].contains(url.pathExtension.lowercased()) {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let key = url.path + "|" + String(date?.timeIntervalSince1970 ?? 0)
            let options = workspace.desktopImageOptions(for: screen) ?? [:]
            info = WallpaperInfo(url: url, sampleKey: key,
                scaling: (options[.imageScaling] as? NSNumber)?.uintValue,
                clipping: (options[.allowClipping] as? NSNumber)?.boolValue)
        } else {
            info = nil
        }
        // Also bound negative lookups for unsupported wallpapers.
        if lookups[id] == nil, lookups.count >= 16 { lookups.removeAll() }
        lookups[id] = WallpaperLookup(checkedAt: ProcessInfo.processInfo.systemUptime, info: info)
        return info
    }

    private static func sample(_ info: WallpaperInfo) -> Sample? {
        let key = info.sampleKey
        let url = info.url
        if let cached = cache[key] { return cached }
        if let until = failedUntil[key], until > Date() { return nil }
        // Do not enqueue new work recursively from a sample-completion refresh.
        guard !deliveringSample, pending.count < 8, pending.insert(key).inserted else { return nil }
        decodeQueue.async {
            let result = decodeSample(url)
            DispatchQueue.main.async {
                pending.remove(key)
                if let result = result {
                    if cache.count >= 8, let victim = cache.keys.first { cache.removeValue(forKey: victim) }
                    cache[key] = result
                    failedUntil.removeValue(forKey: key)
                    // Refresh current visible quotes, not the historical request.
                    deliveringSample = true
                    defer { deliveringSample = false }
                    NotificationCenter.default.post(name: sampleDidLoad, object: nil)
                } else {
                    if failedUntil.count >= 8 { failedUntil.removeAll() }
                    failedUntil[key] = Date().addingTimeInterval(30)
                }
            }
        }
        // Use saved colours until the current wallpaper sample is available.
        return nil
    }
    private static func decodeSample(_ url: URL) -> Sample? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [
                kCGImageSourceShouldCache: false
              ] as CFDictionary), CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 192,
                kCGImageSourceShouldCacheImmediately: true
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
        return Sample(width: w, height: h, rgba: bytes)
    }
    static func prepare(for screen: NSScreen) {
        if let info = wallpaperInfo(for: screen) { _ = sample(info) }
    }
    static func colour(for screen: NSScreen, rect: NSRect, background: NSColor? = nil) -> NSColor? {
        let backing = background?.usingColorSpace(.sRGB)
        let backgroundRGB = backing.map {
            DeskQuoteContrastMath.RGB(r: Double($0.redComponent), g: Double($0.greenComponent), b: Double($0.blueComponent))
        }
        let alpha = Double(backing?.alphaComponent ?? 0)
        // An opaque background needs no wallpaper lookup or image decoding.
        if let rgb = backgroundRGB, alpha >= 1 {
            return DeskQuoteContrastMath.prefersBlack(rgb.luminance) ? .black : .white
        }
        guard screen.frame.width > 0, screen.frame.height > 0,
              let info = wallpaperInfo(for: screen), let image = sample(info) else { return nil }
        let frame = screen.frame
        // Default macOS fill uses a centred aspect-fill crop. For fit / centre
        // modes, do not guess at the background outside the wallpaper image.
        let scaling = info.scaling
        let clipping = info.clipping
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
        var total = 0.0, count = 0.0
        for row in 0..<7 {
            for col in 0..<11 {
                let x = region.minX + region.width * (CGFloat(col) + 0.5) / 11
                let y = region.maxY - region.height * (CGFloat(row) + 0.5) / 7
                let px = min(image.width - 1, max(0, Int((x - left) / drawW * iw)))
                let py = min(image.height - 1, max(0, Int((top - y) / drawH * ih)))
                let i = (py * image.width + px) * 4
                guard image.rgba[i + 3] >= 250 else { continue }
                let pixel = DeskQuoteContrastMath.RGB(r: Double(image.rgba[i]) / 255,
                    g: Double(image.rgba[i + 1]) / 255, b: Double(image.rgba[i + 2]) / 255)
                total += (backgroundRGB?.over(pixel, alpha: alpha) ?? pixel).luminance
                count += 1
            }
        }
        guard count > 0 else { return nil }
        // Compare WCAG contrast against white and black at average luminance.
        let luminance = total / count
        return DeskQuoteContrastMath.prefersBlack(luminance) ? .black : .white
    }
}

// MARK: - Overlay (the text on the desktop)

// Native TextKit layout for the exceptional script + highlight combination.
// Ordinary quotes keep the proven NSTextField drawing path and sizing.
private class DeskQuoteScriptAwareLabel: NSTextField {
    var usesScriptHighlightLayout = false {
        didSet { if oldValue != usesScriptHighlightLayout { needsDisplay = true } }
    }
    var paintsHighlightOnly = false
    override func draw(_ dirtyRect: NSRect) {
        if usesScriptHighlightLayout, let cell = cell {
            let rect = cell.drawingRect(forBounds: bounds)
            if DeskQuoteScriptHighlightLayout.draw(attributedStringValue, in: rect,
                flipped: isFlipped, backgroundOnly: paintsHighlightOnly) { return }
        }
        super.draw(dirtyRect)
    }
}

// A paint-only mirror must never influence the primary text field’s size.
// NSTextField normally contributes intrinsic size even when hidden.
private final class DeskQuoteHighlightLabel: DeskQuoteScriptAwareLabel {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}

// Outside-only outline: draw a double-width centred stroke, subtract the
// opaque glyph interior in an isolated transparency group, then paint the
// original fill. This keeps translucent fills from revealing the stroke
// beneath them, and never erases highlights or other surfaces.
private enum DeskQuoteOutsideOutline {
    static func thickness(in text: NSAttributedString) -> Double? {
        guard text.length > 0,
              let width = text.attribute(.strokeWidth, at: 0, effectiveRange: nil) as? NSNumber,
              width.doubleValue < 0 else { return nil }
        return -width.doubleValue
    }

    static func draw(_ text: NSAttributedString, using paint: (NSAttributedString) -> Void) {
        guard thickness(in: text) != nil, let context = NSGraphicsContext.current else {
            paint(text)
            return
        }
        let range = NSRange(location: 0, length: text.length)
        let fill = NSMutableAttributedString(attributedString: text)
        for key: NSAttributedString.Key in [.strokeWidth, .strokeColor, .backgroundColor, .shadow] {
            fill.removeAttribute(key, range: range)
        }
        let stroke = NSMutableAttributedString(attributedString: text)
        let mask = NSMutableAttributedString(attributedString: fill)
        for key: NSAttributedString.Key in [.underlineStyle, .underlineColor, .strikethroughStyle, .strikethroughColor, .backgroundColor, .shadow] {
            stroke.removeAttribute(key, range: range)
            mask.removeAttribute(key, range: range)
        }
        // Outside-only drawing doubles each run's centred stroke, not the
        // first run's width: reduced script glyphs need a larger percentage
        // to produce the same physical thickness as their logical font.
        text.enumerateAttribute(.strokeWidth, in: range) { value, part, _ in
            guard let width = value as? NSNumber, width.doubleValue < 0 else { return }
            stroke.addAttribute(.strokeWidth, value: NSNumber(value: -2 * width.doubleValue), range: part)
        }
        // An opaque mask removes the interior regardless of saved text alpha.
        mask.addAttribute(.foregroundColor, value: NSColor.white, range: range)
        let cg = context.cgContext
        cg.saveGState()
        cg.beginTransparencyLayer(auxiliaryInfo: nil)
        cg.setBlendMode(.normal)
        paint(stroke)
        cg.setBlendMode(.destinationOut)
        paint(mask)
        cg.setBlendMode(.normal)
        cg.endTransparencyLayer()
        cg.restoreGState()
        paint(fill)
    }
}

// An inherited multicolour effect uses the same padded glyph geometry as
// the ordinary shadow. Quartz shadows have one colour; draw a local coloured
// glyph bitmap and blur it instead. No extra windows or continuous rendering.
private enum DeskQuoteTextColourEffect {
    static let dragKey = NSAttributedString.Key("DeskQuoteMulticolourEffect")
    private static let imageContext = CIContext(options: [.cacheIntermediates: false])

    // Ignore alpha for this comparison: the existing Quartz path already
    // accounts for the alpha of individual glyphs when casting one colour.
    static func colours(in text: NSAttributedString) -> (first: NSColor, mixed: Bool) {
        var first: NSColor?
        var mixed = false
        text.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: text.length)) { value, _, stop in
            let colour = ((value as? NSColor ?? .white).usingColorSpace(.sRGB) ?? .white).withAlphaComponent(1)
            if let original = first {
                if !original.isEqual(colour) { mixed = true; stop.pointee = true }
            } else { first = colour }
        }
        return (first ?? .white, mixed)
    }

    // Retain actual fill/stroke alpha and geometry, but use text RGB for
    // every visible part of the glyph, even with a custom outline colour.
    private static func tinted(_ text: NSAttributedString) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: text)
        let range = NSRange(location: 0, length: text.length)
        result.removeAttribute(.backgroundColor, range: range)
        result.removeAttribute(.shadow, range: range)
        result.removeAttribute(dragKey, range: range)
        text.enumerateAttributes(in: range) { attrs, part, _ in
            let foreground = attrs[.foregroundColor] as? NSColor ?? .white
            for key: NSAttributedString.Key in [.strokeColor, .underlineColor, .strikethroughColor] {
                if let original = attrs[key] as? NSColor {
                    result.addAttribute(key, value: foreground.withAlphaComponent(original.alphaComponent), range: part)
                }
            }
        }
        return result
    }

    // Both callers are unflipped NSViews. The supplied painter uses their
    // original coordinates, including the exact native text layout.
    static func draw(_ text: NSAttributedString, in bounds: NSRect, scale: CGFloat,
                     shadow: NSShadow, paint: (NSAttributedString) -> Void) -> Bool {
        guard let current = NSGraphicsContext.current, let colour = shadow.shadowColor,
              bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 0, bounds.height > 0 else { return false }
        // Limit temporary bitmap memory for exceptionally large quotes.
        let maxPixels: CGFloat = 8_000_000
        let pixelScale = min(max(1, scale), sqrt(maxPixels / (bounds.width * bounds.height)),
                             8190 / max(bounds.width, bounds.height))
        guard pixelScale.isFinite, pixelScale > 0 else { return false }
        let w = max(1, Int(floor(bounds.width * pixelScale)))
        let h = max(1, Int(floor(bounds.height * pixelScale)))
        guard let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        bitmap.clear(CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
        bitmap.scaleBy(x: CGFloat(w) / bounds.width, y: CGFloat(h) / bounds.height)
        bitmap.translateBy(x: -bounds.minX, y: -bounds.minY)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
        paint(tinted(text))
        NSGraphicsContext.restoreGraphicsState()
        guard let source = bitmap.makeImage() else { return false }
        var image = source
        if shadow.shadowBlurRadius > 0 {
            let input = CIImage(cgImage: source)
            let blurred = input.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: shadow.shadowBlurRadius * pixelScale])
            guard let rendered = imageContext.createCGImage(blurred, from: input.extent) else { return false }
            image = rendered
        }
        let cg = current.cgContext
        cg.saveGState()
        cg.setAlpha(colour.alphaComponent)
        cg.draw(image, in: bounds.offsetBy(dx: shadow.shadowOffset.width, dy: shadow.shadowOffset.height))
        cg.restoreGState()
        return true
    }
}

// Draw glyphs and their shadow inside a padded backing surface, not as a
// CALayer shadow that extends outside a child layer's rendered bounds.
private final class DeskQuoteGlyphSurface: NSView {
    weak var glyphLabel: DeskQuoteScriptAwareLabel?
    var glyphShadow: NSShadow? {
        didSet { needsDisplay = true }
    }
    var drawsMulticolourShadow = false {
        didSet { if oldValue != drawsMulticolourShadow { needsDisplay = true } }
    }
    var drawsOutline = false {
        didSet { if oldValue != drawsOutline { needsDisplay = true } }
    }
    private var lastGlyphRect = NSRect.zero
    private var lastSurfaceBounds = NSRect.zero

    override func layout() {
        super.layout()
        let rect = glyphLabel.map { $0.convert($0.bounds, to: self) } ?? .zero
        if rect != lastGlyphRect || bounds != lastSurfaceBounds {
            lastGlyphRect = rect
            lastSurfaceBounds = bounds
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard glyphShadow != nil || drawsOutline,
              let label = glyphLabel, let cell = label.cell,
              let context = NSGraphicsContext.current else { return }
        let rect = label.convert(label.bounds, to: self)
        guard rect.width > 0, rect.height > 0 else { return }
        let cg = context.cgContext
        cg.saveGState()
        defer { cg.restoreGState() }
        let glyphs = label.attributedStringValue
        let paint: (NSAttributedString) -> Void = { pass in
            self.paintGlyphs(pass, label: label, cell: cell, rect: rect)
        }
        let shadow = glyphShadow
        if drawsMulticolourShadow, let shadow = shadow,
           DeskQuoteTextColourEffect.draw(glyphs, in: bounds,
               scale: window?.backingScaleFactor ?? 1, shadow: shadow, paint: paint) {
            paint(glyphs)
            return
        }
        // Keep the existing bounded Quartz path for custom or single-colour
        // effects, and use the first text colour if bitmap allocation fails.
        let hasShadow = shadow?.shadowColor != nil
        if let shadow = shadow, let colour = shadow.shadowColor {
            cg.setShadow(offset: shadow.shadowOffset, blur: shadow.shadowBlurRadius, color: colour.cgColor)
            cg.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        paint(glyphs)
        if hasShadow { cg.endTransparencyLayer() }
    }

    private func paintGlyphs(_ glyphs: NSAttributedString, label: DeskQuoteScriptAwareLabel,
                             cell: NSCell, rect: NSRect) {
        guard let context = NSGraphicsContext.current else { return }
        let cg = context.cgContext
        NSGraphicsContext.saveGraphicsState()
        cg.translateBy(x: rect.minX, y: label.isFlipped ? rect.maxY : rect.minY)
        if label.isFlipped { cg.scaleBy(x: 1, y: -1) }
        cg.translateBy(x: -label.bounds.minX, y: -label.bounds.minY)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: label.isFlipped)
        let drawingRect = cell.drawingRect(forBounds: label.bounds)
        if DeskQuoteOutsideOutline.thickness(in: glyphs) != nil || !glyphs.isEqual(to: label.attributedStringValue) {
            // Copy the cell for alternate paint passes; never mutate the live
            // label or its intrinsic size while drawing.
            if let paintCell = cell.copy() as? NSCell {
                DeskQuoteOutsideOutline.draw(glyphs) { pass in
                    if !label.usesScriptHighlightLayout || !DeskQuoteScriptHighlightLayout.draw(
                        pass, in: drawingRect, flipped: label.isFlipped, backgroundOnly: false) {
                        paintCell.attributedStringValue = pass
                        paintCell.draw(withFrame: label.bounds, in: label)
                    }
                }
            } else {
                cell.draw(withFrame: label.bounds, in: label)
            }
        } else if !label.usesScriptHighlightLayout || !DeskQuoteScriptHighlightLayout.draw(
            glyphs, in: drawingRect, flipped: label.isFlipped, backgroundOnly: false) {
            cell.draw(withFrame: label.bounds, in: label)
        }
        NSGraphicsContext.current = context
        NSGraphicsContext.restoreGraphicsState()
    }
}

final class Overlay {
    private let window: NSWindow
    private let label = DeskQuoteScriptAwareLabel(wrappingLabelWithString: "")
    // Keep text layout within the usable desktop, but let effects extend outside it.
    private let layoutArea = NSView()
    private let effectGroup = NSView()
    private let quoteBackground = NSView()
    private var backgroundPaddingConstraints: [NSLayoutConstraint] = []
    private let shadowContainer = DeskQuoteGlyphSurface()
    private let highlightLabel = DeskQuoteHighlightLabel(wrappingLabelWithString: "")
    private var renderedAttributedText = NSAttributedString(string: "")
    private var shadowPaddingConstraints: [NSLayoutConstraint] = []
    private var resolvedShadow: NSShadow?
    private var widthConstraint: NSLayoutConstraint?
    private var justifiedWidthConstraint: NSLayoutConstraint?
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
        // Shadow pixels are drawn into this surface, within its own bounds.
        shadowContainer.canDrawSubviewsIntoLayer = false
        shadowContainer.layerContentsRedrawPolicy = .onSetNeedsDisplay
        shadowContainer.layer?.masksToBounds = false
        shadowContainer.glyphLabel = label
        // Keep the highlight and padded glyph surfaces geometrically grouped.
        // Whole-quote opacity is composited by the overlay window itself.
        effectGroup.translatesAutoresizingMaskIntoConstraints = false
        effectGroup.wantsLayer = true
        effectGroup.clipsToBounds = false
        content.addSubview(effectGroup)
        highlightLabel.translatesAutoresizingMaskIntoConstraints = false
        highlightLabel.isSelectable = false
        highlightLabel.isEditable = false
        highlightLabel.isBordered = false
        highlightLabel.drawsBackground = false
        highlightLabel.maximumNumberOfLines = 0
        highlightLabel.lineBreakMode = .byWordWrapping
        highlightLabel.clipsToBounds = false
        highlightLabel.isHidden = true
        highlightLabel.paintsHighlightOnly = true
        // No intrinsic size: the primary label alone determines layout.
        quoteBackground.translatesAutoresizingMaskIntoConstraints = false
        quoteBackground.wantsLayer = true
        quoteBackground.isHidden = true
        effectGroup.addSubview(quoteBackground)
        effectGroup.addSubview(highlightLabel)
        effectGroup.addSubview(shadowContainer)
        NSLayoutConstraint.activate([
            shadowContainer.leadingAnchor.constraint(equalTo: effectGroup.leadingAnchor),
            shadowContainer.trailingAnchor.constraint(equalTo: effectGroup.trailingAnchor),
            shadowContainer.topAnchor.constraint(equalTo: effectGroup.topAnchor),
            shadowContainer.bottomAnchor.constraint(equalTo: effectGroup.bottomAnchor)
        ])

        label.translatesAutoresizingMaskIntoConstraints = false
        label.isSelectable = false
        label.isEditable = false
        label.isBordered = false
        label.drawsBackground = false
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.clipsToBounds = false
        label.wantsLayer = true
        label.layer?.masksToBounds = false
        shadowContainer.addSubview(label)
        shadowPaddingConstraints = [
            label.leadingAnchor.constraint(equalTo: shadowContainer.leadingAnchor),
            shadowContainer.trailingAnchor.constraint(equalTo: label.trailingAnchor),
            label.topAnchor.constraint(equalTo: shadowContainer.topAnchor),
            shadowContainer.bottomAnchor.constraint(equalTo: label.bottomAnchor)
        ]
        // The background follows the text bounds; it never supplies intrinsic
        // dimensions or changes the label's position, width or wrapping.
        backgroundPaddingConstraints = [
            label.leftAnchor.constraint(equalTo: quoteBackground.leftAnchor),
            quoteBackground.rightAnchor.constraint(equalTo: label.rightAnchor),
            label.topAnchor.constraint(equalTo: quoteBackground.topAnchor),
            quoteBackground.bottomAnchor.constraint(equalTo: label.bottomAnchor)
        ]
        NSLayoutConstraint.activate(backgroundPaddingConstraints)
        NSLayoutConstraint.activate(shadowPaddingConstraints + [
            highlightLabel.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            highlightLabel.trailingAnchor.constraint(equalTo: label.trailingAnchor),
            highlightLabel.topAnchor.constraint(equalTo: label.topAnchor),
            highlightLabel.bottomAnchor.constraint(equalTo: label.bottomAnchor)
        ])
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
        // Justification needs a definite line width. Other alignments retain
        // the original intrinsic-size / maximum-width behaviour.
        justifiedWidthConstraint = label.widthAnchor.constraint(equalToConstant: 1)

    }

    private var fadingAfterUnlock = false
    private var quoteAlpha: CGFloat = 1
    private var unlockProgress: CGFloat = 1

    private func updateWindowAlpha() {
        // Window compositing includes both AppKit drawing surfaces and their
        // shadows. Keep the transient unlock fade separate from saved opacity.
        window.alphaValue = quoteAlpha * unlockProgress
    }

    func hide() {
        window.orderOut(nil)
        fadingAfterUnlock = false
        unlockProgress = 1
        updateWindowAlpha()
    }

    func show(fadeIn: Bool = false) {
        guard !window.isVisible else { return }
        fadingAfterUnlock = fadeIn
        unlockProgress = fadeIn ? 0 : 1
        updateWindowAlpha()
        window.orderFrontRegardless()
    }

    func advanceUnlockFade(_ progress: CGFloat) {
        guard fadingAfterUnlock else { return }
        unlockProgress = min(1, max(0, progress))
        updateWindowAlpha()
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
            let contrast = contrastColour(for: quote, screen: screen, rect: rect)
            let isBlack = contrast.map { $0.isEqual(NSColor.black) }
            if isBlack == renderedContrastIsBlack { return }
        }
        // Opacity and shadow-only edits do not change the glyph layout or the
        // rectangle used by the wallpaper sampler. Avoid rebuilding it on every tick.
        if !forceAdaptive, let old = renderedQuote, renderedFrame == screen.frame,
           renderedVisibleFrame == screen.visibleFrame, renderedScreenID == screen.deskQuoteID,
           renderedScale == screen.backingScaleFactor {
            var comparable = old
            comparable.opacityPercent = quote.opacityPercent
            if var priorStyle = old.desktopStyle, let newStyle = quote.desktopStyle {
                priorStyle.shadow = newStyle.shadow
                priorStyle.shadowOpacityPercent = newStyle.shadowOpacityPercent
                priorStyle.shadowBlurPoints = newStyle.shadowBlurPoints
                priorStyle.shadowOffsetPoints = newStyle.shadowOffsetPoints
                priorStyle.shadowHorizontalPoints = newStyle.shadowHorizontalPoints
                priorStyle.shadowRGBA = newStyle.shadowRGBA
                priorStyle.shadowGlowEnabled = newStyle.shadowGlowEnabled
                priorStyle.glowOpacityPercent = newStyle.glowOpacityPercent
                priorStyle.glowBlurPoints = newStyle.glowBlurPoints
                priorStyle.glowRGBA = newStyle.glowRGBA
                priorStyle.shadowInheritsTextColour = newStyle.shadowInheritsTextColour
                priorStyle.glowInheritsTextColour = newStyle.glowInheritsTextColour
                // With adaptive colour enabled, changes to the visible backing
                // must be re-evaluated before rendering the glyphs.
                if quote.adaptiveColour != true || (!priorStyle.showsBackground && !newStyle.showsBackground) {
                    priorStyle.backgroundEnabled = newStyle.backgroundEnabled
                    priorStyle.backgroundRGBA = newStyle.backgroundRGBA
                    priorStyle.backgroundColourModeName = newStyle.backgroundColourModeName
                    priorStyle.backgroundOpacityPercent = newStyle.backgroundOpacityPercent
                }
                priorStyle.backgroundPaddingPoints = newStyle.backgroundPaddingPoints
                priorStyle.backgroundIndividualPaddingEnabled = newStyle.backgroundIndividualPaddingEnabled
                priorStyle.backgroundTopPaddingPoints = newStyle.backgroundTopPaddingPoints
                priorStyle.backgroundRightPaddingPoints = newStyle.backgroundRightPaddingPoints
                priorStyle.backgroundBottomPaddingPoints = newStyle.backgroundBottomPaddingPoints
                priorStyle.backgroundLeftPaddingPoints = newStyle.backgroundLeftPaddingPoints
                priorStyle.backgroundCornerPoints = newStyle.backgroundCornerPoints
                comparable.desktopStyle = priorStyle
            }
            if comparable == quote {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                defer { CATransaction.commit() }
                applyQuoteOpacity(quote)
                let appearance = quote.desktopStyle ?? .global
                if old.desktopStyle != quote.desktopStyle {
                    updateShadowPadding(appearance)
                    updateBackground(appearance, adaptiveTextIsBlack: quote.adaptsBackgroundColour ? renderedContrastIsBlack : nil)
                    // Commit any change in the padded effect bounds before
                    // setting the shadow; the label's own geometry stays fixed.
                    window.contentView?.layoutSubtreeIfNeeded()
                    let adaptsEffect = quote.adaptsEffectColour && renderedContrastIsBlack != nil
                    let colour = (adaptsEffect ? renderedContrastIsBlack.map { $0 ? NSColor.white : NSColor.black } : nil)
                        ?? appearance.activeEffectColour
                    applyShadow(appearance, colour: colour, adaptive: adaptsEffect)
                }
                // Window opacity alone does not invalidate the drawn surface.
                renderedQuote = quote
                return
            }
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
        updateShadowPadding(appearance)
        updateBackground(appearance)

        let position = appearance.position
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = appearance.customPosition && appearance.alignment == .auto
            ? .center : appearance.alignment.resolved(for: position)
        // Keep Apple's original font metrics at the default of 100%.
        if appearance.lineHeightPercent != 100 {
            paragraph.lineHeightMultiple = CGFloat(appearance.lineHeightPercent / 100)
        }
        paragraph.paragraphSpacing = CGFloat(appearance.paragraphSpacing)
        var attributes: [NSAttributedString.Key: Any] = [
            .font: quote.desktopStyle?.font ?? Prefs.font,
            .foregroundColor: quote.desktopStyle?.color ?? Prefs.color,
            .paragraphStyle: paragraph,
        ]
        // Omit the attribute at zero so the font's native kerning is preserved.
        if appearance.letterSpacing != 0 {
            attributes[.kern] = NSNumber(value: appearance.letterSpacing)
        }
        label.attributedStringValue = DeskQuoteRichFormatting.desktopText(for: quote, base: attributes)
        // Fade the complete desktop label, including rich colours and its shadow.
        // At 100% the existing per-colour alpha values remain exactly as before.
        applyQuoteOpacity(quote)
        let width = DeskQuoteTextWidth.limit(for: label.attributedStringValue,
            appearance: appearance, screenWidth: frame.width)
        justifiedWidthConstraint?.isActive = false
        widthConstraint?.constant = width
        justifiedWidthConstraint?.constant = width
        justifiedWidthConstraint?.isActive = appearance.alignment == .justified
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
            if appearance.verticalAnchor != .auto {
                // Measure natural wrapped height with the existing layout first.
                // The replacement constrains only placement, not text height.
                window.contentView?.layoutSubtreeIfNeeded()
                let height = label.bounds.height
                if height > 0, height <= frame.height {
                    let top = appearance.verticalAnchor.topOffset(percent: appearance.positionY,
                        labelHeight: height, screenHeight: frame.height)
                    verticalConstraint?.isActive = false
                    verticalConstraint = topSpace.heightAnchor.constraint(equalToConstant: top)
                    verticalConstraint?.isActive = true
                }
                // Oversized text retains the legacy layout instead of forcing
                // a contradictory on-screen constraint or shrinking the text.
            }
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

    private func applyQuoteOpacity(_ quote: Quote) {
        let requestedOpacity = quote.opacityPercent ?? Prefs.opacityPercent
        let opacity = requestedOpacity.isFinite ? min(100, max(0, requestedOpacity)) : 100
        quoteAlpha = CGFloat(opacity / 100)
        updateWindowAlpha()
    }

    private func updateBackground(_ appearance: DeskQuoteDesktopStyle, adaptiveTextIsBlack: Bool? = nil) {
        let insets = appearance.activeBackgroundInsets
        // Constraints are ordered left, right, top, bottom (see init).
        for (constraint, padding) in zip(backgroundPaddingConstraints,
            [insets.left, insets.right, insets.top, insets.bottom]) where constraint.constant != padding {
            constraint.constant = padding
        }
        quoteBackground.isHidden = !appearance.showsBackground
        let colour = adaptiveTextIsBlack.map { isBlack in
            (isBlack ? NSColor.white : NSColor.black).withAlphaComponent(CGFloat(appearance.backgroundOpacity / 100))
        } ?? appearance.resolvedBackgroundColour
        quoteBackground.layer?.backgroundColor = colour.cgColor
        quoteBackground.layer?.cornerRadius = CGFloat(appearance.backgroundCornerRadius)
    }

    private func updateShadowPadding(_ appearance: DeskQuoteDesktopStyle) {
        // Transparent effect padding does not change the label's placement.
        // Keep the padded surface stable when the opacity slider reaches zero.
        let shadowPadding: CGFloat = appearance.shadow
            ? ceil(4 * CGFloat(appearance.activeEffectBlur) + max(abs(CGFloat(appearance.activeEffectDistance)), abs(CGFloat(appearance.activeEffectHorizontal))) + 4)
            : 0
        // Outline grows outward by the selected percentage; Hollow extends
        // half that amount. Keep the original label geometry unchanged.
        let extent = CGFloat(appearance.outlineWidth) / (appearance.outlineMode == .outline ? 100 : 200)
        let outlinePadding: CGFloat = appearance.outlineMode == .off ? 0
            : ceil(160 * extent + 4)
        let backgroundPadding = appearance.maximumBackgroundPadding
        let padding = max(shadowPadding + outlinePadding, backgroundPadding)
        for constraint in shadowPaddingConstraints where constraint.constant != padding {
            constraint.constant = padding
        }
    }

    private func contrastColour(for quote: Quote, screen: NSScreen, rect: NSRect) -> NSColor? {
        let style = quote.desktopStyle ?? .global
        if quote.adaptsBackgroundColour {
            // Choose the pair from wallpaper alone, avoiding a circular
            // dependency between the adaptive text and background colours.
            guard let wallpaperText = DeskQuoteWallpaperContrast.colour(for: screen, rect: rect) else { return nil }
            if style.backgroundColourMode == .contrastWallpaper {
                return wallpaperText.isEqual(NSColor.black) ? .white : .black
            }
            return wallpaperText
        }
        return DeskQuoteWallpaperContrast.colour(for: screen, rect: rect,
            background: style.showsBackground ? style.resolvedBackgroundColour : nil)
    }

    private func finishAppearance(_ quote: Quote, screen: NSScreen, appearance: DeskQuoteDesktopStyle) {
        // Choose both colours from the same wallpaper sample. Manual mode and
        // unsupported wallpapers keep the saved shadow colour (black by default).
        window.contentView?.layoutSubtreeIfNeeded()
        var shadowColour = appearance.activeEffectColour
        renderedContrastIsBlack = nil
        if quote.adaptiveColour == true {
            let rect = window.convertToScreen(label.convert(label.bounds, to: nil))
            if let contrast = contrastColour(for: quote, screen: screen, rect: rect) {
                // Both choices come from the same sample, but the scope can
                // leave either text or shadow/glow using its saved colour mode.
                let isBlack = contrast.isEqual(NSColor.black)
                renderedContrastIsBlack = isBlack
                if quote.adaptsEffectColour { shadowColour = isBlack ? .white : .black }
                if quote.adaptsTextColour {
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
        }
        updateBackground(appearance, adaptiveTextIsBlack: quote.adaptsBackgroundColour ? renderedContrastIsBlack : nil)
        // Shadow only the glyphs, never the rectangular highlight fills.
        // Preserve the complete string for desktop dragging and later redraws.
        renderedAttributedText = DeskQuoteRichFormatting.outlinedDesktopText(label.attributedStringValue, appearance: appearance)
        label.attributedStringValue = renderedAttributedText
        let normalized = DeskQuoteScriptHighlightLayout.needed(for: renderedAttributedText)
        label.usesScriptHighlightLayout = normalized
        highlightLabel.usesScriptHighlightLayout = normalized
        if let layers = DeskQuoteRichFormatting.highlightLayers(for: renderedAttributedText) {
            highlightLabel.attributedStringValue = layers.highlight
            highlightLabel.isHidden = false
            label.attributedStringValue = layers.glyphs
            highlightLabel.needsDisplay = true
        } else {
            highlightLabel.isHidden = true
            highlightLabel.attributedStringValue = NSAttributedString(string: "")
        }
        applyShadow(appearance, colour: shadowColour,
            adaptive: quote.adaptsEffectColour && renderedContrastIsBlack != nil)
        label.needsDisplay = true
    }

    private func applyShadow(_ appearance: DeskQuoteDesktopStyle, colour: NSColor, adaptive: Bool) {
        shadowContainer.drawsMulticolourShadow = false
        if appearance.shadow && appearance.activeEffectStrength > 0 {
            var effectColour = colour
            if !adaptive && appearance.activeEffectInheritsTextColour {
                let inherited = DeskQuoteTextColourEffect.colours(in: label.attributedStringValue)
                effectColour = inherited.first
                shadowContainer.drawsMulticolourShadow = inherited.mixed
            }
            let shadow = NSShadow()
            shadow.shadowColor = effectColour.withAlphaComponent(effectColour.alphaComponent * CGFloat(appearance.activeEffectStrength / 100))
            shadow.shadowBlurRadius = CGFloat(appearance.activeEffectBlur)
            shadow.shadowOffset = NSSize(width: CGFloat(appearance.activeEffectHorizontal), height: -CGFloat(appearance.activeEffectDistance))
            resolvedShadow = shadow
        } else {
            resolvedShadow = nil
        }
        // The label continues to supply native layout and measurement. With
        // shadow or outline enabled its glyphs are painted once by the padded
        // parent. With both disabled the original native label draws as before.
        // Do not use any AppKit view shadow or Core Animation shadow here.
        shadowContainer.shadow = nil
        shadowContainer.layer?.shadowOpacity = 0
        shadowContainer.glyphShadow = resolvedShadow
        shadowContainer.drawsOutline = appearance.outlineMode != .off
        label.alphaValue = resolvedShadow == nil && !shadowContainer.drawsOutline ? 1 : 0
        shadowContainer.needsDisplay = true
    }

    func anchorGeometry() -> DeskQuoteAnchorGeometry? {
        guard let area = renderedVisibleFrame, area.height > 0 else { return nil }
        window.contentView?.layoutSubtreeIfNeeded()
        let rect = window.convertToScreen(label.convert(label.bounds, to: nil))
        guard rect.height > 0, rect.height <= area.height else { return nil }
        return DeskQuoteAnchorGeometry(topOffset: area.maxY - rect.maxY,
            labelHeight: rect.height, screenHeight: area.height)
    }

    func dragSnapshot() -> (NSRect, NSAttributedString, NSColor?)? {
        window.contentView?.layoutSubtreeIfNeeded()
        let rect = window.convertToScreen(label.convert(label.bounds, to: nil))
        guard rect.width > 0, rect.height > 0 else { return nil }
        let snapshot = NSMutableAttributedString(attributedString: renderedAttributedText)
        if let shadow = resolvedShadow, snapshot.length > 0 {
            let range = NSRange(location: 0, length: snapshot.length)
            snapshot.addAttribute(.shadow, value: shadow, range: range)
            if shadowContainer.drawsMulticolourShadow {
                snapshot.addAttribute(DeskQuoteTextColourEffect.dragKey, value: true, range: range)
            }
        }
        let background = quoteBackground.layer?.backgroundColor
        return (rect, snapshot, background.flatMap { NSColor(cgColor: $0) })
    }
}

// One independent click-through overlay per visible quote; reuse windows on edits.
final class DesktopOverlays {
    private var windows: [UUID: Overlay] = [:]
    var draggingID: UUID?
    private var suspendedForLock = false
    private var unlockTimer: Timer?
    private var fadeTimer: Timer?

    func anchorGeometry(_ id: UUID) -> DeskQuoteAnchorGeometry? {
        guard !suspendedForLock else { return nil }
        return windows[id]?.anchorGeometry()
    }

    func dragSnapshot(_ id: UUID) -> (NSRect, NSAttributedString, NSColor?)? {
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
            DeskQuoteWallpaperContrast.invalidateLookups()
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
        ) { [weak self] _ in
            DeskQuoteWallpaperContrast.invalidateLookups()
            self?.refresh(forceAdaptive: true)
        }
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
    let quoteStyle: DeskQuoteDesktopStyle
    let displayedBackgroundColour: NSColor?
    var onDrop: (NSRect) -> Void = { _ in }
    private var startMouse: NSPoint = .zero
    private var startOrigin: NSPoint = .zero
    init(frame: NSRect, text: NSAttributedString, margin: CGFloat, appearance: DeskQuoteDesktopStyle, backgroundColour: NSColor?) {
        self.text = text
        self.margin = margin
        self.quoteStyle = appearance
        self.displayedBackgroundColour = backgroundColour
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
        let rect = bounds.insetBy(dx: margin, dy: margin)
        if quoteStyle.showsBackground {
            let backgroundRect = quoteStyle.backgroundRect(around: rect, flipped: isFlipped)
            let radius = min(CGFloat(quoteStyle.backgroundCornerRadius), min(backgroundRect.width, backgroundRect.height) / 2)
            (displayedBackgroundColour ?? quoteStyle.resolvedBackgroundColour).setFill()
            NSBezierPath(roundedRect: backgroundRect, xRadius: radius, yRadius: radius).fill()
        }
        let layers = DeskQuoteRichFormatting.highlightLayers(for: text)
        let normalized = DeskQuoteScriptHighlightLayout.needed(for: text)
        if let layers = layers {
            if !normalized || !DeskQuoteScriptHighlightLayout.draw(layers.highlight, in: rect,
                flipped: isFlipped, backgroundOnly: true) {
                layers.highlight.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            }
        }
        let glyphs = layers?.glyphs ?? text
        if (DeskQuoteOutsideOutline.thickness(in: glyphs) != nil ||
            (glyphs.length > 0 && glyphs.attribute(.shadow, at: 0, effectiveRange: nil) is NSShadow)),
           let context = NSGraphicsContext.current {
            let cg = context.cgContext
            let range = NSRange(location: 0, length: glyphs.length)
            let shadow = glyphs.attribute(.shadow, at: 0, effectiveRange: nil) as? NSShadow
            let clean = NSMutableAttributedString(attributedString: glyphs)
            clean.removeAttribute(.shadow, range: range)
            let multicolour = (clean.attribute(DeskQuoteTextColourEffect.dragKey, at: 0, effectiveRange: nil) as? Bool) == true
            clean.removeAttribute(DeskQuoteTextColourEffect.dragKey, range: range)
            let paint: (NSAttributedString) -> Void = { source in
                DeskQuoteOutsideOutline.draw(source) { pass in
                    if !normalized || !DeskQuoteScriptHighlightLayout.draw(pass, in: rect,
                        flipped: self.isFlipped, backgroundOnly: false) {
                        pass.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                    }
                }
            }
            if multicolour, let shadow = shadow,
               DeskQuoteTextColourEffect.draw(clean, in: bounds,
                   scale: window?.backingScaleFactor ?? 1, shadow: shadow, paint: paint) {
                paint(clean)
                return
            }
            cg.saveGState()
            if let shadow = shadow, let colour = shadow.shadowColor {
                cg.setShadow(offset: shadow.shadowOffset, blur: shadow.shadowBlurRadius, color: colour.cgColor)
                cg.beginTransparencyLayer(auxiliaryInfo: nil)
            }
            paint(clean)
            if shadow?.shadowColor != nil { cg.endTransparencyLayer() }
            cg.restoreGState()
        } else if !normalized || !DeskQuoteScriptHighlightLayout.draw(glyphs, in: rect,
            flipped: isFlipped, backgroundOnly: false) {
            glyphs.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        }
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
    var anchorGeometry: (UUID) -> DeskQuoteAnchorGeometry? = { _ in nil }
    var onRotationChange: () -> Void = {}
    @Published var positioningID: UUID? = nil {
        didSet { if positioningID != oldValue { onRotationChange() } }
    }

    func togglePositioning(_ id: UUID) {
        onPositionRequest(positioningID == id ? nil : id)
    }

    func setTextAdaptive(_ id: UUID, enabled: Bool) {
        guard let i = quotes.firstIndex(where: { $0.id == id }) else { return }
        var quote = quotes[i]
        guard enabled != quote.adaptsTextColour else { return }
        quote.setAdaptiveColours(text: enabled, effect: quote.adaptsEffectColour)
        quotes[i] = quote
    }

    func effectColourMode(_ id: UUID) -> Binding<DeskQuoteEffectColourMode> {
        Binding(get: {
            guard let quote = self.quotes.first(where: { $0.id == id }) else { return .custom }
            if quote.adaptsEffectColour { return .adaptive }
            return (quote.desktopStyle ?? .global).activeEffectInheritsTextColour ? .textColours : .custom
        }, set: { mode in
            guard let i = self.quotes.firstIndex(where: { $0.id == id }) else { return }
            var quote = self.quotes[i]
            var style = quote.desktopStyle ?? .global
            guard style.shadowMode != .off else { return }
            quote.setAdaptiveColours(text: quote.adaptsTextColour, effect: mode == .adaptive)
            if mode != .adaptive {
                if style.shadowMode == .glow { style.glowUsesCustomColour = mode == .custom }
                else { style.shadowUsesCustomColour = mode == .custom }
            }
            quote.desktopStyle = style
            if quote != self.quotes[i] { self.quotes[i] = quote }
        })
    }

    func positionMode(_ id: UUID) -> Binding<Bool> {
        Binding(get: { (self.quotes.first(where: { $0.id == id })?.desktopStyle ?? .global).customPosition },
                set: { custom in
                    guard let i = self.quotes.firstIndex(where: { $0.id == id }) else { return }
                    var style = self.quotes[i].desktopStyle ?? .global
                    guard style.customPosition != custom else { return }
                    if self.positioningID == id { self.onPositionRequest(nil) }
                    style.customPosition = custom
                    if custom {
                        if style.alignment == .auto { style.alignmentName = TextAlign.center.rawValue }
                    } else {
                        style.alignmentName = TextAlign.auto.rawValue
                    }
                    self.quotes[i].desktopStyle = style
                })
    }

    func alignment(_ id: UUID) -> Binding<String> {
        Binding(get: {
            let style = self.quotes.first(where: { $0.id == id })?.desktopStyle ?? .global
            return style.customPosition && style.alignment == .auto ? TextAlign.center.rawValue : style.alignment.rawValue
        }, set: { value in
            guard let i = self.quotes.firstIndex(where: { $0.id == id }),
                  let alignment = TextAlign(rawValue: value) else { return }
            var style = self.quotes[i].desktopStyle ?? .global
            style.alignmentName = (style.customPosition && alignment == .auto ? TextAlign.center : alignment).rawValue
            self.quotes[i].desktopStyle = style
        })
    }

    func verticalAnchor(_ id: UUID) -> Binding<DeskQuoteVerticalAnchor> {
        Binding(get: { (self.quotes.first(where: { $0.id == id })?.desktopStyle ?? .global).verticalAnchor },
                set: { anchor in
                    guard let i = self.quotes.firstIndex(where: { $0.id == id }) else { return }
                    var style = self.quotes[i].desktopStyle ?? .global
                    guard style.customPosition, style.verticalAnchor != anchor else { return }
                    if self.positioningID == id { self.onPositionRequest(nil) }
                    // When a quote is on screen, reinterpret the vertical
                    // percentage using its current box rather than moving it.
                    // Hidden or oversized quotes keep their numeric position.
                    if let geometry = self.anchorGeometry(id) {
                        style.positionY = geometry.percent(for: anchor)
                    }
                    style.verticalAnchor = anchor
                    self.quotes[i].desktopStyle = style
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
    @Published var defaultQuoteFontName = Prefs.defaultQuoteFontName {
        didSet { Prefs.defaultQuoteFontName = defaultQuoteFontName; recoveryDirty = true }
    }
    // Keep an unavailable imported font name saved; resolve a safe local
    // fallback only when applying the preference to a quote.
    var resolvedDefaultQuoteFont: NSFont {
        if let saved = NSFont(name: defaultQuoteFontName, size: 20) {
            let face = (saved.fontDescriptor.object(forKey: .face) as? String)?.lowercased() ?? ""
            let traits = NSFontManager.shared.traits(of: saved)
            if ["regular", "normal", "roman", "book", "plain"].contains(face),
               !traits.contains(.boldFontMask), !traits.contains(.italicFontMask) { return saved }
            return saved.familyName.flatMap { Self.regularFont(in: $0) } ?? saved
        }
        return NSFont(name: "ArialMT", size: 20) ?? NSFont.systemFont(ofSize: 20)
    }

    static func regularFont(in family: String) -> NSFont? {
        let manager = NSFontManager.shared
        let members = manager.availableMembers(ofFontFamily: family) ?? []
        var best: NSFont?
        var bestScore = Int.min
        for member in members {
            guard let name = member.first as? String,
                  let candidate = NSFont(name: name, size: 20) else { continue }
            let face = (member.count > 1 ? member[1] as? String : nil)?.lowercased() ?? ""
            let traits = manager.traits(of: candidate)
            let emphasized = traits.contains(.boldFontMask) || traits.contains(.italicFontMask)
            let ordinary = ["regular", "normal", "roman", "book", "plain"].contains(face)
            let weight = (member.count > 2 ? member[2] as? NSNumber : nil)?.intValue ?? 5
            let score = (emphasized ? 0 : 100) + (ordinary ? 20 : 0) - abs(weight - 5)
            if score > bestScore { best = candidate; bestScore = score }
        }
        return best
    }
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
        if a.prefix != b.prefix { return a.id.uuidString + "prefix" }
        if a.suffix != b.suffix { return a.id.uuidString + "suffix" }
        if a.richRuns != b.richRuns {
            return NSApp.currentEvent?.type == .leftMouseDragged ? a.id.uuidString + "rich-drag" : nil
        }
        if a.opacityPercent != b.opacityPercent { return a.id.uuidString + "opacity" }
        if let x = a.desktopStyle, let y = b.desktopStyle {
            let differences: [(String, Bool)] = [
                ("font", x.fontName != y.fontName), ("size", x.size != y.size),
                ("colour", x.rgba != y.rgba), ("position", x.positionName != y.positionName),
                ("underline", x.textUnderlined != y.textUnderlined),
                ("strike", x.textStruckThrough != y.textStruckThrough),
                ("highlight", x.textHighlightEnabled != y.textHighlightEnabled),
                ("highlightColour", x.textHighlightRGBA != y.textHighlightRGBA),
                ("custom", x.customPosition != y.customPosition), ("x", x.positionX != y.positionX),
                ("y", x.positionY != y.positionY), ("alignment", x.alignmentName != y.alignmentName),
                ("verticalAnchor", x.verticalAnchorName != y.verticalAnchorName),
                ("shadow", x.shadow != y.shadow), ("line", x.lineHeightPercent != y.lineHeightPercent),
                ("spacing", x.letterSpacing != y.letterSpacing),
                ("wordSpacing", x.wordSpacingPoints != y.wordSpacingPoints),
                ("paragraphSpacing", x.paragraphSpacingPoints != y.paragraphSpacingPoints), ("strength", x.shadowOpacityPercent != y.shadowOpacityPercent),
                ("blur", x.shadowBlurPoints != y.shadowBlurPoints), ("shadowY", x.shadowOffsetPoints != y.shadowOffsetPoints),
                ("shadowX", x.shadowHorizontalPoints != y.shadowHorizontalPoints),
                ("shadowColour", x.shadowRGBA != y.shadowRGBA), ("width", x.relativeWidthPercent != y.relativeWidthPercent),
                ("shadowGlowMode", x.shadowGlowEnabled != y.shadowGlowEnabled),
                ("glowOpacity", x.glowOpacityPercent != y.glowOpacityPercent),
                ("glowBlur", x.glowBlurPoints != y.glowBlurPoints),
                ("glowColour", x.glowRGBA != y.glowRGBA),
                ("shadowColourMode", x.shadowInheritsTextColour != y.shadowInheritsTextColour),
                ("glowColourMode", x.glowInheritsTextColour != y.glowInheritsTextColour),
                ("outlineMode", x.outlineModeName != y.outlineModeName),
                ("outlineWidth", x.outlineWidthPercent != y.outlineWidthPercent),
                ("outlineColour", x.outlineRGBA != y.outlineRGBA),
                ("outlineColourMode", x.outlineInheritsTextColour != y.outlineInheritsTextColour),
                ("hollowColourMode", x.hollowCustomColourEnabled != y.hollowCustomColourEnabled),
                ("hollowColour", x.hollowRGBA != y.hollowRGBA),
                ("backgroundEnabled", x.backgroundEnabled != y.backgroundEnabled),
                ("backgroundColour", x.backgroundRGBA != y.backgroundRGBA),
                ("backgroundColourMode", x.backgroundColourModeName != y.backgroundColourModeName),
                ("backgroundOpacity", x.backgroundOpacityPercent != y.backgroundOpacityPercent),
                ("backgroundPadding", x.backgroundPaddingPoints != y.backgroundPaddingPoints),
                ("backgroundPaddingMode", x.backgroundIndividualPaddingEnabled != y.backgroundIndividualPaddingEnabled),
                ("backgroundPaddingTop", x.backgroundTopPaddingPoints != y.backgroundTopPaddingPoints),
                ("backgroundPaddingRight", x.backgroundRightPaddingPoints != y.backgroundRightPaddingPoints),
                ("backgroundPaddingBottom", x.backgroundBottomPaddingPoints != y.backgroundBottomPaddingPoints),
                ("backgroundPaddingLeft", x.backgroundLeftPaddingPoints != y.backgroundLeftPaddingPoints),
                ("backgroundCorner", x.backgroundCornerPoints != y.backgroundCornerPoints)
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
        style.verticalAnchorName = old.verticalAnchorName
        let first = source.richRuns?.first(where: { $0.location == 0 })
        if target.text != source.text, source.richRuns != nil {
            if let first = first { style.fontName = first.fontName; style.size = first.size; style.rgba = first.rgba }
            style.takeTextEmphasis(from: first)
        }
        target.desktopStyle = style; target.opacityPercent = source.opacityPercent ?? Prefs.opacityPercent
        target.adaptiveColour = source.adaptiveColour
        target.adaptiveScopeName = source.adaptiveScopeName
        // Character ranges can only be copied verbatim to identical text.
        if target.text == source.text { target.richRuns = source.richRuns }
        else if target.richRuns != nil || source.richRuns != nil {
            let length = target.text.utf16.count
            target.richRuns = length == 0 ? [] : [DeskQuoteRichRun(location: 0, length: length,
                fontName: style.fontName, size: style.size, rgba: style.rgba, underlined: style.textUnderlined == true,
                struckThrough: style.textStruckThrough, highlightRGBA: style.activeHighlightRGBA,
                scriptLevel: style.script.storedValue)]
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
        didSet {
            guard rotation != oldValue else { return }
            Prefs.rotation = rotation; Prefs.lastRotation = Date(); recoveryDirty = true
            onRotationChange()
        }
    }
    @Published var rotationDuration = Prefs.rotationDuration {
        didSet {
            guard rotationDuration != oldValue else { return }
            Prefs.rotationDuration = rotationDuration; recoveryDirty = true
            if rotation == .custom { Prefs.lastRotation = Date(); onRotationChange() }
        }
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

    func nextRotationDelay() -> TimeInterval? {
        guard positioningID == nil, !hideAll, showMainQuote,
              quotes.contains(where: {
                  $0.id != shownID && $0.pinned != true && $0.hidden != true
                      && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else { return nil }
        return rotation.delay(since: Prefs.lastRotation, custom: rotationDuration)
    }

    func rotateIfDue() {
        if let delay = nextRotationDelay(), delay <= 0 { showNextQuote() }
    }

    func addQuote() {
        var style = DeskQuoteDesktopStyle.global
        style.fontName = resolvedDefaultQuoteFont.fontName
        style.maximumWidth = 100
        // New quotes start at full text opacity, independent of the legacy
        // global colour alpha. Preserve RGB, quote-wide opacity and old quotes.
        style.rgba = DeskQuoteDesktopStyle.rgba(from: style.color.withAlphaComponent(1))
        let quote = Quote(text: "", opacityPercent: Prefs.opacityPercent, desktopStyle: style)
        quotes.append(quote)
        if shownID == nil { shownID = quote.id }
        selectedID = quote.id
    }

    func resetQuoteFont(_ id: UUID) {
        guard let i = quotes.firstIndex(where: { $0.id == id }) else { return }
        let defaultFont = resolvedDefaultQuoteFont
        var quote = quotes[i]
        var style = quote.desktopStyle ?? .global
        style.fontName = Self.resetFontFace(from: style.fontName, to: defaultFont)
        quote.desktopStyle = style
        // Bold and italic are font traits, not separate rich-run fields.
        // Preserve supported emphasis in the chosen default family, while
        // retaining the exact ranges, sizes, colours and other attributes.
        // Gaps inherit the new base font. Resolve each distinct face once.
        if let runs = quote.richRuns {
            var faces: [String: String] = [:]
            quote.richRuns = runs.map { run in
                var updated = run
                if let cached = faces[run.fontName] {
                    updated.fontName = cached
                } else {
                    let resolved = Self.resetFontFace(from: run.fontName, to: defaultFont)
                    faces[run.fontName] = resolved
                    updated.fontName = resolved
                }
                return updated
            }
        }
        if quote != quotes[i] { quotes[i] = quote }
    }

    private static func resetFontFace(from originalName: String, to defaultFont: NSFont) -> String {
        let manager = NSFontManager.shared
        let emphasis: NSFontTraitMask = [.boldFontMask, .italicFontMask]
        let baseTraits = manager.traits(of: defaultFont).intersection(emphasis)
        guard let original = NSFont(name: originalName, size: defaultFont.pointSize) else {
            return defaultFont.fontName
        }
        let wanted = baseTraits.union(manager.traits(of: original).intersection(emphasis))
        guard wanted != baseTraits, let family = defaultFont.familyName else {
            return defaultFont.fontName
        }
        // Ask AppKit for real installed faces; never fake a trait or switch
        // to an unrelated family. Prefer a complete match and preserve the
        // user's default style if a requested variant is unavailable.
        var best = defaultFont
        func score(_ font: NSFont) -> Int {
            guard font.familyName == family else { return -1 }
            let traits = manager.traits(of: font).intersection(emphasis)
            guard traits.intersection(baseTraits) == baseTraits,
                  traits.subtracting(wanted).isEmpty else { return -1 }
            return (traits.contains(.boldFontMask) ? 1 : 0)
                + (traits.contains(.italicFontMask) ? 1 : 0)
        }
        let combined = manager.convert(defaultFont, toHaveTrait: wanted)
        if score(combined) > score(best) { best = combined }
        for order: [NSFontTraitMask] in [[.boldFontMask, .italicFontMask], [.italicFontMask, .boldFontMask]] {
            var candidate = defaultFont
            for trait in order where wanted.contains(trait) && !manager.traits(of: candidate).contains(trait) {
                let converted = manager.convert(candidate, toHaveTrait: trait)
                if score(converted) > score(candidate) { candidate = converted }
            }
            if score(candidate) > score(best) { best = candidate }
        }
        // Some families have named variants AppKit's conversion does not find.
        if manager.traits(of: best).intersection(emphasis) != wanted {
            for member in manager.availableMembers(ofFontFamily: family) ?? [] {
                guard let name = member.first as? String,
                      let candidate = NSFont(name: name, size: defaultFont.pointSize) else { continue }
                if score(candidate) > score(best) { best = candidate }
            }
        }
        return best.fontName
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

    func displayAffix(_ id: UUID, _ key: WritableKeyPath<Quote, String?>) -> Binding<String> {
        Binding(get: { self.quotes.first(where: { $0.id == id })?[keyPath: key] ?? "" },
                set: { value in
                    guard let i = self.quotes.firstIndex(where: { $0.id == id }) else { return }
                    let stored = value.isEmpty ? nil : value
                    if self.quotes[i][keyPath: key] != stored { self.quotes[i][keyPath: key] = stored }
                })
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

    func resetShadowOrGlow(_ id: UUID) {
        guard let i = quotes.firstIndex(where: { $0.id == id }) else { return }
        var style = quotes[i].desktopStyle ?? .global
        switch style.shadowMode {
        case .off: return
        case .shadow:
            style.shadowOpacityPercent = nil
            style.shadowBlurPoints = nil
            style.shadowOffsetPoints = nil
            style.shadowHorizontalPoints = nil
            style.shadowRGBA = nil
            style.shadowInheritsTextColour = nil
        case .glow:
            style.glowOpacityPercent = nil
            style.glowBlurPoints = nil
            style.glowRGBA = nil
            style.glowInheritsTextColour = nil
        }
        quotes[i].desktopStyle = style
    }

    func resetBackground(_ id: UUID) {
        guard let i = quotes.firstIndex(where: { $0.id == id }) else { return }
        var style = quotes[i].desktopStyle ?? .global
        style.backgroundRGBA = nil
        style.backgroundColourModeName = nil
        style.backgroundOpacityPercent = nil
        style.backgroundPaddingPoints = nil
        style.backgroundIndividualPaddingEnabled = nil
        style.backgroundTopPaddingPoints = nil
        style.backgroundRightPaddingPoints = nil
        style.backgroundBottomPaddingPoints = nil
        style.backgroundLeftPaddingPoints = nil
        style.backgroundCornerPoints = nil
        quotes[i].desktopStyle = style
    }

    func resetSpacing(_ id: UUID) {
        guard let i = quotes.firstIndex(where: { $0.id == id }) else { return }
        var style = quotes[i].desktopStyle ?? .global
        style.lineHeightPercent = 100
        style.letterSpacing = 0
        style.wordSpacingPoints = nil
        style.paragraphSpacingPoints = nil
        // One history entry; leave text width and other appearance untouched.
        quotes[i].desktopStyle = style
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
            if !recoveryFailed { NSLog("DeskQuote automatic recovery backup failed: %@", error.localizedDescription) }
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
    // Optional so existing version-1 exports still decode.
    var defaultQuoteFontName: String? = nil
    var rotationDuration: DeskQuoteRotationDuration? = nil

    static func capture(_ model: SettingsModel) -> Self {
        Self(quotes: model.quotes, shownID: model.shownID, showMainQuote: model.showMainQuote,
             rotation: model.rotation.rawValue, rotationOrder: model.rotationOrder.rawValue,
             lastRotation: Prefs.lastRotation, defaultsStyle: .global,
             defaultsOpacity: Prefs.opacityPercent, openAtLogin: model.openAtLogin,
             hideAll: model.hideAll, favouriteFonts: model.favouriteFonts, editorZoom: model.editorZoom,
             defaultQuoteFontName: model.defaultQuoteFontName,
             rotationDuration: model.rotationDuration)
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
            && (s.verticalAnchorName.map { DeskQuoteVerticalAnchor(rawValue: $0) != nil } ?? true)
            && valid(s.lineHeightPercent, 50...250) && valid(s.letterSpacing, -10...30)
            && valid(s.wordSpacingPoints ?? 0, 0...30)
            && valid(s.paragraphSpacingPoints ?? 0, 0...60)
            && (s.displayCaseName.map { DeskQuoteTextCase(rawValue: $0) != nil } ?? true)
            && valid(s.shadowOpacityPercent ?? 45, 0...100)
            && valid(s.shadowBlurPoints ?? 8, 0...30)
            && valid(s.shadowOffsetPoints ?? 1, -20...20)
            && valid(s.shadowHorizontalPoints ?? 0, -20...20)
            && valid(s.maxWidthPercent ?? 70, 10...100)
            && valid(s.relativeWidthPercent ?? 100, 1...100)
            && (s.shadowRGBA.map(colour) ?? true)
            && valid(s.glowOpacityPercent ?? 80, 0...100)
            && valid(s.glowBlurPoints ?? 12, 0...30)
            && (s.glowRGBA.map(colour) ?? true)
            && (s.outlineModeName.map { DeskQuoteOutlineMode(rawValue: $0) != nil } ?? true)
            && valid(s.outlineWidthPercent ?? 3, 1...30)
            && (s.outlineRGBA.map(colour) ?? true)
            && (s.hollowRGBA.map(colour) ?? true)
            && (s.backgroundRGBA.map(colour) ?? true)
            && valid(s.backgroundOpacityPercent ?? 60, 0...100)
            && (s.backgroundColourModeName.map { DeskQuoteBackgroundColourMode(rawValue: $0) != nil } ?? true)
            && valid(s.backgroundPaddingPoints ?? 12, DeskQuoteDesktopStyle.storedBackgroundPaddingLimit)
            && valid(s.backgroundTopPaddingPoints ?? 12, DeskQuoteDesktopStyle.storedBackgroundPaddingLimit)
            && valid(s.backgroundRightPaddingPoints ?? 12, DeskQuoteDesktopStyle.storedBackgroundPaddingLimit)
            && valid(s.backgroundBottomPaddingPoints ?? 12, DeskQuoteDesktopStyle.storedBackgroundPaddingLimit)
            && valid(s.backgroundLeftPaddingPoints ?? 12, DeskQuoteDesktopStyle.storedBackgroundPaddingLimit)
            && valid(s.backgroundCornerPoints ?? 8, 0...40)
            && (s.textHighlightRGBA.map(colour) ?? true)
            && DeskQuoteScript.valid(s.textScriptLevel)
        }
        guard version == 1, Set(quotes.map(\.id)).count == quotes.count,
              RotationInterval(rawValue: rotation) != nil, RotationOrder(rawValue: rotationOrder) != nil,
              (rotationDuration?.isValid ?? (rotation != "custom")),
              style(defaultsStyle), valid(defaultsOpacity, 0...100),
              valid(editorZoom ?? 1, 1...4), (favouriteFonts?.count ?? 0) <= 10000,
              (defaultQuoteFontName.map { !$0.isEmpty && $0.count <= 512 } ?? true),
              shownID == nil || quotes.contains(where: { $0.id == shownID }) else {
            throw Self.invalid("Unsupported or invalid DeskQuote backup.")
        }
        for q in quotes {
            if let s = q.desktopStyle, !style(s) { throw Self.invalid("Invalid quote appearance.") }
            if let scope = q.adaptiveScopeName, DeskQuoteAdaptiveScope(rawValue: scope) == nil {
                throw Self.invalid("Invalid automatic contrast scope.")
            }
            if let opacity = q.opacityPercent, !valid(opacity, 0...100) { throw Self.invalid("Invalid quote opacity.") }
            let length = q.text.utf16.count
            var end = 0
            for run in (q.richRuns ?? []).sorted(by: { $0.location < $1.location }) {
                guard run.location >= end, run.location <= length, run.length > 0,
                      run.length <= length - run.location, valid(run.size, 1...160),
                      !run.fontName.isEmpty, colour(run.rgba),
                      (run.highlightRGBA.map(colour) ?? true),
                      DeskQuoteScript.valid(run.scriptLevel) else { throw Self.invalid("Invalid text formatting.") }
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
        Prefs.verticalAnchor = s.verticalAnchor
        Prefs.alignment = s.alignment
        Prefs.shadow = s.shadow
        Prefs.lineHeightPercent = s.lineHeightPercent
        Prefs.letterSpacing = s.letterSpacing
        Prefs.wordSpacing = s.wordSpacing
        Prefs.paragraphSpacing = s.paragraphSpacing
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
        if let defaultQuoteFontName = defaultQuoteFontName { model.defaultQuoteFontName = defaultQuoteFontName }
        model.rotationDuration = rotationDuration ?? DeskQuoteRotationDuration()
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
    var fontName: String
    let size: Double
    let rgba: [Double]
    let underlined: Bool
    // Optional fields keep older saved quotes and version-1 backups readable.
    let struckThrough: Bool?
    let highlightRGBA: [Double]?
    let scriptLevel: Int?
}

private enum DeskQuoteRichFormatting {
    // These transient attributes belong only to the rendered/editor copy.
    // They are never persisted in Quote, exported backups or source text.
    static let scriptKey = NSAttributedString.Key("DeskQuote.ScriptLevel")
    private static let originalFontKey = NSAttributedString.Key("DeskQuote.ScriptOriginalFont")
    private static let editorFontKey = NSAttributedString.Key("DeskQuote.EditorOriginalFont")

    static func logicalFont(_ attrs: [NSAttributedString.Key: Any]) -> NSFont {
        attrs[editorFontKey] as? NSFont ?? visualBaseFont(attrs)
    }

    // Used by highlight geometry: measure the displayed font, not the saved size.
    static func visualBaseFont(_ attrs: [NSAttributedString.Key: Any]) -> NSFont {
        attrs[originalFontKey] as? NSFont ?? attrs[.font] as? NSFont ?? Prefs.font
    }

    static func editorAttributes(_ attrs: [NSAttributedString.Key: Any],
                                 font: NSFont, script: DeskQuoteScript) -> [NSAttributedString.Key: Any] {
        let visual = NSFontManager.shared.convert(font, toSize: (14.0 + 11.0) / 2.0)
        var result = scriptAttributes(attrs, font: visual, script: script)
        result[editorFontKey] = font
        return result
    }

    static func renderEditorFonts(in storage: NSMutableAttributedString) {
        guard storage.length > 0 else { return }
        var updates: [(NSRange, [NSAttributedString.Key: Any])] = []
        storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attrs, part, _ in
            // Already normalized character styles (including typing) stay intact.
            guard attrs[editorFontKey] == nil || attrs[.superscript] != nil else { return }
            updates.append((part, editorAttributes(attrs, font: logicalFont(attrs), script: script(in: attrs))))
        }
        guard !updates.isEmpty else { return }
        storage.beginEditing()
        for (range, attrs) in updates { storage.setAttributes(attrs, range: range) }
        storage.endEditing()
    }

    static func script(in attrs: [NSAttributedString.Key: Any]) -> DeskQuoteScript {
        DeskQuoteScript.resolved((attrs[scriptKey] as? NSNumber)?.intValue
            ?? (attrs[.superscript] as? NSNumber)?.intValue)
    }

    // Use native font and baseline offset attributes, rather than letting
    // AppKit choose a font-dependent superscript size. Bound displacement
    // by the original font's metrics to minimize line-height changes.
    static func scriptAttributes(_ attrs: [NSAttributedString.Key: Any],
                                 font: NSFont, script: DeskQuoteScript) -> [NSAttributedString.Key: Any] {
        var result = attrs
        result.removeValue(forKey: .superscript)
        result.removeValue(forKey: .baselineOffset)
        result.removeValue(forKey: scriptKey)
        result.removeValue(forKey: originalFontKey)
        result.removeValue(forKey: editorFontKey)
        result[.font] = font
        guard script != .normal else { return result }
        let smaller = NSFontManager.shared.convert(font, toSize: font.pointSize * 0.7)
        let offset: CGFloat
        if script == .superscripted {
            offset = min(font.pointSize * 0.30, max(0, font.ascender - smaller.ascender))
        } else {
            offset = -min(font.pointSize * 0.15, max(0, smaller.descender - font.descender))
        }
        result[.font] = smaller
        result[.baselineOffset] = NSNumber(value: Double(offset))
        result[scriptKey] = NSNumber(value: script.rawValue)
        result[originalFontKey] = font
        return result
    }

    // Convert native logical script runs to explicitly sized visual runs.
    // Already-rendered runs are left alone, so successive edits cannot shrink them.
    static func renderScripts(in storage: NSMutableAttributedString) {
        let range = NSRange(location: 0, length: storage.length)
        guard range.length > 0 else { return }
        var updates: [(NSRange, [NSAttributedString.Key: Any])] = []
        storage.enumerateAttributes(in: range) { attrs, part, _ in
            guard DeskQuoteScript.resolved((attrs[.superscript] as? NSNumber)?.intValue) != .normal else { return }
            updates.append((part, scriptAttributes(attrs, font: logicalFont(attrs), script: script(in: attrs))))
        }
        guard !updates.isEmpty else { return }
        storage.beginEditing()
        for (part, attrs) in updates { storage.setAttributes(attrs, range: part) }
        storage.endEditing()
    }

    static func renderedScripts(_ original: NSAttributedString) -> NSAttributedString {
        guard original.length > 0 else { return original }
        var found = false
        original.enumerateAttribute(.superscript, in: NSRange(location: 0, length: original.length)) { value, _, stop in
            if DeskQuoteScript.resolved((value as? NSNumber)?.intValue) != .normal {
                found = true; stop.pointee = true
            }
        }
        guard found else { return original }
        let copy = NSMutableAttributedString(attributedString: original)
        renderScripts(in: copy)
        return copy
    }

    // RTF supports native script markers, not transient editor metadata.
    // Export the original stored font size for every editor run, so
    // pasted content retains logical sizes, including sub/superscript.
    static func logicalClipboardText(_ original: NSAttributedString) -> NSAttributedString? {
        guard original.length > 0 else { return nil }
        var updates: [(NSRange, [NSAttributedString.Key: Any])] = []
        original.enumerateAttributes(in: NSRange(location: 0, length: original.length)) { attrs, part, _ in
            guard attrs[editorFontKey] != nil || attrs[originalFontKey] != nil else { return }
            let level = script(in: attrs).storedValue
            var logical = scriptAttributes(attrs, font: logicalFont(attrs), script: .normal)
            if let level = level { logical[.superscript] = NSNumber(value: level) }
            updates.append((part, logical))
        }
        guard !updates.isEmpty else { return nil }
        let copy = NSMutableAttributedString(attributedString: original)
        for (part, attrs) in updates { copy.setAttributes(attrs, range: part) }
        return copy
    }

    static func runs(from text: NSAttributedString) -> [DeskQuoteRichRun] {
        var result: [DeskQuoteRichRun] = []
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attrs, range, _ in
            let font = logicalFont(attrs)
            let color = (attrs[.foregroundColor] as? NSColor ?? Prefs.color).usingColorSpace(.sRGB)
                ?? NSColor.white
            let highlight = (attrs[.backgroundColor] as? NSColor)?.usingColorSpace(.sRGB)
            let highlightRGBA: [Double]? = highlight.flatMap { c in
                guard c.alphaComponent > 0 else { return nil }
                return [Double(c.redComponent), Double(c.greenComponent),
                        Double(c.blueComponent), Double(c.alphaComponent)]
            }
            result.append(DeskQuoteRichRun(location: range.location, length: range.length,
                fontName: font.fontName, size: Double(font.pointSize),
                rgba: [Double(color.redComponent), Double(color.greenComponent),
                       Double(color.blueComponent), Double(color.alphaComponent)],
                underlined: (attrs[.underlineStyle] as? Int ?? 0) != 0,
                struckThrough: (attrs[.strikethroughStyle] as? Int ?? 0) != 0 ? true : nil,
                highlightRGBA: highlightRGBA,
                scriptLevel: script(in: attrs).storedValue))
        }
        return result
    }

    static func text(for quote: Quote, base: [NSAttributedString.Key: Any]) -> NSAttributedString {
        // Uniform emphasis is applied only in single-style mode. Rich runs
        // remain authoritative (including unformatted gaps) in individual mode.
        let attributes = quote.richRuns == nil ? uniformAttributes(for: quote, base: base) : base
        let output = NSMutableAttributedString(string: quote.text, attributes: attributes)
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
            if run.struckThrough == true {
                output.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
            }
            if let level = DeskQuoteScript.resolved(run.scriptLevel).storedValue {
                output.addAttribute(.superscript, value: NSNumber(value: level), range: range)
            }
            if let c = run.highlightRGBA, c.count == 4,
               c.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }), c[3] > 0 {
                output.addAttribute(.backgroundColor, value: NSColor(srgbRed: CGFloat(c[0]),
                    green: CGFloat(c[1]), blue: CGFloat(c[2]), alpha: CGFloat(c[3])), range: range)
            }
        }
        return output
    }

    // Transform a desktop-only attributed copy. Equal-length characters retain
    // their exact UTF-16 attributes; expanded characters inherit the source
    // grapheme's first style. The original rich runs are never rewritten.
    static func applyingCase(_ mode: DeskQuoteTextCase, to original: NSAttributedString) -> NSAttributedString {
        guard mode != .original, original.length > 0 else { return original }
        let mapped = mode.mapping(original.string)
        // String equality is canonically equivalent; compare exact UTF-16 here.
        guard !mapped.text.utf16.elementsEqual(original.string.utf16) else { return original }
        let result = NSMutableAttributedString(string: mapped.text)
        if mapped.pieces.allSatisfy({ $0.source.length == $0.rendered.length }) {
            original.enumerateAttributes(in: NSRange(location: 0, length: original.length)) { attrs, range, _ in
                result.setAttributes(attrs, range: range)
            }
        } else {
            for piece in mapped.pieces {
                if piece.source.length == piece.rendered.length {
                    original.enumerateAttributes(in: piece.source) { attrs, range, _ in
                        let destination = NSRange(location: piece.rendered.location + range.location - piece.source.location,
                                                  length: range.length)
                        result.setAttributes(attrs, range: destination)
                    }
                } else if piece.rendered.length > 0 {
                    result.setAttributes(original.attributes(at: piece.source.location, effectiveRange: nil),
                                         range: piece.rendered)
                }
            }
        }
        return result
    }

    static func displayText(for quote: Quote, base: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let original = text(for: quote, base: base)
        guard original.length > 0 else { return original }
        let body = applyingCase((quote.desktopStyle ?? .global).displayCase, to: original)
        let prefix = quote.prefix ?? "", suffix = quote.suffix ?? ""
        guard !prefix.isEmpty || !suffix.isEmpty else { return body }
        let output = NSMutableAttributedString(string: prefix, attributes: original.attributes(at: 0, effectiveRange: nil))
        output.append(body)
        output.append(NSAttributedString(string: suffix, attributes: original.attributes(at: original.length - 1, effectiveRange: nil)))
        return output
    }

    // Apply only desktop layout attributes; the editor, stored string, and
    // UTF-16 rich run ranges stay unchanged. Add to existing letter spacing.
    static func desktopText(for quote: Quote, base: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let original = renderedScripts(displayText(for: quote, base: base))
        let extra = (quote.desktopStyle ?? .global).wordSpacing
        guard extra > 0, original.length > 0 else { return original }
        let output = NSMutableAttributedString(attributedString: original)
        let string = output.string as NSString
        // Visible inter-word space characters only; not tabs, newlines,
        // zero-width spaces or combining characters. UTF-16 indices match runs.
        for index in 0..<string.length {
            switch string.character(at: index) {
            case 0x0020, 0x00A0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000:
                let existing = (output.attribute(.kern, at: index, effectiveRange: nil) as? NSNumber)?.doubleValue ?? 0
                output.addAttribute(.kern, value: NSNumber(value: existing + extra),
                                    range: NSRange(location: index, length: 1))
            default: break
            }
        }
        return output
    }

    // Apply outline after adaptive foreground colours are resolved. Never
    // write these desktop-only attributes back to the editor or stored runs.
    static func outlinedDesktopText(_ text: NSAttributedString, appearance: DeskQuoteDesktopStyle) -> NSAttributedString {
        let width = appearance.outlineMode.strokeWidth(appearance.outlineWidth)
        guard width != 0, text.length > 0 else { return text }
        let range = NSRange(location: 0, length: text.length)
        let output = NSMutableAttributedString(attributedString: text)
        let isHollow = appearance.outlineMode == .hollow
        let inheritsTextColour = isHollow ? !appearance.hollowUsesCustomColour : !appearance.outlineUsesCustomColour
        let colour = isHollow ? appearance.hollowColour : appearance.outlineColour
        // Stroke percentages are relative to the *rendered* font in AppKit.
        // Compensate for script reduction using the original logical size.
        // Normal runs retain their exact existing stroke percentages.
        // Inherited colours keep each run's alpha; custom colours multiply it.
        text.enumerateAttributes(in: range) { attrs, part, _ in
            let logical = logicalFont(attrs).pointSize
            let rendered = (attrs[.font] as? NSFont)?.pointSize ?? logical
            let ratio = rendered > 0 ? Double(logical / rendered) : 1
            let foreground = attrs[.foregroundColor] as? NSColor ?? .white
            let stroke = inheritsTextColour ? foreground
                : colour.withAlphaComponent(colour.alphaComponent * foreground.alphaComponent)
            output.addAttribute(.strokeWidth, value: NSNumber(value: width * ratio), range: part)
            output.addAttribute(.strokeColor, value: stroke, range: part)
        }
        return output
    }

    // Both surfaces share the exact fonts, strings and paragraph layout. The
    // highlight-only surface contains invisible glyphs and no glyph effects.
    static func highlightLayers(for text: NSAttributedString) -> (highlight: NSAttributedString, glyphs: NSAttributedString)? {
        let range = NSRange(location: 0, length: text.length)
        guard range.length > 0 else { return nil }
        var hasHighlight = false
        text.enumerateAttribute(.backgroundColor, in: range) { value, _, stop in
            if let colour = value as? NSColor, colour.alphaComponent > 0 {
                hasHighlight = true
                stop.pointee = true
            }
        }
        guard hasHighlight else { return nil }
        let highlight = NSMutableAttributedString(attributedString: text)
        highlight.addAttribute(.foregroundColor, value: NSColor.clear, range: range)
        for key: NSAttributedString.Key in [.underlineStyle, .strikethroughStyle, .shadow, .strokeWidth, .strokeColor] {
            highlight.removeAttribute(key, range: range)
        }
        let glyphs = NSMutableAttributedString(attributedString: text)
        glyphs.removeAttribute(.backgroundColor, range: range)
        return (highlight, glyphs)
    }

    static func uniformAttributes(for quote: Quote, base: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        var attributes = base
        let style = quote.desktopStyle ?? .global
        if style.textUnderlined == true { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if style.textStruckThrough == true { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if style.activeHighlightRGBA != nil { attributes[.backgroundColor] = style.highlightColour }
        if let level = style.script.storedValue { attributes[.superscript] = NSNumber(value: level) }
        return attributes
    }

    static func editorBase(for quote: Quote) -> [NSAttributedString.Key: Any] {
        let base: [NSAttributedString.Key: Any] = [.font: quote.desktopStyle?.font ?? Prefs.font,
                .foregroundColor: quote.desktopStyle?.color ?? Prefs.color]
        // Empty rich editors still need the uniform typing style when first opened.
        return quote.text.isEmpty ? uniformAttributes(for: quote, base: base) : base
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
        let text = DeskQuoteRichFormatting.desktopText(for: original, base: attributes)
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
private enum DeskQuoteEditorCanvas {
    // Both editing modes use the same stable, appearance-specific background.
    static func background(dark: Bool) -> NSColor {
        let white: CGFloat = dark ? 0.16 : 0.92
        return NSColor(srgbRed: white, green: white, blue: white, alpha: 1)
    }
}

private final class DeskQuoteEditorScrollView: NSScrollView {
    private var sizingDocument = false

    func updateCanvasAppearance() {
        guard let editor = documentView as? NSTextView else { return }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let background = DeskQuoteEditorCanvas.background(dark: dark)
        backgroundColor = background
        editor.backgroundColor = background
        editor.insertionPointColor = dark ? .white : .black
        horizontalScroller?.knobStyle = dark ? .light : .dark
        verticalScroller?.knobStyle = dark ? .light : .dark
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateCanvasAppearance()
    }

    // Reset only when opening the editor or changing zoom; ordinary scrolling
    // and editing must never snap the viewport back to the beginning.
    func setEditorMagnification(_ value: CGFloat) {
        // At normal zoom the document tracks the actual viewport width.
        // Horizontal panning is only useful when zoom magnifies the canvas.
        hasHorizontalScroller = value > 1.001
        magnification = value
        resetViewport()
    }

    func resetViewport() {
        layoutSubtreeIfNeeded()
        scrollToDocumentStart()
        // AppKit may retile after magnification or initial attachment.
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.window != nil else { return }
            self.layoutSubtreeIfNeeded()
            self.scrollToDocumentStart()
        }
    }

    private func scrollToDocumentStart() {
        guard let document = documentView else { return }
        let clip = contentView
        let rect = document.frame
        var bounds = clip.bounds
        bounds.origin = NSPoint(x: rect.minX, y: clip.isFlipped ? rect.minY : rect.maxY - bounds.height)
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        reflectScrolledClipView(clip)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            updateCanvasAppearance()
            resetViewport()
        }
    }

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

// NSColorPanel is shared by the application's colour wells. Reassert alpha
// support on every activation and keep one well active at a time.
private final class DeskQuoteAlphaColourWell: NSColorWell {
    override func activate(_ exclusive: Bool) {
        supportsAlpha = true
        NSColorPanel.shared.showsAlpha = true
        super.activate(true)
        NSColorPanel.shared.showsAlpha = true
    }
}

// Preserve TextKit's horizontal background rectangles (including ligatures
// and bidi layout), but give persistent highlights a common vertical band
// on visual lines containing raised/lowered characters. Selection and marked
// text fills are left to AppKit. No font or storage attributes are rewritten.
private final class DeskQuoteScriptHighlightLayout: NSLayoutManager {
    private struct Band {
        let characters: NSRange
        let rect: NSRect
        let line: NSRect
    }
    private var bands: [Band] = []

    static func needed(for text: NSAttributedString) -> Bool {
        guard text.length > 0 else { return false }
        let range = NSRange(location: 0, length: text.length)
        var hasScript = false, hasHighlight = false
        text.enumerateAttributes(in: range) { attrs, _, stop in
            hasScript = hasScript || DeskQuoteRichFormatting.script(in: attrs) != .normal
            hasHighlight = hasHighlight || ((attrs[.backgroundColor] as? NSColor)?.alphaComponent ?? 0) > 0
            if hasScript && hasHighlight { stop.pointee = true }
        }
        return hasScript && hasHighlight
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        bands.removeAll(keepingCapacity: true)
        if let storage = textStorage, glyphsToShow.length > 0, Self.needed(for: storage) {
            enumerateLineFragments(forGlyphRange: glyphsToShow) { line, used, _, glyphs, _ in
                guard glyphs.length > 0, used.height > 0 else { return }
                let chars = self.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                guard chars.length > 0, NSMaxRange(chars) <= storage.length else { return }
                var scripted = false, highlighted = false
                var ascent: CGFloat = 0, descent: CGFloat = 0
                var normalIndex: Int?
                storage.enumerateAttributes(in: chars) { attrs, part, _ in
                    let script = DeskQuoteRichFormatting.script(in: attrs)
                    scripted = scripted || script != .normal
                    highlighted = highlighted || ((attrs[.backgroundColor] as? NSColor)?.alphaComponent ?? 0) > 0
                    let font = DeskQuoteRichFormatting.visualBaseFont(attrs)
                    // Use the displayed font's natural line band, not the
                    // paragraph's additional line/paragraph spacing.
                    let height = self.defaultLineHeight(for: font)
                    let above = self.defaultBaselineOffset(for: font)
                    ascent = max(ascent, above)
                    descent = max(descent, height - above)
                    if script == .normal && normalIndex == nil { normalIndex = part.location }
                }
                guard scripted, highlighted else { return }
                var band = used
                if let index = normalIndex {
                    let glyph = self.glyphIndexForCharacter(at: index)
                    if NSLocationInRange(glyph, glyphs) {
                        let baseline = line.minY + self.location(forGlyphAt: glyph).y
                        let top = max(used.minY, baseline - ascent)
                        let bottom = min(used.maxY, baseline + descent)
                        if bottom > top { band.origin.y = top; band.size.height = bottom - top }
                    }
                }
                self.bands.append(Band(characters: chars,
                    rect: band.offsetBy(dx: origin.x, dy: origin.y),
                    line: used.offsetBy(dx: origin.x, dy: origin.y)))
            }
        }
        defer { bands.removeAll(keepingCapacity: true) }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    override func fillBackgroundRectArray(_ rectArray: UnsafePointer<NSRect>, count rectCount: Int,
                                          forCharacterRange charRange: NSRange, color: NSColor) {
        guard !bands.isEmpty, rectCount > 0, let storage = textStorage,
              charRange.location != NSNotFound, charRange.length > 0,
              charRange.location < storage.length,
              charRange.length <= storage.length - charRange.location else {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }
        // The callback is also used for selection and marked-text decoration.
        // Only adjust a fill matching the actual stored background colour.
        if let editor = firstTextView,
           (editor.hasMarkedText() && NSIntersectionRange(editor.markedRange(), charRange).length > 0)
            || (color.isEqual(NSColor.selectedTextBackgroundColor) &&
                editor.selectedRanges.contains { NSIntersectionRange($0.rangeValue, charRange).length > 0 }) {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }
        var persistent = true
        storage.enumerateAttribute(.backgroundColor, in: charRange) { value, _, stop in
            if let saved = value as? NSColor, saved.isEqual(color) { return }
            persistent = false; stop.pointee = true
        }
        guard persistent else {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }
        var rects = Array(UnsafeBufferPointer(start: rectArray, count: rectCount))
        for i in rects.indices {
            let original = rects[i]
            // Match the visual line, not the character's displaced baseline.
            let matching = bands.filter { NSIntersectionRange($0.characters, charRange).length > 0
                && original.maxY > $0.line.minY && original.minY < $0.line.maxY }
            guard let nearest = matching.min(by: {
                abs($0.line.midY - original.midY) < abs($1.line.midY - original.midY)
            }) else { continue }
            rects[i].origin.y = nearest.rect.minY
            rects[i].size.height = nearest.rect.height
        }
        rects.withUnsafeBufferPointer { buffer in
            if let pointer = buffer.baseAddress {
                super.fillBackgroundRectArray(pointer, count: buffer.count, forCharacterRange: charRange, color: color)
            }
        }
    }

    // Both desktop surfaces and the drag handle use identical TextKit geometry
    // for script highlights. Never change the label's Auto Layout constraints.
    @discardableResult
    static func draw(_ text: NSAttributedString, in rect: NSRect,
                     flipped: Bool, backgroundOnly: Bool) -> Bool {
        guard text.length > 0, rect.width > 0, rect.height > 0,
              let context = NSGraphicsContext.current else { return false }
        let storage = NSTextStorage(attributedString: text)
        defer { withExtendedLifetime(storage) {} }
        let layout = DeskQuoteScriptHighlightLayout()
        let container = NSTextContainer(containerSize: NSSize(width: rect.width, height: 1_000_000))
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        let glyphs = layout.glyphRange(for: container)
        guard glyphs.length > 0 else { return false }
        NSGraphicsContext.saveGraphicsState()
        defer {
            NSGraphicsContext.current = context
            NSGraphicsContext.restoreGraphicsState()
        }
        let cg = context.cgContext
        cg.translateBy(x: rect.minX, y: flipped ? rect.minY : rect.maxY)
        if !flipped { cg.scaleBy(x: 1, y: -1) }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        if backgroundOnly { layout.drawBackground(forGlyphRange: glyphs, at: .zero) }
        else { layout.drawGlyphs(forGlyphRange: glyphs, at: .zero) }
        return true
    }
}

private final class DeskQuoteScriptTextView: NSTextView {
    var uniformMode = false

    override func paste(_ sender: Any?) {
        if uniformMode { pasteAsPlainText(sender) }
        else { super.paste(sender) }
    }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if type == .rtf || type == .rtfd,
           let storage = textStorage, selectedRange().length > 0,
           selectedRange().location <= storage.length,
           selectedRange().length <= storage.length - selectedRange().location,
           let logical = DeskQuoteRichFormatting.logicalClipboardText(storage.attributedSubstring(from: selectedRange())) {
            let documentType: NSAttributedString.DocumentType = type == .rtf ? .rtf : .rtfd
            if let data = try? logical.data(from: NSRange(location: 0, length: logical.length),
                                            documentAttributes: [.documentType: documentType]) {
                return pboard.setData(data, forType: type)
            }
        }
        return super.writeSelection(to: pboard, type: type)
    }
}

// A native push-on/push-off control with quiet formatting-tool chrome.
private final class DeskQuoteFormattingButton: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        if state != .off {
            NSColor.controlAccentColor.withAlphaComponent(0.30).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4).fill()
        }
        super.draw(dirtyRect)
    }
}

private struct DeskQuoteRichEditor: NSViewRepresentable {
    @ObservedObject var model: SettingsModel
    let id: UUID

    func makeCoordinator() -> Coordinator { Coordinator(model: model, id: id) }
    func makeNSView(context: Context) -> NSView { context.coordinator.makeView() }
    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.loadIfNeeded() }
    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.invalidate()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let model: SettingsModel
        let id: UUID
        private var lastQuote: Quote?
        private var loading = false
        private var active = true
        private var formattingKeyMonitor: Any?
        private let family = NSButton(title: "Font…", target: nil, action: nil)
        private let zoom = NSPopUpButton(frame: .zero, pullsDown: false)
        private weak var editorScroll: DeskQuoteEditorScrollView?
        private let style = NSPopUpButton(frame: .zero, pullsDown: false)
        private let size = NSTextField(string: "")
        private let sizeSlider = DeskQuoteWholeStepSlider(value: 20, minValue: 1, maxValue: 160, target: nil, action: nil)
        private let colourMode = NSPopUpButton(frame: .zero, pullsDown: false)
        private let color = DeskQuoteAlphaColourWell(frame: .zero)
        private let selectionOpacity = DeskQuoteWholeStepSlider(value: 100, minValue: 0, maxValue: 100, target: nil, action: nil)
        private let selectionOpacityField = NSTextField(string: "100.0")
        private var textView: NSTextView!
        private var boldButton: NSButton!
        private var italicButton: NSButton!
        private var underlineButton: NSButton!
        private var strikethroughButton: NSButton!
        private var highlightButton: NSButton!
        private var subscriptButton: NSButton!
        private var superscriptButton: NSButton!
        private let highlightColour = DeskQuoteAlphaColourWell(frame: .zero)
        private var displayedFamily = ""

        init(model: SettingsModel, id: UUID) {
            self.model = model
            self.id = id
            super.init()
        }

        func deactivateColourWells() {
            if color.isActive { color.deactivate() }
            if highlightColour.isActive { highlightColour.deactivate() }
        }

        func invalidate() {
            // The view is no longer an editor for the model. Colour-panel
            // callbacks or selection changes must not write back stale data.
            active = false
            textView?.delegate = nil
            if let monitor = formattingKeyMonitor {
                NSEvent.removeMonitor(monitor)
                formattingKeyMonitor = nil
            }
            deactivateColourWells()
            color.target = nil
            highlightColour.target = nil
        }

        private func button(_ title: String, _ action: Selector, help: String) -> NSButton {
            let b = DeskQuoteFormattingButton(frame: .zero)
            b.title = title
            b.target = self; b.action = action
            b.isBordered = false
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            b.setButtonType(.pushOnPushOff)
            b.widthAnchor.constraint(equalToConstant: 24).isActive = true
            b.heightAnchor.constraint(equalToConstant: 23).isActive = true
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
            family.widthAnchor.constraint(greaterThanOrEqualToConstant: 82).isActive = true
            family.widthAnchor.constraint(lessThanOrEqualToConstant: 150).isActive = true
            style.widthAnchor.constraint(greaterThanOrEqualToConstant: 72).isActive = true
            style.widthAnchor.constraint(lessThanOrEqualToConstant: 112).isActive = true
            family.controlSize = .small; style.controlSize = .small; zoom.controlSize = .small
            for control in [family as NSControl, style, zoom, size, colourMode, selectionOpacityField] {
                control.font = .systemFont(ofSize: 11)
            }
            family.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            style.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            family.setAccessibilityLabel("Font family")
            style.setAccessibilityLabel("Font style")
            zoom.addItems(withTitles: ["100%", "150%", "200%", "300%", "400%"])
            zoom.target = self; zoom.action = #selector(changeZoom(_:))
            zoom.toolTip = "Editor zoom only — desktop size is unchanged"
            zoom.setAccessibilityLabel("Editor zoom")
            zoom.selectItem(withTitle: "\(Int(model.editorZoom * 100))%")
            boldButton = button("B", #selector(toggleBold(_:)), help: "Toggle bold (⌘B)")
            boldButton.font = NSFont.boldSystemFont(ofSize: 11)
            italicButton = button("I", #selector(toggleItalic(_:)), help: "Toggle italic (⌘I)")
            italicButton.font = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 11), toHaveTrait: .italicFontMask)
            underlineButton = button("U", #selector(toggleUnderline(_:)), help: "Toggle underline (⌘U)")
            underlineButton.attributedTitle = NSAttributedString(string: "U", attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue])
            strikethroughButton = button("S", #selector(toggleStrikethrough(_:)), help: "Toggle strikethrough (⇧⌘X)")
            strikethroughButton.attributedTitle = NSAttributedString(string: "S", attributes: [.strikethroughStyle: NSUnderlineStyle.single.rawValue])
            strikethroughButton.allowsMixedState = true
            highlightButton = button("H", #selector(toggleHighlight(_:)), help: "Toggle highlighting")
            if let image = NSImage(systemSymbolName: "highlighter", accessibilityDescription: "Highlight") {
                highlightButton.image = image
                highlightButton.imagePosition = .imageOnly
            }
            highlightButton.allowsMixedState = true
            subscriptButton = button("X₂", #selector(toggleSubscript(_:)), help: "Subscript (⌃⌘−)")
            superscriptButton = button("X²", #selector(toggleSuperscript(_:)), help: "Superscript (⌃⇧⌘+)")
            for b in [subscriptButton!, superscriptButton!] {
                b.controlSize = .small
                b.allowsMixedState = true
            }
            highlightColour.target = self
            highlightColour.action = #selector(changeHighlightColour(_:))
            highlightColour.toolTip = "Highlight colour of selected text, or the entire quote"
            highlightColour.setAccessibilityLabel("Highlight colour")
            highlightColour.colorWellStyle = .default
            highlightColour.supportsAlpha = true
            highlightColour.color = NSColor(srgbRed: 1, green: 0.82, blue: 0.2, alpha: 0.45)
            highlightColour.widthAnchor.constraint(equalToConstant: 26).isActive = true
            highlightColour.heightAnchor.constraint(equalToConstant: 20).isActive = true
            size.alignment = .right
            size.setAccessibilityLabel("Font size in points")
            size.target = self
            size.action = #selector(changeSize(_:))
            size.toolTip = "Size of selected text, or the entire quote; press Return"
            size.widthAnchor.constraint(equalToConstant: 40).isActive = true
            size.controlSize = .small
            color.target = self
            color.action = #selector(changeColour(_:))
            color.toolTip = "Colour of selected text, or the entire quote"
            color.setAccessibilityLabel("Text colour")
            color.colorWellStyle = .default
            color.supportsAlpha = true
            color.widthAnchor.constraint(equalToConstant: 22).isActive = true
            color.heightAnchor.constraint(equalToConstant: 20).isActive = true
            let tools = NSStackView(views: [boldButton, italicButton, underlineButton, strikethroughButton,
                                          subscriptButton, superscriptButton,
                                          highlightButton, highlightColour])
            tools.orientation = .horizontal
            tools.spacing = 3
            tools.alignment = .centerY

            selectionOpacity.target = self
            selectionOpacity.action = #selector(changeSelectionOpacity(_:))
            selectionOpacity.isContinuous = true
            selectionOpacity.numberOfTickMarks = 0
            selectionOpacity.allowsTickMarkValuesOnly = false
            selectionOpacity.toolTip = "Set selected text to one opacity, or all text if nothing is selected. To fade the whole quote without changing its styles, use Quote opacity in Effects."
            selectionOpacity.setAccessibilityLabel("Text colour opacity")
            selectionOpacity.widthAnchor.constraint(equalToConstant: 46).isActive = true
            selectionOpacity.controlSize = .mini
            selectionOpacity.setContentHuggingPriority(.defaultLow, for: .horizontal)
            selectionOpacityField.target = self
            selectionOpacityField.action = #selector(changeSelectionOpacityField(_:))
            selectionOpacityField.alignment = .right
            selectionOpacityField.widthAnchor.constraint(equalToConstant: 37).isActive = true
            selectionOpacityField.controlSize = .small
            selectionOpacityField.setAccessibilityLabel("Text colour opacity percent")
            colourMode.addItems(withTitles: ["Custom", "Adaptive"])
            colourMode.target = self; colourMode.action = #selector(changeTextColourMode(_:))
            colourMode.controlSize = .small
            colourMode.widthAnchor.constraint(equalToConstant: 78).isActive = true
            colourMode.setAccessibilityLabel("Text colour mode")
            colourMode.toolTip = "Adaptive uses black or white for desktop readability; Custom restores saved text colours."
            let colourGroup = NSStackView(views: [NSTextField(labelWithString: "Colour"), color, colourMode])
            let opacityGroup = NSStackView(views: [NSTextField(labelWithString: "Opacity"), selectionOpacity,
                selectionOpacityField, NSTextField(labelWithString: "%")])
            for group in [colourGroup, opacityGroup] {
                group.orientation = .horizontal
                group.alignment = .centerY
                group.spacing = 3
                group.setContentHuggingPriority(.required, for: .horizontal)
            }
            let colourGap = NSView()
            colourGap.widthAnchor.constraint(greaterThanOrEqualToConstant: 10).isActive = true
            colourGap.setContentHuggingPriority(.defaultLow, for: .horizontal)
            colourGap.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let colourTools = NSStackView(views: [colourGroup, colourGap, opacityGroup])
            colourTools.orientation = .horizontal
            colourTools.alignment = .centerY
            colourTools.spacing = 0

            sizeSlider.target = self
            sizeSlider.action = #selector(changeSizeSlider(_:))
            sizeSlider.isContinuous = true
            sizeSlider.controlSize = .mini
            sizeSlider.setAccessibilityLabel("Font size")
            sizeSlider.widthAnchor.constraint(equalToConstant: 56).isActive = true
            sizeSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let fonts = NSStackView(views: [family, style, size, NSTextField(labelWithString: "pt"), sizeSlider])
            fonts.orientation = .horizontal; fonts.alignment = .centerY; fonts.spacing = 4
            for label in (colourGroup.views + opacityGroup.views + fonts.views).compactMap({ $0 as? NSTextField }) where !label.isEditable {
                label.font = .systemFont(ofSize: 11)
                label.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
            let toolbar = NSStackView(views: [fonts, tools, colourTools])
            toolbar.orientation = .vertical; toolbar.alignment = .leading
            toolbar.spacing = DeskQuoteWorkspaceMetrics.rowGap
            for row in [fonts, tools, colourTools] {
                row.heightAnchor.constraint(equalToConstant: DeskQuoteWorkspaceMetrics.rowHeight).isActive = true
            }
            fonts.widthAnchor.constraint(lessThanOrEqualTo: toolbar.widthAnchor).isActive = true
            colourTools.widthAnchor.constraint(equalTo: fonts.widthAnchor).isActive = true
            tools.widthAnchor.constraint(lessThanOrEqualTo: toolbar.widthAnchor).isActive = true
            let zoomLabel = NSTextField(labelWithString: "Zoom")
            zoomLabel.font = .systemFont(ofSize: 11)
            zoomLabel.textColor = .secondaryLabelColor
            zoom.widthAnchor.constraint(equalToConstant: 65).isActive = true
            let clear = NSButton(title: "Clear formatting", target: self, action: #selector(clearQuoteFormatting(_:)))
            clear.bezelStyle = .rounded
            clear.controlSize = .small
            clear.font = .systemFont(ofSize: 11)
            clear.toolTip = "Clear character formatting from the entire quote, keeping its text, font, size and quote-wide effects."
            clear.setAccessibilityLabel("Clear formatting")
            let reset = NSButton(title: "Reset font", target: self, action: #selector(resetQuoteFont(_:)))
            reset.bezelStyle = .rounded
            reset.controlSize = .small
            reset.font = .systemFont(ofSize: 11)
            reset.toolTip = "Restore the default font family, preserving supported bold and italic styles and other formatting."
            reset.setAccessibilityLabel("Reset font")
            let footer = NSStackView(views: [zoomLabel, zoom, clear, reset])
            footer.orientation = .horizontal; footer.alignment = .centerY; footer.spacing = 4

            let scroll = DeskQuoteEditorScrollView(frame: .zero)
            editorScroll = scroll
            scroll.borderType = .noBorder
            // Keep draggable legacy bars whenever content overflows.
            scroll.scrollerStyle = .legacy
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = model.editorZoom > 1.001
            scroll.autohidesScrollers = true
            let editor = DeskQuoteScriptTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
            // Accessing the legacy layout manager selects TextKit 1 when needed.
            if editor.layoutManager != nil {
                editor.textContainer?.replaceLayoutManager(DeskQuoteScriptHighlightLayout())
            }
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
            // Quote edits already enter SettingsModel's bounded history.
            // Do not also register native undo actions against a transient
            // text view which can be replaced when the inspector changes.
            textView.allowsUndo = false
            textView.usesFontPanel = false
            textView.textContainerInset = NSSize(width: 8, height: 8)
            textView.delegate = self
            scroll.drawsBackground = true
            // Match the single-style editor canvas regardless of text colour.
            scroll.updateCanvasAppearance()
            let toolbarSurface = NSBox()
            toolbarSurface.boxType = .custom
            toolbarSurface.titlePosition = .noTitle
            toolbarSurface.cornerRadius = 6
            toolbarSurface.borderWidth = 0
            toolbarSurface.fillColor = .clear
            let editorSurface = NSBox()
            editorSurface.boxType = .custom
            editorSurface.titlePosition = .noTitle
            editorSurface.cornerRadius = 6
            editorSurface.borderWidth = 1
            editorSurface.borderColor = .separatorColor
            editorSurface.fillColor = .controlBackgroundColor
            let editorRule = NSBox(); editorRule.boxType = .separator
            for v in [toolbarSurface as NSView, toolbar as NSView, editorSurface as NSView,
                      scroll as NSView, editorRule as NSView, footer as NSView] {
                v.translatesAutoresizingMaskIntoConstraints = false
                root.addSubview(v)
            }
            NSLayoutConstraint.activate([
                toolbarSurface.topAnchor.constraint(equalTo: root.topAnchor),
                toolbarSurface.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                toolbarSurface.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                toolbarSurface.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 4),
                toolbar.topAnchor.constraint(equalTo: toolbarSurface.topAnchor),
                toolbar.leadingAnchor.constraint(equalTo: toolbarSurface.leadingAnchor),
                toolbar.trailingAnchor.constraint(lessThanOrEqualTo: toolbarSurface.trailingAnchor, constant: -4),
                editorSurface.topAnchor.constraint(equalTo: toolbarSurface.bottomAnchor, constant: 8),
                editorSurface.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                editorSurface.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                editorSurface.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                scroll.topAnchor.constraint(equalTo: editorSurface.topAnchor, constant: 1),
                scroll.leadingAnchor.constraint(equalTo: editorSurface.leadingAnchor, constant: 1),
                scroll.trailingAnchor.constraint(equalTo: editorSurface.trailingAnchor, constant: -1),
                scroll.bottomAnchor.constraint(equalTo: editorRule.topAnchor),
                scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
                editorRule.leadingAnchor.constraint(equalTo: editorSurface.leadingAnchor, constant: 1),
                editorRule.trailingAnchor.constraint(equalTo: editorSurface.trailingAnchor, constant: -1),
                editorRule.heightAnchor.constraint(equalToConstant: 1),
                editorRule.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -4),
                footer.leadingAnchor.constraint(equalTo: editorSurface.leadingAnchor, constant: 7),
                footer.bottomAnchor.constraint(equalTo: editorSurface.bottomAnchor, constant: -4),
                footer.trailingAnchor.constraint(lessThanOrEqualTo: editorSurface.trailingAnchor, constant: -7)
            ])
            loadIfNeeded()
            // App-local only: catch exact formatting key equivalents before
            // SwiftUI/AppKit menu or responder dispatch can consume them.
            // One monitor per live editor; weak capture and explicit teardown.
            if formattingKeyMonitor == nil {
                formattingKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard self?.handleFormattingShortcut(event) == true else { return event }
                    return nil
                }
            }
            return root
        }

        @objc private func resetQuoteFont(_ sender: Any?) {
            guard active else { return }
            model.resetQuoteFont(id)
        }

        @objc private func clearQuoteFormatting(_ sender: Any?) {
            guard active, let index = model.quotes.firstIndex(where: { $0.id == id }) else { return }
            var q = model.quotes[index]
            var base = q.desktopStyle ?? .global
            // Use the actual first character's font, face and size, not the
            // potentially stale single-style base. Clear only character styling;
            // keep quote-wide appearance, placement and opacity intact.
            if let first = q.richRuns?.first(where: { $0.location == 0 }) {
                base.fontName = first.fontName
                base.size = first.size
            }
            base.rgba = [1, 1, 1, 1]
            base.clearTextEmphasis()
            q.desktopStyle = base
            if q.richRuns != nil {
                let plain = NSAttributedString(string: q.text, attributes: DeskQuoteRichFormatting.editorBase(for: q))
                q.richRuns = DeskQuoteRichFormatting.runs(from: plain)
            }
            if model.quotes[index] != q { model.quotes[index] = q }
        }

        private var uniform: Bool {
            model.quotes.first(where: { $0.id == id })?.richRuns == nil
        }

        private func uniformAttributes(_ quote: Quote) -> [NSAttributedString.Key: Any] {
            let attrs = DeskQuoteRichFormatting.uniformAttributes(for: quote,
                base: DeskQuoteRichFormatting.editorBase(for: quote))
            return DeskQuoteRichFormatting.editorAttributes(attrs,
                font: DeskQuoteRichFormatting.logicalFont(attrs), script: DeskQuoteRichFormatting.script(in: attrs))
        }

        func loadIfNeeded() {
            guard active, let tv = textView,
                  let quote = model.quotes.first(where: { $0.id == id }) else { return }
            syncTextColourMode(quote.adaptsTextColour)
            (tv as? DeskQuoteScriptTextView)?.uniformMode = quote.richRuns == nil
            if let scroll = editorScroll, abs(Double(scroll.magnification) - model.editorZoom) > 0.001 {
                scroll.setEditorMagnification(CGFloat(model.editorZoom))
                zoom.selectItem(withTitle: "\(Int(model.editorZoom * 100))%")
            }
            if let previous = lastQuote, previous.text == quote.text,
               previous.richRuns == quote.richRuns,
               (quote.richRuns == nil || quote.text.isEmpty
                    ? previous.desktopStyle?.fontName == quote.desktopStyle?.fontName
                    && previous.desktopStyle?.size == quote.desktopStyle?.size
                    && previous.desktopStyle?.rgba == quote.desktopStyle?.rgba
                    && previous.desktopStyle?.textUnderlined == quote.desktopStyle?.textUnderlined
                    && previous.desktopStyle?.textStruckThrough == quote.desktopStyle?.textStruckThrough
                    && previous.desktopStyle?.textScriptLevel == quote.desktopStyle?.textScriptLevel
                    && previous.desktopStyle?.activeHighlightRGBA == quote.desktopStyle?.activeHighlightRGBA : true) {
                lastQuote = quote
                return
            }
            loading = true
            defer { loading = false }
            let firstLoad = lastQuote == nil
            let previousSelection = tv.selectedRange()
            deactivateColourWells()
            lastQuote = quote
            let buffer = NSMutableAttributedString(attributedString:
                DeskQuoteRichFormatting.text(for: quote, base: DeskQuoteRichFormatting.editorBase(for: quote)))
            DeskQuoteRichFormatting.renderEditorFonts(in: buffer)
            tv.textStorage?.setAttributedString(buffer)
            let location = firstLoad ? 0 : min(previousSelection.location, buffer.length)
            let length = firstLoad ? 0 : min(previousSelection.length, buffer.length - location)
            tv.setSelectedRange(NSRange(location: location, length: length))
            tv.typingAttributes = buffer.length > 0
                ? buffer.attributes(at: min(location, buffer.length - 1), effectiveRange: nil)
                : uniformAttributes(quote)
            syncControls()
        }

        private func save() {
            guard active, !loading, let storage = textView?.textStorage,
                  let index = model.quotes.firstIndex(where: { $0.id == id }) else { return }
            var quote = model.quotes[index]
            quote.text = storage.string
            if quote.richRuns != nil { quote.richRuns = DeskQuoteRichFormatting.runs(from: storage) }
            lastQuote = quote
            if model.quotes[index] != quote { model.quotes[index] = quote }
        }

        func textDidChange(_ notification: Notification) {
            guard active, !loading, let storage = textView.textStorage,
                  let quote = model.quotes.first(where: { $0.id == id }) else { return }
            loading = true
            if quote.richRuns == nil {
                // Clipboard, drag-in and typing cannot introduce extra styles in
                // whole-quote mode. Keep the selected quote's existing appearance.
                let attrs = uniformAttributes(quote)
                if storage.length > 0 {
                    storage.setAttributes(attrs, range: NSRange(location: 0, length: storage.length))
                }
                textView.typingAttributes = attrs
            } else {
                DeskQuoteRichFormatting.renderEditorFonts(in: storage)
            }
            loading = false
            save(); syncControls()
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard active, !loading else { return }
            let selection = textView.selectedRange()
            if selection.length == 0, !textView.hasMarkedText(),
               let storage = textView.textStorage, storage.length > 0 {
                let location = min(max(0, selection.location - 1), storage.length - 1)
                textView.typingAttributes = storage.attributes(at: location, effectiveRange: nil)
            }
            syncControls()
        }

        private var currentAttributes: [NSAttributedString.Key: Any] {
            let range = textView.selectedRange()
            if let storage = textView.textStorage, storage.length > 0 {
                let start = range.length > 0 ? min(range.location, storage.length - 1) : 0
                return storage.attributes(at: start, effectiveRange: nil)
            }
            return textView.typingAttributes
        }
        private var currentFont: NSFont { DeskQuoteRichFormatting.logicalFont(currentAttributes) }

        private func syncControls() {
            guard active, textView != nil else { return }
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
            if size.currentEditor() == nil { size.stringValue = Self.formatted(Double(font.pointSize)) }
            sizeSlider.doubleValue = Double(font.pointSize)
            let adaptive = model.quotes.first(where: { $0.id == id })?.adaptsTextColour == true
            syncTextColourMode(adaptive)
            let currentColour = currentAttributes[.foregroundColor] as? NSColor ?? Prefs.color
            if !color.isActive { color.color = currentColour }
            let alpha = Double(currentColour.alphaComponent) * 100
            selectionOpacity.doubleValue = alpha
            if selectionOpacityField.currentEditor() == nil {
                selectionOpacityField.stringValue = Self.formatted(alpha)
            }
            let traits = NSFontManager.shared.traits(of: font)
            boldButton.state = traits.contains(.boldFontMask) ? .on : .off
            italicButton.state = traits.contains(.italicFontMask) ? .on : .off
            underlineButton.state = (currentAttributes[.underlineStyle] as? Int ?? 0) != 0 ? .on : .off
            strikethroughButton.isEnabled = true
            highlightButton.isEnabled = true
            highlightColour.isEnabled = true
            subscriptButton.isEnabled = true
            superscriptButton.isEnabled = true
            subscriptButton.state = formattingState(.superscript) { ($0 as? NSNumber)?.intValue == -1 }
            superscriptButton.state = formattingState(.superscript) { ($0 as? NSNumber)?.intValue == 1 }
            strikethroughButton.state = formattingState(.strikethroughStyle) { ($0 as? Int ?? 0) != 0 }
            highlightButton.state = formattingState(.backgroundColor) { (($0 as? NSColor)?.alphaComponent ?? 0) > 0 }
            if !highlightColour.isActive {
                if let c = currentAttributes[.backgroundColor] as? NSColor, c.alphaComponent > 0 {
                    highlightColour.color = c
                } else if uniform, let quote = model.quotes.first(where: { $0.id == id }) {
                    highlightColour.color = (quote.desktopStyle ?? .global).highlightColour
                }
            }
        }

        // Mixed selections display a mixed state. Toggling them applies the
        // attribute to the entire selection; toggling a fully styled range clears it.
        private func formattingState(_ key: NSAttributedString.Key,
                                     isOn: (Any?) -> Bool) -> NSControl.StateValue {
            let effectiveKey = key == .superscript ? DeskQuoteRichFormatting.scriptKey : key
            if uniform || (textView.textStorage?.length ?? 0) == 0 {
                return isOn(currentAttributes[effectiveKey]) ? .on : .off
            }
            guard let storage = textView.textStorage else { return .off }
            let selected = textView.selectedRange()
            let range = selected.length == 0 ? NSRange(location: 0, length: storage.length) : selected
            guard range.location <= storage.length, range.length <= storage.length - range.location else { return .off }
            var foundOn = false, foundOff = false
            storage.enumerateAttribute(effectiveKey, in: range) { value, _, stop in
                if isOn(value) { foundOn = true } else { foundOff = true }
                if foundOn && foundOff { stop.pointee = true }
            }
            return foundOn ? (foundOff ? .mixed : .on) : .off
        }

        // Apply only the requested attribute; nil removes that attribute.
        private func apply(_ key: NSAttributedString.Key, transform: (Any?) -> Any?) {
            guard active, !loading, model.selectedID == id,
                  let index = model.quotes.firstIndex(where: { $0.id == id }),
                  let storage = textView.textStorage else { return }
            if model.quotes[index].richRuns == nil {
                applyUniform(key, transform: transform, index: index)
                return
            }
            let selected = textView.selectedRange()
            let range = selected.length == 0 ? NSRange(location: 0, length: storage.length) : selected
            if range.length == 0 {
                var attrs = textView.typingAttributes
                if key == .font {
                    let original = DeskQuoteRichFormatting.logicalFont(attrs)
                    attrs = DeskQuoteRichFormatting.editorAttributes(attrs,
                        font: transform(original) as? NSFont ?? original,
                        script: DeskQuoteRichFormatting.script(in: attrs))
                } else if key == .superscript {
                    let raw = NSNumber(value: DeskQuoteRichFormatting.script(in: attrs).rawValue)
                    attrs = DeskQuoteRichFormatting.editorAttributes(attrs,
                        font: DeskQuoteRichFormatting.logicalFont(attrs),
                        script: DeskQuoteScript.resolved((transform(raw) as? NSNumber)?.intValue))
                } else { attrs[key] = transform(attrs[key]) }
                textView.typingAttributes = attrs
                if let index = model.quotes.firstIndex(where: { $0.id == id }) {
                    var quote = model.quotes[index]
                    var appearance = quote.desktopStyle ?? .global
                    if attrs[.font] is NSFont {
                        let font = DeskQuoteRichFormatting.logicalFont(attrs)
                        appearance.fontName = font.fontName
                        appearance.size = Double(font.pointSize)
                    }
                    if let colour = attrs[.foregroundColor] as? NSColor {
                        appearance.rgba = DeskQuoteDesktopStyle.rgba(from: colour)
                    }
                    appearance.textUnderlined = (attrs[.underlineStyle] as? Int ?? 0) != 0 ? true : nil
                    appearance.textStruckThrough = (attrs[.strikethroughStyle] as? Int ?? 0) != 0 ? true : nil
                    appearance.script = DeskQuoteRichFormatting.script(in: attrs)
                    if let highlight = attrs[.backgroundColor] as? NSColor, highlight.alphaComponent > 0 {
                        appearance.textHighlightEnabled = true
                        appearance.textHighlightRGBA = DeskQuoteDesktopStyle.rgba(from: highlight)
                    } else { appearance.textHighlightEnabled = nil }
                    quote.desktopStyle = appearance
                    lastQuote = quote
                    if model.quotes[index] != quote { model.quotes[index] = quote }
                }
            } else {
                guard range.location <= storage.length, range.length <= storage.length - range.location,
                      textView.shouldChangeText(in: range, replacementString: nil) else { return }
                if key == .font || key == .superscript {
                    // Font controls always edit the original font, never the
                    // 70% visual size. Keep independent runs intact when a
                    // selection spans several sizes or script levels.
                    var updates: [(NSRange, [NSAttributedString.Key: Any])] = []
                    storage.enumerateAttributes(in: range) { attrs, subrange, _ in
                        let original = DeskQuoteRichFormatting.logicalFont(attrs)
                        let existingScript = DeskQuoteRichFormatting.script(in: attrs)
                        let font = key == .font ? (transform(original) as? NSFont ?? original) : original
                        let script = key == .superscript
                            ? DeskQuoteScript.resolved((transform(NSNumber(value: existingScript.rawValue)) as? NSNumber)?.intValue)
                            : existingScript
                        updates.append((subrange, DeskQuoteRichFormatting.editorAttributes(attrs, font: font, script: script)))
                    }
                    storage.beginEditing()
                    for (subrange, attrs) in updates { storage.setAttributes(attrs, range: subrange) }
                    storage.endEditing()
                } else {
                    var updates: [(NSRange, Any?)] = []
                    storage.enumerateAttribute(key, in: range) { value, subrange, _ in
                        updates.append((subrange, transform(value)))
                    }
                    storage.beginEditing()
                    for (subrange, value) in updates {
                        if let value = value { storage.addAttribute(key, value: value, range: subrange) }
                        else { storage.removeAttribute(key, range: subrange) }
                    }
                    storage.endEditing()
                }
                textView.didChangeText()
                if selected.length == 0, storage.length > 0 {
                    let caret = min(selected.location, storage.length - 1)
                    textView.typingAttributes = storage.attributes(at: caret, effectiveRange: nil)
                }
                save()
            }
            syncControls()
        }

        private func applyUniform(_ key: NSAttributedString.Key, transform: (Any?) -> Any?, index: Int) {
            var quote = model.quotes[index]
            var style = quote.desktopStyle ?? .global
            let attrs = uniformAttributes(quote)
            switch key {
            case .font:
                let font = transform(style.font) as? NSFont ?? style.font
                style.fontName = font.fontName
                style.size = Double(font.pointSize)
            case .foregroundColor:
                if let colour = transform(style.color) as? NSColor {
                    style.rgba = DeskQuoteDesktopStyle.rgba(from: colour)
                }
            case .underlineStyle:
                style.textUnderlined = (transform(attrs[key]) as? Int ?? 0) != 0 ? true : nil
            case .strikethroughStyle:
                style.textStruckThrough = (transform(attrs[key]) as? Int ?? 0) != 0 ? true : nil
            case .superscript:
                style.script = DeskQuoteScript.resolved((transform(NSNumber(value: style.script.rawValue)) as? NSNumber)?.intValue)
            case .backgroundColor:
                if let colour = transform(attrs[key]) as? NSColor {
                    style.textHighlightRGBA = DeskQuoteDesktopStyle.rgba(from: colour)
                    style.textHighlightEnabled = true
                } else { style.textHighlightEnabled = nil }
            default: return
            }
            quote.desktopStyle = style
            if model.quotes[index] != quote {
                let selected = textView.selectedRange()
                loading = true
                let attributes = uniformAttributes(quote)
                if let storage = textView.textStorage, storage.length > 0 {
                    storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
                }
                textView.setSelectedRange(selected)
                textView.typingAttributes = attributes
                lastQuote = quote
                model.quotes[index] = quote
                loading = false
            }
            syncControls()
        }

        private static func formatted(_ value: Double) -> String {
            value.rounded() == value ? String(format: "%.0f", value) : String(format: "%.1f", value)
        }

        private func syncTextColourMode(_ adaptive: Bool) {
            colourMode.selectItem(at: adaptive ? 1 : 0)
            if adaptive && color.isActive { color.deactivate() }
            color.isEnabled = !adaptive
            color.toolTip = adaptive ? "Saved custom text colour. Choose Custom to edit it." : "Colour of selected text, or the entire quote"
        }

        @objc private func changeTextColourMode(_ sender: NSPopUpButton) {
            guard active, !loading else { return }
            let adaptive = sender.indexOfSelectedItem == 1
            model.setTextAdaptive(id, enabled: adaptive)
            syncTextColourMode(adaptive)
        }

        @objc private func changeSizeSlider(_ sender: NSSlider) {
            let points = CGFloat(sender.doubleValue.rounded())
            sender.doubleValue = Double(points)
            apply(.font) { value in
                let font = value as? NSFont ?? Prefs.font
                return NSFont(name: font.fontName, size: points) ?? NSFontManager.shared.convert(font, toSize: points)
            }
        }

        private func refocus() {
            if active { textView.window?.makeFirstResponder(textView) }
        }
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
            if let scroll = editorScroll, abs(Double(scroll.magnification) - values[i]) > 0.001 {
                scroll.setEditorMagnification(CGFloat(values[i]))
            }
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
                sender.stringValue = Self.formatted(Double(currentFont.pointSize)); return
            }
            let points = CGFloat((min(160, max(1, n)) * 10).rounded() / 10)
            apply(.font) { value in
                let f = value as? NSFont ?? Prefs.font
                return NSFont(name: f.fontName, size: points)
                    ?? NSFontManager.shared.convert(f, toSize: points)
            }
            sender.stringValue = Self.formatted(Double(points))
            refocus()
        }
        @objc private func changeColour(_ sender: NSColorWell) {
            guard model.quotes.first(where: { $0.id == id })?.adaptsTextColour != true else { return }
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
            selectionOpacityField.stringValue = Self.formatted(percent)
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
            else { sender.stringValue = Self.formatted(selectionOpacity.doubleValue) }
            refocus()
        }
        private func handleFormattingShortcut(_ event: NSEvent) -> Bool {
            guard active, !loading, model.selectedID == id, let editor = textView,
                  let window = editor.window, NSApp.keyWindow === window,
                  window.firstResponder === editor, window.attachedSheet == nil,
                  event.window == nil || event.window === window,
                  !editor.hasMarkedText() else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            guard let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
            // Match the Pages conventions, accepting the shifted equals key
            // and a literal plus key on layouts/keypads that provide one.
            if modifiers == [.command, .control] && key == "-" {
                if subscriptButton.isEnabled && !event.isARepeat { toggleSubscript(subscriptButton) }
                return true
            }
            if (modifiers == [.command, .control, .shift] && (key == "+" || key == "="))
                || (modifiers == [.command, .control] && key == "+") {
                if superscriptButton.isEnabled && !event.isARepeat { toggleSuperscript(superscriptButton) }
                return true
            }
            guard modifiers == .command || modifiers == [.command, .shift] else { return false }
            // Use the same actions as the toolbar, without a simulated button
            // click or a second undo registration.
            if modifiers == .command {
                switch key {
                case "b":
                    if boldButton.isEnabled && !event.isARepeat { toggleBold(boldButton) }
                case "i":
                    if italicButton.isEnabled && !event.isARepeat { toggleItalic(italicButton) }
                case "u":
                    if underlineButton.isEnabled && !event.isARepeat { toggleUnderline(underlineButton) }
                default: return false
                }
            } else if key == "x" {
                if strikethroughButton.isEnabled && !event.isARepeat { toggleStrikethrough(strikethroughButton) }
            } else { return false }
            return true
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
        @objc private func toggleStrikethrough(_ sender: NSButton) {
            let on = formattingState(.strikethroughStyle) { ($0 as? Int ?? 0) != 0 } == .on
            apply(.strikethroughStyle) { _ in on ? nil : NSUnderlineStyle.single.rawValue }
            refocus()
        }
        private func toggleScript(_ script: DeskQuoteScript) {
            let on = formattingState(.superscript) { ($0 as? NSNumber)?.intValue == script.rawValue } == .on
            // Both buttons edit the same attribute; switching between them
            // replaces the previous level. Removing it restores the original font.
            apply(.superscript) { _ in on ? nil : NSNumber(value: script.rawValue) }
            refocus()
        }
        @objc private func toggleSubscript(_ sender: NSButton) { toggleScript(.subscripted) }
        @objc private func toggleSuperscript(_ sender: NSButton) { toggleScript(.superscripted) }
        @objc private func toggleHighlight(_ sender: NSButton) {
            let on = formattingState(.backgroundColor) { (($0 as? NSColor)?.alphaComponent ?? 0) > 0 } == .on
            if !on && highlightColour.color.alphaComponent == 0 {
                highlightColour.color = highlightColour.color.withAlphaComponent(0.45)
            }
            let chosen = highlightColour.color
            apply(.backgroundColor) { _ in on ? nil : chosen }
            refocus()
        }
        @objc private func changeHighlightColour(_ sender: NSColorWell) {
            let chosen = sender.color
            apply(.backgroundColor) { _ in self.uniform || chosen.alphaComponent > 0 ? chosen : nil }
        }
    }
}

// MARK: - Settings window

// MARK: - Resizable settings workspace

private enum DeskQuoteInspector: String, CaseIterable, Identifiable {
    case layout = "Layout", position = "Position", effects = "Effects"
    var id: Self { self }
}

private final class DeskQuoteWorkspaceNavigation: ObservableObject {
    @Published var page = 0
    @Published var inspector: DeskQuoteInspector = .layout
    @Published var textExtra = false
}

private struct DeskQuoteWorkspace: View {
    @ObservedObject var navigation: DeskQuoteWorkspaceNavigation
    @ObservedObject var model: SettingsModel
    let updater: SPUUpdater

    var body: some View {
        Group {
            if navigation.page == 0 {
                DeskQuoteSettingsView(model: model, inspector: $navigation.inspector, showTextExtra: $navigation.textExtra)
            } else {
                DeskQuoteGeneralTab(model: model, updater: updater)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// A single compact, keyboard-focusable segmented control, with measured
// leading/trailing edges (no hidden Picker inset) and visible separators.
private struct DeskQuoteSegmentStrip<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [Value]
    let title: (Value) -> String
    var icon: ((Value) -> String?)? = nil

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { value in
                let selected = selection == value
                if options.first != value {
                    Rectangle()
                        .fill(Color.primary.opacity(0.15))
                        .frame(width: 1, height: 12)
                        .accessibilityHidden(true)
                }
                Button {
                    if selection != value { selection = value }
                } label: {
                    Group {
                        if let symbol = icon?(value) {
                            Image(systemName: symbol)
                        } else {
                            Text(title(value))
                        }
                    }
                    .font(.system(size: 11, weight: selected ? .medium : .regular))
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .frame(height: 20)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.22))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(title(value))
                .accessibilityLabel(Text(title(value)))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(1)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
    }
}

// Small visual controls without shrinking the surrounding rows or hit targets.
private struct DeskQuoteCompactSwitchStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule()
                    .fill(configuration.isOn ? Color(nsColor: .controlAccentColor) : Color.primary.opacity(0.19))
                    .frame(width: 30, height: 14)
                Circle()
                    .fill(Color.white)
                    .frame(width: 11, height: 11)
                    .padding(.horizontal, 2)
            }
            .opacity(isEnabled ? 1 : 0.45)
            .frame(width: 30, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
        }
    }
}

private struct DeskQuoteCompactDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: DeskQuoteWorkspaceMetrics.rowGap) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 7.5, weight: .semibold))
                        .frame(width: 10, height: 18)
                        .accessibilityHidden(true)
                    configuration.label
                    Spacer(minLength: 0)
                }
                .frame(minHeight: DeskQuoteWorkspaceMetrics.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(Text(configuration.isExpanded ? "Expanded" : "Collapsed"))
            if configuration.isExpanded {
                VStack(alignment: .leading, spacing: DeskQuoteWorkspaceMetrics.rowGap) {
                    configuration.content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

// Use the same NSPopUpButton style as the AppKit text toolbar.
// The selected item opens over the control, using normal macOS menu placement.
private final class DeskQuotePopupTarget: NSObject {
    var choose: (Int) -> Void = { _ in }
    @objc func changed(_ sender: NSPopUpButton) { choose(sender.indexOfSelectedItem) }
}

private struct DeskQuotePopup<Value: Hashable>: NSViewRepresentable {
    let label: String
    @Binding var selection: Value
    let options: [Value]
    let title: (Value) -> String

    func makeCoordinator() -> DeskQuotePopupTarget { DeskQuotePopupTarget() }
    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11)
        button.target = context.coordinator
        button.action = #selector(DeskQuotePopupTarget.changed(_:))
        button.setAccessibilityLabel(label)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return button
    }
    func updateNSView(_ button: NSPopUpButton, context: Context) {
        let titles = options.map(title)
        if button.itemArray.map(\.title) != titles {
            button.removeAllItems()
            button.addItems(withTitles: titles)
        }
        if let i = options.firstIndex(of: selection), button.indexOfSelectedItem != i {
            button.selectItem(at: i)
        }
        button.isEnabled = context.environment.isEnabled
        let binding = $selection
        let values = options
        context.coordinator.choose = { index in
            guard values.indices.contains(index) else { return }
            binding.wrappedValue = values[index]
        }
    }
}

private enum DeskQuoteWorkspaceMetrics {
    static let panelInset: CGFloat = 10
    static let headerHeight: CGFloat = 18
    static let rowHeight: CGFloat = 24
    static let rowGap: CGFloat = 6
    static let stackedSectionGap: CGFloat = 18
    static let chromeIconSize: CGFloat = 10
    static let chromeIconCell: CGFloat = 16
    // The native 18pt toolbar canvas is scaled by AppKit; preserve the
    // approved gear/back artwork and hit area at their optical sizes.
    static let toolbarGearPoints: CGFloat = chromeIconSize * 1.25
    static let toolbarBackPoints: CGFloat = 9.5
    static let richEditorMinimumHeight: CGFloat = 255
    static let textExtraHeight: CGFloat = 78
    static let settingsCardGap: CGFloat = 10
    static let settingsSectionGap: CGFloat = 20
    static let settingsRowInset: CGFloat = 6
    static let minimumEditorWidth: CGFloat = 322
    static let inspectorLabelWidth: CGFloat = 82
    static let inspectorLabelGap: CGFloat = 6
    static let inspectorControlsWidth: CGFloat = 162
    static let inspectorDetailInset: CGFloat = 7
    static let inspectorControlGap: CGFloat = 5
    static let inspectorColourWellWidth: CGFloat = 26
    static let dividerWidth: CGFloat = 1

    static var inspectorRowWidth: CGFloat {
        inspectorLabelWidth + inspectorLabelGap + inspectorControlsWidth
    }

    static var inspectorContentWidth: CGFloat {
        panelInset * 2 + inspectorRowWidth
    }

    static func inspectorColourPopupWidth(hasWell: Bool) -> CGFloat {
        inspectorControlsWidth - (hasWell ? inspectorColourWellWidth + inspectorControlGap : 0)
    }

    static var legacyScrollGutter: CGFloat {
        NSScroller.preferredScrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
    }

    // Text header, mode row, editor and Extra share exactly three row gaps.
    static func editorHeight(extra: Bool) -> CGFloat {
        panelInset * 2 + headerHeight + rowHeight * 2 + richEditorMinimumHeight
            + rowGap * 3 + (extra ? textExtraHeight + rowGap : 0)
    }

    // Independent wide-column scrolling never changes the width breakpoint.
    static var wideMinimum: CGFloat {
        minimumEditorWidth + dividerWidth + inspectorContentWidth
    }
}

private struct DeskQuoteSectionTitle: View {
    let title: String
    var secondary = false

    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(secondary ? Color.secondary : Color.primary)
            .frame(height: DeskQuoteWorkspaceMetrics.headerHeight, alignment: .center)
            .accessibilityAddTraits(.isHeader)
    }
}

// A consistent optical bounding box, independent of List's symbol scaling.
// Keep a larger cell/hit area around the small artwork.
private struct DeskQuoteChromeGlyph: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .resizable()
            .scaledToFit()
            .frame(width: DeskQuoteWorkspaceMetrics.chromeIconSize,
                   height: DeskQuoteWorkspaceMetrics.chromeIconSize)
    }
}

private struct DeskQuoteQuoteOverview: View {
    @ObservedObject var model: SettingsModel
    @State private var presented = false
    @State private var overAnchor = false
    @State private var overPreview = false
    @State private var dismissal: DispatchWorkItem?

    private func cancelDismissal() {
        dismissal?.cancel()
        dismissal = nil
    }

    private func showPreview() {
        cancelDismissal()
        presented = true
    }

    private func deferDismissal(after delay: TimeInterval) {
        cancelDismissal()
        guard presented, !overAnchor, !overPreview else { return }
        let work = DispatchWorkItem {
            dismissal = nil
            if !overAnchor && !overPreview { presented = false }
        }
        dismissal = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    var body: some View {
        Button(action: showPreview) {
            DeskQuoteChromeGlyph(name: "info.circle")
                .foregroundStyle(Color.secondary.opacity(0.75))
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Preview all quotes"))
        .accessibilityHint(Text("Shows the complete, read-only quote library."))
        .onHover { inside in
            overAnchor = inside
            if inside { showPreview() }
            else { deferDismissal(after: 0.16) }
        }
        .popover(isPresented: $presented, arrowEdge: .trailing) {
            preview
                .contentShape(Rectangle())
                .onHover { inside in
                    overPreview = inside
                    if inside { cancelDismissal() }
                    else { deferDismissal(after: 0.10) }
                }
                .onDisappear {
                    overPreview = false
                    cancelDismissal()
                }
        }
        .onChange(of: presented) { _, shown in
            if !shown {
                overPreview = false
                cancelDismissal()
            }
        }
        .onDisappear {
            cancelDismissal()
            overAnchor = false
            overPreview = false
            presented = false
        }
    }

    private var preview: some View {
        ViewThatFits(in: .vertical) {
            quoteList.fixedSize(horizontal: false, vertical: true)
            ScrollView(.vertical) {
                quoteList
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: 170)
        .frame(maxHeight: 184)
        .font(.system(size: 11))
        .textSelection(.disabled)
    }

    private var quoteList: some View {
        VStack(alignment: .leading, spacing: 7) {
            if model.quotes.isEmpty {
                Text("No quotes").foregroundStyle(.secondary)
            } else {
                ForEach(model.quotes) { quote in
                    if quote.id != model.quotes.first?.id {
                        Divider()
                    }
                    Text(verbatim: quote.text.isEmpty ? "New quote" : quote.text)
                        .foregroundStyle(quote.text.isEmpty ? Color.secondary : Color.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct DeskQuoteSettingsView: View {
    @ObservedObject var model: SettingsModel
    @Binding var inspector: DeskQuoteInspector
    @Binding var showTextExtra: Bool

    @State private var showLibrary = false

    var body: some View {
        GeometryReader { geometry in
            let hasSidebar = geometry.size.width >= 490
            let libraryWidth: CGFloat = hasSidebar ? min(150, max(120, geometry.size.width * 0.17)) : 0
            let workWidth = max(1, geometry.size.width - libraryWidth - (hasSidebar ? 1 : 0))
            let wide = hasSidebar && workWidth >= DeskQuoteWorkspaceMetrics.wideMinimum
            HStack(spacing: 0) {
                if hasSidebar {
                    library(showOverview: true).frame(width: libraryWidth)
                    Divider()
                }
                VStack(alignment: .leading, spacing: 0) {
                    if !hasSidebar {
                        compactLibrary
                    }
                    workspaceContent(width: workWidth,
                                     height: max(1, geometry.size.height - (hasSidebar ? 0 : 31)),
                                     wide: wide)
                }
                .frame(width: workWidth, height: geometry.size.height, alignment: .topLeading)
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .onChange(of: hasSidebar) { _, shown in if shown { showLibrary = false } }
        }
        .font(.system(size: 11))
        .controlSize(.small)
        .onChange(of: model.selectedID) { _, _ in showLibrary = false }
    }

    private var compactLibrary: some View {
        HStack(spacing: 8) {
            Button {
                showLibrary.toggle()
            } label: {
                HStack(spacing: 5) {
                    DeskQuoteChromeGlyph(name: "list.bullet")
                    Text("Quotes")
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .medium))
                }
            }
            .help("Open quote library")
            .popover(isPresented: $showLibrary, arrowEdge: .bottom) {
                library(showOverview: false).frame(width: 245, height: 260)
                    .font(.system(size: 11)).controlSize(.small)
            }
            DeskQuoteQuoteOverview(model: model)
            if let id = model.selectedID, let quote = model.quotes.first(where: { $0.id == id }) {
                let firstLine = quote.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
                Text(firstLine.isEmpty ? "New quote" : firstLine)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 31, alignment: .center)
    }

    @ViewBuilder
    private func workspaceContent(width: CGFloat, height: CGFloat, wide: Bool) -> some View {
        let minimumEditorHeight = DeskQuoteWorkspaceMetrics.editorHeight(extra: showTextExtra)
        if wide {
            // Each column has its own viewport, even if one of them overflows.
            // Suppress outer scroll indicators here so a legacy scrollbar
            // cannot consume the symmetric inspector inset or width threshold.
            let inspectorWidth = DeskQuoteWorkspaceMetrics.inspectorContentWidth
            let editorWidth = max(1, width - inspectorWidth - DeskQuoteWorkspaceMetrics.dividerWidth)
            HStack(alignment: .top, spacing: 0) {
                ScrollView(.vertical) {
                    quoteEditor
                        .frame(width: editorWidth, height: max(height, minimumEditorHeight),
                               alignment: .topLeading)
                }
                .scrollIndicators(.never)
                .scrollBounceBehavior(.basedOnSize)
                .frame(width: editorWidth, height: height, alignment: .topLeading)
                Rectangle().fill(Color(nsColor: .separatorColor))
                    .frame(width: DeskQuoteWorkspaceMetrics.dividerWidth, height: height)
                appearanceInspector(scrolls: true)
                    .frame(width: inspectorWidth, height: height, alignment: .topLeading)
            }
            .frame(width: width, height: height, alignment: .topLeading)
        } else {
            // At two columns, Text and Appearance are one scrolling column;
            // at one column, the compact Quotes selector remains accessible.
            let contentWidth = max(1, width - DeskQuoteWorkspaceMetrics.legacyScrollGutter)
            let editorHeight = max(minimumEditorHeight, min(440, height * 0.55))
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    quoteEditor
                        .frame(width: contentWidth, height: editorHeight, alignment: .topLeading)
                    Divider()
                        .padding(.horizontal, DeskQuoteWorkspaceMetrics.panelInset)
                        // Text already supplies its bottom panel inset.
                        .padding(.top, DeskQuoteWorkspaceMetrics.stackedSectionGap - DeskQuoteWorkspaceMetrics.panelInset)
                        .padding(.bottom, DeskQuoteWorkspaceMetrics.stackedSectionGap)
                    appearanceInspector(scrolls: false)
                        .frame(width: contentWidth, alignment: .topLeading)
                }
                .frame(width: contentWidth, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .scrollIndicators(.automatic)
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: width, height: height, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private func appearanceInspector(scrolls: Bool) -> some View {
        if let id = model.selectedID, model.quotes.contains(where: { $0.id == id }) {
            VStack(alignment: .leading, spacing: 0) {
                DeskQuoteSectionTitle(title: "Appearance")
                    .padding(.bottom, DeskQuoteWorkspaceMetrics.rowGap)
                    .padding(.horizontal, DeskQuoteWorkspaceMetrics.panelInset)
                    .padding(.top, scrolls ? DeskQuoteWorkspaceMetrics.panelInset : 0)
                DeskQuoteSegmentStrip(selection: $inspector, options: DeskQuoteInspector.allCases, title: { $0.rawValue })
                    .frame(width: 183, height: DeskQuoteWorkspaceMetrics.rowHeight)
                    .padding(.horizontal, DeskQuoteWorkspaceMetrics.panelInset)
                    .padding(.bottom, DeskQuoteWorkspaceMetrics.rowGap)
                DeskQuoteLayoutPane(model: model, id: id, pane: inspector, scrolls: scrolls).id(id)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        } else {
            VStack(alignment: .leading, spacing: DeskQuoteWorkspaceMetrics.rowGap) {
                DeskQuoteSectionTitle(title: "Appearance")
                Text("Select a quote to edit its appearance.").foregroundStyle(.secondary)
            }
            .padding(.horizontal, DeskQuoteWorkspaceMetrics.panelInset)
            .padding(.top, scrolls ? DeskQuoteWorkspaceMetrics.panelInset : 0)
            .padding(.bottom, DeskQuoteWorkspaceMetrics.panelInset)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private func library(showOverview: Bool) -> some View {
        VStack(spacing: 0) {
            HStack {
                DeskQuoteSectionTitle(title: "Quotes", secondary: true)
                Spacer(minLength: 0)
                if showOverview { DeskQuoteQuoteOverview(model: model) }
            }
            .frame(height: DeskQuoteWorkspaceMetrics.headerHeight)
            .padding(.horizontal, DeskQuoteWorkspaceMetrics.panelInset)
            .padding(.top, DeskQuoteWorkspaceMetrics.panelInset)
            .padding(.bottom, DeskQuoteWorkspaceMetrics.rowGap)
            List(selection: $model.selectedID) {
                ForEach(model.quotes) { quote in
                    row(quote).tag(quote.id)
                        .listRowInsets(EdgeInsets(top: DeskQuoteWorkspaceMetrics.rowGap / 2, leading: 5, bottom: DeskQuoteWorkspaceMetrics.rowGap / 2, trailing: 5))
                }
                    .onMove { model.quotes.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.sidebar)
            .contentMargins(.top, 0, for: .scrollContent)
            .environment(\.defaultMinListRowHeight, DeskQuoteWorkspaceMetrics.rowHeight)
            .font(.system(size: 11))
            .onDeleteCommand { if let id = model.selectedID { model.removeQuote(id) } }
            Divider()
            HStack(spacing: DeskQuoteWorkspaceMetrics.rowGap) {
                Button(action: model.addQuote) { libraryActionGlyph("plus") }
                    .help("Add quote").accessibilityLabel(Text("Add quote"))
                Button { if let id = model.selectedID { model.removeQuote(id) } } label: {
                    libraryActionGlyph("minus")
                }
                .disabled(model.selectedID == nil).help("Delete selected quote")
                .accessibilityLabel(Text("Delete quote"))
                Spacer(minLength: 0)
                Button(action: model.undoQuoteChange) { libraryActionGlyph("arrow.uturn.backward") }
                    .disabled(!model.canUndoQuote).help("Undo quote or appearance change")
                    .accessibilityLabel(Text("Undo quote change"))
                Button(action: model.redoQuoteChange) { libraryActionGlyph("arrow.uturn.forward") }
                    .disabled(!model.canRedoQuote).help("Redo quote or appearance change")
                    .accessibilityLabel(Text("Redo quote change"))
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))
            .padding(.horizontal, DeskQuoteWorkspaceMetrics.panelInset)
            .padding(.vertical, DeskQuoteWorkspaceMetrics.rowGap)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func libraryActionGlyph(_ name: String) -> some View {
        DeskQuoteChromeGlyph(name: name)
            .frame(width: DeskQuoteWorkspaceMetrics.chromeIconCell, height: 18)
            .contentShape(Rectangle())
    }

    private func row(_ quote: Quote) -> some View {
        let shown = quote.id == model.shownID && model.showMainQuote
        let firstLine = quote.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return HStack(spacing: DeskQuoteWorkspaceMetrics.rowGap) {
            Button {
                if quote.hidden == true { model.toggleHidden(quote.id) }
                model.shownID = quote.id
                model.showMainQuote = true
            } label: {
                DeskQuoteChromeGlyph(name: shown ? "circle.fill" : "circle")
                    .foregroundStyle(shown ? Color.accentColor : Color.secondary.opacity(0.65))
                    .frame(width: DeskQuoteWorkspaceMetrics.chromeIconCell, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(shown ? "Main quote" : "Make this the main quote")
            .accessibilityLabel(Text(shown ? "Main quote" : "Make main quote"))
            Text(firstLine.isEmpty ? "New quote" : firstLine)
                .font(.system(size: 11))
                .lineLimit(1)
                .foregroundStyle(firstLine.isEmpty ? .secondary : .primary)
            Spacer(minLength: 0)
            if quote.pinned == true {
                DeskQuoteChromeGlyph(name: "pin.fill")
                    .frame(width: DeskQuoteWorkspaceMetrics.chromeIconCell, height: 18)
                    .foregroundStyle(.secondary)
                    .help("Pinned on desktop").accessibilityLabel(Text("Pinned"))
            }
            if quote.hidden == true {
                DeskQuoteChromeGlyph(name: "eye.slash")
                    .frame(width: DeskQuoteWorkspaceMetrics.chromeIconCell, height: 18)
                    .foregroundStyle(.secondary).help("Hidden temporarily")
                    .accessibilityLabel(Text("Hidden temporarily"))
            }
        }
        .font(.system(size: 11))
        .frame(minHeight: DeskQuoteWorkspaceMetrics.rowHeight)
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
            DeskQuoteTextPane(model: model, id: id, quote: quote,
                              visibilityTitle: visibilityTitle(quote),
                              extraHeight: DeskQuoteWorkspaceMetrics.textExtraHeight, showExtra: $showTextExtra)
                .id(id)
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
    let visibilityTitle: String
    let extraHeight: CGFloat
    @Binding var showExtra: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: DeskQuoteWorkspaceMetrics.rowGap) {
            HStack {
                DeskQuoteSectionTitle(title: "Text")
                Spacer(minLength: 0)
                HStack(spacing: 5) {
                    Circle().fill(model.isVisible(quote) ? Color.green : Color.secondary.opacity(0.6))
                        .frame(width: 6, height: 6)
                    Text(visibilityTitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                    .help("Select the main quote using the circle, or pin a quote to keep it visible.")
            }
            .frame(height: DeskQuoteWorkspaceMetrics.headerHeight)
            DeskQuoteSegmentStrip(selection: Binding(
                get: { quote.richRuns != nil },
                set: { individual in
                    if individual { enableIndividualFormatting() }
                    else if quote.richRuns != nil { removeFormatting() }
                }),
                options: [false, true], title: { $0 ? "Individual" : "Whole quote" })
                .frame(width: 175, height: DeskQuoteWorkspaceMetrics.rowHeight)
                .help("Whole quote applies formatting to all text. Individual text applies it to a selection, or all text when nothing is selected.")
            DeskQuoteRichEditor(model: model, id: id)
                .frame(minHeight: DeskQuoteWorkspaceMetrics.richEditorMinimumHeight, maxHeight: .infinity)
            DisclosureGroup("Extra", isExpanded: $showExtra) {
                ScrollView {
                    VStack(alignment: .leading, spacing: DeskQuoteWorkspaceMetrics.rowGap) {
                        HStack(spacing: 7) {
                            Text("Case").frame(width: 48, alignment: .leading)
                            DeskQuotePopup(label: "Case", selection: model.desktopStyle(id, \.displayCase),
                                           options: DeskQuoteTextCase.allCases, title: { $0.title })
                                .frame(width: 140)
                        }
                        .help("Changes displayed capitalization without changing the original text.")
                        HStack(spacing: 7) {
                            Text("Prefix").frame(width: 48, alignment: .leading)
                            TextField("Prefix", text: model.displayAffix(id, \.prefix), axis: .vertical)
                                .labelsHidden().lineLimit(1...2).frame(maxWidth: 200)
                        }
                        HStack(spacing: 7) {
                            Text("Suffix").frame(width: 48, alignment: .leading)
                            TextField("Suffix", text: model.displayAffix(id, \.suffix), axis: .vertical)
                                .labelsHidden().lineLimit(1...2).frame(maxWidth: 200)
                        }
                    }
                    .controlSize(.small)
                }
                .frame(height: extraHeight)
            }
            .disclosureGroupStyle(DeskQuoteCompactDisclosureStyle())
            .font(.system(size: 11))
        }
        .padding(DeskQuoteWorkspaceMetrics.panelInset)
    }

    private func enableIndividualFormatting() {
        guard let index = model.quotes.firstIndex(where: { $0.id == id }),
              model.quotes[index].richRuns == nil else { return }
        let q = model.quotes[index]
        let plain = DeskQuoteRichFormatting.text(for: q,
            base: DeskQuoteRichFormatting.editorBase(for: q))
        model.quotes[index].richRuns = DeskQuoteRichFormatting.runs(from: plain)
    }

    private func removeFormatting() {
        let alert = NSAlert()
        alert.messageText = "Use one style for this quote?"
        alert.informativeText = "The text is kept. The entire quote will use its first character’s font, size, colour and emphasis. Differences between characters will be removed."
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
            style.takeTextEmphasis(from: first)
        } else if !q.text.isEmpty {
            style.clearTextEmphasis()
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
        slider.controlSize = .mini
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        slider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        slider.setAccessibilityLabel(title)
        slider.toolTip = "Adjust in whole units, or type a precise value in the field."
        return slider
    }

    func updateNSView(_ slider: DeskQuoteWholeStepSlider, context: Context) {
        context.coordinator.value = $value
        if slider.controlSize != .mini { slider.controlSize = .mini }
        slider.isEnabled = context.environment.isEnabled
        slider.minValue = limits.lowerBound
        slider.maxValue = limits.upperBound
        // Keep typed fractional values intact, even when the slider redraws.
        if abs(slider.doubleValue - value) > 0.000001 { slider.doubleValue = value }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DeskQuoteWholeStepSlider, context: Context) -> CGSize? {
        let intrinsic = nsView.intrinsicContentSize.height
        let fitting = nsView.fittingSize.height
        let height = intrinsic > 0 ? intrinsic : (fitting > 0 ? fitting : 14)
        return CGSize(width: proposal.width ?? 90, height: height)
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
        String(format: number.rounded() == number ? "%.0f" : "%.1f",
               locale: Locale(identifier: "en_US_POSIX"), number)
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
                .font(.system(size: 11))
                .frame(width: 43)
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
                .font(.system(size: 11))
                .frame(width: 13, alignment: .leading)
        }
    }
}

private final class DeskQuoteInspectorColourControl: NSColorWell {
    override func activate(_ exclusive: Bool) {
        NSColorPanel.shared.showsAlpha = supportsAlpha
        super.activate(true)
        NSColorPanel.shared.showsAlpha = supportsAlpha
    }
}

private struct DeskQuoteInspectorColourWell: NSViewRepresentable {
    let title: String
    @Binding var selection: Color
    let supportsOpacity: Bool

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeNSView(context: Context) -> DeskQuoteInspectorColourControl {
        let well = DeskQuoteInspectorColourControl(frame: .zero)
        well.colorWellStyle = .default
        well.controlSize = .regular
        well.supportsAlpha = supportsOpacity
        well.color = NSColor(selection)
        well.target = context.coordinator
        well.action = #selector(Coordinator.changed(_:))
        well.setAccessibilityLabel(title)
        well.toolTip = title
        well.setContentHuggingPriority(.required, for: .horizontal)
        return well
    }

    func updateNSView(_ well: DeskQuoteInspectorColourControl, context: Context) {
        context.coordinator.selection = $selection
        if well.controlSize != .regular { well.controlSize = .regular }
        well.supportsAlpha = supportsOpacity
        well.isEnabled = context.environment.isEnabled
        let colour = NSColor(selection)
        if well.color != colour { well.color = colour }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DeskQuoteInspectorColourControl, context: Context) -> CGSize? {
        CGSize(width: DeskQuoteWorkspaceMetrics.inspectorColourWellWidth, height: 20)
    }

    static func dismantleNSView(_ well: DeskQuoteInspectorColourControl, coordinator: Coordinator) {
        if well.isActive { well.deactivate() }
        well.target = nil
    }

    final class Coordinator: NSObject {
        var selection: Binding<Color>
        init(selection: Binding<Color>) { self.selection = selection }

        @objc func changed(_ sender: NSColorWell) {
            selection.wrappedValue = Color(nsColor: sender.color)
        }
    }
}

private struct DeskQuoteLayoutPane: View {
    @ObservedObject var model: SettingsModel
    let id: UUID
    let pane: DeskQuoteInspector
    let scrolls: Bool
    @State private var screens = NSScreen.screens
    @State private var spacingOpen = false

    @ViewBuilder
    private var contents: some View {
        if let quote = model.quotes.first(where: { $0.id == id }) {
            let appearance = quote.desktopStyle ?? .global
            VStack(alignment: .leading, spacing: DeskQuoteWorkspaceMetrics.rowGap) {
                switch pane {
                case .layout: layoutContent(appearance)
                case .position: positionContent(quote, appearance: appearance)
                case .effects: effectsContent(quote, appearance: appearance)
                }
            }
            .padding(.horizontal, DeskQuoteWorkspaceMetrics.panelInset)
            .padding(.bottom, DeskQuoteWorkspaceMetrics.panelInset)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    var body: some View {
        Group {
            if scrolls {
                ScrollView(.vertical) { contents }
                    .scrollIndicators(.never)
                    .scrollBounceBehavior(.basedOnSize)
            } else { contents }
        }
        .id(pane)  // A newly selected category starts at its own top.
        .font(.system(size: 11))
        .controlSize(.small)
        .onAppear { screens = NSScreen.screens; prepareContrastSample() }
        .onChange(of: pane) { _, _ in prepareContrastSample() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            screens = NSScreen.screens
        }
    }

    private func row<Content: View>(_ title: String, indented: Bool = false,
                                    @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: DeskQuoteWorkspaceMetrics.inspectorLabelGap) {
            Text(title).lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, indented ? DeskQuoteWorkspaceMetrics.inspectorDetailInset : 0)
                .frame(width: DeskQuoteWorkspaceMetrics.inspectorLabelWidth, alignment: .leading)
            HStack(spacing: DeskQuoteWorkspaceMetrics.inspectorControlGap, content: content)
                .frame(width: DeskQuoteWorkspaceMetrics.inspectorControlsWidth, alignment: .leading)
        }
        .frame(width: DeskQuoteWorkspaceMetrics.inspectorRowWidth, alignment: .leading)
        .frame(minHeight: DeskQuoteWorkspaceMetrics.rowHeight, alignment: .leading)
    }

    private func details<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: DeskQuoteWorkspaceMetrics.rowGap, content: content)
            .padding(.bottom, DeskQuoteWorkspaceMetrics.rowGap)
    }

    private func resetButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .frame(width: DeskQuoteWorkspaceMetrics.inspectorRowWidth,
                   height: DeskQuoteWorkspaceMetrics.rowHeight, alignment: .trailing)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private func layoutContent(_ appearance: DeskQuoteDesktopStyle) -> some View {
        alignmentControl(custom: appearance.customPosition)
        number("Width", model.desktopStyle(id, \.maximumWidth), 1...100, "%")
            .help("100% is the natural width capped by the display; lower values wrap text.")
        DisclosureGroup("Spacing", isExpanded: $spacingOpen) {
            number("Line", model.desktopStyle(id, \.lineHeightPercent), 50...250, "%", indented: true)
            number("Letter", model.desktopStyle(id, \.letterSpacing), -10...30, "pt", indented: true)
            number("Word", model.desktopStyle(id, \.wordSpacing), 0...30, "pt", indented: true)
            number("Paragraph", model.desktopStyle(id, \.paragraphSpacing), 0...60, "pt", indented: true)
            resetButton("Reset spacing") { model.resetSpacing(id) }
        }
        .disclosureGroupStyle(DeskQuoteCompactDisclosureStyle())
    }

    @ViewBuilder
    private func positionContent(_ quote: Quote, appearance: DeskQuoteDesktopStyle) -> some View {
        if screens.count > 1 || quote.displayID != nil {
            row("Display") {
                let disconnected = quote.displayID.map { saved in
                    screens.contains(where: { $0.deskQuoteID == saved }) ? [] : [saved]
                } ?? []
                DeskQuotePopup(label: "Display", selection: model.display(of: id),
                               options: [""] + screens.map(\.deskQuoteID) + disconnected,
                               title: { value in
                    if value.isEmpty { return "Primary" }
                    guard let index = screens.firstIndex(where: { $0.deskQuoteID == value }) else { return "Disconnected" }
                    let screen = screens[index]
                    return screens.filter { $0.localizedName == screen.localizedName }.count > 1
                        ? "\(screen.localizedName) (\(index + 1))" : screen.localizedName
                })
                .frame(width: DeskQuoteWorkspaceMetrics.inspectorControlsWidth)
            }
        }
        row("Position") {
            DeskQuoteSegmentStrip(selection: model.positionMode(id), options: [true, false],
                                  title: { $0 ? "Custom" : "Preset" })
                .frame(width: DeskQuoteWorkspaceMetrics.inspectorControlsWidth)
        }
        if appearance.customPosition {
            number("Horizontal", model.desktopStyle(id, \.positionX), 0...100, "%")
            number("Vertical", model.desktopStyle(id, \.positionY), 0...100, "%")
            row("Anchor") {
                DeskQuotePopup(label: "Vertical anchor", selection: model.verticalAnchor(id),
                               options: DeskQuoteVerticalAnchor.allCases, title: { $0.title })
                    .frame(width: DeskQuoteWorkspaceMetrics.inspectorControlsWidth)
                .help("Proportional follows available space. Top, Centre or Bottom anchor that part of the quote.")
            }
        } else {
            row("Preset") {
                PositionGrid(selection: Binding(get: { appearance.position }, set: { pos in
                    model.desktopStyle(id, \.positionName).wrappedValue = pos.rawValue
                }))
            }
        }
        HStack(spacing: 7) {
            Button(model.positioningID == id ? "Cancel positioning" : "Move on Desktop") {
                model.togglePositioning(id)
            }
            .disabled(model.positioningID != id && !model.isVisible(quote))
            .help("Drag the highlighted quote on your desktop and release to save.")
            if appearance.customPosition {
                Button(appearance.verticalAnchor == .top || appearance.verticalAnchor == .bottom ? "Centre anchor" : "Centre quote") {
                    model.desktopStyle(id, \.positionX).wrappedValue = 50
                    model.desktopStyle(id, \.positionY).wrappedValue = 50
                }
            }
        }
        .frame(minHeight: DeskQuoteWorkspaceMetrics.rowHeight, alignment: .leading)
        if model.positioningID == id {
            Text("Drag the quote on your desktop, then release.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func effectsContent(_ quote: Quote, appearance: DeskQuoteDesktopStyle) -> some View {
        number("Quote opacity", model.quoteOpacity(of: id), 0...100, "%")
            .help("Fade text, highlighting, effects and background together.")
        outlineContent(appearance)
        shadowContent(quote, appearance: appearance)
        backgroundContent(quote, appearance: appearance)
    }

    @ViewBuilder
    private func outlineContent(_ appearance: DeskQuoteDesktopStyle) -> some View {
        row("Stroke") {
            DeskQuoteSegmentStrip(selection: model.desktopStyle(id, \.outlineMode),
                                  options: DeskQuoteOutlineMode.allCases, title: { $0.title })
                .frame(width: DeskQuoteWorkspaceMetrics.inspectorControlsWidth).accessibilityLabel(Text("Stroke"))
        }
        if appearance.outlineMode != .off {
            let hollow = appearance.outlineMode == .hollow
            let custom = hollow ? appearance.hollowUsesCustomColour : appearance.outlineUsesCustomColour
            details {
                row("Colour", indented: true) {
                    DeskQuotePopup(label: "Outline colour", selection: hollow ? model.desktopStyle(id, \.hollowUsesCustomColour) : model.desktopStyle(id, \.outlineUsesCustomColour),
                                   options: [false, true], title: { $0 ? "Custom" : "Text colours" })
                        .frame(width: DeskQuoteWorkspaceMetrics.inspectorColourPopupWidth(hasWell: custom))
                    if custom {
                        DeskQuoteInspectorColourWell(title: "Custom outline colour", selection: Binding(
                            get: { Color(nsColor: hollow ? appearance.hollowColour : appearance.outlineColour) },
                            set: { value in
                                let rgba = DeskQuoteDesktopStyle.rgba(from: NSColor(value))
                                if hollow { model.desktopStyle(id, \.hollowRGBA).wrappedValue = rgba }
                                else { model.desktopStyle(id, \.outlineRGBA).wrappedValue = rgba }
                            }), supportsOpacity: true)
                        .controlSize(.regular)
                        .frame(width: DeskQuoteWorkspaceMetrics.inspectorColourWellWidth, height: 20)
                        .id(appearance.outlineMode)
                    }
                }
                number("Thickness", model.desktopStyle(id, \.outlineWidth), 1...30, "%", indented: true)
            }
        }

    }

    @ViewBuilder
    private func shadowContent(_ quote: Quote, appearance: DeskQuoteDesktopStyle) -> some View {
        row("Shadow / Glow") {
            DeskQuoteSegmentStrip(selection: model.desktopStyle(id, \.shadowMode),
                                  options: DeskQuoteShadowMode.allCases, title: { $0.title })
                .frame(width: DeskQuoteWorkspaceMetrics.inspectorControlsWidth).accessibilityLabel(Text("Shadow or glow"))
        }
        if appearance.shadowMode != .off {
            let glow = appearance.shadowMode == .glow
            let custom = !quote.adaptsEffectColour && !appearance.activeEffectInheritsTextColour
            details {
                row("Colour", indented: true) {
                    DeskQuotePopup(label: "Effect colour", selection: model.effectColourMode(id),
                                   options: DeskQuoteEffectColourMode.allCases, title: { $0.rawValue })
                        .frame(width: DeskQuoteWorkspaceMetrics.inspectorColourPopupWidth(hasWell: custom))
                    .help("Adaptive uses the opposite of the adaptive text contrast colour; Text colours follows displayed text.")
                    if custom {
                        DeskQuoteInspectorColourWell(title: "Custom effect colour", selection: Binding(
                            get: { Color(nsColor: appearance.activeEffectColour) },
                            set: { value in
                                let rgba = DeskQuoteDesktopStyle.rgba(from: NSColor(value).withAlphaComponent(1))
                                if glow { model.desktopStyle(id, \.glowRGBA).wrappedValue = rgba }
                                else { model.desktopStyle(id, \.shadowRGBA).wrappedValue = rgba }
                            }), supportsOpacity: false)
                        .controlSize(.regular)
                        .frame(width: DeskQuoteWorkspaceMetrics.inspectorColourWellWidth, height: 20)
                        .id(appearance.shadowMode)
                    }
                }
                number("Opacity", glow ? model.desktopStyle(id, \.glowStrength) : model.desktopStyle(id, \.shadowStrength), 0...100, "%", indented: true)
                number("Blur", glow ? model.desktopStyle(id, \.glowBlur) : model.desktopStyle(id, \.shadowBlur), 0...30, "pt", indented: true)
                if !glow {
                    number("Horizontal", model.desktopStyle(id, \.shadowHorizontal), -20...20, "pt", indented: true)
                    number("Vertical", model.desktopStyle(id, \.shadowDistance), -20...20, "pt", indented: true)
                }
                resetButton(glow ? "Reset glow" : "Reset shadow") { model.resetShadowOrGlow(id) }
            }
        }

    }

    @ViewBuilder
    private func backgroundContent(_ quote: Quote, appearance: DeskQuoteDesktopStyle) -> some View {
        row("Background") {
            Toggle("Background", isOn: model.desktopStyle(id, \.showsBackground))
                .labelsHidden().toggleStyle(DeskQuoteCompactSwitchStyle())
        }
        if appearance.showsBackground {
            let custom = !quote.adaptsBackgroundColour
            details {
                row("Colour", indented: true) {
                    if quote.adaptsTextColour {
                        DeskQuotePopup(label: "Background colour", selection: model.desktopStyle(id, \.backgroundColourMode),
                                       options: DeskQuoteBackgroundColourMode.allCases, title: { $0.title })
                            .frame(width: DeskQuoteWorkspaceMetrics.inspectorColourPopupWidth(hasWell: custom))
                        .help("Match wallpaper follows its brightness; Contrast wallpaper reverses the pair. Both use opposite text and background colours.")
                    }
                    if custom {
                        if !quote.adaptsTextColour { Spacer(minLength: 0) }
                        DeskQuoteInspectorColourWell(title: "Custom background colour", selection: Binding(
                            get: { Color(nsColor: appearance.backgroundColour) },
                            set: { value in
                                model.desktopStyle(id, \.backgroundRGBA).wrappedValue =
                                    DeskQuoteDesktopStyle.rgba(from: NSColor(value).withAlphaComponent(1))
                            }), supportsOpacity: false)
                        .controlSize(.regular)
                        .frame(width: DeskQuoteWorkspaceMetrics.inspectorColourWellWidth, height: 20)
                    }
                }
                number("Opacity", model.desktopStyle(id, \.backgroundOpacity), 0...100, "%", indented: true)
                row("Padding", indented: true) {
                    DeskQuoteSegmentStrip(selection: model.desktopStyle(id, \.backgroundUsesIndividualPadding),
                                          options: [false, true], title: { $0 ? "By side" : "Uniform" })
                        .frame(width: DeskQuoteWorkspaceMetrics.inspectorControlsWidth)
                }
                if appearance.backgroundUsesIndividualPadding {
                    number("Top", model.desktopStyle(id, \.backgroundTopPadding), DeskQuoteDesktopStyle.individualBackgroundPaddingLimit, "pt", indented: true)
                    number("Right", model.desktopStyle(id, \.backgroundRightPadding), DeskQuoteDesktopStyle.individualBackgroundPaddingLimit, "pt", indented: true)
                    number("Bottom", model.desktopStyle(id, \.backgroundBottomPadding), DeskQuoteDesktopStyle.individualBackgroundPaddingLimit, "pt", indented: true)
                    number("Left", model.desktopStyle(id, \.backgroundLeftPadding), DeskQuoteDesktopStyle.individualBackgroundPaddingLimit, "pt", indented: true)
                } else {
                    number("All sides", model.desktopStyle(id, \.backgroundPadding), DeskQuoteDesktopStyle.uniformBackgroundPaddingLimit, "pt", indented: true)
                }
                number("Corners", model.desktopStyle(id, \.backgroundCornerRadius), 0...40, "pt", indented: true)
                resetButton("Reset background") { model.resetBackground(id) }
            }
        }
    }

    private func alignmentControl(custom: Bool) -> some View {
        let binding = model.alignment(id)
        let options: [TextAlign] = custom ? [.left, .center, .right, .justified] : [.auto, .left, .center, .right, .justified]
        return row("Alignment") {
            DeskQuoteSegmentStrip(selection: binding, options: options.map(\.rawValue), title: { raw in
                raw == TextAlign.center.rawValue ? "Centre" : raw.capitalized
            }, icon: { raw in
                switch TextAlign(rawValue: raw) {
                case .some(.left): return "text.alignleft"
                case .some(.center): return "text.aligncenter"
                case .some(.right): return "text.alignright"
                case .some(.justified): return "text.justify"
                default: return nil
                }
            })
            .frame(width: DeskQuoteWorkspaceMetrics.inspectorControlsWidth).id(custom)
        }
    }

    private func prepareContrastSample() {
        // Warm only the selected visible quote's local wallpaper when the
        // user opens Effects, not continuously while manual contrast is used.
        guard pane == .effects, let quote = model.quotes.first(where: { $0.id == id }),
              model.isVisible(quote), let screen = screens.first(where: { $0.deskQuoteID == quote.displayID }) ?? screens.first else { return }
        let style = quote.desktopStyle ?? .global
        guard quote.adaptsBackgroundColour || !style.showsBackground || style.backgroundOpacity < 100 else { return }
        DeskQuoteWallpaperContrast.prepare(for: screen)
    }

    private func number(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ unit: String,
                        indented: Bool = false) -> some View {
        row(title, indented: indented) {
            HStack(spacing: 4) {
                DeskQuoteNativeSlider(value: value, limits: range, title: title)
                    .controlSize(.mini)
                    .frame(minWidth: 38, maxWidth: .infinity)
                    .fixedSize(horizontal: false, vertical: true)
                DeskQuoteNumericField(value: value, limits: range, unit: unit, title: title)
            }
            .frame(width: DeskQuoteWorkspaceMetrics.inspectorControlsWidth)
        }
    }
}

// MARK: - General settings (including Sparkle updates)
private struct DeskQuoteRotationDurationField: View {
    @Binding var duration: DeskQuoteRotationDuration
    @State private var draft = ""
    @FocusState private var focused: Bool

    private func amount(for unit: DeskQuoteRotationUnit) -> Int {
        let entered = Int(draft.trimmingCharacters(in: .whitespacesAndNewlines)) ?? duration.amount
        return min(unit.maxAmount, max(1, entered))
    }

    private func commit() {
        let value = amount(for: duration.unit)
        if value != duration.amount { duration.amount = value }
        draft = String(value)
    }

    var body: some View {
        LabeledContent("Every") {
            HStack(spacing: 6) {
                TextField("Interval", text: $draft)
                    .labelsHidden().multilineTextAlignment(.trailing)
                    .monospacedDigit().frame(width: 88).focused($focused)
                    .accessibilityLabel(Text("Rotation interval"))
                    .onSubmit { commit(); focused = false }
                    .onChange(of: focused) { _, active in if !active { commit() } }
                DeskQuotePopup(label: "Interval unit", selection: Binding(
                    get: { duration.unit },
                    set: { unit in
                        let value = amount(for: unit)
                        duration = DeskQuoteRotationDuration(amount: value, unit: unit)
                        draft = String(value)
                        focused = false
                    }
                ), options: DeskQuoteRotationUnit.allCases, title: { $0.title })
                .frame(width: 104)
            }
        }
        .onAppear { draft = String(duration.amount) }
        .onChange(of: duration) { _, value in draft = String(value.amount) }
        .help("Enter an interval from one second up to 365 days. Changes restart the timer.")
    }
}

private struct DeskQuoteGeneralTab: View {
    @ObservedObject var model: SettingsModel
    let updater: SPUUpdater
    @State private var canCheck: Bool
    @State private var automatic: Bool
    @State private var showingDefaultFontBrowser = false
    @State private var pendingDefaultFontFamily: String? = nil
    @State private var showBackupExtra = false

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

    private func settingsRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, minHeight: DeskQuoteWorkspaceMetrics.rowHeight, alignment: .leading)
            .padding(.vertical, DeskQuoteWorkspaceMetrics.settingsRowInset)
    }

    private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .padding(.horizontal, DeskQuoteWorkspaceMetrics.panelInset)
            .padding(.vertical, 2)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.55),
                        in: RoundedRectangle(cornerRadius: 7))
    }

    private func heading(_ title: String) -> some View {
        DeskQuoteSectionTitle(title: title)
            .padding(.leading, 2)
    }

    private func switchRow(_ title: String, isOn: Binding<Bool>) -> some View {
        settingsRow {
            LabeledContent(title) {
                Toggle(title, isOn: isOn).labelsHidden().toggleStyle(DeskQuoteCompactSwitchStyle())
            }
        }
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: DeskQuoteWorkspaceMetrics.settingsSectionGap) {
                VStack(alignment: .leading, spacing: DeskQuoteWorkspaceMetrics.settingsCardGap) {
                    heading("App Settings")
                    settingsCard {
                        switchRow("Launch on login", isOn: Binding(
                            get: { model.openAtLogin }, set: { model.setOpenAtLogin($0) }
                        ))
                        Divider()
                        switchRow("Hide menu bar icon", isOn: $model.hideMenuBarIcon)
                        if model.hideMenuBarIcon {
                            settingsRow {
                                Text("To open Settings again, open DeskQuote from Applications or Spotlight while it is running.")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    settingsCard {
                        settingsRow {
                            HStack(spacing: 8) {
                                Button("Check for Updates…", action: updater.checkForUpdates)
                                    .disabled(!canCheck)
                                Spacer(minLength: 0)
                                Text(version).font(.caption).foregroundStyle(.secondary)
                                    .monospacedDigit().lineLimit(1)
                            }
                        }
                        Divider()
                        switchRow("Automatic updates", isOn: Binding(
                            get: { automatic },
                            set: { value in
                                automatic = value
                                updater.automaticallyChecksForUpdates = value
                            }
                        ))
                    }
                    settingsCard {
                        settingsRow {
                            HStack(spacing: 8) {
                                Button(action: model.importSettings) { Label("Import…", systemImage: "square.and.arrow.down") }
                                    .help("Import quotes and settings")
                                Button(action: model.exportSettings) { Label("Export…", systemImage: "square.and.arrow.up") }
                                    .help("Export quotes and settings")
                            }
                        }
                        Divider()
                        settingsRow {
                            DisclosureGroup("Extra", isExpanded: $showBackupExtra) {
                                Button("Open recovery folder", action: model.revealRecovery)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .disclosureGroupStyle(DeskQuoteCompactDisclosureStyle())
                        }
                        if model.recoveryFailed {
                            settingsRow {
                                Text("Automatic recovery could not be saved. Export a backup manually.")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: DeskQuoteWorkspaceMetrics.settingsCardGap) {
                    heading("Behaviour")
                    settingsCard {
                        switchRow("Hide all quotes", isOn: $model.hideAll)
                        Divider()
                        switchRow("Show main quote", isOn: $model.showMainQuote)
                            .help("The main quote follows your rotation settings. Pinned quotes stay visible independently.")
                        if model.showMainQuote {
                            Divider()
                            settingsRow {
                                LabeledContent("Rotation") {
                                    DeskQuotePopup(label: "Rotation", selection: $model.rotation,
                                                   options: RotationInterval.allCases, title: { $0.title })
                                        .frame(width: 156)
                                }
                            }
                            if model.rotation == .custom {
                                Divider()
                                settingsRow {
                                    DeskQuoteRotationDurationField(duration: $model.rotationDuration)
                                }
                            }
                            if model.rotation != .never {
                                Divider()
                                settingsRow {
                                    LabeledContent("Order") {
                                        DeskQuotePopup(label: "Order", selection: $model.rotationOrder,
                                                       options: [.sequential, .random], title: { $0 == .sequential ? "In order" : "Random" })
                                            .frame(width: 156)
                                    }
                                }
                            }
                            Divider()
                            settingsRow {
                                Button("Next quote", action: model.showNextQuote)
                                    .disabled(!model.quotes.contains { $0.pinned != true && $0.hidden != true && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.id != model.shownID })
                            }
                        }
                    }
                    settingsCard {
                        settingsRow {
                            LabeledContent("Default font") {
                                Button {
                                    pendingDefaultFontFamily = nil
                                    showingDefaultFontBrowser = true
                                } label: {
                                    Text((model.resolvedDefaultQuoteFont.familyName ?? model.resolvedDefaultQuoteFont.fontName) + "…")
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                .help("Choose an installed font for new quotes and Reset font.")
                            }
                        }
                        if NSFont(name: model.defaultQuoteFontName, size: 20) == nil {
                            settingsRow {
                                Text("The saved font is unavailable on this Mac. New quotes and Reset font use the local fallback until you choose an installed font.")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Divider()
                        settingsRow {
                            Button("Reset font") { model.defaultQuoteFontName = "ArialMT" }
                                .disabled(model.defaultQuoteFontName == "ArialMT")
                        }
                    }
                }
            }
            .frame(maxWidth: 500, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .scrollIndicators(.automatic)
        .scrollBounceBehavior(.basedOnSize)
        .font(.system(size: 11))
        .controlSize(.small)
        .sheet(isPresented: $showingDefaultFontBrowser, onDismiss: applyPendingDefaultFontFamily) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Choose default font").font(.headline)
                    .padding(.horizontal, 16).padding(.top, 16)
                DeskQuoteFontBrowser(model: model,
                    current: model.resolvedDefaultQuoteFont.familyName ?? "Arial") { name in
                    pendingDefaultFontFamily = name
                    showingDefaultFontBrowser = false
                }
            }
        }
        .onReceive(updater.publisher(for: \.canCheckForUpdates)) { canCheck = $0 }
        .onReceive(updater.publisher(for: \.automaticallyChecksForUpdates)) { automatic = $0 }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func applyPendingDefaultFontFamily() {
        guard let family = pendingDefaultFontFamily else { return }
        pendingDefaultFontFamily = nil
        if let font = SettingsModel.regularFont(in: family) { model.defaultQuoteFontName = font.fontName }
    }
}

/// A small screen with a 3×3 grid of spots to place the text.
struct PositionGrid: View {
    @Binding var selection: Position

    var body: some View {
        Grid(horizontalSpacing: 3, verticalSpacing: 3) {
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
                .frame(width: 28, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(position.title)
        .accessibilityLabel(Text(position.title))
        .accessibilityAddTraits(selected ? .isSelected : [])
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
            // Visible height, slant from vertical, and minimum horizontal gap.
            // Preserve the original body/stem proportions, widths and canvas.
            let height: CGFloat = 8.9
            let slant = CGFloat(tan(14.0 * Double.pi / 180.0))
            let gap: CGFloat = 1.7
            let bodyHeight = height * 5.2 / 9.4
            let stemHeight = height - bodyHeight
            let bodyWidth: CGFloat = 6.2
            let stemWidth = bodyWidth * 0.55
            let bodyShift = bodyHeight * slant
            let stemShift = stemHeight * slant
            let offset = bodyWidth + bodyShift - stemShift + gap
            let visibleWidth = bodyWidth + bodyShift + offset
            let x = (18.0 - visibleWidth) / 2.0
            let top = (16.0 - height) / 2.0
            let middle = top + stemHeight
            let bottom = top + height
            let bodyRight = x + bodyWidth + bodyShift
            let points: [NSPoint] = [
                NSPoint(x: bodyRight - stemWidth - stemShift, y: top),
                NSPoint(x: bodyRight - stemShift, y: top),
                NSPoint(x: bodyRight, y: middle),
                NSPoint(x: x + bodyWidth, y: bottom),
                NSPoint(x: x, y: bottom),
                NSPoint(x: x + bodyShift, y: middle),
                NSPoint(x: bodyRight - stemWidth, y: middle)
            ]
            for mark in [points, points.map({ NSPoint(x: $0.x + offset, y: 16.0 - $0.y) })] {
                let path = NSBezierPath()
                path.move(to: mark[0])
                for point in mark.dropFirst() { path.line(to: point) }
                path.close()
                path.fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "DeskQuote"
        return image
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSToolbarDelegate, NSWindowDelegate {
    private var overlay: DesktopOverlays!
    private var model: SettingsModel!
    private var settingsWindow: NSWindow?
    private let workspaceMinimum = NSSize(width: 337, height: 347)
    private var correctingWorkspaceFrame = false
    private let workspaceNavigation = DeskQuoteWorkspaceNavigation()
    private weak var workspaceNavigationItem: NSToolbarItem?
    private let workspacePageItem = NSToolbarItem.Identifier("DeskQuote.WorkspacePage")
    private let settingsSymbol = "gear"
    private var statusItem: NSStatusItem!
    private var dragPanel: NSPanel?
    private var cancelPositionItem: NSMenuItem?
    private var visibilityItem: NSMenuItem?
    private var screenLockObservers: [NSObjectProtocol] = []
    private var rotationTimer: Timer?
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
            self.updateVisibilityMenuItem()
            self.overlay.refresh()
            self.scheduleRotation()
        }
        model.onRotationChange = { [weak self] in self?.scheduleRotation() }
        model.onPositionRequest = { [weak self] id in
            if let id = id { self?.startPositioning(id) } else { self?.cancelPositioning() }
        }
        model.anchorGeometry = { [weak self] id in self?.overlay.anchorGeometry(id) }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in self?.cancelPositioning() }
        NotificationCenter.default.addObserver(forName: DeskQuoteWallpaperContrast.sampleDidLoad,
            object: nil, queue: .main) { [weak self] _ in
                guard let self = self, self.model.quotes.contains(where: {
                    $0.adaptiveColour == true && self.model.isVisible($0)
                }) else { return }
                self.overlay.refresh(forceAdaptive: true)
            }
        installEditMenu()

        // Keep the existing 30-second maintenance heartbeat. Also reconcile
        // the one-shot rotation deadline after wall-clock or time-zone changes.
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.scheduleRotation()
            self.model.saveRecoveryIfNeeded()
            if self.model.quotes.contains(where: { $0.adaptiveColour == true && self.model.isVisible($0) }) {
                DeskQuoteWallpaperContrast.invalidateLookups()
                self.overlay.refresh(forceAdaptive: true)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            DeskQuoteWallpaperContrast.invalidateLookups()
            self?.model.rotateIfDue()
            self?.scheduleRotation()
            self?.overlay.refresh(forceAdaptive: true)
        }
        model.rotateIfDue()
        scheduleRotation()
        model.saveRecoveryIfNeeded()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.isVisible = !model.hideMenuBarIcon
        if let button = statusItem.button {
            button.image = DeskQuoteMenuMark.image()
            button.imagePosition = .imageOnly
            button.toolTip = "DeskQuote — Settings and desktop quotes"
            button.setAccessibilityLabel("DeskQuote")
        }
        let menu = NSMenu(title: "DeskQuote")
        func item(_ title: String, _ action: Selector, key: String = "", symbol: String? = nil) -> NSMenuItem {
            let result = NSMenuItem(title: title, action: action, keyEquivalent: key)
            result.target = self
            if let symbol = symbol { result.image = menuChromeSymbol(symbol) }
            return result
        }
        menu.addItem(item(isReleasePreview ? "Settings (Preview)…" : "Settings…", #selector(showSettings), symbol: settingsSymbol))
        menu.addItem(item("New Quote", #selector(newQuote), symbol: "plus"))
        menu.addItem(item("Next Quote", #selector(showNextQuote), symbol: "arrow.right"))
        let visibility = item("", #selector(toggleAllQuotes))
        visibilityItem = visibility
        updateVisibilityMenuItem()
        menu.addItem(visibility)
        let cancel = item("Cancel Positioning", #selector(cancelPositioning))
        cancel.isHidden = true
        cancelPositionItem = cancel
        menu.addItem(cancel)
        menu.addItem(.separator())
        menu.addItem(item("Import Backup…", #selector(importBackup), symbol: "square.and.arrow.down"))
        menu.addItem(item("Export Backup…", #selector(exportBackup), symbol: "square.and.arrow.up"))
        menu.addItem(.separator())
        menu.addItem(item("About DeskQuote", #selector(showAbout), symbol: "info.circle"))
        menu.addItem(item("Check for Updates…", #selector(checkForUpdates), symbol: "arrow.down.circle"))
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit DeskQuote", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        quit.keyEquivalentModifierMask = [.command]
        quit.image = menuChromeSymbol("xmark.rectangle")
        menu.addItem(quit)
        statusItem.menu = menu
        model.onMenuBarVisibilityChange = { [weak self] hidden in
            self?.statusItem?.isVisible = !hidden
        }
        updaterController.startUpdater()
        if isReleasePreview && CommandLine.arguments.contains("--deskquote-preview-settings") {
            DispatchQueue.main.async { [weak self] in
                self?.showSettings()
                self?.selectWorkspacePage(1)
            }
        }
        if let notice = model.recoveryNotice {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "DeskQuote recovery"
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
        guard let (rect, text, backgroundColour) = overlay.dragSnapshot(id) else { NSSound.beep(); return }
        var strokeExtent: CGFloat = 0
        var effectShadowPadding: CGFloat = 0
        if text.length > 0 {
            let range = NSRange(location: 0, length: text.length)
            text.enumerateAttributes(in: range) { attrs, _, _ in
                guard let width = (attrs[.strokeWidth] as? NSNumber)?.doubleValue, width != 0 else { return }
                let size = (attrs[.font] as? NSFont)?.pointSize ?? DeskQuoteRichFormatting.logicalFont(attrs).pointSize
                let extent = size * CGFloat(abs(width)) / (width < 0 ? 100 : 200)
                strokeExtent = max(strokeExtent, extent)
            }
            if let shadow = text.attribute(.shadow, at: 0, effectiveRange: nil) as? NSShadow {
                effectShadowPadding = ceil(4 * shadow.shadowBlurRadius + max(abs(shadow.shadowOffset.width), abs(shadow.shadowOffset.height)) + 4)
            }
        }
        let appearance = model.quotes.first(where: { $0.id == id })?.desktopStyle ?? .global
        let effectMargin: CGFloat = strokeExtent > 0 || effectShadowPadding > 0
            ? max(14, ceil(strokeExtent + 4) + effectShadowPadding) : 10
        let margin = max(effectMargin, appearance.showsBackground ? appearance.maximumBackgroundPadding + 4 : 0)
        let panelRect = rect.insetBy(dx: -margin, dy: -margin)
        let panel = NSPanel(contentRect: panelRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let handle = DeskQuoteDragHandle(frame: NSRect(origin: .zero, size: panelRect.size), text: text, margin: margin, appearance: appearance, backgroundColour: backgroundColour)
        handle.onDrop = { [weak self] rect in
            guard let self = self else { return }
            let mouse = NSEvent.mouseLocation
            let centre = NSPoint(x: rect.midX, y: rect.midY)
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(centre) })
                    ?? NSScreen.screens.first(where: { $0.frame.contains(mouse) })
                    ?? NSScreen.screens.first else { self.cancelPositioning(); return }
            let area = screen.visibleFrame
            let freeX = max(0, area.width - rect.width)
            let x = freeX > 0 ? Double((rect.minX - area.minX) / freeX * 100) : 50
            let anchor = (self.model.quotes.first(where: { $0.id == id })?.desktopStyle ?? .global).verticalAnchor
            let y = anchor.percent(topOffset: area.maxY - rect.maxY,
                labelHeight: rect.height, screenHeight: area.height)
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

    private func scheduleRotation() {
        guard let delay = model.nextRotationDelay() else {
            rotationTimer?.invalidate(); rotationTimer = nil
            return
        }
        let interval = max(0.05, delay)
        let deadline = Date().addingTimeInterval(interval)
        if let current = rotationTimer, current.isValid,
           abs(current.fireDate.timeIntervalSince(deadline)) < 0.1 { return }
        rotationTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.rotationTimer = nil
            self.model.rotateIfDue()
            self.scheduleRotation()
        }
        rotationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func updateVisibilityMenuItem() {
        visibilityItem?.title = model.hideAll ? "Show All Quotes" : "Hide All Quotes"
        visibilityItem?.image = menuChromeSymbol(model.hideAll ? "eye" : "eye.slash")
    }

    @objc private func toggleAllQuotes() { model.hideAll.toggle() }

    @objc private func checkForUpdates() {
        guard updaterController.updater.canCheckForUpdates else { return }
        NSApp.activate(ignoringOtherApps: true)
        updaterController.updater.checkForUpdates()
    }
    func applicationWillTerminate(_ notification: Notification) {
        rotationTimer?.invalidate(); rotationTimer = nil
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
        selectWorkspacePage(0)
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

    private func menuChromeSymbol(_ name: String) -> NSImage? {
        compactNavigationSymbol(name, description: "",
                                points: 14,
                                weight: .regular, canvasSize: 14)
    }

    private func compactNavigationSymbol(_ name: String, description: String,
                                         points: CGFloat, weight: NSFont.Weight,
                                         canvasSize: CGFloat = 18) -> NSImage? {
        guard let original = NSImage(systemSymbolName: name, accessibilityDescription: description),
              let symbol = original.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: points, weight: weight)) else { return nil }
        let canvas = NSImage(size: NSSize(width: canvasSize, height: canvasSize), flipped: false) { rect in
            let size = symbol.size
            guard size.width > 0, size.height > 0 else { return false }
            let scale = min(points / size.width, points / size.height)
            let width = size.width * scale
            let height = size.height * scale
            let target = NSRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
            symbol.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        canvas.isTemplate = true
        canvas.accessibilityDescription = description
        return canvas
    }

    private func updateWorkspaceNavigationItem() {
        let settings = workspaceNavigation.page == 1
        workspaceNavigationItem?.image = compactNavigationSymbol(
            settings ? "chevron.left" : settingsSymbol,
            description: settings ? "Back to quotes" : "Settings",
            points: settings ? DeskQuoteWorkspaceMetrics.toolbarBackPoints : DeskQuoteWorkspaceMetrics.toolbarGearPoints,
            weight: settings ? .bold : .medium)
        workspaceNavigationItem?.label = settings ? "Quotes" : "Settings"
        workspaceNavigationItem?.toolTip = settings ? "Back to quotes" : "Settings"
        settingsWindow?.title = settings ? "DeskQuote Settings" : "DeskQuote"
    }

    private func selectWorkspacePage(_ page: Int) {
        workspaceNavigation.page = page
        updateWorkspaceNavigationItem()
    }

    @objc private func switchWorkspacePage(_ sender: Any?) {
        settingsWindow?.makeFirstResponder(nil)
        selectWorkspacePage(workspaceNavigation.page == 0 ? 1 : 0)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, workspacePageItem]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, workspacePageItem]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard identifier == workspacePageItem else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.target = self
        item.action = #selector(switchWorkspacePage(_:))
        workspaceNavigationItem = item
        updateWorkspaceNavigationItem()
        return item
    }

    // Enforce the user-specified full frame, including titlebar. The delegate
    // guards live resizing and catches external/programmatic undersizing too.
    private func enforceWorkspaceMinimum(_ window: NSWindow) {
        guard !correctingWorkspaceFrame, !window.styleMask.contains(.fullScreen) else { return }
        let frame = window.frame
        let width = max(workspaceMinimum.width, frame.width)
        let height = max(workspaceMinimum.height, frame.height)
        guard width != frame.width || height != frame.height else { return }
        correctingWorkspaceFrame = true
        defer { correctingWorkspaceFrame = false }
        window.setFrame(NSRect(x: frame.minX, y: frame.maxY - height, width: width, height: height), display: true)
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard sender === settingsWindow else { return frameSize }
        return NSSize(width: max(workspaceMinimum.width, frameSize.width),
                      height: max(workspaceMinimum.height, frameSize.height))
    }

    func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settingsWindow else { return }
        enforceWorkspaceMinimum(window)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settingsWindow else { return }
        enforceWorkspaceMinimum(window)
    }

    @objc private func showSettings() {
        if settingsWindow == nil {
            let page = NSHostingController(rootView: DeskQuoteWorkspace(navigation: workspaceNavigation,
                model: model, updater: updaterController.updater))
            page.sizingOptions = []
            let window = NSWindow(contentViewController: page)
            window.styleMask = [.titled, .closable, .resizable]
            // Use native full-screen and window tiling, even as a menu-bar app.
            window.collectionBehavior.remove([.fullScreenAuxiliary, .fullScreenNone, .fullScreenDisallowsTiling])
            window.collectionBehavior.insert([.fullScreenPrimary, .fullScreenAllowsTiling])
            let toolbar = NSToolbar(identifier: "DeskQuote.CompactWorkspaceToolbar")
            toolbar.delegate = self
            toolbar.allowsUserCustomization = false
            toolbar.autosavesConfiguration = false
            toolbar.displayMode = .iconOnly
            window.toolbar = toolbar
            window.toolbarStyle = .unifiedCompact
            window.title = "DeskQuote"
            let available = NSScreen.main?.visibleFrame.size ?? NSSize(width: 520, height: 480)
            let initialSize = NSSize(width: max(workspaceMinimum.width, min(520, available.width)),
                                     height: max(workspaceMinimum.height, min(480, available.height)))
            window.setFrame(NSRect(origin: window.frame.origin, size: initialSize), display: false)
            window.isReleasedWhenClosed = false
            window.tabbingMode = .disallowed
            window.center()
            // Start with the new compact size, not a collapsed Build 42 frame.
            _ = window.setFrameUsingName("DeskQuote.SettingsWindow.v6")
            window.setFrameAutosaveName("DeskQuote.SettingsWindow.v6")
            settingsWindow = window
            window.delegate = self
            updateWorkspaceNavigationItem()
        }
        NSApp.activate(ignoringOtherApps: true)
        if let window = settingsWindow {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.contentMinSize = window.contentRect(forFrameRect: NSRect(origin: .zero, size: workspaceMinimum)).size
            window.minSize = workspaceMinimum
            enforceWorkspaceMinimum(window)
            window.makeKeyAndOrderFront(nil)
        }
    }

    // Quote keyboard shortcuts and sidebar arrows share one model history.
    // Auxiliary windows (e.g. the font search sheet) may still use native undo.
    private var usesQuoteHistory: Bool {
        guard let key = NSApp.keyWindow else { return false }
        return key === settingsWindow || key is NSColorPanel
    }

    @objc private func undoEdit(_ sender: Any?) {
        if usesQuoteHistory { model.undoQuoteChange() }
        else { _ = NSApp.sendAction(Selector(("undo:")), to: nil, from: sender) }
    }

    @objc private func redoEdit(_ sender: Any?) {
        if usesQuoteHistory { model.redoQuoteChange() }
        else { _ = NSApp.sendAction(Selector(("redo:")), to: nil, from: sender) }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(checkForUpdates) {
            return updaterController.updater.canCheckForUpdates
        }
        if menuItem.action == #selector(undoEdit(_:)) {
            return usesQuoteHistory ? model.canUndoQuote : (NSApp.keyWindow?.firstResponder?.undoManager?.canUndo ?? false)
        }
        if menuItem.action == #selector(redoEdit(_:)) {
            return usesQuoteHistory ? model.canRedoQuote : (NSApp.keyWindow?.firstResponder?.undoManager?.canRedo ?? false)
        }
        return true
    }

    // Menu-bar-only apps need an explicit Edit menu for standard shortcuts.
    private func installEditMenu() {
        let edit = NSMenu(title: "Edit")
        let undo = edit.addItem(withTitle: "Undo", action: #selector(undoEdit(_:)), keyEquivalent: "z")
        undo.target = self
        let redo = edit.addItem(withTitle: "Redo", action: #selector(redoEdit(_:)), keyEquivalent: "z")
        redo.target = self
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
        let applicationMenu = NSMenu(title: "DeskQuote")
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: "")
        settings.target = self
        applicationMenu.addItem(settings)
        applicationMenu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit DeskQuote",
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
