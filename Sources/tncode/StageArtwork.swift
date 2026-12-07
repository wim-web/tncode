import SwiftUI

/// Settings → Appearance → Environment identification (T3 Code's EnvironmentIdentificationMode): how a Dev build marks
/// itself. "artwork" follows the running build and shows nothing on a release build; the fixed artwork modes let any
/// build opt into one.
enum EnvironmentIdentification: String, CaseIterable, Sendable {
    case artwork
    case nightlyArtwork = "nightly-artwork"
    case devArtwork = "dev-artwork"
    case pill
    case none

    static let storageKey = "appearance.environmentIdentification"
    static let defaultValue = EnvironmentIdentification.artwork

    /// The select's options, as localization keys. A Dev build names its own artwork first.
    static func options(for stage: AppEdition.Stage) -> [(EnvironmentIdentification, String)] {
        switch stage {
        case .dev: [(.artwork, "Dev artwork"), (.nightlyArtwork, "Nightly artwork"), (.pill, "Version pill"), (.none, "None")]
        case .release: [(.artwork, "None"), (.nightlyArtwork, "Nightly artwork"), (.devArtwork, "Dev artwork")]
        }
    }

    /// What a value is called when the running build doesn't offer it.
    var fallbackTitle: String {
        switch self {
        case .artwork: "Artwork"
        case .nightlyArtwork: "Nightly artwork"
        case .devArtwork: "Dev artwork"
        case .pill: "Version pill"
        case .none: "None"
        }
    }

    static func description(for stage: AppEdition.Stage) -> String {
        switch stage {
        case .dev: "Choose how Dev and Nightly environments are identified."
        case .release: "Show Dev or Nightly artwork in the sidebar header."
        }
    }

    func display(for stage: AppEdition.Stage) -> EnvironmentIdentificationDisplay {
        switch self {
        case .artwork: EnvironmentIdentificationDisplay(artwork: stage == .dev ? .dev : nil)
        case .nightlyArtwork: EnvironmentIdentificationDisplay(artwork: .nightly)
        case .devArtwork: EnvironmentIdentificationDisplay(artwork: .dev)
        // The pill names the channel and is untranslated, like T3 Code's.
        case .pill: EnvironmentIdentificationDisplay(pill: stage == .dev ? "Dev" : nil)
        case .none: EnvironmentIdentificationDisplay()
        }
    }
}

/// What the sidebar header and the send button show for the running build.
struct EnvironmentIdentificationDisplay: Equatable, Sendable {
    var artwork: StageArtwork?
    var pill: String?
}

private struct EnvironmentIdentificationKey: EnvironmentKey {
    static let defaultValue = EnvironmentIdentificationDisplay()
}

extension EnvironmentValues {
    var environmentIdentification: EnvironmentIdentificationDisplay {
        get { self[EnvironmentIdentificationKey.self] }
        set { self[EnvironmentIdentificationKey.self] = newValue }
    }
}

/// T3 Code's stage artwork (SidebarStageBackdrop.tsx): blueprint paper for Dev, a night sky for Nightly.
enum StageArtwork: Sendable {
    case dev, nightly
}

/// A color in OKLCH, as T3 Code's index.css writes the stage pigments.
struct OKLCH: Equatable {
    var l: Double
    var c: Double
    var h: Double

    init(_ l: Double, _ c: Double, _ h: Double) {
        self.l = l
        self.c = c
        self.h = h
    }

    static let white = OKLCH(1, 0, 0)

    /// CSS `color-mix(in oklch, self weight, other)`: shorter hue arc; an achromatic hue is missing and takes the other.
    func mixed(_ weight: Double, with other: OKLCH) -> OKLCH {
        var first = h
        var second = other.h
        if c == 0 { first = second }
        if other.c == 0 { second = first }
        var delta = second - first
        if delta > 180 { delta -= 360 } else if delta < -180 { delta += 360 }
        var hue = (first + (1 - weight) * delta).truncatingRemainder(dividingBy: 360)
        if hue < 0 { hue += 360 }
        return OKLCH(l * weight + other.l * (1 - weight), c * weight + other.c * (1 - weight), hue)
    }

    /// Linear sRGB, unclamped.
    var linearSRGB: (r: Double, g: Double, b: Double) {
        let radians = h * .pi / 180
        let a = c * cos(radians)
        let b = c * sin(radians)
        let l1 = pow(l + 0.3963377774 * a + 0.2158037573 * b, 3)
        let m1 = pow(l - 0.1055613458 * a - 0.0638541728 * b, 3)
        let s1 = pow(l - 0.0894841775 * a - 1.2914855480 * b, 3)
        return (4.0767416621 * l1 - 3.3077115913 * m1 + 0.2309699292 * s1,
                -1.2684380046 * l1 + 2.6097574011 * m1 - 0.3413193965 * s1,
                -0.0041960863 * l1 - 0.7034186147 * m1 + 1.7076147010 * s1)
    }

    /// Display P3 components, clipped to its gamut.
    var displayP3: (r: Double, g: Double, b: Double) {
        let (r, g, b) = linearSRGB
        func encode(_ value: Double) -> Double {
            let v = min(max(value, 0), 1)
            return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
        }
        return (encode(0.8224621 * r + 0.1775380 * g),
                encode(0.0331941 * r + 0.9668058 * g),
                encode(0.0170827 * r + 0.0723974 * g + 0.9105199 * b))
    }

    var color: Color {
        let p3 = displayP3
        return Color(.displayP3, red: p3.r, green: p3.g, blue: p3.b)
    }
}

/// The `--stage-art-*` and `--stage-night-*` pigments for a theme and appearance (T3 Code v0.1.12 index.css).
struct StageArtColors: Equatable {
    struct Pigments: Equatable {
        var top, mid, bottom, highlight, secondary, tertiary, line: OKLCH
    }

    var art: Pigments
    var celesteHighlight, celesteSecondary, violetHighlight, gridLine: OKLCH
    var night: Pigments
    var nightGlowHighlight, nightGlowSecondary, nightSparkle: OKLCH

    init(theme: T3ThemeID, dark: Bool) {
        // :root, which T3 Code's own theme uses.
        var art = Pigments(top: OKLCH(0.782169, 0.123386, 240.226), mid: OKLCH(0.616111, 0.195824, 259.735),
                           bottom: OKLCH(0.441553, 0.232394, 265.474), highlight: OKLCH(0.951597, 0.037289, 215.482),
                           secondary: OKLCH(0.794668, 0.12136, 235.46), tertiary: OKLCH(0.678991, 0.170261, 275.365),
                           line: OKLCH(0.959666, 0.029238, 218.179))
        if dark {
            art.top = OKLCH(0.581473, 0.149124, 256.9)
            art.mid = OKLCH(0.456509, 0.159377, 261.945)
            art.bottom = OKLCH(0.291327, 0.136578, 267.649)
        }
        let nightBase = (top: OKLCH(0.283792, 0.117327, 297.201), mid: OKLCH(0.227147, 0.086086, 277.99),
                         bottom: OKLCH(0.200528, 0.055699, 261.216))
        var night = Pigments(top: nightBase.top, mid: nightBase.mid, bottom: nightBase.bottom,
                             highlight: OKLCH(0.707246, 0.157418, 252.091), secondary: OKLCH(0.600473, 0.182225, 277.296),
                             tertiary: OKLCH(0.62583, 0.210886, 305.994), line: OKLCH(0.938794, 0.029114, 273.103))
        guard theme != .t3Code else {
            self.art = art
            celesteHighlight = OKLCH(0.968763, 0.045822, 196.42)
            celesteSecondary = OKLCH(0.827395, 0.126071, 211.26)
            violetHighlight = OKLCH(0.895381, 0.053248, 286.447)
            gridLine = OKLCH(0.966822, 0.01757, 239.99)
            self.night = night
            nightGlowHighlight = OKLCH(0.553749, 0.176543, 271.958)
            nightGlowSecondary = OKLCH(0.345571, 0.117466, 273.568)
            nightSparkle = OKLCH(0.880867, 0.057747, 269.011)
            return
        }
        // Each built-in palette draws the same line art in its own material.
        art = Self.themeArt(theme, dark: dark)
        if let own = Self.themeNight(theme, dark: dark) {
            night = own
        } else {
            night.top = art.top.mixed(0.38, with: nightBase.top)
            night.mid = art.mid.mixed(0.38, with: nightBase.mid)
            night.bottom = art.bottom.mixed(0.38, with: nightBase.bottom)
            night.highlight = art.highlight
            night.secondary = art.secondary.mixed(0.55, with: night.mid)
            night.tertiary = art.tertiary.mixed(0.6, with: night.top)
            night.line = art.line.mixed(0.82, with: .white)
        }
        self.art = art
        celesteHighlight = art.highlight
        celesteSecondary = art.secondary
        violetHighlight = art.highlight
        gridLine = art.line
        self.night = night
        nightGlowHighlight = night.highlight
        nightGlowSecondary = night.secondary
        nightSparkle = night.line
    }

    private static func pigments(_ values: [(Double, Double, Double)]) -> Pigments {
        let c = values.map { OKLCH($0.0, $0.1, $0.2) }
        return Pigments(top: c[0], mid: c[1], bottom: c[2], highlight: c[3], secondary: c[4], tertiary: c[5], line: c[6])
    }

    // Order: top, mid, bottom, highlight, secondary, tertiary, line.
    private static func themeArt(_ theme: T3ThemeID, dark: Bool) -> Pigments {
        switch (theme, dark) {
        case (.t3Chat, false):
            pigments([(0.760675, 0.141361, 348.019), (0.588093, 0.188832, 353.138), (0.383959, 0.135096, 348.656),
                      (0.949689, 0.034241, 339.171), (0.763402, 0.163836, 352.525), (0.70819, 0.180285, 311.949),
                      (0.952158, 0.034194, 336.179)])
        case (.t3Chat, true):
            pigments([(0.540689, 0.143665, 347.587), (0.396586, 0.126592, 347.6), (0.249959, 0.079694, 340.523),
                      (0.921297, 0.051708, 343.229), (0.667398, 0.165674, 352.549), (0.609315, 0.163722, 306.315),
                      (0.945349, 0.036045, 341.433)])
        case (.grove, false):
            pigments([(0.751465, 0.112731, 157.313), (0.567105, 0.11099, 158.859), (0.367918, 0.067635, 160.558),
                      (0.976387, 0.034353, 161.456), (0.80968, 0.117071, 158.817), (0.784102, 0.108047, 88.516),
                      (0.981098, 0.027812, 158.718)])
        case (.grove, true):
            pigments([(0.58719, 0.09869, 157.426), (0.454979, 0.079031, 159.756), (0.297856, 0.050355, 161.167),
                      (0.952407, 0.053872, 158.44), (0.732591, 0.120606, 155.853), (0.716282, 0.116547, 80.563),
                      (0.961577, 0.035285, 157.03)])
        case (.ocean, false):
            pigments([(0.792993, 0.088072, 220.421), (0.590296, 0.116841, 243.184), (0.409123, 0.093718, 247.98),
                      (0.971217, 0.023008, 213.615), (0.788391, 0.090856, 215.684), (0.76441, 0.099607, 187.893),
                      (0.976025, 0.019647, 212.543)])
        case (.ocean, true):
            pigments([(0.59663, 0.089167, 233.427), (0.461094, 0.084904, 243.478), (0.294818, 0.05947, 250.526),
                      (0.952907, 0.032224, 221.27), (0.732079, 0.09296, 224.414), (0.720885, 0.095495, 190.903),
                      (0.961039, 0.027355, 219.756)])
        case (.ember, false):
            pigments([(0.782439, 0.118806, 52.569), (0.62863, 0.15922, 39.401), (0.404251, 0.117664, 30.424),
                      (0.962469, 0.02774, 70.95), (0.815735, 0.11904, 53.659), (0.69361, 0.159346, 24.787),
                      (0.970313, 0.02052, 67.583)])
        case (.ember, true):
            pigments([(0.597533, 0.120694, 43.455), (0.437763, 0.101287, 34.86), (0.264269, 0.055858, 26.548),
                      (0.929214, 0.042638, 55.801), (0.705592, 0.137369, 43.176), (0.629583, 0.158322, 24.088),
                      (0.945058, 0.033906, 58.824)])
        case (.iris, false):
            pigments([(0.738305, 0.113454, 298.926), (0.551826, 0.159189, 294.531), (0.37147, 0.133317, 289.999),
                      (0.949472, 0.029204, 303.081), (0.745085, 0.125892, 298.647), (0.73066, 0.167815, 340.964),
                      (0.960278, 0.024064, 306.969)])
        case (.iris, true):
            pigments([(0.57297, 0.145973, 295.185), (0.419499, 0.13752, 292.131), (0.274235, 0.095798, 286.608),
                      (0.916698, 0.047206, 300.224), (0.670994, 0.13095, 296.689), (0.679357, 0.165376, 340.439),
                      (0.940582, 0.032921, 299.076)])
        case (.t3Code, _):
            fatalError("T3 Code's own pigments come from :root.")
        }
    }

    /// Grove and Ember paint their own night sky; T3 Chat, Ocean and Iris mix it from their art.
    private static func themeNight(_ theme: T3ThemeID, dark: Bool) -> Pigments? {
        switch (theme, dark) {
        case (.grove, false):
            pigments([(0.45805, 0.079616, 160.092), (0.368483, 0.065631, 162.719), (0.264797, 0.044397, 168.088),
                      (0.912563, 0.055173, 158.974), (0.665652, 0.109731, 156.599), (0.698651, 0.103024, 89.828),
                      (0.945336, 0.041923, 157.222)])
        case (.grove, true):
            pigments([(0.398632, 0.065534, 158.601), (0.290561, 0.049694, 160.456), (0.210147, 0.03173, 169.818),
                      (0.866303, 0.057526, 156.796), (0.586553, 0.093722, 157.365), (0.6364, 0.101769, 82.985),
                      (0.913292, 0.035718, 156.976)])
        case (.ember, false):
            pigments([(0.470236, 0.102322, 39.355), (0.345367, 0.080697, 33.217), (0.227386, 0.056077, 27.437),
                      (0.903891, 0.059281, 56.181), (0.641705, 0.126508, 44.376), (0.538694, 0.129931, 25.865),
                      (0.926348, 0.046029, 58.73)])
        case (.ember, true):
            pigments([(0.392352, 0.081287, 36.444), (0.271305, 0.056352, 31.135), (0.182126, 0.028154, 27.774),
                      (0.851007, 0.061294, 53.805), (0.560789, 0.10645, 42.953), (0.476228, 0.106656, 24.165),
                      (0.884931, 0.046607, 56.556)])
        default:
            nil
        }
    }
}

/// Draws the stage art like T3 Code's SVG: `preserveAspectRatio="xMinYMin slice"` over a 96-unit-tall view box,
/// so the art keeps its proportions and tiles to any width. `compact` is the send button's crop.
struct StageArtworkView: View {
    let artwork: StageArtwork
    var compact = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("StageArtworkView.body")
        let dark = colorScheme == .dark
        let colors = StageArtColors(theme: t3Themes.theme(dark: dark), dark: dark)
        let artwork = artwork
        let originX: CGFloat = compact ? (artwork == .dev ? 64 : 96) : 0
        Canvas { context, size in
            let drawing = StageArtDrawing(colors: colors, size: size, originX: originX)
            switch artwork {
            case .dev: drawing.drawBlueprint(in: context)
            case .nightly: drawing.drawNightSky(in: context)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// SidebarStageBackdrop: the art across the top 80pt of the sidebar, fading into the sidebar's color.
struct SidebarStageBackdrop: View {
    let artwork: StageArtwork
    let fade: Color

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarStageBackdrop.body")
        StageArtworkView(artwork: artwork)
            .overlay {
                LinearGradient(stops: [
                    .init(color: fade.opacity(0), location: 0), .init(color: fade.opacity(0), location: 0.28),
                    .init(color: fade.opacity(0.1), location: 0.4), .init(color: fade.opacity(0.3), location: 0.52),
                    .init(color: fade.opacity(0.58), location: 0.64), .init(color: fade.opacity(0.82), location: 0.75),
                    .init(color: fade.opacity(0.96), location: 0.85), .init(color: fade, location: 0.93)
                ], startPoint: .top, endPoint: .bottom)
            }
            .mask {
                LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.55),
                                       .init(color: .clear, location: 0.92)],
                               startPoint: .top, endPoint: .bottom)
            }
            .frame(height: 80)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The two SVGs of SidebarStageBackdrop.tsx, in view-box units.
private struct StageArtDrawing {
    let colors: StageArtColors
    let size: CGSize
    let scale: CGFloat
    let originX: CGFloat
    /// The view-box x range on screen.
    let start: CGFloat
    let end: CGFloat

    init(colors: StageArtColors, size: CGSize, originX: CGFloat) {
        self.colors = colors
        self.size = size
        scale = max(size.width / 8192, size.height / 96, 0.0001)
        self.originX = originX
        start = originX
        end = originX + size.width / scale
    }

    private func units(_ context: GraphicsContext) -> GraphicsContext {
        var context = context
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -originX, y: 0)
        return context
    }

    private var band: CGRect { CGRect(x: start, y: 0, width: end - start, height: 96) }

    func drawBlueprint(in context: GraphicsContext) {
        var c = units(context)
        let art = colors.art
        fillReflected(&c, from: CGPoint(x: 60, y: 0), to: CGPoint(x: 220, y: 96),
                      colors: [art.bottom.color, art.mid.color, art.top.color])
        for x in tiles(768) {
            glow(c, tile: x, width: 768, at: CGPoint(x: 216, y: 14), angle: 137, scale: CGSize(width: 120, height: 84),
                 stops: [(colors.art.highlight, 0.4, 0), (colors.art.secondary, 0.16, 0.52), (art.bottom, 0, 1)])
            glow(c, tile: x, width: 768, at: CGPoint(x: 474, y: 44), angle: 166, scale: CGSize(width: 156, height: 92),
                 stops: [(colors.celesteHighlight, 0.34, 0), (colors.celesteSecondary, 0.18, 0.5), (art.bottom, 0, 1)])
            glow(c, tile: x, width: 768, at: CGPoint(x: 704, y: 18), angle: 145, scale: CGSize(width: 132, height: 88),
                 stops: [(colors.violetHighlight, 0.3, 0), (art.tertiary, 0.14, 0.52), (art.bottom, 0, 1)])
        }
        // Each pattern cell strokes its top and left edges; the cell clips the stroke to its inner half.
        grid(c, pitch: 8, line: 0.25, opacity: 0.14)
        grid(c, pitch: 32, line: 0.3, opacity: 0.26)
        var ruler = Path()
        for x in tiles(32) {
            for (offset, length) in [(4.0, 2.5), (12, 2.5), (20, 4), (28, 2.5)] {
                ruler.move(to: CGPoint(x: x + offset, y: 0))
                ruler.addLine(to: CGPoint(x: x + offset, y: length))
            }
        }
        c.stroke(ruler, with: .color(art.line.color.opacity(0.5)), lineWidth: 0.5)
        for x in tiles(768) { annotations(c, tile: x) }
    }

    func drawNightSky(in context: GraphicsContext) {
        var c = units(context)
        let night = colors.night
        fillReflected(&c, from: CGPoint(x: 24, y: 0), to: CGPoint(x: 264, y: 96),
                      colors: [night.bottom.color, night.mid.color, night.top.color])
        for x in tiles(640) {
            glow(c, tile: x, width: 640, at: CGPoint(x: 216, y: 18), angle: 137, scale: CGSize(width: 120, height: 84),
                 stops: [(colors.nightGlowHighlight, 0.4, 0), (colors.nightGlowSecondary, 0.16, 0.5), (night.bottom, 0, 1)])
        }
        let stars: [(CGFloat, CGFloat, CGFloat, Double)] = [
            (14, 10, 0.6, 0.85), (38, 22, 0.4, 0.55), (58, 8, 0.5, 0.7), (84, 16, 0.4, 0.5), (104, 7, 0.6, 0.8),
            (126, 20, 0.4, 0.55), (148, 11, 0.5, 0.7), (170, 24, 0.4, 0.5), (192, 9, 0.6, 0.8), (214, 18, 0.4, 0.55),
            (236, 8, 0.5, 0.7), (258, 20, 0.45, 0.6), (278, 11, 0.55, 0.75), (26, 34, 0.4, 0.45), (118, 34, 0.4, 0.45),
            (202, 32, 0.4, 0.5), (268, 34, 0.4, 0.45)
        ]
        var sparkles = Path()
        for x in tiles(288) {
            for (cx, cy, r, opacity) in stars {
                c.fill(Path(ellipseIn: CGRect(x: x + cx - r, y: cy - r, width: r * 2, height: r * 2)),
                       with: .color(night.line.color.opacity(opacity)))
            }
            for (sx, sy) in [(70.0, 28.0), (160, 36), (246, 26)] {
                sparkles.move(to: CGPoint(x: x + sx - 1.5, y: sy))
                sparkles.addLine(to: CGPoint(x: x + sx + 1.5, y: sy))
                sparkles.move(to: CGPoint(x: x + sx, y: sy - 1.5))
                sparkles.addLine(to: CGPoint(x: x + sx, y: sy + 1.5))
            }
        }
        c.stroke(sparkles, with: .color(colors.nightSparkle.color.opacity(0.7)),
                 style: StrokeStyle(lineWidth: 0.6, lineCap: .round))
        // The two clouds are drawn once, softened by a 4-unit Gaussian blur.
        let cloud = Gradient(stops: [.init(color: night.highlight.color.opacity(0.5), location: 0),
                                     .init(color: night.secondary.color.opacity(0.62), location: 0.52),
                                     .init(color: night.tertiary.color.opacity(0.5), location: 1)])
        context.drawLayer { layer in
            layer.addFilter(.blur(radius: 4 * scale))
            var layer = units(layer)
            layer.clip(to: Path(CGRect(x: -24, y: -24, width: 336, height: 144)))
            let shading = GraphicsContext.Shading.linearGradient(cloud, startPoint: CGPoint(x: 0, y: 60),
                                                                 endPoint: CGPoint(x: 288, y: 96))
            layer.fill(Self.path { p in
                p.move(to: CGPoint(x: -12, y: 88))
                p.addCurve(to: CGPoint(x: 14, y: 63), control1: CGPoint(x: -12, y: 74), control2: CGPoint(x: 0, y: 63))
                p.addCurve(to: CGPoint(x: 44, y: 41), control1: CGPoint(x: 18, y: 50), control2: CGPoint(x: 30, y: 41))
                p.addCurve(to: CGPoint(x: 74, y: 62), control1: CGPoint(x: 58, y: 41), control2: CGPoint(x: 70, y: 49))
                p.addCurve(to: CGPoint(x: 94, y: 54), control1: CGPoint(x: 79, y: 57), control2: CGPoint(x: 86, y: 54))
                p.addCurve(to: CGPoint(x: 124, y: 82), control1: CGPoint(x: 110, y: 54), control2: CGPoint(x: 123, y: 66))
                p.addCurve(to: CGPoint(x: 141, y: 96), control1: CGPoint(x: 132, y: 83), control2: CGPoint(x: 138, y: 88))
                p.addLine(to: CGPoint(x: -12, y: 96))
                p.closeSubpath()
            }, with: shading)
            layer.opacity = 0.8
            layer.fill(Self.path { p in
                p.move(to: CGPoint(x: 150, y: 96))
                p.addCurve(to: CGPoint(x: 173, y: 75), control1: CGPoint(x: 151, y: 84), control2: CGPoint(x: 161, y: 75))
                p.addCurve(to: CGPoint(x: 198, y: 57), control1: CGPoint(x: 176, y: 64), control2: CGPoint(x: 186, y: 57))
                p.addCurve(to: CGPoint(x: 223, y: 75), control1: CGPoint(x: 210, y: 57), control2: CGPoint(x: 220, y: 64))
                p.addCurve(to: CGPoint(x: 241, y: 87), control1: CGPoint(x: 231, y: 75), control2: CGPoint(x: 238, y: 80))
                p.addCurve(to: CGPoint(x: 260, y: 96), control1: CGPoint(x: 250, y: 87), control2: CGPoint(x: 257, y: 91))
                p.closeSubpath()
            }, with: shading)
        }
    }

    /// Left edges of the pattern tiles that cross the visible range; patterns start at view-box x 0.
    private func tiles(_ width: CGFloat) -> StrideThrough<CGFloat> {
        stride(from: (start / width).rounded(.down) * width, through: end, by: width)
    }

    /// A linear gradient with `spreadMethod="reflect"` across the band.
    private func fillReflected(_ c: inout GraphicsContext, from p0: CGPoint, to p1: CGPoint, colors: [Color]) {
        let d = CGPoint(x: p1.x - p0.x, y: p1.y - p0.y)
        let length = d.x * d.x + d.y * d.y
        let corners = [CGPoint(x: start, y: 0), CGPoint(x: end, y: 0), CGPoint(x: start, y: 96), CGPoint(x: end, y: 96)]
        let ts = corners.map { (($0.x - p0.x) * d.x + ($0.y - p0.y) * d.y) / length }
        let low = (ts.min() ?? 0).rounded(.down)
        let high = max((ts.max() ?? 1).rounded(.up), low + 1)
        var stops: [Gradient.Stop] = []
        let count = colors.count - 1
        for n in stride(from: low, to: high, by: 1) {
            let forward = Int(n).isMultiple(of: 2)
            for index in 0...count {
                let fraction = CGFloat(index) / CGFloat(count)
                let color = forward ? colors[index] : colors[count - index]
                stops.append(.init(color: color, location: (n + fraction - low) / (high - low)))
            }
        }
        c.fill(Path(band), with: .linearGradient(Gradient(stops: stops),
                                                 startPoint: CGPoint(x: p0.x + d.x * low, y: p0.y + d.y * low),
                                                 endPoint: CGPoint(x: p0.x + d.x * high, y: p0.y + d.y * high)))
    }

    /// A radial gradient with `gradientTransform="translate(…) rotate(…) scale(…)"`, clipped to its pattern tile.
    private func glow(_ context: GraphicsContext, tile x: CGFloat, width: CGFloat, at center: CGPoint, angle: Double,
                      scale: CGSize, stops: [(OKLCH, Double, CGFloat)]) {
        var c = context
        c.clip(to: Path(CGRect(x: x, y: 0, width: width, height: 96)))
        c.translateBy(x: x + center.x, y: center.y)
        c.rotate(by: .degrees(angle))
        c.scaleBy(x: scale.width, y: scale.height)
        let gradient = Gradient(stops: stops.map { .init(color: $0.0.color.opacity($0.1), location: $0.2) })
        c.fill(Path(CGRect(x: -1, y: -1, width: 2, height: 2)),
               with: .radialGradient(gradient, center: .zero, startRadius: 0, endRadius: 1))
    }

    private func grid(_ c: GraphicsContext, pitch: CGFloat, line: CGFloat, opacity: Double) {
        var path = Path()
        for x in tiles(pitch) { path.addRect(CGRect(x: x, y: 0, width: line, height: 96)) }
        for y in stride(from: CGFloat(0), to: 96, by: pitch) {
            path.addRect(CGRect(x: start, y: y, width: end - start, height: line))
        }
        c.fill(path, with: .color(colors.gridLine.color.opacity(opacity)))
    }

    /// The blueprint's dimension lines, crosses and circles, repeated every 768 units.
    private func annotations(_ context: GraphicsContext, tile: CGFloat) {
        var c = context
        c.translateBy(x: tile, y: 0)
        let line = colors.art.line.color
        func stroke(_ opacity: Double, _ width: CGFloat, dash: [CGFloat] = [], round: Bool = true,
                    _ build: (inout Path) -> Void) {
            c.stroke(Self.path(build), with: .color(line.opacity(opacity)),
                     style: StrokeStyle(lineWidth: width, lineCap: round ? .round : .butt, dash: dash))
        }
        func h(_ p: inout Path, _ x1: CGFloat, _ x2: CGFloat, _ y: CGFloat) {
            p.move(to: CGPoint(x: x1, y: y))
            p.addLine(to: CGPoint(x: x2, y: y))
        }
        func v(_ p: inout Path, _ x: CGFloat, _ y1: CGFloat, _ y2: CGFloat) {
            p.move(to: CGPoint(x: x, y: y1))
            p.addLine(to: CGPoint(x: x, y: y2))
        }
        stroke(0.6, 0.7, dash: [5, 4]) { h(&$0, 180, 264, 64) }
        stroke(0.6, 0.7) { v(&$0, 180, 61, 67); v(&$0, 264, 61, 67) }
        stroke(0.5, 0.7, dash: [4, 4]) { v(&$0, 276, 10, 44) }
        stroke(0.5, 0.7) { h(&$0, 273, 279, 10); h(&$0, 273, 279, 44) }
        stroke(0.5, 0.7, dash: [3.5, 5]) { h(&$0, 348, 428, 30) }
        stroke(0.5, 0.7) { v(&$0, 348, 27, 33); v(&$0, 428, 27, 33) }
        stroke(0.45, 0.7, dash: [5, 3]) { v(&$0, 512, 48, 80) }
        stroke(0.45, 0.7) { h(&$0, 509, 515, 48); h(&$0, 509, 515, 80) }
        stroke(0.55, 0.7, dash: [7, 4]) { h(&$0, 590, 724, 70) }
        stroke(0.55, 0.7) { v(&$0, 590, 67, 73); v(&$0, 724, 67, 73) }
        stroke(0.55, 0.6) { p in
            for (x, y) in [(34.0, 60.0), (316, 16), (558, 28)] {
                let size: CGFloat = x == 34 ? 4 : 6
                p.move(to: CGPoint(x: x, y: y))
                p.addLine(to: CGPoint(x: x + size, y: y + size))
                p.move(to: CGPoint(x: x + size, y: y))
                p.addLine(to: CGPoint(x: x, y: y + size))
            }
            for (x, y, arm) in [(231.0, 26.0, 3.0), (146, 51, 3), (472, 70, 4), (746, 44, 4)] {
                h(&p, x - arm, x + arm, y)
                v(&p, x, y - arm, y + arm)
            }
        }
        for (x, y, r, dash, arm) in [(196.0, 38.0, 13.0, [3.5, 4.0], 5.0), (414, 64, 10, [2.5, 3.5], 4),
                                     (648, 32, 15, [4, 5], 6)] {
            stroke(0.35, 0.6, dash: dash.map { CGFloat($0) }, round: false) { p in
                p.addEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
            }
            stroke(0.6, 0.4, round: false) { p in
                v(&p, x, y - arm, y + arm)
                h(&p, x - arm, x + arm, y)
            }
        }
    }

    private static func path(_ build: (inout Path) -> Void) -> Path {
        var path = Path()
        build(&path)
        return path
    }
}

/// SidebarChromeHeader's version pill: a small secondary Badge naming the channel.
struct EnvironmentPill: View {
    let label: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("EnvironmentPill.body")
        let palette = T3Palette(colorScheme, t3Themes)
        // T3 Code's --secondary: zinc-50 in light, white at 3% in dark; built-in themes use their accent surface.
        let fill = palette.isDefaultTheme ? (palette.isDark ? Color.white.opacity(0.03) : Color(hex: 0xFAFAFA))
            : palette.accentFill
        let text = palette.isDefaultTheme ? (palette.isDark ? Color(hex: 0xF5F5F5) : Color(hex: 0x27272A)) : palette.foreground
        Text(verbatim: label)
            .t3Font(size: 10, weight: .medium)
            .foregroundStyle(text)
            .padding(.horizontal, 3)
            .frame(minWidth: 16, minHeight: 16)
            .background(fill, in: RoundedRectangle(cornerRadius: 4))
            .frame(height: 28)
            .accessibilityIdentifier("environment-identification-pill")
    }
}
