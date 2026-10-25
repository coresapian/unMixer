import SwiftUI
import AppKit
import CoreText

/// coresapian inc. brand tokens, verbatim from the brand bible v1.0.
///
/// ONE brand, TWO faces, keyed to system appearance:
/// - LIGHT = warm PAPER: paper bg, rust accent, ember-brown text, a faint
///   32px grid plus ruled sheet lines. Never scanlines.
/// - DARK = orange-phosphor SCREEN (CRT): Abyss bg (never pure black),
///   Screen surface, phosphor accent, signal-amber text, faint scanlines
///   (3px transparent / 1px line, orange at ~3%) and a phosphor glow on
///   display headings only.
///
/// SHIPPED-SURFACE RULE (bible, Typography usage rules): "Screen mode,
/// and every shipped surface, keep the mono and the straight edge." The
/// bible's hand-drawn paper treatment (Patrick Hand / Caveat handwriting,
/// wobbled radii, rotations, paper grain) is the bible's own draft
/// rendering of itself — it is deliberately NOT used here, in either mode.
/// Both modes use IBM Plex Mono and straight edges; only the palette and
/// the background treatment change.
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

    /// Page background: warm paper / Abyss (never pure black).
    static let background = dynamic(light: 0xEFE4CD, dark: 0x090704)
    /// Panels and cards: warm paper surface / CRT glass.
    static let surface = dynamic(light: 0xF7EEDC, dark: 0x100C07)
    /// Recessed wells: tab bars, input fields, toolbars.
    static let surface2 = dynamic(light: 0xE5D4B5, dark: 0x191007)
    /// Body text: ember brown / signal amber. Never the action colour.
    static let text = dynamic(light: 0x39220F, dark: 0xFFB45F)
    /// Secondary text and hints.
    static let muted = dynamic(light: 0x755433, dark: 0xBE7A35)
    /// Structural 1px borders.
    static let line = dynamic(light: 0x9F7141, dark: 0x6D350D)
    /// Primary action: rust on paper, phosphor on screen.
    static let accent = dynamic(light: 0xBD4B0B, dark: 0xFF7A18)
    /// Headings and pressed primary: deep rust / signal amber.
    static let accentDeep = dynamic(light: 0x7B2E05, dark: 0xFFB45F)
    /// Soft wash for badges and notice fills.
    static let accentSoft = dynamic(light: 0xEDC79A, dark: 0x2B1508)
    /// Focus rings and peak highlights.
    static let focus = dynamic(light: 0x9B3B05, dark: 0xFFD09A)
    /// Ready / success.
    static let ok = dynamic(light: 0x6F4B12, dark: 0xFFC47C)
    /// Errors, destructive actions, warnings. Signal only, never decoration.
    static let signal = dynamic(light: 0xC94B32, dark: 0xEF765E)
    /// Ink on top of accent fills. Same in both modes.
    static let onAccent = hex(0x1B0B02)

    /// Mixer stems as a phosphor ramp within the core (no invented hues),
    /// so the three lanes stay distinguishable without colour carrying
    /// meaning alone — track titles always sit beside the waveforms.
    static let stemDialog = dynamic(light: 0xBD4B0B, dark: 0xFF7A18)
    static let stemMusic = dynamic(light: 0x7B2E05, dark: 0xFFB45F)
    static let stemEffect = dynamic(light: 0x39220F, dark: 0xFFC47C)
    /// Playhead: the signal colour, not system red.
    static let playhead = signal

    // MARK: - Type

    /// Bundled IBM Plex Mono faces, by PostScript name. The family name
    /// alone ("IBM Plex Mono") plus a weight is not used: naming the exact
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

    /// IBM Plex Mono at the given size and weight. Falls back to the
    /// system monospaced face ONLY if font registration failed — that
    /// fallback is a defect to report, not a quiet substitute.
    static func font(size: CGFloat, weight: Weight = .regular) -> Font {
        let name = weight.faceName
        if NSFont(name: name, size: size) != nil {
            return Font.custom(name, size: size)
        }
        return Font.system(size: size, weight: weight.systemWeight, design: .monospaced)
    }

    /// Registers the bundled OFL TTFs with the process font manager.
    /// Called once from DemixerApp.init. Prints one line per face so a
    /// launch log proves whether each face actually resolved.
    static func registerFonts() {
        for face in ["IBMPlexMono-Regular", "IBMPlexMono-Medium",
                     "IBMPlexMono-SemiBold", "IBMPlexMono-Bold"] {
            // Resource file names match the PostScript face names.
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

extension Font {
    /// Shorthand so call sites read `.font(.brand(size: 13, weight: .semibold))`.
    static func brand(size: CGFloat, weight: Brand.Weight = .regular) -> Font {
        Brand.font(size: size, weight: weight)
    }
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
    static let brandStemDialog = Color(nsColor: Brand.stemDialog)
    static let brandStemMusic = Color(nsColor: Brand.stemMusic)
    static let brandStemEffect = Color(nsColor: Brand.stemEffect)
    static let brandPlayhead = Color(nsColor: Brand.playhead)
}

// MARK: - Background treatment: paper grid + ruled lines, or scanlines

/// Full-window background. Light: warm paper with a faint 32px grid and
/// ruled sheet lines every 28px. Dark: near-black glass with faint
/// scanlines (1px orange line every 4px, ~3% opacity). No scanlines on
/// paper, no ruled lines on screen — the two ramps never mix.
struct BrandBackground: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Canvas { context, size in
            if scheme == .dark {
                var y: CGFloat = 0
                while y < size.height {
                    context.fill(
                        Path(CGRect(x: 0, y: y, width: size.width, height: 1)),
                        with: .color(Color.brandAccent.opacity(0.03)))
                    y += 4
                }
            } else {
                var x: CGFloat = 0
                while x < size.width {
                    context.fill(
                        Path(CGRect(x: x, y: 0, width: 1, height: size.height)),
                        with: .color(Color.brandAccent.opacity(0.04)))
                    x += 32
                }
                var y: CGFloat = 0
                while y < size.height {
                    context.fill(
                        Path(CGRect(x: 0, y: y, width: size.width, height: 1)),
                        with: .color(Color.brandAccent.opacity(0.06)))
                    y += 28
                }
            }
        }
        .background(Color.brandBackground)
    }
}

// MARK: - Panels, labels, headings, badges

private struct BrandPanelModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(Color.brandSurface)
            .cornerRadius(0)
            .overlay(
                RoundedRectangle(cornerRadius: 0)
                    .stroke(Color.brandLine, lineWidth: 1))
            .shadow(color: Color.brandLine.opacity(0.25), radius: 10, x: 0, y: 4)
    }
}

/// Panel card: surface fill + 1px line border + warm shallow shadow.
/// Radius 0 — the terminal does not round corners — never the old 12/6 rounded corners.
extension View {
    func brandPanel() -> some View { modifier(BrandPanelModifier()) }
}

private struct BrandMastheadModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .brandPanel()
            // 3px accent top border — the hot edge of the screen.
            .overlay(alignment: .top) {
                Rectangle().fill(Color.brandAccent).frame(height: 3)
            }
    }
}

extension View {
    func brandMasthead() -> some View { modifier(BrandMastheadModifier()) }
}

/// Field label: "// " prefix, uppercase, semibold. The prefix is part of
/// the type system, generated here — never typed into every label.
struct BrandLabel: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text("// \(text.uppercased())")
            .font(.brand(size: 13, weight: .semibold))
            .foregroundStyle(Color.brandAccentDeep)
    }
}

/// Section heading: "> " prefix, uppercase, semibold. Glow applies to
/// display headings only — never to body text.
struct BrandHeading: View {
    let text: String
    @Environment(\.colorScheme) private var scheme

    init(_ text: String) { self.text = text }

    var body: some View {
        Text("> \(text.uppercased())")
            .font(.brand(size: 22, weight: .semibold))
            .foregroundStyle(Color.brandAccentDeep)
            .shadow(
                color: Color.brandAccent.opacity(scheme == .dark ? 0.38 : 0.18),
                radius: 8, x: 0, y: 0)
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

/// Status badge. Uppercase micro type; the style carries the meaning,
/// and the text beside it always carries it too.
struct BrandBadge: View {
    let text: String
    let style: BrandBadgeStyle

    init(_ text: String, style: BrandBadgeStyle = .plain) {
        self.text = text
        self.style = style
    }

    var body: some View {
        Text(text.uppercased())
            .font(.brand(size: 11, weight: .semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(background)
            .foregroundStyle(foreground)
            .overlay(border)
            .cornerRadius(0)
    }

    private var background: Color {
        switch style {
        case .solid: return Color.brandAccent
        case .ok, .signal, .plain: return Color.clear
        }
    }

    private var foreground: Color {
        switch style {
        case .solid: return Color.brandOnAccent
        case .ok: return Color.brandOk
        case .signal: return Color.brandSignal
        case .plain: return Color.brandAccentDeep
        }
    }

    private var border: some View {
        let base = RoundedRectangle(cornerRadius: 0)
        switch style {
        case .solid:
            return AnyView(base.stroke(Color.brandAccent, lineWidth: 1))
        case .ok:
            return AnyView(base.stroke(Color.brandOk, lineWidth: 1))
        case .signal:
            return AnyView(base.stroke(
                Color.brandSignal, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        case .plain:
            return AnyView(base.stroke(Color.brandLine, lineWidth: 1))
        }
    }
}

// MARK: - Blinking block cursor

/// The block cursor is type: one per surface, at the point of address
/// (the sign-in brandline), never sprinkled through body copy.
struct BrandCursor: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.05)) { timeline in
            let on = Int(timeline.date.timeIntervalSince1970 / 1.05) % 2 == 0
            Text("▮")
                .font(.brand(size: 11, weight: .medium))
                .foregroundStyle(Color.brandAccent)
                .opacity(on ? 1 : 0)
        }
    }
}

// MARK: - Buttons

/// Primary bracket button: accent fill, Forge Brown ink, min-height 44,
/// brackets generated here — never typed into labels. Pressed state
/// deepens to accent-deep (the bible's primary hover). Disabled = 38%.
struct BrandPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 0) {
            Text("[ ").foregroundStyle(Color.brandOnAccent)
            configuration.label
            Text(" ]").foregroundStyle(Color.brandOnAccent)
        }
        .font(.brand(size: 13, weight: .semibold))
        .textCase(.uppercase)
        .foregroundStyle(Color.brandOnAccent)
        .frame(minHeight: 44)
        .padding(.horizontal, 15)
        .background(configuration.isPressed ? Color.brandAccentDeep : Color.brandAccent)
        .cornerRadius(0)
        .opacity(isEnabled ? 1 : 0.38)
    }
}

/// Secondary bracket button: surface fill + 1px line border, accent
/// brackets, disabled = 38%.
struct BrandSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 0) {
            Text("[ ").foregroundStyle(Color.brandAccent)
            configuration.label
            Text(" ]").foregroundStyle(Color.brandAccent)
        }
        .font(.brand(size: 13, weight: .semibold))
        .textCase(.uppercase)
        .foregroundStyle(Color.brandText)
        .frame(minHeight: 44)
        .padding(.horizontal, 15)
        .background(Color.brandSurface)
        .cornerRadius(0)
        .overlay(
            RoundedRectangle(cornerRadius: 0)
                .stroke(Color.brandLine, lineWidth: 1))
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
    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(.brand(size: 13))
            .foregroundStyle(Color.brandText)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.brandSurface2)
            .cornerRadius(0)
            .overlay(
                RoundedRectangle(cornerRadius: 0)
                    .stroke(Color.brandLine, lineWidth: 1))
    }
}

/// Input well: surface-2 fill, 1px line border, radius 0. Focus adds the
/// accent edge via the standard focus ring tinted by the app accent.
extension View {
    func brandField() -> some View { modifier(BrandFieldModifier()) }
}

// MARK: - Tab bar

/// Brand tab bar, replacing the system TabView chrome. Surface-2 bar with
/// a 1px line border; tabs are bracketed uppercase mono; the selected tab
/// is a surface fill with an inset 2px accent underline. Order matches the
/// old TabView (Demix, Library, History, Mixer); tags are unchanged.
struct BrandTabBar: View {
    @Binding var selection: Int

    private let tabs: [(tag: Int, title: String)] = [
        (0, "DEMIX"), (1, "LIBRARY"), (3, "HISTORY"), (2, "MIXER"),
    ]

    var body: some View {
        HStack(spacing: 5) {
            ForEach(tabs, id: \.tag) { tab in
                Button { selection = tab.tag } label: {
                    Text("[ \(tab.title) ]")
                        .font(.brand(size: 13, weight: .semibold))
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
        .padding(5)
        .background(Color.brandSurface2)
        .cornerRadius(0)
        .overlay(
            RoundedRectangle(cornerRadius: 0)
                .stroke(Color.brandLine, lineWidth: 1))
    }
}
