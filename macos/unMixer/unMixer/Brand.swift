import SwiftUI
import AppKit
import CoreText

/// coresapian inc. brand tokens, verbatim from the brand bible v1.1
/// (file md5 2f02505622bdccbc78a7cfca79ecdc9a, 2026-10-27).
///
/// ONE brand, TWO faces, keyed to effective appearance:
/// - PAPER (light) ships hand-drawn EVERYWHERE on shipped surfaces:
///   Caveat headings, Patrick Hand body, wobbled sketch radii, 2px ink
///   borders, slight rotations, paper grain + ruled lines, no glow, no
///   scanlines. This supersedes the 2026-10-25 reading that hand-drawn
///   Paper was draft rendering only. Do not revive that reading.
/// - SCREEN (dark) = orange-phosphor CRT: IBM Plex Mono, straight edges,
///   radius 0, 1px borders, faint scanlines, phosphor glow on display
///   headings only.
///
/// The effective face is the saved theme choice when one exists, and
/// the system appearance otherwise (see BrandThemeManager). The
/// NSColor dynamic tokens below follow the forced appearance, so
/// `Color.brand*` and the mode-aware type/components in this file
/// always agree.
///
/// unMixer has NO registered product accent in the bible, so it uses the
/// core alone — no invented accent colour anywhere in this file.
enum Brand {

    // MARK: - Adaptive colours

    private static func hex(_ rgb: UInt32) -> NSColor {
        NSColor(
            red: CGFloat((rgb >> 16) & 0xff) / 255,
            green: CGFloat((rgb >> 8) & 0xff) / 255,
            blue: CGFloat(rgb & 0xff) / 255,
            alpha: 1)
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? hex(dark) : hex(light)
        }
    }

    /// Page background: Aged Paper / Abyss (never pure black).
    static let background = dynamic(light: 0xEFE4CD, dark: 0x090704)
    /// Panels and cards: Warm Paper / CRT glass.
    static let surface = dynamic(light: 0xF7EEDC, dark: 0x100C07)
    /// Recessed wells: Parchment Deep / Ember Field.
    static let surface2 = dynamic(light: 0xE5D4B5, dark: 0x191007)
    /// Body text: Ember Brown / Signal Amber. Never the action colour.
    static let text = dynamic(light: 0x39220F, dark: 0xFFB45F)
    /// Secondary text and hints.
    static let muted = dynamic(light: 0x755433, dark: 0xBE7A35)
    /// Structural borders: 2px ink on Paper, 1px on Screen.
    static let line = dynamic(light: 0x9F7141, dark: 0x6D350D)
    /// Primary action graphics/marks: Rust on Paper (graphics ONLY,
    /// never body text), Phosphor on Screen.
    static let accent = dynamic(light: 0xBD4B0B, dark: 0xFF7A18)
    /// All Rust text + Paper primary fill: Deep Rust / Signal Amber.
    static let accentDeep = dynamic(light: 0x7B2E05, dark: 0xFFB45F)
    /// Soft wash for badges and notice fills.
    static let accentSoft = dynamic(light: 0xEDC79A, dark: 0x2B1508)
    /// Focus rings and peak highlights.
    static let focus = dynamic(light: 0x9B3B05, dark: 0xFFD09A)
    /// Ready / success.
    static let ok = dynamic(light: 0x6F4B12, dark: 0xFFC47C)
    /// Errors, destructive actions, warnings. Signal only, never decoration.
    static let signal = dynamic(light: 0xC94B32, dark: 0xEF765E)
    /// Ink on top of Screen accent fills (Forge Brown).
    static let onAccent = hex(0x1B0B02)
    /// Words on top of the Paper primary fill (Warm Paper). Identical
    /// to the Paper surface value, held as a fixed token so primary
    /// button ink never depends on appearance resolution.
    static let warmPaper = hex(0xF7EEDC)
    /// Logo strokes. The ONE exception to the close-cousin rule:
    /// identical in both modes. Glow on Screen only.
    static let logoOuter = hex(0xFFB000)
    static let logoInner = hex(0xFF7A18)
    /// Paper grain / ruled-line ink (bible: rgba(122, 72, 20, …)).
    static let paperInk = hex(0x7A4814)

    /// Mixer stems as a phosphor/rust ramp within the core (no invented
    /// hues). These are GRAPHICS colours for waveforms: Rust on Paper
    /// is allowed here because a waveform is a mark, not text. Stem
    /// TITLES are text and must never use Rust on Paper — they use
    /// brandText. Track titles always sit beside the waveforms.
    static let stemDialog = dynamic(light: 0xBD4B0B, dark: 0xFF7A18)
    static let stemMusic = dynamic(light: 0x7B2E05, dark: 0xFFB45F)
    static let stemEffect = dynamic(light: 0x39220F, dark: 0xFFC47C)
    /// Playhead: the signal colour, not system red.
    static let playhead = signal

    // MARK: - Theme

    /// The effective face. Paper is light, Screen is dark.
    static func mode(for scheme: ColorScheme, override: BrandThemeManager.Override?) -> BrandMode {
        switch override {
        case .light: return .paper
        case .dark: return .screen
        case nil: return scheme == .dark ? .screen : .paper
        }
    }

    // MARK: - Type

    /// Bundled IBM Plex Mono faces (Screen), by PostScript name. The
    /// family name alone plus a weight is not used: naming the exact
    /// face guarantees the SemiBold/Medium TTF is picked, not a
    /// synthesised weight.
    enum Weight {
        case regular, medium, semibold, bold

        var faceName: String {
            switch self {
            case .regular: return "IBMPlexMono-Regular"
            case .medium: return "IBMPlexMono-Medium"
            case .semibold: return "IBMPlexMono-SemiBold"
            case .bold: return "IBMPlexMono-Bold"
            }
        }
    }

    /// What a run of text is for. Paper and Screen use different faces
    /// per role (Caveat headings/labels, Patrick Hand body), so the
    /// role — not the call site's size alone — decides the face.
    enum TextRole {
        case display, heading, label, body, small, micro, data
    }

    /// IBM Plex Mono at the given size and weight (Screen face). Falls
    /// back to the system monospaced face ONLY if font registration
    /// failed — that fallback is a defect to report, not a quiet
    /// substitute.
    static func font(size: CGFloat, weight: Weight = .regular) -> Font {
        let name = weight.faceName
        if NSFont(name: name, size: size) != nil {
            return Font.custom(name, size: size)
        }
        return Font.system(size: size, weight: weight.systemWeight, design: .monospaced)
    }

    /// Paper renders Caveat headings larger than the same nominal size
    /// (the bible's own Paper display/heading sizes run ~1.28x the
    /// Screen sizes, brandline ~1.36x, because hand lettering reads
    /// smaller at the same nominal size). The nominal size stays the
    /// same; only the rendered Caveat size is scaled. Patrick Hand
    /// body/small/data keep the nominal size, per the bible.
    static func paperScale(for role: TextRole) -> CGFloat {
        switch role {
        case .display, .heading, .label: return 1.28
        case .micro: return 1.36
        case .body, .small, .data: return 1.0
        }
    }

    /// The mode-correct face for a role at a nominal size.
    /// Screen: IBM Plex Mono in the requested weight.
    /// Paper: Caveat (600/700) for display/heading/label/micro,
    /// Patrick Hand for body/small/data. Numbers take the mode face
    /// (Patrick Hand on Paper) — see the open Plex-in-Paper question
    /// in the brand-pass report; the skill as written allows no
    /// third face and no borrowing of the other mode's face.
    static func fontFor(mode: BrandMode, role: TextRole, size: CGFloat, weight: Weight = .regular) -> Font {
        guard mode == .paper else { return font(size: size, weight: weight) }
        let scaled = size * paperScale(for: role)
        switch role {
        case .display, .heading, .label, .micro:
            let name = (weight == .bold) ? "Caveat-Bold" : "Caveat-SemiBold"
            if NSFont(name: name, size: scaled) != nil {
                return Font.custom(name, size: scaled)
            }
            // Caveat missing is a defect; Patrick Hand keeps the
            // hand-lettered face rather than falling back to mono.
            return Font.custom("PatrickHand-Regular", size: scaled)
        case .body, .small, .data:
            if NSFont(name: "PatrickHand-Regular", size: scaled) != nil {
                return Font.custom("PatrickHand-Regular", size: scaled)
            }
            return font(size: size, weight: weight)
        }
    }

    /// Registers the bundled OFL TTFs with the process font manager.
    /// Called once from DemixerApp.init. Prints one line per face so a
    /// launch log proves whether each face actually resolved.
    /// Caveat faces are static instances (600/700) instantiated from
    /// the OFL variable font with fontTools, so each PostScript name
    /// resolves exactly like the Plex faces.
    static func registerFonts() {
        for face in ["IBMPlexMono-Regular", "IBMPlexMono-Medium",
                     "IBMPlexMono-SemiBold", "IBMPlexMono-Bold",
                     "Caveat-SemiBold", "Caveat-Bold",
                     "PatrickHand-Regular"] {
            guard let url = Bundle.main.url(forResource: face, withExtension: "ttf") else {
                print("BRAND FONTS: missing from bundle: \(face).ttf")
                continue
            }
            var error: Unmanaged<CFError>?
            let registered = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
            let resolved = NSFont(name: face, size: 12) != nil
            print("BRAND FONTS: \(face) registered=\(registered) resolved=\(resolved)")
            if let error {
                print("BRAND FONTS: \(face) error: \(error.takeRetainedValue())")
            }
        }
    }

    /// Screen terminal-imperative line vs. Paper softer line with the
    /// same facts and the same next action. Call sites pass both.
    static func voice(screen: String, paper: String, mode: BrandMode) -> String {
        mode == .paper ? paper : screen
    }
}

private extension Brand.Weight {
    var systemWeight: Font.Weight {
        switch self {
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        }
    }
}

/// The effective brand face, carried through the environment by the
/// app root. Paper = light/hand-drawn, Screen = dark/CRT.
enum BrandMode {
    case paper, screen
}

private struct BrandModeKey: EnvironmentKey {
    static let defaultValue: BrandMode = .screen
}

extension EnvironmentValues {
    var brandMode: BrandMode {
        get { self[BrandModeKey.self] }
        set { self[BrandModeKey.self] = newValue }
    }
}

/// Manual Paper/Screen choice, persisted. This is the native
/// equivalent of the bible's `coresapian-theme` localStorage key:
/// the same key name, values "light"/"dark", absent = follow the
/// system. A saved choice wins over the system setting until the
/// user changes it; a system change moves the surface only when
/// no choice is saved. Read before the first render (init).
final class BrandThemeManager: ObservableObject {
    static let defaultsKey = "coresapian-theme"

    enum Override: String {
        case light, dark
    }

    @Published private(set) var override: Override?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let raw = defaults.string(forKey: Self.defaultsKey),
           let saved = Override(rawValue: raw) {
            override = saved
        }
    }

    func setOverride(_ newValue: Override?) {
        override = newValue
        if let newValue {
            defaults.set(newValue.rawValue, forKey: Self.defaultsKey)
        } else {
            defaults.removeObject(forKey: Self.defaultsKey)
        }
    }

    /// The appearance to force on the window, or nil to follow the system.
    var preferredScheme: ColorScheme? {
        switch override {
        case .light: return .light
        case .dark: return .dark
        case nil: return nil
        }
    }
}

/// Mode-correct type for a role. Reads the effective brand mode from
/// the environment, so the same call site renders Plex on Screen and
/// hand lettering on Paper at the same nominal size.
struct BrandTypeModifier: ViewModifier {
    let role: Brand.TextRole
    let size: CGFloat
    let weight: Brand.Weight
    @Environment(\.brandMode) private var mode

    func body(content: Content) -> some View {
        content.font(Brand.fontFor(mode: mode, role: role, size: size, weight: weight))
    }
}

extension View {
    func brandType(_ role: Brand.TextRole, size: CGFloat, weight: Brand.Weight = .regular) -> some View {
        modifier(BrandTypeModifier(role: role, size: size, weight: weight))
    }
}

/// Uppercase structural text on Screen only. On Paper the hand
/// lettering carries the structure and text stays in its natural
/// case — call sites write sentence case and this modifier does
/// the Screen uppercasing.
struct BrandCaseModifier: ViewModifier {
    @Environment(\.brandMode) private var mode

    func body(content: Content) -> some View {
        if mode == .screen {
            content.textCase(.uppercase)
        } else {
            content
        }
    }
}

extension View {
    func brandCase() -> some View { modifier(BrandCaseModifier()) }
}

extension Color {
    static let brandBackground = Color(nsColor: Brand.background)
    static let brandSurface = Color(nsColor: Brand.surface)
    static let brandSurface2 = Color(nsColor: Brand.surface2)
    static let brandText = Color(nsColor: Brand.text)
    static let brandMuted = Color(nsColor: Brand.muted)
    static let brandLine = Color(nsColor: Brand.line)
    static let brandAccent = Color(nsColor: Brand.accent)
    static let brandAccentDeep = Color(nsColor: Brand.accentDeep)
    static let brandAccentSoft = Color(nsColor: Brand.accentSoft)
    static let brandFocus = Color(nsColor: Brand.focus)
    static let brandOk = Color(nsColor: Brand.ok)
    static let brandSignal = Color(nsColor: Brand.signal)
    static let brandOnAccent = Color(nsColor: Brand.onAccent)
    static let brandWarmPaper = Color(nsColor: Brand.warmPaper)
    static let brandLogoOuter = Color(nsColor: Brand.logoOuter)
    static let brandLogoInner = Color(nsColor: Brand.logoInner)
    static let brandPaperInk = Color(nsColor: Brand.paperInk)
    static let brandStemDialog = Color(nsColor: Brand.stemDialog)
    static let brandStemMusic = Color(nsColor: Brand.stemMusic)
    static let brandStemEffect = Color(nsColor: Brand.stemEffect)
    static let brandPlayhead = Color(nsColor: Brand.playhead)
}

// MARK: - Sketch radii: the bible's asymmetric sets, faithfully

/// CSS border-radius sets from the bible (horizontal radii, then
/// vertical radii after the slash), translated to a SwiftUI Shape.
/// `a`/`b`/`c` are panel-scale sets, `s` is the small/control set.
/// The radii are applied with the CSS clamping rule: when the summed
/// radii on a side exceed the rect, all radii scale down together.
struct SketchRadii {
    let horizontal: [CGFloat] // TL, TR, BR, BL
    let vertical: [CGFloat] // TL, TR, BR, BL

    static let a = SketchRadii(
        horizontal: [255, 18, 225, 18], vertical: [18, 225, 18, 255])
    static let b = SketchRadii(
        horizontal: [18, 225, 20, 255], vertical: [225, 20, 255, 18])
    static let c = SketchRadii(
        horizontal: [225, 22, 155, 22], vertical: [22, 155, 22, 225])
    static let s = SketchRadii(
        horizontal: [28, 6, 24, 7], vertical: [7, 24, 6, 28])
}

/// A hand-sketched border path: elliptical corners from a SketchRadii
/// set (CSS-clamped), with straight edges subdivided and offset by a
/// small deterministic wobble — the bible's roughen displacement,
/// rendered as path geometry. Deterministic per rect size: the same
/// rect always draws the same wobble. Never applied to rune glyphs,
/// which stay exact.
struct SketchShape: Shape {
    var radii: SketchRadii
    var wobble: CGFloat = 1.1

    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        guard w > 0, h > 0 else { return Path() }
        var rx = radii.horizontal
        var ry = radii.vertical
        // CSS border-radius clamping.
        let scale = min(1,
                        w / max(rx[0] + rx[1], 1),
                        w / max(rx[2] + rx[3], 1),
                        h / max(ry[0] + ry[3], 1),
                        h / max(ry[1] + ry[2], 1))
        rx = rx.map { $0 * scale }
        ry = ry.map { $0 * scale }
        let k: CGFloat = 0.5522847498
        // Deterministic phase from the rect size, so the wobble is
        // stable across redraws of the same rect.
        let phase = (w * 0.37 + h * 0.73).truncatingRemainder(dividingBy: 6.283185307)

        func edgePoint(from: CGPoint, to: CGPoint, t: CGFloat) -> CGPoint {
            let base = CGPoint(x: from.x + (to.x - from.x) * t,
                               y: from.y + (to.y - from.y) * t)
            let dx = to.x - from.x, dy = to.y - from.y
            let len = max(hypot(dx, dy), 1)
            let nx = -dy / len, ny = dx / len
            let off = wobble * sin(phase + t * 6.283185307)
            return CGPoint(x: base.x + nx * off, y: base.y + ny * off)
        }

        var path = Path()
        let topLeft = CGPoint(x: rect.minX + rx[0], y: rect.minY)
        path.move(to: topLeft)
        // Top edge -> top-right corner.
        let topRightStart = CGPoint(x: rect.maxX - rx[1], y: rect.minY)
        path.addLine(to: edgePoint(from: topLeft, to: topRightStart, t: 1.0 / 3))
        path.addLine(to: edgePoint(from: topLeft, to: topRightStart, t: 2.0 / 3))
        path.addLine(to: topRightStart)
        path.addCurve(to: CGPoint(x: rect.maxX, y: rect.minY + ry[1]),
                      control1: CGPoint(x: rect.maxX - rx[1] + k * rx[1], y: rect.minY),
                      control2: CGPoint(x: rect.maxX, y: rect.minY + ry[1] - k * ry[1]))
        // Right edge -> bottom-right corner.
        let rightTop = CGPoint(x: rect.maxX, y: rect.minY + ry[1])
        let rightBottom = CGPoint(x: rect.maxX, y: rect.maxY - ry[2])
        path.addLine(to: edgePoint(from: rightTop, to: rightBottom, t: 1.0 / 3))
        path.addLine(to: edgePoint(from: rightTop, to: rightBottom, t: 2.0 / 3))
        path.addLine(to: rightBottom)
        path.addCurve(to: CGPoint(x: rect.maxX - rx[2], y: rect.maxY),
                      control1: CGPoint(x: rect.maxX, y: rect.maxY - ry[2] + k * ry[2]),
                      control2: CGPoint(x: rect.maxX - rx[2] + k * rx[2], y: rect.maxY))
        // Bottom edge -> bottom-left corner.
        let bottomRight = CGPoint(x: rect.maxX - rx[2], y: rect.maxY)
        let bottomLeft = CGPoint(x: rect.minX + rx[3], y: rect.maxY)
        path.addLine(to: edgePoint(from: bottomRight, to: bottomLeft, t: 1.0 / 3))
        path.addLine(to: edgePoint(from: bottomRight, to: bottomLeft, t: 2.0 / 3))
        path.addLine(to: bottomLeft)
        path.addCurve(to: CGPoint(x: rect.minX, y: rect.maxY - ry[3]),
                      control1: CGPoint(x: rect.minX + rx[3] - k * rx[3], y: rect.maxY),
                      control2: CGPoint(x: rect.minX, y: rect.maxY - ry[3] + k * ry[3]))
        // Left edge -> top-left corner.
        let leftBottom = CGPoint(x: rect.minX, y: rect.maxY - ry[3])
        let leftTop = CGPoint(x: rect.minX, y: rect.minY + ry[0])
        path.addLine(to: edgePoint(from: leftBottom, to: leftTop, t: 1.0 / 3))
        path.addLine(to: edgePoint(from: leftBottom, to: leftTop, t: 2.0 / 3))
        path.addLine(to: leftTop)
        path.addCurve(to: topLeft,
                      control1: CGPoint(x: rect.minX, y: rect.minY + ry[0] - k * ry[0]),
                      control2: CGPoint(x: rect.minX + rx[0] - k * rx[0], y: rect.minY))
        path.closeSubpath()
        return path
    }
}

/// Mode-correct border: 2px wobbled sketch stroke on Paper, 1px
/// straight stroke on Screen. Radius zero is Screen-only.
struct BrandBorder: View {
    var radii: SketchRadii = .s
    var color: Color = .brandLine
    @Environment(\.brandMode) private var mode

    var body: some View {
        if mode == .paper {
            SketchShape(radii: radii).stroke(color, lineWidth: 2)
        } else {
            Rectangle().stroke(color, lineWidth: 1)
        }
    }
}

// MARK: - Logo mark: two concentric triangles, exact

/// Outer triangle, bible viewBox 0 0 120 104:
/// points (60,8) (112,96) (8,96), stroke #FFB000 width 6.
private struct LogoOuterShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let sx = rect.width / 120, sy = rect.height / 104
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        path.move(to: pt(60, 8))
        path.addLine(to: pt(112, 96))
        path.addLine(to: pt(8, 96))
        path.closeSubpath()
        return path
    }
}

/// Inner triangle: points (60,37) (86,81) (34,81), stroke #FF7A18
/// width 5. Inner-triangle height is 44 viewBox units; the clear
/// space x equals that height, held on all sides (see BrandLockup).
private struct LogoInnerShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let sx = rect.width / 120, sy = rect.height / 104
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        path.move(to: pt(60, 37))
        path.addLine(to: pt(86, 81))
        path.addLine(to: pt(34, 81))
        path.closeSubpath()
        return path
    }
}

/// The coresapian inc. mark: two concentric up-pointing triangles,
/// outer #FFB000, inner #FF7A18, identical in both modes. Glow on
/// Screen only; flat on Paper. Never rotated, separated, redrawn
/// or recolored. Minimum mark height 24px (call sites use 48px).
struct BrandLogoMark: View {
    var height: CGFloat = 48
    @Environment(\.brandMode) private var mode

    var body: some View {
        ZStack {
            LogoOuterShape()
                .stroke(Color.brandLogoOuter, lineWidth: 6 * height / 104)
            LogoInnerShape()
                .stroke(Color.brandLogoInner, lineWidth: 5 * height / 104)
        }
        .frame(width: height * 120 / 104, height: height)
        .shadow(color: mode == .screen
                ? Color.brandLogoOuter.opacity(0.5) : .clear,
                radius: mode == .screen ? 8 : 0, x: 0, y: 0)
        .accessibilityLabel("coresapian inc. logo")
    }
}

/// Fixed lockup: mark left, wordmark right, tagline under the
/// wordmark. Name always lowercase `coresapian inc.`; tagline
/// exactly "Protect the CORE", never reworded, never in runes.
/// Clear space: the masthead padding (20pt) holds x — the inner
/// triangle height at the 48pt mark size (~22pt) — on the outer
/// sides; the 22pt gap matches the bible lockup. Lockup width is
/// well over the 120px minimum. The guard rune ᛉ rides beside the
/// wordmark text, never load-bearing.
struct BrandLockup: View {
    var markHeight: CGFloat = 48

    var body: some View {
        HStack(spacing: 22) {
            BrandLogoMark(height: markHeight)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text("ᛉ")
                        .brandType(.micro, size: 11, weight: .medium)
                        .foregroundStyle(Color.brandAccent)
                        .accessibilityHidden(true)
                    Text("coresapian inc.")
                        .brandType(.heading, size: 20, weight: .bold)
                        .foregroundStyle(Color.brandText)
                    BrandCursor()
                }
                Text("Protect the CORE")
                    .brandType(.micro, size: 11, weight: .medium)
                    .foregroundStyle(Color.brandMuted)
            }
        }
    }
}

// MARK: - Background treatment: paper grain + ruled lines, or scanlines

/// Full-window background. Paper: warm paper with paper grain
/// (deterministic speckles), a faint 32px grid and ruled sheet
/// lines every 28px — no scanlines, no glow. Screen: near-black
/// glass with faint scanlines (1px orange line every 4px, ~3%
/// opacity). The two ramps never mix.
struct BrandBackground: View {
    @Environment(\.brandMode) private var mode

    var body: some View {
        ZStack {
            Color.brandBackground
            Canvas { context, size in
                if mode == .screen {
                    var y: CGFloat = 0
                    while y < size.height {
                        context.fill(
                            Path(CGRect(x: 0, y: y, width: size.width, height: 1)),
                            with: .color(Color.brandAccent.opacity(0.03)))
                        y += 4
                    }
                } else {
                    // 32px etched grid in paper ink.
                    let grid = Color.brandPaperInk.opacity(0.055)
                    var x: CGFloat = 0
                    while x < size.width {
                        context.fill(
                            Path(CGRect(x: x, y: 0, width: 1, height: size.height)),
                            with: .color(grid))
                        x += 32
                    }
                    // Ruled sheet lines every 28px.
                    var y: CGFloat = 0
                    while y < size.height {
                        context.fill(
                            Path(CGRect(x: 0, y: y, width: size.width, height: 1)),
                            with: .color(Color.brandPaperInk.opacity(0.06)))
                        y += 28
                    }
                    // Paper grain: deterministic speckles (seeded
                    // LCG, same grain for the same canvas size).
                    var seed: UInt64 = 0x9E3779B97F4A7C15
                    func nextRandom() -> Double {
                        seed = seed &* 6364136223846793005 &+ 1442695040888963407
                        return Double(seed >> 11) / Double(1 << 53)
                    }
                    let count = Int((size.width * size.height) / 900)
                    for _ in 0..<count {
                        let px = nextRandom() * size.width
                        let py = nextRandom() * size.height
                        let s = 1 + nextRandom()
                        context.fill(
                            Path(CGRect(x: px, y: py, width: s, height: s)),
                            with: .color(Color.brandPaperInk.opacity(0.05)))
                    }
                }
            }
        }
    }
}

// MARK: - Panels, labels, headings, badges

private struct BrandPanelModifier: ViewModifier {
    var radii: SketchRadii = .b
    /// Paper rotation in degrees (bible: cards alternate about
    /// -0.35 / +0.3). Screen is always straight.
    var paperRotation: Double = 0
    @Environment(\.brandMode) private var mode

    func body(content: Content) -> some View {
        content
            .background(Color.brandSurface)
            .overlay(BrandBorder(radii: radii))
            .shadow(color: Color.brandLine.opacity(0.25), radius: 10, x: 0, y: 4)
            .rotationEffect(.degrees(mode == .paper ? paperRotation : 0))
    }
}

/// Panel card: surface fill + mode border + warm shallow shadow.
extension View {
    func brandPanel(radii: SketchRadii = .b, paperRotation: Double = 0) -> some View {
        modifier(BrandPanelModifier(radii: radii, paperRotation: paperRotation))
    }
}

private struct BrandMastheadModifier: ViewModifier {
    @Environment(\.brandMode) private var mode

    func body(content: Content) -> some View {
        content
            .brandPanel(radii: .a)
            .rotationEffect(.degrees(mode == .paper ? -0.35 : 0))
            // 3px accent top border — the hot edge — in both modes.
            .overlay(alignment: .top) {
                Rectangle().fill(Color.brandAccent).frame(height: 3)
            }
    }
}

extension View {
    func brandMasthead() -> some View { modifier(BrandMastheadModifier()) }
}

/// Hand-drawn wavy underline for Paper labels (the bible's
/// sec-label underline), in the accent colour.
private struct WavyUnderline: View {
    var color: Color = .brandAccent

    var body: some View {
        Canvas { context, size in
            var path = Path()
            let step: CGFloat = 4
            var x: CGFloat = 0
            path.move(to: CGPoint(x: 0, y: 3))
            while x <= size.width {
                path.addLine(to: CGPoint(x: x, y: 3 + sin(x * 0.35) * 1.6))
                x += step
            }
            context.stroke(path, with: .color(color), lineWidth: 1.6)
        }
        .frame(height: 6)
    }
}

/// Field label. Screen: "// " prefix, uppercase, semibold.
/// Paper: hand lettering, no uppercase, prefix dropped and the
/// structure carried by a hand-drawn wavy underline instead.
/// The prefix is generated here — never typed into labels.
struct BrandLabel: View {
    let text: String
    @Environment(\.brandMode) private var mode

    init(_ text: String) { self.text = text }

    var body: some View {
        if mode == .paper {
            VStack(alignment: .leading, spacing: 0) {
                Text(text)
                    .brandType(.label, size: 13, weight: .semibold)
                    .foregroundStyle(Color.brandAccentDeep)
                WavyUnderline()
                    .frame(width: 40)
            }
        } else {
            Text("// \(text.uppercased())")
                .brandType(.label, size: 13, weight: .semibold)
                .foregroundStyle(Color.brandAccentDeep)
        }
    }
}

/// Section heading. Screen: "> " prefix, uppercase, trailing
/// period, glow on display type only. Paper: hand lettering, no
/// prefix, no uppercase, no period, no glow. The prefix and
/// period are generated here — never typed into headings.
struct BrandHeading: View {
    let text: String
    @Environment(\.brandMode) private var mode

    init(_ text: String) { self.text = text }

    var body: some View {
        if mode == .paper {
            Text(text)
                .brandType(.heading, size: 22, weight: .semibold)
                .foregroundStyle(Color.brandAccentDeep)
        } else {
            Text("> \(text.uppercased())\(text.hasSuffix(".") ? "" : ".")")
                .brandType(.heading, size: 22, weight: .semibold)
                .foregroundStyle(Color.brandAccentDeep)
                .shadow(color: Color.brandAccent.opacity(0.38), radius: 8, x: 0, y: 0)
        }
    }
}

enum BrandBadgeStyle {
    /// Solid accent badge for primary states.
    case solid
    /// Ready / success, ok colour.
    case ok
    /// Errors / DRAFT / signal: dashed signal border, signal text.
    case signal
    /// Plain bordered chip (step markers, counts).
    case plain
}

/// Status badge. Screen: uppercase micro type. Paper: hand
/// lettering, natural case. The style carries the meaning, and
/// the text beside it always carries it too.
struct BrandBadge: View {
    let text: String
    let style: BrandBadgeStyle
    @Environment(\.brandMode) private var mode

    init(_ text: String, style: BrandBadgeStyle = .plain) {
        self.text = text
        self.style = style
    }

    var body: some View {
        Group {
            if mode == .paper {
                Text(text)
            } else {
                Text(text.uppercased())
            }
        }
        .brandType(.micro, size: 11, weight: .semibold)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(background)
        .foregroundStyle(foreground)
        .overlay(border)
    }

    private var background: Color {
        switch style {
        case .solid:
            return mode == .paper ? Color.brandAccentDeep : Color.brandAccent
        case .ok, .signal, .plain:
            return Color.clear
        }
    }

    private var foreground: Color {
        switch style {
        case .solid:
            return mode == .paper ? Color.brandWarmPaper : Color.brandOnAccent
        case .ok: return Color.brandOk
        case .signal: return Color.brandSignal
        case .plain: return Color.brandAccentDeep
        }
    }

    private var border: some View {
        Group {
            if style == .signal {
                if mode == .paper {
                    SketchShape(radii: .s).stroke(
                        Color.brandSignal,
                        style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                } else {
                    Rectangle().stroke(
                        Color.brandSignal,
                        style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
            } else {
                BrandBorder(radii: .s, color: borderColor)
            }
        }
    }

    private var borderColor: Color {
        switch style {
        case .solid: return mode == .paper ? Color.brandAccentDeep : Color.brandAccent
        case .ok: return Color.brandOk
        case .signal: return Color.brandSignal
        case .plain: return Color.brandLine
        }
    }
}

// MARK: - Blinking block cursor

/// The block cursor is type: one per surface, at the point of
/// address (the sign-in lockup), never sprinkled through body
/// copy. The block glyph itself stays in the mono face in both
/// modes (it is a block, not text); on Paper it tilts -4deg,
/// per the bible's Paper cursor.
struct BrandCursor: View {
    @Environment(\.brandMode) private var mode

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.05)) { timeline in
            let on = Int(timeline.date.timeIntervalSince1970 / 1.05) % 2 == 0
            Text("▮")
                .font(Brand.font(size: 11, weight: .medium))
                .foregroundStyle(Color.brandAccent)
                .opacity(on ? 1 : 0)
                .rotationEffect(.degrees(mode == .paper ? -4 : 0))
        }
    }
}

// MARK: - Buttons

/// Primary bracket button: min-height 44, brackets generated
/// here — never typed into labels. Screen: Phosphor fill, Forge
/// Brown ink, brackets, uppercase. Paper: Deep Rust fill with
/// Warm Paper words (8.15:1), hand lettering, no brackets, 2px
/// sketch border in the fill colour. Disabled = 38%.
struct BrandPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.brandMode) private var mode

    func makeBody(configuration: Configuration) -> some View {
        Group {
            if mode == .paper {
                configuration.label
                    .brandType(.label, size: 13, weight: .semibold)
                    .foregroundStyle(Color.brandWarmPaper)
                    .frame(minHeight: 44)
                    .padding(.horizontal, 15)
                    .background(fillColor(configuration: configuration))
                    .overlay(
                        SketchShape(radii: .s)
                            .stroke(fillColor(configuration: configuration), lineWidth: 2))
            } else {
                HStack(spacing: 0) {
                    Text("[ ").foregroundStyle(Color.brandOnAccent)
                    configuration.label
                    Text(" ]").foregroundStyle(Color.brandOnAccent)
                }
                .brandType(.label, size: 13, weight: .semibold)
                .brandCase()
                .foregroundStyle(Color.brandOnAccent)
                .frame(minHeight: 44)
                .padding(.horizontal, 15)
                .background(configuration.isPressed ? Color.brandAccentDeep : Color.brandAccent)
            }
        }
        .opacity(isEnabled ? 1 : 0.38)
    }

    private func fillColor(configuration: Configuration) -> Color {
        configuration.isPressed ? Color.brandAccentDeep.opacity(0.82) : Color.brandAccentDeep
    }
}

/// Secondary bracket button: surface fill + line border. Screen:
/// brackets, uppercase, accent brackets. Paper: hand lettering,
/// no brackets, 2px sketch border. Disabled = 38%.
struct BrandSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.brandMode) private var mode

    func makeBody(configuration: Configuration) -> some View {
        Group {
            if mode == .paper {
                configuration.label
                    .brandType(.label, size: 13, weight: .semibold)
                    .foregroundStyle(Color.brandText)
                    .frame(minHeight: 44)
                    .padding(.horizontal, 15)
                    .background(Color.brandSurface)
                    .overlay(BrandBorder(radii: .s))
            } else {
                HStack(spacing: 0) {
                    Text("[ ").foregroundStyle(Color.brandAccent)
                    configuration.label
                    Text(" ]").foregroundStyle(Color.brandAccent)
                }
                .brandType(.label, size: 13, weight: .semibold)
                .brandCase()
                .foregroundStyle(Color.brandText)
                .frame(minHeight: 44)
                .padding(.horizontal, 15)
                .background(Color.brandSurface)
                .overlay(BrandBorder(radii: .s))
            }
        }
        .opacity(isEnabled ? 1 : 0.38)
    }
}

extension ButtonStyle where Self == BrandPrimaryButtonStyle {
    static var brandPrimary: BrandPrimaryButtonStyle { BrandPrimaryButtonStyle() }
}

extension ButtonStyle where Self == BrandSecondaryButtonStyle {
    static var brandSecondary: BrandSecondaryButtonStyle { BrandSecondaryButtonStyle() }
}

// MARK: - Form fields

private struct BrandFieldModifier: ViewModifier {
    @FocusState private var isFocused: Bool
    @Environment(\.brandMode) private var mode

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .brandType(.body, size: 13)
            .foregroundStyle(Color.brandText)
            .focused($isFocused)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            // Well: surface-2 with an ink wash on Paper (warm,
            // accent-soft) or a phosphor wash on Screen. No glow.
            .background(
                ZStack {
                    Color.brandSurface2
                    Color.brandAccentSoft.opacity(mode == .paper ? 0.25 : 0.35)
                }
            )
            .overlay(BrandBorder(radii: .s))
            // 3px accent bar at the left edge on focus.
            .overlay(alignment: .leading) {
                if isFocused {
                    Rectangle().fill(Color.brandAccent).frame(width: 3)
                }
            }
    }
}

/// Input well: surface-2 fill with a wash, mode border, focus bar.
/// Focus adds the accent edge via the standard focus state.
extension View {
    func brandField() -> some View { modifier(BrandFieldModifier()) }
}

// MARK: - Tab bar + theme toggle

/// Manual Paper/Screen toggle, present in the tab bar (every main
/// tab) and on the sign-in surface. Three states: System (follow
/// the device), Paper, Screen. The saved choice persists under
/// the `coresapian-theme` key and wins over the system setting
/// until changed. Selected segment: surface fill + inset 2px
/// accent underline.
struct BrandThemeToggle: View {
    @EnvironmentObject private var theme: BrandThemeManager

    var body: some View {
        HStack(spacing: 0) {
            segment(title: "System", value: nil)
            segment(title: "Paper", value: .light)
            segment(title: "Screen", value: .dark)
        }
        .background(Color.brandSurface2)
        .overlay(BrandBorder(radii: .s))
    }

    private func segment(title: String, value: BrandThemeManager.Override?) -> some View {
        let selected = theme.override == value
        return Button { theme.setOverride(value) } label: {
            Text(title)
                .brandType(.micro, size: 11, weight: .semibold)
                .brandCase()
                .frame(minHeight: 44)
                .padding(.horizontal, 10)
                .background(selected ? Color.brandSurface : Color.clear)
                .foregroundStyle(selected ? Color.brandAccentDeep : Color.brandMuted)
                .overlay(alignment: .bottom) {
                    if selected {
                        Rectangle().fill(Color.brandAccent).frame(height: 2)
                    }
                }
        }
        .buttonStyle(.plain)
        .help("Theme: \(title). Saved choice wins over the system setting.")
    }
}

/// Brand tab bar, replacing the system TabView chrome. Surface-2
/// bar with a mode border; tabs are bracketed uppercase mono on
/// Screen and hand lettering without brackets on Paper; the
/// selected tab is a surface fill with an inset 2px accent
/// underline. Order matches the old TabView (Demix, Library,
/// History, Mixer); tags are unchanged. The theme toggle rides
/// at the right of the bar, so it is present on every tab.
struct BrandTabBar: View {
    @Binding var selection: Int
    @Environment(\.brandMode) private var mode

    private let tabs: [(tag: Int, title: String)] = [
        (0, "Demix"), (1, "Library"), (3, "History"), (2, "Mixer"),
    ]

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                ForEach(tabs, id: \.tag) { tab in
                    Button { selection = tab.tag } label: {
                        Group {
                            if mode == .paper {
                                Text(tab.title)
                            } else {
                                Text("[ \(tab.title.uppercased()) ]")
                            }
                        }
                        .brandType(.label, size: 13, weight: .semibold)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(selection == tab.tag ? Color.brandSurface : Color.clear)
                        .foregroundStyle(
                            selection == tab.tag ? Color.brandAccentDeep : Color.brandMuted)
                        .overlay(alignment: .bottom) {
                            if selection == tab.tag {
                                Rectangle().fill(Color.brandAccent).frame(height: 2)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            BrandThemeToggle()
        }
        .padding(5)
        .background(Color.brandSurface2)
        .overlay(BrandBorder(radii: .b))
        .rotationEffect(.degrees(mode == .paper ? -0.4 : 0))
    }
}
