import Foundation

struct WorkspaceLayout {
    static let defaultSidebarWidth: CGFloat = 256
    static let defaultRightPanelWidth: CGFloat = 540
    static let dividerWidth: CGFloat = 1
    static let headerHeight: CGFloat = 52
    static let detailsWidth: CGFloat = 280
    static let detailsInset: CGFloat = 12
    static let editorInset: CGFloat = 13
    /// T3 Code's macOS title bar: the sidebar toggle sits at x=91 (past the traffic lights), 28pt square, and the
    /// brand and the collapsed sidebar's header content start at `--workspace-titlebar-content-left`, x=130.
    static let sidebarToggleX: CGFloat = 91
    static let titlebarControlSize: CGFloat = 28
    static let titlebarContentLeft: CGFloat = 130
    /// The brand row must fit beside the toggle: inset 126, brand 60, back and forward 2×28 plus 4 and 8 of padding.
    /// T3 Code likewise uses the measured brand row as its minimum.
    static let minimumSidebarWidth: CGFloat = 254

    private static let minimumSplitWidth: CGFloat = 360
    private static let chatGutter: CGFloat = 48
    private static let detailsClearance: CGFloat = 32
    private static let minimumDetailsChatWidth: CGFloat = 640

    let viewportWidth: CGFloat
    let workspaceSize: CGSize
    let preferredRightPanelWidth: CGFloat?
    let rightPanelDrag: CGFloat
    let showingDetails: Bool
    var miniPlayer: BrowserMiniPlayerPlacement? = nil
    var chatWidthMode: ChatWidth = .comfortable

    static func sidebarWidth(in viewportWidth: CGFloat, preferred: CGFloat, drag: CGFloat = 0) -> CGFloat {
        let limits = minimumSidebarWidth...max(minimumSidebarWidth, floor(viewportWidth) - 640)
        let start = min(limits.upperBound, max(limits.lowerBound, preferred))
        return min(limits.upperBound, max(limits.lowerBound, start + drag))
    }

    var rightPanelOverlaysChat: Bool { viewportWidth <= 980 }

    var rightPanelWidth: CGFloat {
        guard preferredRightPanelWidth != nil else { return 0 }
        if rightPanelOverlaysChat {
            return min(workspaceSize.width, min(448, max(320, viewportWidth * 0.42)))
        }
        return resizedRightPanelWidth(drag: rightPanelDrag)
    }

    func resizedRightPanelWidth(drag: CGFloat) -> CGFloat {
        let minimum = Self.minimumSplitWidth
        let maximum = max(minimum, min(floor(viewportWidth * 0.7), floor(workspaceSize.width) - minimum))
        let preferred = preferredRightPanelWidth ?? Self.defaultRightPanelWidth
        let start = min(maximum, max(minimum, preferred))
        return min(maximum, max(minimum, start - drag))
    }

    var chatWidth: CGFloat {
        workspaceSize.width - (rightPanelOverlaysChat ? 0 : rightPanelWidth)
    }

    var detailsHeight: CGFloat {
        max(0, workspaceSize.height - Self.headerHeight - Self.detailsInset * 2)
    }

    /// The popover's `max-height: min(calc(100dvh - 6.5rem), calc(var(--available-height) - 1rem))`.
    var detailsPopoverHeight: CGFloat {
        max(0, min(workspaceSize.height - 104, workspaceSize.height - Self.headerHeight - 16))
    }

    private var detailsLaneEnd: CGFloat {
        chatWidth - Self.detailsWidth - Self.detailsInset - Self.detailsClearance
    }

    var detailsFitInline: Bool {
        detailsHeight >= 160 && detailsLaneEnd - Self.chatGutter >= Self.minimumDetailsChatWidth
    }

    var composerWidth: CGFloat {
        // Give the existing composer controls room when a resized sidebar and panel share a narrow window.
        let gutter = min(Self.chatGutter, max(16, (chatWidth - 240) / 2))
        let laneEnd = composerLaneEnd(gutter: gutter)
        let available = min(chatWidth - gutter * 2, laneEnd - gutter)
        let maximum: CGFloat = switch chatWidthMode {
        case .comfortable: 736
        case .wide: 1152
        case .full: available
        }
        return max(0, min(maximum, available))
    }

    var composerLeading: CGFloat {
        let centered = (chatWidth - composerWidth) / 2
        // Whole points: at half a point the lane sits half a pixel off on a 1x display, and a web view in a
        // transcript row (a show_widget widget) then draws its whole page blurred.
        return floor(min(centered, composerLaneEnd(gutter: 0) - composerWidth))
    }

    private func composerLaneEnd(gutter: CGFloat) -> CGFloat {
        let end = showingDetails && detailsFitInline ? detailsLaneEnd : chatWidth - gutter
        guard let miniPlayer else { return end }
        let canvas = CGSize(width: chatWidth, height: max(0, workspaceSize.height - Self.headerHeight))
        let besidePreview = miniPlayer.frame(in: canvas).minX - BrowserMiniPlayerPlacement.gap
        guard besidePreview - Self.chatGutter >= Self.minimumDetailsChatWidth else { return end }
        return min(end, besidePreview)
    }
}
