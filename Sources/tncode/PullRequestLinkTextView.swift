import SwiftUI

/// Native hit testing and menus shared by a transcript run and the composer's field editor.
class PullRequestLinkTextView: NSTextView {
    var pullRequestActions: PullRequestLinkActions? { nil }

    private var linkTrackingArea: NSTrackingArea?
    private var hover: (match: PullRequestChatLink.Match, intent: PullRequestHoverIntent)?
    private var popover: NSPopover?
    private var middlePress: PullRequestChatLink?

    func characterIndex(onGlyphAt point: NSPoint) -> Int? {
        guard let layoutManager, let textContainer, textStorage?.length ?? 0 > 0 else { return nil }
        let location = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: location, in: textContainer)
        let glyphRange = NSRange(location: glyph, length: 1)
        guard glyph < layoutManager.numberOfGlyphs,
              layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer).contains(location) else { return nil }
        return layoutManager.characterIndexForGlyph(at: glyph)
    }

    func pullRequestLink(at index: Int) -> PullRequestChatLink.Match? {
        guard let textStorage, index < textStorage.length else { return nil }
        var range = NSRange()
        guard let url = textStorage.attribute(.link, at: index, effectiveRange: &range) as? URL,
              let link = PullRequestChatLink(url) else { return nil }
        return .init(link: link, range: range)
    }

    func pullRequestLink(at event: NSEvent) -> PullRequestChatLink.Match? {
        pullRequestLink(atWindowPoint: event.locationInWindow)
    }

    private func pullRequestLink(atWindowPoint point: NSPoint) -> PullRequestChatLink.Match? {
        let local = convert(point, from: nil)
        guard linkTrackingArea != nil, visibleRect.contains(local), let index = characterIndex(onGlyphAt: local) else { return nil }
        return pullRequestLink(at: index)
    }

    func setPullRequestLinkTracking(_ enabled: Bool) {
        dismissPullRequestPreview()
        if enabled, linkTrackingArea == nil {
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            linkTrackingArea = area
        } else if !enabled, let area = linkTrackingArea {
            removeTrackingArea(area)
            linkTrackingArea = nil
        }
    }

    override func mouseEntered(with event: NSEvent) {
        if event.trackingArea === linkTrackingArea { updatePreview(for: event) }
        else { super.mouseEntered(with: event) }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        if linkTrackingArea != nil { updatePreview(for: event) }
    }

    override func mouseExited(with event: NSEvent) {
        if event.trackingArea === linkTrackingArea { dismissPullRequestPreview() }
        else { super.mouseExited(with: event) }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { dismissPullRequestPreview() }
        super.viewWillMove(toWindow: newWindow)
    }

    private func updatePreview(for event: NSEvent) {
        guard NSEvent.pressedMouseButtons == 0, let match = pullRequestLink(at: event), let actions = pullRequestActions else {
            dismissPullRequestPreview()
            return
        }
        if hover?.match.link == match.link, hover?.match.range == match.range { return }
        dismissPullRequestPreview()
        let intent = PullRequestHoverIntent()
        hover = (match, intent)
        intent.begin(match.link, actions: actions) { [weak self] preview in self?.show(preview, for: match) }
    }

    func dismissPullRequestPreview() {
        hover?.intent.cancel()
        hover = nil
        middlePress = nil
        popover?.close()
        popover = nil
    }

    private func show(_ preview: GitHubPullRequestPreview, for match: PullRequestChatLink.Match) {
        guard let window, window.isKeyWindow, let layoutManager, let textContainer, let actions = pullRequestActions else { return }
        let point = window.mouseLocationOutsideOfEventStream
        guard let current = pullRequestLink(atWindowPoint: point), current.range == match.range,
              current.link == match.link, let index = characterIndex(onGlyphAt: convert(point, from: nil)) else { return }
        let glyph = layoutManager.glyphIndexForCharacter(at: index)
        var line = NSRange()
        _ = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &line)
        let glyphs = layoutManager.glyphRange(forCharacterRange: match.range, actualCharacterRange: nil)
        let rect = layoutManager.boundingRect(forGlyphRange: NSIntersectionRange(line, glyphs), in: textContainer)
            .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        popover.contentViewController = NSHostingController(rootView:
            PullRequestLinkPreview(reference: match.link.reference, preview: preview)
                .environment(\.t3Typography, actions.typography)
                .environment(\.t3Themes, actions.themes)
        )
        self.popover = popover
        popover.show(relativeTo: rect, of: self, preferredEdge: isFlipped ? .minY : .maxY)
    }

    override func mouseDown(with event: NSEvent) {
        dismissPullRequestPreview()
        super.mouseDown(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        dismissPullRequestPreview()
        if event.buttonNumber == 2, pullRequestActions != nil, let match = pullRequestLink(at: event) {
            middlePress = match.link
        } else {
            super.otherMouseDown(with: event)
        }
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2, let link = middlePress else { return super.otherMouseUp(with: event) }
        middlePress = nil
        if link == pullRequestLink(at: event)?.link { pullRequestActions?.open(link.url, in: .external) }
    }

    override func otherMouseDragged(with event: NSEvent) {
        middlePress = nil
        super.otherMouseDragged(with: event)
    }

    func addPullRequestMenu(to menu: NSMenu, for link: PullRequestChatLink) -> NSMenu {
        dismissPullRequestPreview()
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let items: [(String, Selector)] = [
            (String(localized: "Open Pull Request"), #selector(openPullRequest(_:))),
            (String(localized: "Open on GitHub"), #selector(openOnGitHub(_:))),
            (String(localized: "Copy link"), #selector(copyPullRequestLink(_:)))
        ]
        for (title, action) in items {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = link.url
        }
        return menu
    }

    @objc private func openPullRequest(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { pullRequestActions?.open(url, in: .workspace) }
    }

    @objc private func openOnGitHub(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { pullRequestActions?.open(url, in: .external) }
    }

    @objc private func copyPullRequestLink(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { pullRequestActions?.copy(url) }
    }
}
