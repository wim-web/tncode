import AVKit
import SwiftUI

struct PullRequestMarkdownVideo: Hashable, Sendable {
    let sources: [URL]
    let original: URL?
    let label: String

    static var defaultLabel: String { String(localized: "Pull request video") }
}

enum PullRequestMarkdownVideoAttribute: AttributedStringKey {
    typealias Value = PullRequestMarkdownVideo
    static let name = "tncode.pullRequestMarkdownVideo"
}

struct PullRequestMarkdownVideoView: View {
    let video: PullRequestMarkdownVideo
    let repository: GitHubRepository?
    let reader: GitHubReader?

    private enum State {
        case idle
        case loading
        case ready(PullRequestLocalVideo, AVPlayer, AVPlayerItem)
        case unavailable
    }

    @SwiftUI.State private var state: State = .idle
    @SwiftUI.State private var attempt = 0

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestMarkdownVideoView.body")
        VStack(alignment: .leading, spacing: 6) {
            switch state {
            case .idle:
                if video.sources.isEmpty {
                    Text("Video unavailable").foregroundStyle(.secondary)
                } else {
                    Button {
                        state = .loading
                        attempt += 1
                    } label: {
                        Label {
                            if video.label == PullRequestMarkdownVideo.defaultLabel {
                                Text("Play video")
                            } else {
                                Text(verbatim: video.label)
                            }
                        } icon: {
                            Image(systemName: "play.circle")
                        }
                    }
                    .accessibilityHint(Text("Play video"))
                }
            case .loading:
                ProgressView("Loading video…")
            case .ready(_, let player, let item):
                VideoPlayer(player: player)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .frame(maxWidth: 640, maxHeight: 360)
                    .accessibilityLabel(Text(verbatim: video.label))
                    .onReceive(item.publisher(for: \.status)) { status in
                        if status == .failed { state = .unavailable }
                    }
                    .onReceive(NotificationCenter.default.publisher(
                        for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item
                    )) { _ in state = .unavailable }
                    .onDisappear { player.pause() }
            case .unavailable:
                Text("Video unavailable").foregroundStyle(.secondary)
            }
            if let original = video.original {
                Link("Open original video", destination: original)
                    .accessibilityHint(Text(verbatim: video.label))
            }
        }
        .t3Font(.callout)
        .task(id: attempt) {
            guard case .loading = state else { return }
            await play()
        }
    }

    @MainActor
    private func play() async {
        for source in video.sources {
            guard !Task.isCancelled else { return }
            guard let data = await PullRequestMarkdownMedia.shared.load(source, repository: repository, kind: .video, token: {
                try? await reader?.githubComToken()
            }), let local = try? PullRequestLocalVideo(data: data),
            let playable = try? await local.asset.load(.isPlayable), playable,
            let tracks = try? await local.asset.loadTracks(withMediaType: .video), !tracks.isEmpty else { continue }
            guard !Task.isCancelled else { return }
            let item = AVPlayerItem(asset: local.asset)
            let player = AVPlayer(playerItem: item)
            state = .ready(local, player, item)
            player.play()
            return
        }
        if !Task.isCancelled { state = .unavailable }
    }
}

final class PullRequestLocalVideo {
    let asset: AVURLAsset
    private let directory: URL

    init(data: Data) throws {
        guard let suffix = Self.fileExtension(for: data) else { throw CocoaError(.fileReadCorruptFile) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("video").appendingPathExtension(suffix)
        do {
            try data.write(to: file, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        self.directory = directory
        asset = AVURLAsset(url: file, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func fileExtension(for data: Data) -> String? {
        if data.count >= 12, data.dropFirst(4).starts(with: "ftyp".utf8) {
            return data.dropFirst(8).starts(with: "qt  ".utf8) ? "mov" : "mp4"
        }
        if data.count >= 8, data.dropFirst(4).starts(with: "moov".utf8) { return "mov" }
        if data.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return "webm" }
        if data.starts(with: "OggS".utf8) { return "ogv" }
        return nil
    }
}
