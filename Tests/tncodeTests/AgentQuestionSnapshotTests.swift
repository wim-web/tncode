import AppKit
import SwiftUI
import XCTest
@testable import tncode

/// Renders the agent question card offscreen, for comparison with T3 Code's ComposerPendingUserInputPanel.
/// Set TNCODE_DESIGN_SNAPSHOTS to an output directory to write question-*.png. The window is never shown.
@MainActor
final class AgentQuestionSnapshotTests: XCTestCase {
    private struct Scene {
        let name: String
        let scheme: ColorScheme
        let request: AgentQuestionRequest
        var draft = AgentQuestionDraft()
        /// The answer field's placeholder, which AgentQuestionTests finds the field by.
        let placeholder: String
    }

    func testRenderQuestionCards() throws {
        let snapshots = try DesignSnapshotSession.open()
        let scope = AgentQuestionScope(threadID: UUID(), turnID: UUID(), requestID: UUID())
        let push = AgentQuestionRequest.Question(
            id: "push", header: "force-push",
            prompt: "作り直した 7 本のブランチは、まだ GitHub に反映できていません。作り直した内容で **force-push** して"
                + "上書きしてよいですか？ 元のコミットはローカルの `backup/pre-rebuild/*` に残してあります。",
            options: [
                .init(label: "force-push する (Recommended)",
                      description: "7 本のブランチを「main + 自分の 1 コミット」に上書きします。元のコミットから動いていた場合は失敗する lease 付きで実行します。"),
                .init(label: "自分で push する", description: "コマンドだけを返信に貼ります。"),
                .init(label: "まだ push しない", description: nil),
            ], multiSelect: false)
        let targets = AgentQuestionRequest.Question(
            id: "targets", header: "Targets", prompt: "Choose the targets to verify.",
            options: [
                .init(label: "macOS", description: "The app and its sidecar."),
                .init(label: "Linux", description: "The sidecar only."),
                .init(label: "Windows", description: nil),
            ], multiSelect: true)
        let name = AgentQuestionRequest.Question(id: "name", header: "Name", prompt: "What should we call the test?",
                                                 options: [], multiSelect: false)
        var chosen = AgentQuestionDraft()
        chosen.select(0, in: push)
        var second = AgentQuestionDraft()
        second.select(0, in: targets)
        second.select(2, in: targets)
        second.setText("Night shift", for: name.id)
        second.index = 1
        var collapsed = AgentQuestionDraft()
        collapsed.expanded = false
        let scenes = [
            Scene(name: "single-dark", scheme: .dark, request: .init(scope: scope, questions: [push]), draft: chosen,
                  placeholder: "Or type an answer"),
            Scene(name: "single-light", scheme: .light, request: .init(scope: scope, questions: [push]), draft: chosen,
                  placeholder: "Or type an answer"),
            Scene(name: "multi-dark", scheme: .dark, request: .init(scope: scope, questions: [name, targets, push]),
                  draft: second, placeholder: "Or type an answer"),
            Scene(name: "text-dark", scheme: .dark, request: .init(scope: scope, questions: [name]),
                  placeholder: "Type an answer"),
            Scene(name: "collapsed-dark", scheme: .dark, request: .init(scope: scope, questions: [push, name]),
                  draft: collapsed, placeholder: "Or type an answer"),
        ]
        for scene in scenes {
            let size = NSSize(width: 740, height: 600)
            let appearance = NSAppearance(named: scene.scheme == .dark ? .darkAqua : .aqua)!
            let host = NSHostingView(rootView: Stage(request: scene.request, draft: scene.draft)
                .environment(\.colorScheme, scene.scheme)
                .frame(width: size.width, height: size.height))
            host.sizingOptions = []
            host.appearance = appearance
            let window = snapshots.makeOffscreenWindow(size: size, appearance: appearance)
            window.contentView = host
            for _ in 0..<6 {
                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            }
            XCTAssertNotNil(textField(scene.placeholder, in: host), scene.name)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2,
                pixelsHigh: Int(size.height) * 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = size
            appearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: bitmap) }
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: snapshots.directory.appending(path: "question-\(scene.name).png"))
            window.close()
        }
    }

    private func textField(_ placeholder: String, in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.placeholderString == placeholder { return field }
        return view.subviews.lazy.compactMap { self.textField(placeholder, in: $0) }.first
    }
}
/// The card where the thread shows it: at the bottom of the chat column, on the canvas.
private struct Stage: View {
    let request: AgentQuestionRequest
    let draft: AgentQuestionDraft
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            AgentQuestionCard(request: request, submitting: false, error: nil, respond: { _ in }, stop: {}, draft: draft)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T3Palette(colorScheme).canvas)
    }
}
