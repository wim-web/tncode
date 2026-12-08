import SwiftUI

struct AgentQuestionScope: Codable, Equatable {
    let threadID: UUID
    let turnID: UUID
    let requestID: UUID
}

struct AgentQuestionRequest: Decodable {
    struct Question: Decodable, Identifiable {
        struct Option: Decodable {
            let label: String
            let description: String?
        }

        let id: String
        let header: String
        let prompt: String
        let options: [Option]
        let multiSelect: Bool
    }

    let scope: AgentQuestionScope
    let questions: [Question]
    /// Set for request_secret (tncode's MCP server), whose card has inputs instead of questions.
    let secret: SecretRequest?

    private enum Field: String, CodingKey { case scope, questions, source, secret }

    init(scope: AgentQuestionScope, questions: [Question], secret: SecretRequest? = nil) {
        self.scope = scope
        self.questions = questions
        self.secret = secret
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        scope = try fields.decode(AgentQuestionScope.self, forKey: .scope)
        secret = try fields.decodeIfPresent(SecretRequest.self, forKey: .secret)
        if secret != nil {
            questions = []
            return
        }
        let questions = try fields.decode([Question].self, forKey: .questions)
        // A Pi extension's dialog arrives with T3 Code's English labels for its fixed parts.
        guard try fields.decodeIfPresent(String.self, forKey: .source) == "extension" else {
            self.questions = questions
            return
        }
        let fixed = [
            "Question": String(localized: "Question"),
            "Empty value": String(localized: "Empty value"),
            "Submit empty value": String(localized: "Submit empty value"),
            "Send an empty string to the extension.": String(localized: "Send an empty string to the extension."),
        ]
        let localized = { (text: String) in fixed[text] ?? text }
        self.questions = questions.map { question in
            Question(id: question.id, header: localized(question.header), prompt: localized(question.prompt),
                     options: question.options.map { Question.Option(label: localized($0.label),
                                                                     description: $0.description.map(localized)) },
                     multiSelect: question.multiSelect)
        }
    }
}

struct AgentQuestionEnd: Decodable {
    enum Status: String, Decodable { case answered, declined, expired, cancelled }
    let scope: AgentQuestionScope
    let status: Status
}

struct AgentQuestionReply: Encodable {
    struct Answer: Encodable {
        private enum Field: String, CodingKey { case questionID, kind, text, selected }
        enum Value {
            case text(String)
            case options([Int])
        }

        let questionID: String
        let value: Value

        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: Field.self)
            try fields.encode(questionID, forKey: .questionID)
            switch value {
            case .text(let text):
                try fields.encode("text", forKey: .kind)
                try fields.encode(text, forKey: .text)
            case .options(let selected):
                try fields.encode("options", forKey: .kind)
                try fields.encode(selected, forKey: .selected)
            }
        }
    }

    enum Decision {
        case answer([Answer])
        case decline
        /// A secret card's files, in input order. The values stay in the files.
        case save([String])
    }

    private enum Field: String, CodingKey { case type, scope, decision, answers, files }
    let scope: AgentQuestionScope
    let decision: Decision

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Field.self)
        try fields.encode("agentQuestionResult", forKey: .type)
        try fields.encode(scope, forKey: .scope)
        switch decision {
        case .answer(let answers):
            try fields.encode("answer", forKey: .decision)
            try fields.encode(answers, forKey: .answers)
        case .decline:
            try fields.encode("decline", forKey: .decision)
        case .save(let files):
            try fields.encode("save", forKey: .decision)
            try fields.encode(files, forKey: .files)
        }
    }
}

struct AgentQuestionDraft {
    struct Answer {
        static let maxLength = 4000
        var text = ""
        var selected: Set<Int> = []

        private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        var tooLong: Bool { trimmed.utf16.count > Self.maxLength }

        var value: AgentQuestionReply.Answer.Value? {
            if !trimmed.isEmpty { return tooLong ? nil : .text(trimmed) }
            return selected.isEmpty ? nil : .options(selected.sorted())
        }
    }

    var index = 0
    var expanded = true
    var answers: [String: Answer] = [:]

    mutating func select(_ option: Int, in question: AgentQuestionRequest.Question) {
        var answer = answers[question.id, default: Answer()]
        if question.multiSelect {
            if answer.selected.remove(option) == nil { answer.selected.insert(option) }
        } else {
            answer.selected = [option]
        }
        answer.text = ""
        answers[question.id] = answer
    }

    mutating func setText(_ text: String, for questionID: String) {
        answers[questionID, default: Answer()].text = text
        if !text.isEmpty { answers[questionID]?.selected = [] }
    }

    func completedAnswers(for request: AgentQuestionRequest) -> [AgentQuestionReply.Answer]? {
        let completed = request.questions.compactMap { question in
            answers[question.id]?.value.map { AgentQuestionReply.Answer(questionID: question.id, value: $0) }
        }
        return completed.count == request.questions.count ? completed : nil
    }
}

/// T3 Code's ComposerPendingUserInputPanel: the question and its options in a banner attached to the top of a
/// composer card, which takes a typed answer and holds the Previous, Next or Submit, and Stop buttons.
struct AgentQuestionCard: View {
    let request: AgentQuestionRequest
    let submitting: Bool
    let error: String?
    let respond: (AgentQuestionReply.Decision) -> Void
    let stop: () -> Void
    /// Starts empty. A design snapshot passes one in to draw chosen options and later questions.
    @State var draft = AgentQuestionDraft()
    /// How tall the question and its options are, so the banner is no taller than they need.
    @State private var bodyHeight: CGFloat = 0
    /// The card's bottom edge in its window. The card sits at the window's bottom, so this stands in for the
    /// window's height.
    @State private var bottom = CGFloat.infinity
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    /// ComposerBanner.Scroll's `max-h-[min(24rem,40dvh)]`.
    private var bodyLimit: CGFloat { min(384, bottom * 0.4) }

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let question = request.questions[draft.index]
        let answer = draft.answers[question.id, default: .init()]
        let last = draft.index == request.questions.count - 1
        let completed = draft.completedAnswers(for: request)
        // What the pill and Return do. Nil while the question has no answer or the reply is on its way.
        let advance: (() -> Void)? = if submitting {
            nil
        } else if last {
            completed.map { answers in { respond(.answer(answers)) } }
        } else if answer.value != nil {
            { draft.index += 1 }
        } else {
            nil
        }

        VStack(spacing: -ComposerShoulder.overlap) {
            banner(question, answer: answer, palette: palette)
                .padding(.horizontal, ComposerShoulder.inset)
            answerCard(question, answer: answer, last: last, advance: advance, palette: palette)
                .zIndex(1)
        }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY.rounded() } action: { bottom = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-question")
    }

    private func banner(_ question: AgentQuestionRequest.Question, answer: AgentQuestionDraft.Answer,
                        palette: T3Palette) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            header(question, palette: palette)
            if draft.expanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(formattedPrompt(question.prompt))
                            .t3Font(size: T3Type.body)
                            .lineSpacing(T3Type.bodyLineSpacing)
                            .foregroundStyle(palette.foreground.opacity(0.85))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 2)
                            .accessibilityIdentifier("agent-question-prompt")
                        // The rows start 6pt left of the question so their marks line up with its text.
                        VStack(spacing: 0) {
                            ForEach(question.options.indices, id: \.self) { index in
                                option(index, of: question, selected: answer.selected.contains(index), palette: palette)
                            }
                        }
                        .padding(.leading, -6)
                    }
                    .padding(.leading, 22)
                    .padding(.trailing, 16)
                    .padding(.bottom, 4)
                    .id(question.id)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bodyHeight = $0 }
                }
                .frame(height: min(bodyHeight, bodyLimit))
                .scrollBounceBehavior(.basedOnSize)
                .disabled(submitting)
            }
        }
        .padding(4)
        .modifier(ComposerShoulderSurface())
    }

    /// The banner's first row: the whole row shows and hides the question, with the dismiss button on top of it.
    private func header(_ question: AgentQuestionRequest.Question, palette: T3Palette) -> some View {
        let actions = HStack(spacing: 0) {
            if request.questions.count > 1 {
                Text("\(draft.index + 1) of \(request.questions.count)")
                    .fontWeight(.medium)
                    .monospacedDigit()
                    .foregroundStyle(palette.mutedForeground)
                    .frame(minWidth: 24)
                    .padding(.trailing, 4)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("agent-question-progress")
            }
            LucideIcon(draft.expanded ? .chevronDown : .chevronUp, size: 14)
                .foregroundStyle(palette.mutedForeground)
                .frame(width: 24, height: 24)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            Button {
                respond(.decline)
            } label: {
                LucideIcon(.x, size: 14)
            }
            .buttonStyle(T3IconButtonStyle(size: 24))
            .disabled(submitting)
            .help("Dismiss question without answering")
            .accessibilityLabel("Dismiss question without answering")
            .accessibilityIdentifier("agent-question-dismiss")
        }
        return Button {
            draft.expanded.toggle()
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: question.header).lineLimit(1)
                if !draft.expanded {
                    Text(verbatim: "·").foregroundStyle(palette.mutedForeground.opacity(0.4))
                    Text(verbatim: String(formattedPrompt(question.prompt).characters).replacing("\n", with: " "))
                        .lineLimit(1)
                        .foregroundStyle(palette.secondaryLabel)
                }
                Spacer(minLength: 0)
                // Room for the count, chevron and dismiss button drawn over the row.
                actions.hidden()
            }
            .padding(.leading, 22)
            .padding(.trailing, 16)
            .padding(.vertical, 6)
        }
        .buttonStyle(ComposerShoulderRowStyle(open: false))
        .accessibilityLabel(Text(verbatim: question.header))
        .accessibilityHint(draft.expanded ? "Hide the question and its options" : "Show the question and its options")
        .accessibilityIdentifier("agent-question-toggle")
        .overlay(alignment: .trailing) { actions.padding(.trailing, 16) }
    }

    private func option(_ index: Int, of question: AgentQuestionRequest.Question, selected: Bool,
                        palette: T3Palette) -> some View {
        let option = question.options[index]
        return Button {
            draft.select(index, in: question)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                AgentQuestionOptionMark(selected: selected, multiSelect: question.multiSelect)
                    // Centred on the label's first line, whatever font Settings picks.
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: option.label).t3Font(size: 14, weight: .medium)
                    if let description = option.description, description != option.label {
                        Text(verbatim: description).t3Font(size: 11).foregroundStyle(palette.secondaryLabel)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(6)
        }
        .buttonStyle(AgentQuestionOptionStyle(selected: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("agent-question-option-\(index)")
    }

    /// The composer card under the banner, drawn as the thread's own composer is.
    private func answerCard(_ question: AgentQuestionRequest.Question, answer: AgentQuestionDraft.Answer, last: Bool,
                            advance: (() -> Void)?, palette: T3Palette) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16)
        return VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 6) {
                let placeholder: LocalizedStringKey = question.options.isEmpty ? "Type an answer" : "Or type an answer"
                TextField(placeholder, text: Binding(
                    get: { draft.answers[question.id]?.text ?? "" },
                    set: { draft.setText($0, for: question.id) }
                ), prompt: Text(placeholder).foregroundStyle(palette.mutedForeground))
                .textFieldStyle(.plain)
                .t3Font(size: T3Type.body)
                .id(question.id)
                .disabled(submitting)
                .onSubmit { advance?() }
                .accessibilityIdentifier("agent-question-answer")
                if answer.tooLong {
                    Text("Shorten your answer to 4,000 characters or fewer.")
                        .t3Font(size: 12)
                        .foregroundStyle(palette.destructive)
                } else if let error {
                    Text(error)
                        .t3Font(size: 12)
                        .foregroundStyle(palette.destructive)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, WorkspaceLayout.editorInset)
            .padding(.top, WorkspaceLayout.editorInset)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if draft.index > 0 {
                    Button("Previous") { draft.index -= 1 }
                        .buttonStyle(T3ButtonStyle(kind: .outline))
                        .disabled(submitting)
                        .accessibilityLabel("Previous question")
                        .accessibilityIdentifier("agent-question-previous")
                }
                if last {
                    Button(request.questions.count == 1 ? "Submit Answer" : "Submit Answers") { advance?() }
                        .buttonStyle(AgentQuestionPillStyle())
                        .disabled(advance == nil)
                        .accessibilityIdentifier("agent-question-submit")
                } else {
                    Button("Next") { advance?() }
                        .buttonStyle(AgentQuestionPillStyle())
                        .disabled(advance == nil)
                        .accessibilityLabel("Next question")
                        .accessibilityIdentifier("agent-question-next")
                }
                Button(action: stop) {
                    RoundedRectangle(cornerRadius: 1.5).frame(width: 8, height: 8)
                }
                .buttonStyle(T3StopButtonStyle(size: 32))
                .accessibilityLabel("Stop")
                .accessibilityIdentifier("stop-message")
            }
            .frame(minHeight: 32)
            .padding(.horizontal, 9)
            .padding(.bottom, 9)
        }
        .background {
            shape
                .fill(palette.composerFill)
                .background(.ultraThinMaterial, in: shape)
                .shadow(color: .black.opacity(palette.isDark ? 0 : 0.05), radius: 1, y: 1)
        }
        .overlay { shape.strokeBorder(palette.composerBorder).allowsHitTesting(false) }
    }

    private func formattedPrompt(_ prompt: String) -> AttributedString {
        var formatted = (try? AttributedString(markdown: prompt, options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        ))) ?? AttributedString(prompt)
        formatted.link = nil
        return formatted
    }
}

/// The radio or checkbox before an option (OptionRadio and CheckboxMark): 16pt, a 55% foreground outline, and the
/// primary fill with a dot or a check once chosen.
private struct AgentQuestionOptionMark: View {
    let selected: Bool
    let multiSelect: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let shape = RoundedRectangle(cornerRadius: multiSelect ? 4 : 8)
        ZStack {
            if selected {
                shape.fill(palette.primary)
                if multiSelect {
                    LucideShape(glyph: .check)
                        .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .frame(width: 12, height: 12)
                        .foregroundStyle(palette.primaryForeground)
                } else {
                    Circle().fill(palette.primaryForeground).frame(width: 6, height: 6)
                }
            } else {
                shape.fill(palette.isDark ? palette.input.opacity(0.32) : palette.canvas)
                shape.strokeBorder(palette.foreground.opacity(0.55))
            }
        }
        .frame(width: 16, height: 16)
    }
}

/// An option row: 70% foreground until chosen, a faint fill under the pointer, radius 6.
private struct AgentQuestionOptionStyle: ButtonStyle {
    let selected: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Chrome(configuration: configuration, selected: selected, palette: T3Palette(colorScheme, t3Themes),
               isEnabled: isEnabled)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let selected: Bool
        let palette: T3Palette
        let isEnabled: Bool
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(selected ? palette.foreground : palette.foreground.opacity(0.7))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(hovering && !selected ? palette.accentFill : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(RoundedRectangle(cornerRadius: 6))
                .opacity(isEnabled ? 1 : 0.5)
                .animation(.easeOut(duration: 0.15), value: hovering)
                .onHover { hovering = $0 && isEnabled }
        }
    }
}

/// ComposerPrimaryActions' pill for Next and Submit: 28pt tall, fully rounded, the primary fill.
private struct AgentQuestionPillStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Chrome(configuration: configuration, palette: T3Palette(colorScheme, t3Themes), isEnabled: isEnabled)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let palette: T3Palette
        let isEnabled: Bool
        @State private var hovering = false

        var body: some View {
            configuration.label
                .t3Font(size: 14, weight: .medium)
                .foregroundStyle(palette.primaryForeground)
                .lineLimit(1)
                .padding(.horizontal, 16)
                .frame(height: 28)
                .background(palette.primary.opacity(hovering ? 0.9 : 1), in: Capsule())
                .shadow(color: palette.primary.opacity(isEnabled ? 0.24 : 0), radius: 1, y: 1)
                .contentShape(Capsule())
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .opacity(isEnabled ? 1 : 0.64)
                .onHover { hovering = $0 && isEnabled }
        }
    }
}
