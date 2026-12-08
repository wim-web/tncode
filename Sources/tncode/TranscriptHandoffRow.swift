import SwiftUI

/// A turn that carried the thread's history into its agent's session, as the transcript keeps it
/// (agent-transcript.mjs): because the agent no longer held the conversation (T3 Code's "Recovered context" handoff
/// turn item), or because the thread moved here from another agent (its "Provider handoff"). It names the agent and
/// model the turn went to, the model of the turn before it when the transcript knows it, and that turn's agent when
/// it was another one.
struct TranscriptHandoff: Codable, Equatable {
    let provider: Provider
    let model: String
    var fromModel: String? = nil
    var fromProvider: Provider? = nil
}

/// T3 Code's context handoff row in the timeline: a hairline on each side of the arrow-right-left glyph, Context
/// handoff and the models it went from and to.
struct TranscriptHandoffRow: View {
    /// One end of the handoff: the agent's logo and the model's catalog name, else the agent's name.
    struct Endpoint: Equatable {
        let provider: Provider
        let label: String
    }

    /// What a message's handoff shows, with the model names resolved.
    struct Content: Equatable {
        let from: Endpoint
        let to: Endpoint

        /// `providerName` gives an account its name from Settings › Providers, which tells two accounts of one
        /// agent apart when both ends run the same model.
        init(_ handoff: TranscriptHandoff, providerName: (Provider) -> String = { $0.label },
             modelName: (ModelSettings) -> String) {
            func endpoint(_ provider: Provider, _ model: String?) -> Endpoint {
                guard let model, !model.isEmpty else { return Endpoint(provider: provider, label: providerName(provider)) }
                return Endpoint(provider: provider, label: modelName(ModelSettings(provider: provider, model: model)))
            }
            let source = handoff.fromProvider ?? handoff.provider
            var from = endpoint(source, handoff.fromModel)
            var to = endpoint(handoff.provider, handoff.model)
            if source != handoff.provider, from.label == to.label {
                from = Endpoint(provider: source, label: "\(providerName(source)) · \(from.label)")
                to = Endpoint(provider: handoff.provider, label: "\(providerName(handoff.provider)) · \(to.label)")
            }
            self.from = from
            self.to = to
        }

        /// The row's text for VoiceOver.
        var accessibilityText: String {
            String(localized: "Context handoff") + ", \(from.label) → \(to.label)"
        }
    }

    let content: Content
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 12) {
            Rectangle().fill(palette.border.opacity(0.7)).frame(height: 1)
            HStack(spacing: 6) {
                LucideIcon(.arrowRightLeft, size: 12).accessibilityHidden(true)
                Text("Context handoff").fontWeight(.medium).lineLimit(1)
                HStack(spacing: 6) {
                    endpoint(content.from)
                    LucideIcon(.arrowRight, size: 12).accessibilityHidden(true)
                    endpoint(content.to)
                }
                .opacity(0.7)
            }
            .layoutPriority(1)
            Rectangle().fill(palette.border.opacity(0.7)).frame(height: 1)
        }
        .t3Font(size: 12)
        .foregroundStyle(palette.mutedForeground)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: content.accessibilityText))
    }

    private func endpoint(_ endpoint: Endpoint) -> some View {
        HStack(spacing: 6) {
            ProviderLogoMark(provider: endpoint.provider)
                .frame(width: 12, height: 12)
                .accessibilityHidden(true)
            Text(verbatim: endpoint.label).fontWeight(.medium).lineLimit(1).truncationMode(.tail)
        }
        .help("\(endpoint.provider.label) · \(endpoint.label)")
    }
}
