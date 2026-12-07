import Observation
import SwiftUI

/// The reply Pi is streaming and the tool it is running. Every chunk of a reply changes them, so they live apart from
/// `WorkspaceModel`'s published state: only the views that show them read them, through `TranscriptStreamReader`,
/// and a chunk no longer evaluates the whole workspace view again.
@MainActor @Observable
final class TranscriptStream {
    private(set) var partial = ""
    private(set) var activity = ""

    /// Observation notifies on every assignment, so an unchanged value is not assigned.
    func setPartial(_ text: String) {
        if partial != text { partial = text }
    }

    func setActivity(_ text: String) {
        if activity != text { activity = text }
    }
}

/// Builds `content` from the stream in its own body, so a chunk updates this view and not the one that contains it.
/// Read the stream's values in `content` itself, not in a closure it hands to another view, such as a TimelineView's.
struct TranscriptStreamReader<Content: View>: View {
    let stream: TranscriptStream
    @ViewBuilder let content: (TranscriptStream) -> Content

    var body: some View {
        let _ = DiagnosticActivity.shared.count("TranscriptStreamReader.body")
        content(stream)
    }
}
