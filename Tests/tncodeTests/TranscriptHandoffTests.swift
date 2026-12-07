import XCTest
@testable import tncode

/// T3 Code's context handoff row for a turn that carried the thread's history into a fresh session of its agent.
final class TranscriptHandoffTests: XCTestCase {
    func testHistoryMessageCarriesItsHandoffAndTheRowNamesBothModels() throws {
        let json = #"""
        {"id": "u1", "role": "user", "text": "try again",
         "handoffs": [{"provider": "claude", "model": "claude-opus-5-5", "fromModel": "claude-sonnet-5-5"}]}
        """#
        let message = try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
        XCTAssertEqual(message.handoffs, [TranscriptHandoff(provider: .claude, model: "claude-opus-5-5",
                                                           fromModel: "claude-sonnet-5-5")])

        let names = ["claude-opus-5-5": "Opus 5.5", "claude-sonnet-5-5": "Sonnet 5.5"]
        let content = TranscriptHandoffRow.Content(try XCTUnwrap(message.handoffs?.first)) { settings in
            XCTAssertEqual(settings.provider, .claude)
            return names[settings.model] ?? settings.model
        }
        XCTAssertEqual(content.from, .init(provider: .claude, label: "Sonnet 5.5"))
        XCTAssertEqual(content.to, .init(provider: .claude, label: "Opus 5.5"))
    }

    /// A transcript saved before it kept each turn's model hands over from the agent alone, as T3 Code names the
    /// provider when it knows no model.
    func testUnknownSourceModelShowsTheAgentsName() throws {
        let message = try JSONDecoder().decode(ChatMessage.self, from: Data(#"""
        {"id": "u1", "role": "user", "text": "next", "handoffs": [{"provider": "codex", "model": "gpt-6.2-sol"}]}
        """#.utf8))
        let content = TranscriptHandoffRow.Content(try XCTUnwrap(message.handoffs?.first)) { _ in "GPT-6.2 Sol" }
        XCTAssertEqual(content.from, .init(provider: .codex, label: "Codex"))
        XCTAssertEqual(content.to, .init(provider: .codex, label: "GPT-6.2 Sol"))
        XCTAssertNil(try JSONDecoder().decode(ChatMessage.self, from: Data(#"{"id": "a", "role": "user", "text": "x"}"#.utf8))
            .handoffs)
    }
}
