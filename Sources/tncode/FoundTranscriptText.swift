import AppKit
import SwiftUI

/// The selected row exposes its native text range to accessibility and scrolls that range into view.
struct FoundTranscriptText: NSViewRepresentable {
    let rendered: AttributedString
    let selection: ThreadFindSession.Selection

    final class View: TranscriptRunView {
        var rendered: AttributedString?
        var typography: T3Typography?
        var linkColor: NSColor?
        var findSelection: ThreadFindSession.Selection?
        var needsReveal = false

        override func layout() {
            super.layout()
            guard needsReveal, window != nil, bounds.width > 0, let findSelection else { return }
            needsReveal = false
            if owner?.surface?.scrollController.revealRange(in: self, range: findSelection.occurrence.range) != true {
                scrollRangeToVisible(findSelection.occurrence.range)
            }
        }
    }

    func makeNSView(context: Context) -> View {
        let view = View()
        view.isEditable = false
        view.isSelectable = true
        view.linkTextAttributes = [:]
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.setAccessibilityIdentifier("thread-find-selected-text")
        return view
    }

    func updateNSView(_ view: View, context: Context) {
        view.configure(row: context.environment.transcriptSelectionRow, block: 0)
        let typography = context.environment.t3Typography
        let linkColor = NSColor(T3Palette(context.environment.colorScheme, context.environment.t3Themes).link)
        let changed = view.rendered != rendered || view.typography != typography || view.linkColor != linkColor
        guard changed || view.findSelection != selection else { return }
        if changed {
            view.setText(styledText(typography, linkColor: linkColor))
            view.rendered = rendered
            view.typography = typography
            view.linkColor = linkColor
        }
        let full = NSRange(location: 0, length: view.string.utf16.count)
        view.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: full)
        let range = selection.occurrence.range
        guard NSMaxRange(range) <= full.length else { return }
        view.layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor.findHighlightColor, forCharacterRange: range)
        view.findHighlight = range
        view.setSelectedRange(range)
        view.findSelection = selection
        view.needsReveal = true
        view.needsLayout = true
    }

    private func styledText(_ typography: T3Typography, linkColor: NSColor) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4 * typography.scale
        let content = NSMutableAttributedString(attributedString: NSAttributedString(rendered))
        let full = NSRange(location: 0, length: content.length)
        content.addAttributes([.paragraphStyle: paragraph, .foregroundColor: NSColor.labelColor], range: full)
        PullRequestChatLink.addMissingLinks(to: content)
        content.enumerateAttribute(.link, in: full) { value, range, _ in
            if value != nil { content.addAttribute(.foregroundColor, value: linkColor, range: range) }
        }
        content.enumerateAttribute(.inlinePresentationIntent, in: full) { value, range, _ in
            let intent = InlinePresentationIntent(rawValue: (value as? NSNumber)?.uintValue ?? 0)
            var font = intent.contains(.code) ? typography.monospacedNSFont(size: 14)
                                              : typography.interfaceNSFont(size: 14)
            if intent.contains(.stronglyEmphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
            if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            content.addAttribute(.font, value: font, range: range)
            if intent.contains(.strikethrough) {
                content.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
            }
        }
        // As in `SelectableTranscriptText.styled`: an intent left in the storage costs inline code its fallback font.
        content.removeAttribute(.inlinePresentationIntent, range: full)
        return content
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: View, context: Context) -> CGSize? {
        nsView.measuredSize(for: proposal)
    }
}
