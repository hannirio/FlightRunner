import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Personalization Enums

enum ThemeMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色模式"
        case .dark: return "夜间模式"
        }
    }

    var iconName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

enum BackgroundMaterialStyle: String, CaseIterable, Identifiable {
    case frosted
    case clearGlass
    case solid

    var id: String { rawValue }

    var label: String {
        switch self {
        case .frosted: return "磨砂毛玻璃"
        case .clearGlass: return "极简清透"
        case .solid: return "纯色高对比"
        }
    }

    var subtitle: String {
        switch self {
        case .frosted: return "macOS 经典磨砂背景"
        case .clearGlass: return "更通透，突出桌面壁纸"
        case .solid: return "无模糊纯色底，置顶最清晰"
        }
    }
}

enum UIDensity: String, CaseIterable, Identifiable {
    case compact
    case standard
    case large

    var id: String { rawValue }

    var label: String {
        switch self {
        case .compact: return "紧凑"
        case .standard: return "标准"
        case .large: return "大字"
        }
    }

    var fontScale: CGFloat {
        switch self {
        case .compact: return 0.90
        case .standard: return 1.00
        case .large: return 1.13
        }
    }

    var outerPadding: CGFloat {
        switch self {
        case .compact: return 11
        case .standard: return 14
        case .large: return 16
        }
    }

    var sectionSpacing: CGFloat {
        switch self {
        case .compact: return 7
        case .standard: return 9
        case .large: return 11
        }
    }

    var groupPadding: CGFloat {
        switch self {
        case .compact: return 7.5
        case .standard: return 9
        case .large: return 11
        }
    }

    var rowSpacing: CGFloat {
        switch self {
        case .compact: return 4
        case .standard: return 5
        case .large: return 6.5
        }
    }

    var cellPaddingH: CGFloat {
        switch self {
        case .compact: return 7
        case .standard: return 8
        case .large: return 10
        }
    }

    var cellPaddingV: CGFloat {
        switch self {
        case .compact: return 5
        case .standard: return 6.5
        case .large: return 8.5
        }
    }

    var headerControlSize: CGFloat {
        switch self {
        case .compact: return 24
        case .standard: return 26
        case .large: return 29
        }
    }

    var defaultTwoColumnWidth: CGFloat {
        switch self {
        case .compact: return 596
        case .standard: return 636
        case .large: return 696
        }
    }

    var defaultThreeColumnWidth: CGFloat {
        switch self {
        case .compact: return 860
        case .standard: return 916
        case .large: return 1004
        }
    }

    func font(_ base: CGFloat) -> CGFloat {
        ((base * fontScale) * 2).rounded() / 2
    }
}

enum CornerStyle: String, CaseIterable, Identifiable {
    case small
    case medium
    case large

    var id: String { rawValue }

    var label: String {
        switch self {
        case .small: return "小圆角"
        case .medium: return "标准"
        case .large: return "大圆角"
        }
    }

    var outerRadius: CGFloat {
        switch self {
        case .small: return 12
        case .medium: return 20
        case .large: return 26
        }
    }

    var groupRadius: CGFloat {
        switch self {
        case .small: return 9
        case .medium: return 13
        case .large: return 16
        }
    }

    var cellRadius: CGFloat {
        switch self {
        case .small: return 7
        case .medium: return 9
        case .large: return 11
        }
    }

    var headerBarRadius: CGFloat {
        switch self {
        case .small: return 8
        case .medium: return 10
        case .large: return 12
        }
    }
}

enum AppearancePreset: String, CaseIterable, Identifiable {
    case systemClassic
    case deepGlass
    case brightDaylight
    case minimalTransparent
    case nightHighContrast

    var id: String { rawValue }

    var label: String {
        switch self {
        case .systemClassic: return "跟随系统"
        case .deepGlass: return "深邃毛玻璃"
        case .brightDaylight: return "清透白昼"
        case .minimalTransparent: return "极简透明"
        case .nightHighContrast: return "暗夜高对比"
        }
    }

    var iconName: String {
        switch self {
        case .systemClassic: return "circle.lefthalf.filled"
        case .deepGlass: return "moon.stars.fill"
        case .brightDaylight: return "sun.max.fill"
        case .minimalTransparent: return "sparkles"
        case .nightHighContrast: return "eye.fill"
        }
    }

    var spec: PresetSpec {
        switch self {
        case .systemClassic:
            return PresetSpec(
                themeMode: .system,
                materialStyle: .frosted,
                backgroundOpacity: 0.85,
                windowOpacity: 1.0,
                idleDimmingEnabled: false,
                idleOpacity: 0.58,
                density: .standard,
                cornerStyle: .medium
            )
        case .deepGlass:
            return PresetSpec(
                themeMode: .dark,
                materialStyle: .frosted,
                backgroundOpacity: 0.88,
                windowOpacity: 1.0,
                idleDimmingEnabled: false,
                idleOpacity: 0.58,
                density: .standard,
                cornerStyle: .medium
            )
        case .brightDaylight:
            return PresetSpec(
                themeMode: .light,
                materialStyle: .frosted,
                backgroundOpacity: 0.86,
                windowOpacity: 1.0,
                idleDimmingEnabled: false,
                idleOpacity: 0.62,
                density: .standard,
                cornerStyle: .medium
            )
        case .minimalTransparent:
            return PresetSpec(
                themeMode: .system,
                materialStyle: .clearGlass,
                backgroundOpacity: 0.42,
                windowOpacity: 0.96,
                idleDimmingEnabled: true,
                idleOpacity: 0.58,
                density: .compact,
                cornerStyle: .large
            )
        case .nightHighContrast:
            return PresetSpec(
                themeMode: .dark,
                materialStyle: .solid,
                backgroundOpacity: 0.96,
                windowOpacity: 1.0,
                idleDimmingEnabled: false,
                idleOpacity: 0.65,
                density: .standard,
                cornerStyle: .small
            )
        }
    }

    struct PresetSpec {
        let themeMode: ThemeMode
        let materialStyle: BackgroundMaterialStyle
        let backgroundOpacity: Double
        let windowOpacity: Double
        let idleDimmingEnabled: Bool
        let idleOpacity: Double
        let density: UIDensity
        let cornerStyle: CornerStyle
    }
}

// MARK: - Appearance Settings Store (UserDefaults-backed, Live Preview)

@MainActor
final class AppearanceSettings: ObservableObject {
    private enum Keys {
        static let themeMode = "FlightRunner.Appearance.ThemeMode"
        static let materialStyle = "FlightRunner.Appearance.MaterialStyle"
        static let backgroundOpacity = "FlightRunner.Appearance.BackgroundOpacity"
        static let windowOpacity = "FlightRunner.Appearance.WindowOpacity"
        static let idleDimmingEnabled = "FlightRunner.Appearance.IdleDimmingEnabled"
        static let idleOpacity = "FlightRunner.Appearance.IdleOpacity"
        static let density = "FlightRunner.Appearance.Density"
        static let cornerStyle = "FlightRunner.Appearance.CornerStyle"
        static let isLocked = "FlightRunner.Appearance.IsLocked"
        static let customWidth2Col = "FlightRunner.Window.CustomWidth2Col"
        static let customWidth3Col = "FlightRunner.Window.CustomWidth3Col"
        static let customHeight = "FlightRunner.Window.CustomHeight"
    }

    private let defaults = UserDefaults.standard

    @Published var themeMode: ThemeMode {
        didSet { defaults.set(themeMode.rawValue, forKey: Keys.themeMode) }
    }

    @Published var materialStyle: BackgroundMaterialStyle {
        didSet { defaults.set(materialStyle.rawValue, forKey: Keys.materialStyle) }
    }

    @Published var backgroundOpacity: Double {
        didSet {
            let clamped = Self.clamp(backgroundOpacity, min: 0.15, max: 1.0)
            if clamped != backgroundOpacity {
                backgroundOpacity = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.backgroundOpacity)
        }
    }

    @Published var windowOpacity: Double {
        didSet {
            let clamped = Self.clamp(windowOpacity, min: 0.35, max: 1.0)
            if clamped != windowOpacity {
                windowOpacity = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.windowOpacity)
            triggerActiveOpacityPreview()
        }
    }

    @Published var idleDimmingEnabled: Bool {
        didSet { defaults.set(idleDimmingEnabled, forKey: Keys.idleDimmingEnabled) }
    }

    @Published var idleOpacity: Double {
        didSet {
            let clamped = Self.clamp(idleOpacity, min: 0.25, max: 0.95)
            if clamped != idleOpacity {
                idleOpacity = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.idleOpacity)
        }
    }

    @Published var density: UIDensity {
        didSet { defaults.set(density.rawValue, forKey: Keys.density) }
    }

    @Published var cornerStyle: CornerStyle {
        didSet { defaults.set(cornerStyle.rawValue, forKey: Keys.cornerStyle) }
    }

    @Published var isLocked: Bool {
        didSet { defaults.set(isLocked, forKey: Keys.isLocked) }
    }

    // Custom window size state (nil = auto-fit)
    @Published var customWidth2Col: CGFloat? {
        didSet {
            if let v = customWidth2Col {
                defaults.set(Double(v), forKey: Keys.customWidth2Col)
            } else {
                defaults.removeObject(forKey: Keys.customWidth2Col)
            }
        }
    }

    @Published var customWidth3Col: CGFloat? {
        didSet {
            if let v = customWidth3Col {
                defaults.set(Double(v), forKey: Keys.customWidth3Col)
            } else {
                defaults.removeObject(forKey: Keys.customWidth3Col)
            }
        }
    }

    @Published var customHeight: CGFloat? {
        didSet {
            if let v = customHeight {
                defaults.set(Double(v), forKey: Keys.customHeight)
            } else {
                defaults.removeObject(forKey: Keys.customHeight)
            }
        }
    }

    // Live runtime state (non-persisted)
    @Published var currentCardSize: CGSize = CGSize(width: 636, height: 540)
    @Published var isPreviewingActiveOpacity: Bool = false
    @Published var isOriginPopoverOpen: Bool = false

    private var previewOpacityTask: Task<Void, Never>?

    init() {
        let d = UserDefaults.standard
        self.themeMode = ThemeMode(rawValue: d.string(forKey: Keys.themeMode) ?? "") ?? .system
        self.materialStyle = BackgroundMaterialStyle(rawValue: d.string(forKey: Keys.materialStyle) ?? "") ?? .frosted

        if d.object(forKey: Keys.backgroundOpacity) != nil {
            self.backgroundOpacity = Self.clamp(d.double(forKey: Keys.backgroundOpacity), min: 0.15, max: 1.0)
        } else {
            self.backgroundOpacity = 0.85
        }

        if d.object(forKey: Keys.windowOpacity) != nil {
            self.windowOpacity = Self.clamp(d.double(forKey: Keys.windowOpacity), min: 0.35, max: 1.0)
        } else {
            self.windowOpacity = 1.0
        }

        self.idleDimmingEnabled = d.bool(forKey: Keys.idleDimmingEnabled)

        if d.object(forKey: Keys.idleOpacity) != nil {
            self.idleOpacity = Self.clamp(d.double(forKey: Keys.idleOpacity), min: 0.25, max: 0.95)
        } else {
            self.idleOpacity = 0.58
        }

        self.density = UIDensity(rawValue: d.string(forKey: Keys.density) ?? "") ?? .standard
        self.cornerStyle = CornerStyle(rawValue: d.string(forKey: Keys.cornerStyle) ?? "") ?? .medium
        self.isLocked = d.bool(forKey: Keys.isLocked)

        if d.object(forKey: Keys.customWidth2Col) != nil {
            self.customWidth2Col = CGFloat(d.double(forKey: Keys.customWidth2Col))
        } else {
            self.customWidth2Col = nil
        }

        if d.object(forKey: Keys.customWidth3Col) != nil {
            self.customWidth3Col = CGFloat(d.double(forKey: Keys.customWidth3Col))
        } else {
            self.customWidth3Col = nil
        }

        if d.object(forKey: Keys.customHeight) != nil {
            self.customHeight = CGFloat(d.double(forKey: Keys.customHeight))
        } else {
            self.customHeight = nil
        }
    }

    var hasCustomSize: Bool {
        customWidth2Col != nil || customWidth3Col != nil || customHeight != nil
    }

    func customWidth(isThreeColumn: Bool) -> CGFloat? {
        isThreeColumn ? customWidth3Col : customWidth2Col
    }

    func setCustomWidth(_ width: CGFloat, isThreeColumn: Bool) {
        if isThreeColumn {
            customWidth3Col = width
        } else {
            customWidth2Col = width
        }
    }

    func clearCustomSize() {
        customWidth2Col = nil
        customWidth3Col = nil
        customHeight = nil
    }

    func applyPreset(_ preset: AppearancePreset) {
        let s = preset.spec
        themeMode = s.themeMode
        materialStyle = s.materialStyle
        backgroundOpacity = s.backgroundOpacity
        windowOpacity = s.windowOpacity
        idleDimmingEnabled = s.idleDimmingEnabled
        idleOpacity = s.idleOpacity
        density = s.density
        cornerStyle = s.cornerStyle
    }

    func resetAppearanceToDefaults() {
        applyPreset(.systemClassic)
        isLocked = false
    }

    var activePreset: AppearancePreset? {
        for preset in AppearancePreset.allCases {
            let s = preset.spec
            if themeMode == s.themeMode
                && materialStyle == s.materialStyle
                && abs(backgroundOpacity - s.backgroundOpacity) < 0.025
                && abs(windowOpacity - s.windowOpacity) < 0.025
                && idleDimmingEnabled == s.idleDimmingEnabled
                && (!idleDimmingEnabled || abs(idleOpacity - s.idleOpacity) < 0.025)
                && density == s.density
                && cornerStyle == s.cornerStyle {
                return preset
            }
        }
        return nil
    }

    private func triggerActiveOpacityPreview() {
        guard idleDimmingEnabled else { return }
        previewOpacityTask?.cancel()
        isPreviewingActiveOpacity = true
        previewOpacityTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard !Task.isCancelled else { return }
            self.isPreviewingActiveOpacity = false
        }
    }

    private static func clamp(_ value: Double, min minVal: Double, max maxVal: Double) -> Double {
        Swift.min(Swift.max(value, minVal), maxVal)
    }
}

// MARK: - Adaptive Semantic Theme Palette (Light & Dark)

struct CardThemePalette {
    let isDark: Bool
    let materialStyle: BackgroundMaterialStyle
    let backgroundOpacity: Double

    init(colorScheme: ColorScheme, materialStyle: BackgroundMaterialStyle, backgroundOpacity: Double) {
        self.isDark = (colorScheme == .dark)
        self.materialStyle = materialStyle
        self.backgroundOpacity = min(max(backgroundOpacity, 0.15), 1.0)
    }

    // Semantic Price & Accent Colors (High contrast in both Light and Dark)
    var goodPrice: Color {
        isDark
            ? Color(red: 0.30, green: 0.90, blue: 0.56)
            : Color(red: 0.04, green: 0.54, blue: 0.27)
    }

    var highPrice: Color {
        isDark
            ? Color(red: 1.00, green: 0.42, blue: 0.42)
            : Color(red: 0.82, green: 0.17, blue: 0.20)
    }

    var bargainAmber: Color {
        isDark
            ? Color(red: 1.00, green: 0.72, blue: 0.28)
            : Color(red: 0.80, green: 0.42, blue: 0.02)
    }

    var accentCyan: Color {
        isDark
            ? Color(red: 0.32, green: 0.84, blue: 1.00)
            : Color(red: 0.00, green: 0.47, blue: 0.74)
    }

    var locationGreen: Color {
        isDark
            ? Color(red: 0.30, green: 0.88, blue: 0.54)
            : Color(red: 0.08, green: 0.60, blue: 0.29)
    }

    var pinOrange: Color {
        isDark
            ? Color(red: 1.00, green: 0.62, blue: 0.22)
            : Color(red: 0.86, green: 0.43, blue: 0.04)
    }

    // Text Hierarchy
    var primaryText: Color {
        isDark
            ? Color.white.opacity(0.95)
            : Color(red: 0.09, green: 0.10, blue: 0.13)
    }

    var secondaryText: Color {
        isDark
            ? Color.white.opacity(0.62)
            : Color(red: 0.31, green: 0.34, blue: 0.40)
    }

    var tertiaryText: Color {
        isDark
            ? Color.white.opacity(0.46)
            : Color(red: 0.45, green: 0.48, blue: 0.54)
    }

    // VisualEffectView Blur Configuration
    var visualEffectMaterial: NSVisualEffectView.Material {
        switch materialStyle {
        case .frosted:
            return isDark ? .hudWindow : .popover
        case .clearGlass:
            return isDark ? .hudWindow : .underWindowBackground
        case .solid:
            return .hudWindow
        }
    }

    var visualEffectAlpha: CGFloat {
        switch materialStyle {
        case .frosted:
            return CGFloat(min(1.0, max(0.12, backgroundOpacity * (isDark ? 1.0 : 1.05))))
        case .clearGlass:
            return CGFloat(min(0.68, max(0.08, backgroundOpacity * 0.48)))
        case .solid:
            return 0.0
        }
    }

    // Outer Backdrop Overlay (layered over NSVisualEffectView)
    var backdropGradientColors: [Color] {
        let op = backgroundOpacity
        switch materialStyle {
        case .frosted:
            if isDark {
                let extraSolid = max(0.0, (op - 0.55) * 1.45)
                return [
                    Color(red: 0.11, green: 0.12, blue: 0.15).opacity(0.10 * op + extraSolid * 0.72),
                    Color(red: 0.05, green: 0.06, blue: 0.08).opacity(0.24 * op + extraSolid * 0.80)
                ]
            } else {
                let extraSolid = max(0.0, (op - 0.45) * 1.15)
                return [
                    Color(red: 0.99, green: 0.99, blue: 1.00).opacity(0.24 * op + extraSolid * 0.62),
                    Color(red: 0.93, green: 0.95, blue: 0.98).opacity(0.20 * op + extraSolid * 0.65)
                ]
            }
        case .clearGlass:
            if isDark {
                return [
                    Color.white.opacity(0.06 * op),
                    Color.black.opacity(0.22 * op)
                ]
            } else {
                return [
                    Color.white.opacity(0.38 * op),
                    Color(red: 0.92, green: 0.94, blue: 0.98).opacity(0.28 * op)
                ]
            }
        case .solid:
            if isDark {
                let solidOp = max(0.22, op)
                return [
                    Color(red: 0.125, green: 0.135, blue: 0.165).opacity(solidOp),
                    Color(red: 0.090, green: 0.098, blue: 0.122).opacity(solidOp)
                ]
            } else {
                let solidOp = max(0.28, op)
                return [
                    Color(red: 0.972, green: 0.976, blue: 0.986).opacity(solidOp),
                    Color(red: 0.938, green: 0.946, blue: 0.964).opacity(solidOp)
                ]
            }
        }
    }

    // Inner Surface Tones (scaled subtly so very transparent modes still look refined)
    private var surfaceFactor: Double {
        materialStyle == .clearGlass ? max(0.55, min(1.0, backgroundOpacity + 0.25)) : 1.0
    }

    var outerBorder: Color {
        isDark
            ? Color.white.opacity(0.20)
            : Color.black.opacity(0.14)
    }

    var outerInnerHighlight: Color {
        isDark
            ? Color.white.opacity(0.06)
            : Color.white.opacity(0.65 * surfaceFactor)
    }

    var headerControlFill: Color {
        isDark
            ? Color.white.opacity(0.085)
            : Color.black.opacity(0.055)
    }

    var headerControlStrongFill: Color {
        isDark
            ? Color.white.opacity(0.11)
            : Color.black.opacity(0.075)
    }

    var headerPillBorder: Color {
        isDark
            ? Color.white.opacity(0.13)
            : Color.black.opacity(0.10)
    }

    var originChipFill: Color {
        isDark
            ? Color.white.opacity(0.10)
            : Color.white.opacity(0.65 * surfaceFactor)
    }

    var bannerFill: Color {
        isDark
            ? Color.white.opacity(0.09)
            : Color.black.opacity(0.06)
    }

    var columnHeaderFill: Color {
        isDark
            ? Color.white.opacity(0.06 * surfaceFactor)
            : Color.white.opacity(0.54 * surfaceFactor)
    }

    var columnHeaderBorder: Color {
        isDark
            ? Color.white.opacity(0.10)
            : Color.black.opacity(0.085)
    }

    var groupFill: Color {
        isDark
            ? Color.white.opacity(0.048 * surfaceFactor)
            : Color.white.opacity(0.42 * surfaceFactor)
    }

    var groupBorder: Color {
        isDark
            ? Color.white.opacity(0.10)
            : Color.black.opacity(0.085)
    }

    var cellFill: Color {
        isDark
            ? Color.white.opacity(0.068 * surfaceFactor)
            : Color.white.opacity(0.70 * surfaceFactor)
    }

    var cellHoverFill: Color {
        isDark
            ? Color.white.opacity(0.145)
            : Color.white.opacity(0.94)
    }

    var cellBorder: Color {
        isDark
            ? Color.white.opacity(0.075)
            : Color.black.opacity(0.08)
    }

    var cellHoverBorder: Color {
        isDark
            ? Color.white.opacity(0.24)
            : Color.black.opacity(0.20)
    }

    var emptyCellFill: Color {
        isDark
            ? Color.white.opacity(0.04)
            : Color.black.opacity(0.035)
    }

    var codeBadgeFill: Color {
        isDark
            ? Color.white.opacity(0.085)
            : Color.black.opacity(0.065)
    }

    var neutralTagFill: Color {
        isDark
            ? Color.white.opacity(0.12)
            : Color.black.opacity(0.07)
    }

    var divider: Color {
        isDark
            ? Color.white.opacity(0.11)
            : Color.black.opacity(0.10)
    }

    var subtleDivider: Color {
        isDark
            ? Color.white.opacity(0.09)
            : Color.black.opacity(0.08)
    }

    var sparklineFlat: Color {
        isDark
            ? Color.white.opacity(0.32)
            : Color.black.opacity(0.24)
    }

    var cheapestBadgeBg: Color {
        goodPrice.opacity(isDark ? 0.18 : 0.14)
    }

    func bargainRowFill(kind: String, hovered: Bool) -> Color {
        if hovered { return cellHoverFill }
        switch kind {
        case "both":
            return isDark ? bargainAmber.opacity(0.09) : Color(red: 1.0, green: 0.96, blue: 0.89).opacity(0.84 * surfaceFactor)
        case "drop":
            return isDark ? goodPrice.opacity(0.07) : Color(red: 0.91, green: 0.98, blue: 0.94).opacity(0.84 * surfaceFactor)
        default:
            return isDark ? Color.white.opacity(0.055 * surfaceFactor) : cellFill
        }
    }

    func bargainRowBorder(kind: String, hovered: Bool) -> Color {
        if hovered { return cellHoverBorder }
        switch kind {
        case "both": return bargainAmber.opacity(isDark ? 0.45 : 0.42)
        case "drop": return goodPrice.opacity(isDark ? 0.36 : 0.35)
        case "cheap": return accentCyan.opacity(isDark ? 0.26 : 0.30)
        default: return cellBorder
        }
    }

    func cellStroke(below: Bool, isGoodPrice: Bool, hasPrice: Bool, stale: Bool, hovered: Bool) -> Color {
        if below && !stale {
            return goodPrice.opacity(isDark ? 0.52 : 0.50)
        }
        if isGoodPrice && !stale && hasPrice {
            return goodPrice.opacity(isDark ? 0.30 : 0.32)
        }
        return hovered ? cellHoverBorder : cellBorder
    }
}
