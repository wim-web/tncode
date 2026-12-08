import Observation
import SwiftUI

/// The reply Pi is streaming and the tool it is running. Every chunk of a reply changes them, so they live apart from
/// `WorkspaceModel`'s published state: only the views that show them read them, through `TranscriptStreamReader`,
/// and a chunk no longer evaluates the whole workspace view again.
@MainActor @Observable
final class TranscriptStream {
    private(set) var partial = ""
    private(set) var activity = ""
    @ObservationIgnored private var partialObservers: [UUID: (String) -> Void] = [:]

    /// Observation notifies on every assignment, so an unchanged value is not assigned.
    func setPartial(_ text: String) {
        guard partial != text else { return }
        partial = text
        for observer in partialObservers.values { observer(text) }
    }

    func setActivity(_ text: String) {
        if activity != text { activity = text }
    }

    func addPartialObserver(_ observer: @escaping (String) -> Void) -> UUID {
        let id = UUID()
        partialObservers[id] = observer
        return id
    }

    func removePartialObserver(_ id: UUID) {
        partialObservers.removeValue(forKey: id)
    }
}

/// Builds `content` from the stream in its own body, so a chunk updates this view and not the one that contains it.
/// Read the stream's values in `content` itself, not in a closure it hands to another view, such as a TimelineView's.
struct TranscriptStreamReader<Content: View>: View {
    let stream: TranscriptStream
    @ViewBuilder let content: (TranscriptStream) -> Content

    var body: some View { content(stream) }
}
