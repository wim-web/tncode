import SwiftUI

struct BrowserMiniPlayerPlacement: Equatable {
    static let gap: CGFloat = 12
    let aspect: CGFloat
    var origin: CGPoint?
    var width: CGFloat?

    init(source: CGSize) {
        aspect = source.width > 0 && source.height > 0 ? source.width / source.height : 1
    }

    func frame(in canvas: CGSize, avoiding obstacles: [CGRect] = []) -> CGRect {
        let gap = Self.gap
        let bounds = CGRect(x: gap, y: gap, width: max(0, canvas.width - 2 * gap), height: max(0, canvas.height - 2 * gap))
        let minimumWidth = max(240, 150 * aspect)
        let preferred = width ?? max(minimumWidth, min(320, 320 * aspect))
        let initial = fitted(width: preferred, inside: bounds, near: origin)
        var spaces = [bounds]
        for obstacle in obstacles {
            let blocked = obstacle.insetBy(dx: -gap, dy: -gap)
            spaces = spaces.flatMap { space -> [CGRect] in
                let cut = space.intersection(blocked)
                guard !cut.isNull, !cut.isEmpty else { return [space] }
                return [
                    CGRect(x: space.minX, y: space.minY, width: cut.minX - space.minX, height: space.height),
                    CGRect(x: cut.maxX, y: space.minY, width: space.maxX - cut.maxX, height: space.height),
                    CGRect(x: space.minX, y: space.minY, width: space.width, height: cut.minY - space.minY),
                    CGRect(x: space.minX, y: cut.maxY, width: space.width, height: space.maxY - cut.maxY)
                ].filter { !$0.isEmpty }
            }
        }
        let candidates = spaces.map { fitted(width: preferred, inside: $0, near: initial.origin) }
        return candidates.min { lhs, rhs in
            if lhs.width != rhs.width { return lhs.width > rhs.width }
            func distance(_ frame: CGRect) -> CGFloat {
                abs(frame.minX - initial.minX) + abs(frame.minY - initial.minY)
            }
            return distance(lhs) < distance(rhs)
        } ?? initial
    }

    private func fitted(width: CGFloat, inside space: CGRect, near origin: CGPoint?) -> CGRect {
        let width = min(width, space.width, space.height * aspect)
        let height = width / aspect
        let x = min(max(origin?.x ?? space.maxX, space.minX), space.maxX - width)
        let y = min(max(origin?.y ?? space.maxY, space.minY), space.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    func moved(from start: CGRect, by delta: CGSize, in canvas: CGSize, avoiding obstacles: [CGRect]) -> Self {
        var next = self
        next.origin = CGPoint(x: start.minX + delta.width, y: start.minY + delta.height)
        next.origin = next.frame(in: canvas, avoiding: obstacles).origin
        return next
    }

    func resized(from start: CGRect, edge: BrowserResizeHandle, by delta: CGSize, in canvas: CGSize,
                 avoiding obstacles: [CGRect]) -> Self {
        let dx = edge.horizontal, dy = edge.vertical
        let change = (dx * delta.width + dy * delta.height / aspect) / (dx * dx + dy * dy / (aspect * aspect))
        let maxWidth = dx < 0 ? start.maxX - Self.gap : canvas.width - Self.gap - start.minX
        let maxHeight = dy < 0 ? start.maxY - Self.gap : canvas.height - Self.gap - start.minY
        let minimum = min(start.width, max(240, 150 * aspect))
        let newWidth = max(0, min(maxWidth, maxHeight * aspect, max(start.width + change, minimum)))
        var next = self
        next.width = newWidth
        next.origin = CGPoint(x: dx < 0 ? start.maxX - newWidth : start.minX,
                              y: dy < 0 ? start.maxY - newWidth / aspect : start.minY)
        let result = next.frame(in: canvas, avoiding: obstacles)
        next.width = result.width
        next.origin = result.origin
        return next
    }
}

enum BrowserResizeHandle: String, CaseIterable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    var horizontal: CGFloat {
        switch self {
        case .topLeft, .bottomLeft, .left: -1
        case .topRight, .bottomRight, .right: 1
        case .top, .bottom: 0
        }
    }

    var vertical: CGFloat {
        switch self {
        case .topLeft, .topRight, .top: -1
        case .bottomLeft, .bottomRight, .bottom: 1
        case .left, .right: 0
        }
    }
}

enum BrowserMiniPlayerObstacle: Hashable { case composer, details }

struct BrowserMiniPlayerObstacles: PreferenceKey {
    static let defaultValue: [BrowserMiniPlayerObstacle: Anchor<CGRect>] = [:]

    static func reduce(value: inout [BrowserMiniPlayerObstacle: Anchor<CGRect>], nextValue: () -> [BrowserMiniPlayerObstacle: Anchor<CGRect>]) {
        DiagnosticActivity.shared.count("BrowserMiniPlayerObstacles.reduce")
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

struct BrowserMiniPlayer: View {
    @ObservedObject var tab: BrowserPreviewSession
    let placement: BrowserMiniPlayerPlacement
    let canvas: CGSize
    let obstacles: [CGRect]
    let place: (BrowserMiniPlayerPlacement) -> Void
    let dock: () -> Void
    let popOut: () -> Void
    let close: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var gestureStart: CGRect?
    @State private var showingControls = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserMiniPlayer.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let rect = placement.frame(in: canvas, avoiding: obstacles)
        BrowserPageContent(session: tab, surface: .miniPlayer)
            .frame(width: rect.width, height: rect.height)
            .background(palette.muted)
            .background(palette.canvas)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay {
                ForEach(BrowserResizeHandle.allCases, id: \.self) { edge in
                    Color.clear
                        .frame(width: edge.horizontal == 0 ? max(0, rect.width - 26) : 12,
                               height: edge.vertical == 0 ? max(0, rect.height - 26) : 12)
                        .contentShape(Rectangle())
                        .gesture(gesture(from: rect, edge: edge))
                        .position(x: rect.width / 2 + edge.horizontal * (rect.width / 2 - 6),
                                  y: rect.height / 2 + edge.vertical * (rect.height / 2 - 6))
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border.opacity(0.8)).allowsHitTesting(false)
            }
            .overlay(alignment: .topTrailing) { controls(palette, rect: rect).padding(8) }
            .shadow(color: .black.opacity(0.35), radius: 25, y: 20)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Floating browser preview")
            .accessibilityIdentifier("browser-mini-player")
            .position(x: rect.midX, y: rect.midY)
    }

    /// T3 Code's mini-player handle: a small dot in the corner that opens into a 32pt pill of controls while the
    /// pointer is over it. Dragging the pill moves the player.
    private func controls(_ palette: T3Palette, rect: CGRect) -> some View {
        let _ = DiagnosticActivity.shared.count("BrowserMiniPlayer.controls")
        return ZStack(alignment: .topTrailing) {
            HStack(spacing: 2) {
                control("Open in right panel", label: "Open preview in right panel", .panelRight, "browser-mini-dock", dock)
                control("Pop into separate window", label: "Pop preview into separate window", .pictureInPicture2,
                        "browser-mini-undock", popOut)
                control("Close floating preview", label: "Close floating preview", .x, "browser-mini-close", close)
            }
            .padding(2)
            .frame(height: 32)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
            .background(palette.popover.opacity(0.92), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border.opacity(0.8)).allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.2), radius: 8, y: 4)
            .opacity(showingControls ? 1 : 0)
            .allowsHitTesting(showingControls)
            Circle()
                .fill(palette.foreground.opacity(0.25))
                .overlay { Circle().strokeBorder(palette.canvas.opacity(0.7)) }
                .frame(width: 8, height: 8)
                .shadow(color: .black.opacity(0.1), radius: 1)
                .opacity(showingControls ? 0 : 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        // Collapsed, only the dot's 12pt corner opens the pill; open, the whole pill keeps it open.
        .frame(width: showingControls ? nil : 12, height: showingControls ? nil : 12, alignment: .topTrailing)
        .contentShape(Rectangle())
        .onHover { showingControls = $0 }
        .animation(.easeOut(duration: 0.15), value: showingControls)
        .gesture(gesture(from: rect, edge: nil))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Move Mini Player")
        .accessibilityIdentifier("browser-mini-move")
    }

    private func gesture(from rect: CGRect, edge: BrowserResizeHandle?) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .global)
            .onChanged { value in
                let start = gestureStart ?? rect
                gestureStart = start
                if let edge {
                    place(placement.resized(from: start, edge: edge, by: value.translation, in: canvas, avoiding: obstacles))
                } else {
                    place(placement.moved(from: start, by: value.translation, in: canvas, avoiding: obstacles))
                }
            }
            .onEnded { _ in gestureStart = nil }
    }

    private func control(_ tooltip: String, label: String, _ glyph: LucideGlyph, _ id: String,
                         _ action: @escaping () -> Void) -> some View {
        let _ = DiagnosticActivity.shared.count("BrowserMiniPlayer.control")
        return Button(action: action) {
            LucideIcon(glyph, size: 14)
        }
        .buttonStyle(T3IconButtonStyle(size: 24))
        .help(Text(localized: tooltip))
        .accessibilityLabel(Text(localized: label))
        .accessibilityIdentifier(id)
    }
}
