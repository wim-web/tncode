import SwiftUI

/// Draws one of the Lucide icons T3 Code uses, from its 24×24 outline with Lucide's 2-unit round stroke.
/// The outlines live in LucideIcons.generated.swift (scripts/generate-lucide-icons.py).
struct LucideIcon: View {
    let glyph: LucideGlyph
    var size: CGFloat = 16

    init(_ glyph: LucideGlyph, size: CGFloat = 16) {
        self.glyph = glyph
        self.size = size
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("LucideIcon.body")
        LucideShape(glyph: glyph)
            .stroke(style: StrokeStyle(lineWidth: size / 12, lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct LucideShape: Shape {
    let glyph: LucideGlyph

    func path(in rect: CGRect) -> Path {
        DiagnosticActivity.shared.count("LucideShape.path")
        let scale = min(rect.width, rect.height) / 24
        var transform = CGAffineTransform(translationX: rect.midX - 12 * scale, y: rect.midY - 12 * scale)
            .scaledBy(x: scale, y: scale)
        guard let outline = LucideOutline.path(for: glyph).copy(using: &transform) else { return Path() }
        return Path(outline)
    }
}

enum LucideOutline {
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cache: [LucideGlyph: CGPath] = [:]

    static func path(for glyph: LucideGlyph) -> CGPath {
        cacheLock.lock()
        if let cached = cache[glyph] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        let mutable = CGMutablePath()
        for element in glyph.elements { element.add(to: mutable) }
        let immutable = mutable.copy() ?? mutable
        cacheLock.lock()
        cache[glyph] = immutable
        cacheLock.unlock()
        return immutable
    }
}

enum LucideElement {
    case path(String)
    case circle(cx: CGFloat, cy: CGFloat, r: CGFloat)
    case ellipse(cx: CGFloat, cy: CGFloat, rx: CGFloat, ry: CGFloat)
    case rect(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat, rx: CGFloat, ry: CGFloat)
    case line(x1: CGFloat, y1: CGFloat, x2: CGFloat, y2: CGFloat)
    case polyline([CGPoint])
    case polygon([CGPoint])

    func add(to path: CGMutablePath) {
        switch self {
        case .path(let data):
            LucidePathData(data).add(to: path)
        case let .circle(cx, cy, r):
            path.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
        case let .ellipse(cx, cy, rx, ry):
            path.addEllipse(in: CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2))
        case let .rect(x, y, width, height, rx, ry):
            let rect = CGRect(x: x, y: y, width: width, height: height)
            let radiusX = min(rx, width / 2), radiusY = min(ry, height / 2)
            if radiusX > 0 || radiusY > 0 {
                path.addRoundedRect(in: rect, cornerWidth: radiusX, cornerHeight: radiusY)
            } else {
                path.addRect(rect)
            }
        case let .line(x1, y1, x2, y2):
            path.move(to: CGPoint(x: x1, y: y1))
            path.addLine(to: CGPoint(x: x2, y: y2))
        case .polyline(let points):
            path.addLines(between: points)
        case .polygon(let points):
            path.addLines(between: points)
            path.closeSubpath()
        }
    }
}

/// SVG path data (`d`) with every command Lucide outlines use, including elliptical arcs.
struct LucidePathData {
    private let scalars: [Character]
    private var index = 0

    init(_ data: String) { scalars = Array(data) }

    func add(to path: CGMutablePath) {
        var reader = self
        reader.run(into: path)
    }

    private mutating func run(into path: CGMutablePath) {
        var current = CGPoint.zero
        var start = CGPoint.zero
        var lastControl: CGPoint?
        var lastCommand: Character = " "
        var command: Character = " "
        while true {
            skipSeparators()
            guard index < scalars.count else { return }
            if scalars[index].isLetter {
                command = scalars[index]
                index += 1
            } else if command == "M" {
                command = "L"
            } else if command == "m" {
                command = "l"
            }
            let relative = command.isLowercase
            let base = relative ? current : .zero
            func point() -> CGPoint? {
                guard let x = number(), let y = number() else { return nil }
                return CGPoint(x: base.x + x, y: base.y + y)
            }
            switch command.uppercased().first {
            case "M":
                guard let p = point() else { return }
                path.move(to: p)
                current = p; start = p; lastControl = nil
            case "L":
                guard let p = point() else { return }
                path.addLine(to: p)
                current = p; lastControl = nil
            case "H":
                guard let x = number() else { return }
                current = CGPoint(x: relative ? current.x + x : x, y: current.y)
                path.addLine(to: current); lastControl = nil
            case "V":
                guard let y = number() else { return }
                current = CGPoint(x: current.x, y: relative ? current.y + y : y)
                path.addLine(to: current); lastControl = nil
            case "C":
                guard let c1 = point(), let c2 = point(), let p = point() else { return }
                path.addCurve(to: p, control1: c1, control2: c2)
                current = p; lastControl = c2
            case "S":
                guard let c2 = point(), let p = point() else { return }
                let c1 = "CcSs".contains(lastCommand) ? reflect(lastControl, around: current) : current
                path.addCurve(to: p, control1: c1, control2: c2)
                current = p; lastControl = c2
            case "Q":
                guard let c = point(), let p = point() else { return }
                path.addQuadCurve(to: p, control: c)
                current = p; lastControl = c
            case "T":
                guard let p = point() else { return }
                let c = "QqTt".contains(lastCommand) ? reflect(lastControl, around: current) : current
                path.addQuadCurve(to: p, control: c)
                current = p; lastControl = c
            case "A":
                guard let rx = number(), let ry = number(), let rotation = number(),
                      let large = flag(), let sweep = flag(), let p = point() else { return }
                addArc(to: path, from: current, to: p, rx: rx, ry: ry, rotation: rotation, large: large, sweep: sweep)
                current = p; lastControl = nil
            case "Z":
                path.closeSubpath()
                current = start; lastControl = nil
            default:
                return
            }
            lastCommand = command
        }
    }

    private func reflect(_ control: CGPoint?, around point: CGPoint) -> CGPoint {
        guard let control else { return point }
        return CGPoint(x: 2 * point.x - control.x, y: 2 * point.y - control.y)
    }

    private mutating func skipSeparators() {
        while index < scalars.count, scalars[index] == " " || scalars[index] == "," || scalars[index].isNewline {
            index += 1
        }
    }

    private mutating func flag() -> Bool? {
        skipSeparators()
        guard index < scalars.count, scalars[index] == "0" || scalars[index] == "1" else { return nil }
        defer { index += 1 }
        return scalars[index] == "1"
    }

    private mutating func number() -> CGFloat? {
        skipSeparators()
        let begin = index
        if index < scalars.count, scalars[index] == "-" || scalars[index] == "+" { index += 1 }
        var seenDot = false, seenDigit = false
        while index < scalars.count {
            let c = scalars[index]
            if c.isNumber { seenDigit = true; index += 1 }
            else if c == ".", !seenDot { seenDot = true; index += 1 }
            else if c == "e" || c == "E", seenDigit {
                index += 1
                if index < scalars.count, scalars[index] == "-" || scalars[index] == "+" { index += 1 }
            } else { break }
        }
        guard seenDigit, let value = Double(String(scalars[begin..<index])) else {
            index = begin
            return nil
        }
        return CGFloat(value)
    }

    /// SVG's endpoint arc, converted to center form (SVG 1.1 implementation notes F.6.5) and drawn as an ellipse arc.
    private func addArc(to path: CGMutablePath, from p0: CGPoint, to p1: CGPoint, rx: CGFloat, ry: CGFloat,
                        rotation: CGFloat, large: Bool, sweep: Bool) {
        var rx = abs(rx), ry = abs(ry)
        guard rx > 0, ry > 0, p0 != p1 else {
            path.addLine(to: p1)
            return
        }
        let phi = rotation * .pi / 180
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
        let x1 = cosPhi * dx + sinPhi * dy
        let y1 = -sinPhi * dx + cosPhi * dy
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 {
            rx *= sqrt(lambda); ry *= sqrt(lambda)
        }
        let numerator = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var coefficient = sqrt(max(0, numerator / denominator))
        if large == sweep { coefficient = -coefficient }
        let cx1 = coefficient * rx * y1 / ry
        let cy1 = -coefficient * ry * x1 / rx
        let center = CGPoint(x: cosPhi * cx1 - sinPhi * cy1 + (p0.x + p1.x) / 2,
                             y: sinPhi * cx1 + cosPhi * cy1 + (p0.y + p1.y) / 2)
        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let sign: CGFloat = ux * vy - uy * vx < 0 ? -1 : 1
            let dot = (ux * vx + uy * vy) / (hypot(ux, uy) * hypot(vx, vy))
            return sign * acos(min(1, max(-1, dot)))
        }
        let start = angle(1, 0, (x1 - cx1) / rx, (y1 - cy1) / ry)
        var delta = angle((x1 - cx1) / rx, (y1 - cy1) / ry, (-x1 - cx1) / rx, (-y1 - cy1) / ry)
        if !sweep, delta > 0 { delta -= 2 * .pi }
        if sweep, delta < 0 { delta += 2 * .pi }
        let transform = CGAffineTransform(translationX: center.x, y: center.y)
            .rotated(by: phi)
            .scaledBy(x: rx, y: ry)
        // Cubic segments of at most 90° keep the arc in the current subpath, so a later Z closes the whole outline.
        let segments = max(1, Int(ceil(abs(delta) / (.pi / 2) - 0.001)))
        let step = delta / CGFloat(segments)
        let k = 4 / 3 * tan(step / 4)
        var theta = start
        for _ in 0..<segments {
            let next = theta + step
            let c1 = CGPoint(x: cos(theta) - k * sin(theta), y: sin(theta) + k * cos(theta))
            let c2 = CGPoint(x: cos(next) + k * sin(next), y: sin(next) - k * cos(next))
            let end = CGPoint(x: cos(next), y: sin(next))
            path.addCurve(to: end.applying(transform), control1: c1.applying(transform), control2: c2.applying(transform))
            theta = next
        }
    }
}
