import Darwin
import Foundation

struct SidebarMessageSearch: Equatable, Sendable {
    struct Thread: Hashable, Sendable {
        let projectID: UUID
        let threadID: UUID
    }

    struct Match: Sendable {
        let occurrence: TranscriptOccurrence
        var messageID: String { occurrence.messageID }
        let excerpt: String
    }

    let term: TranscriptSearchTerm
    let threads: [Thread]

    init(query: String, threads: [Thread]) {
        self.init(term: .literal(query), threads: threads)
    }

    init(term: TranscriptSearchTerm, threads: [Thread]) {
        self.term = term
        self.threads = threads
    }

    func matches(in root: URL) async throws -> [UUID: Match] {
        try Task.checkCancellation()
        guard !term.text.isEmpty, !threads.isEmpty else { return [:] }
        return try await Self.readOffMain { try scan(root) }
    }

    static func occurrences(in root: URL, thread: Thread, term: TranscriptSearchTerm) async throws -> [TranscriptOccurrence] {
        try await readOffMain {
            let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard rootFD >= 0 else { throw WorkspaceHistory.accessError(errno) }
            defer { close(rootFD) }
            guard let history = try openHistory(in: rootFD, thread: thread) else { return [] }
            defer { history.close() }
            var matches: [TranscriptOccurrence] = []
            let valid = try visitMessages(in: history, threadID: thread.threadID) { id, message in
                for range in term.ranges(in: message.visibleText).reversed() {
                    matches.append(TranscriptOccurrence(messageID: id, range: range))
                }
            }
            guard valid else { throw WorkspaceError("The thread history is incomplete.") }
            return Array(matches.reversed())
        }
    }

    private static func readOffMain<T: Sendable>(_ read: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated, operation: read)
        return try await withTaskCancellationHandler {
            let matches = try await worker.value
            try Task.checkCancellation()
            return matches
        } onCancel: {
            worker.cancel()
        }
    }

    private func scan(_ root: URL) throws -> [UUID: Match] {
        let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard rootFD >= 0 else { return [:] }
        defer { close(rootFD) }
        var matches: [UUID: Match] = [:]
        for thread in threads {
            try Task.checkCancellation()
            guard let history = try? Self.openHistory(in: rootFD, thread: thread) else { continue }
            defer { history.close() }
            do {
                matches[thread.threadID] = try match(in: history, threadID: thread.threadID)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
        }
        return matches
    }

    private func match(in history: History, threadID: UUID) throws -> Match? {
        var match: Match?
        let valid = try Self.visitMessages(in: history, threadID: threadID) { id, message in
            guard match == nil else { return }
            let text = message.visibleText
            guard let hit = term.ranges(in: text, firstOnly: true).first,
                  let range = Range((text as NSString).rangeOfComposedCharacterSequences(for: hit), in: text)
            else { return }
            let start = text.index(range.lowerBound, offsetBy: -24, limitedBy: text.startIndex) ?? text.startIndex
            let end = text.index(range.upperBound, offsetBy: 48, limitedBy: text.endIndex) ?? text.endIndex
            let excerpt = text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
            match = Match(occurrence: TranscriptOccurrence(messageID: id, range: hit), excerpt: (start == text.startIndex ? "" : "…") +
                          excerpt + (end == text.endIndex ? "" : "…"))
        }
        return valid ? match : nil
    }

    /// A thread's history: Pi's session, tncode's own for Codex, Claude and GitHub Copilot (agent-transcript.mjs), or
    /// one of each for a thread that ran on both (thread-history.mjs).
    private struct History {
        let session: FileHandle?
        let agent: FileHandle?

        func close() {
            try? session?.close()
            try? agent?.close()
        }
    }

    private static func openHistory(in rootFD: Int32, thread: Thread) throws -> History? {
        let session = try WorkspaceHistory.open(in: rootFD, projectID: thread.projectID, threadID: thread.threadID)
        do {
            let agent = try WorkspaceHistory.open(in: rootFD, projectID: thread.projectID, threadID: thread.threadID,
                                                  named: WorkspaceHistory.agentMessagesFile)
            return session == nil && agent == nil ? nil : History(session: session, agent: agent)
        } catch {
            try? session?.close()
            throw error
        }
    }

    /// Visits the messages newest first, as the transcript is searched from its end. When the thread has both
    /// histories, the one it ran on last holds every message of the other.
    private static func visitMessages(in history: History, threadID: UUID, visit: (String, Message) -> Void) throws -> Bool {
        let agent = try history.agent.map(agentMessages) ?? []
        let session = try history.session.flatMap { try branchMessages(in: $0, threadID: threadID) }
        let messages: [(id: String, message: Message)]
        if let session, !agent.isEmpty {
            let held = Set(session.map(\.id))
            messages = agent.allSatisfy { held.contains($0.id) } ? session : agent
        } else if let session {
            messages = session
        } else if history.agent != nil {
            messages = agent
        } else {
            return false
        }
        for (id, message) in messages {
            try Task.checkCancellation()
            visit(id, message)
        }
        return true
    }

    private static func agentMessages(in file: FileHandle) throws -> [(id: String, message: Message)] {
        let decoder = JSONDecoder()
        var records: [AgentRecord] = []
        try WorkspaceHistory.readLines(in: file) { line in
            if let record = try? decoder.decode(AgentRecord.self, from: line) { records.append(record) }
        }
        return records.reversed().map { ($0.id, Message(text: $0.text, role: $0.role)) }
    }

    private struct AgentRecord: Decodable {
        let id: String
        let role: ChatMessage.Role
        let text: String
    }

    /// The agent's records a Pi session keeps for the part of the thread an agent ran. Its notes of compactions,
    /// handoffs and widgets are not messages.
    private struct HeldRecords: Decodable {
        let records: [AgentRecord]

        private enum Field: String, CodingKey { case records }
        private struct Item: Decodable {
            let record: AgentRecord?
            init(from decoder: Decoder) throws { record = try? AgentRecord(from: decoder) }
        }

        init(from decoder: Decoder) throws {
            records = try decoder.container(keyedBy: Field.self).decode([Item].self, forKey: .records).compactMap(\.record)
        }
    }

    /// The session's messages newest first, or nil when the file holds no session that can be followed.
    private static func branchMessages(in file: FileHandle, threadID: UUID) throws -> [(id: String, message: Message)]? {
        let decoder = JSONDecoder()
        var hasHeader = false
        var leaf: String?
        var entries: [String: Entry] = [:]
        try WorkspaceHistory.readLines(in: file) { line in
            guard let entry = try? decoder.decode(Entry.self, from: line) else { return }
            if entry.type == "session" {
                guard !hasHeader else { return }
                // V1 has no stable message IDs. Pi assigns IDs when it migrates the file.
                guard entry.id == threadID.uuidString, let version = entry.version, version >= 2 else {
                    throw WorkspaceError("Unsupported search history.")
                }
                hasHeader = true
            } else {
                leaf = entry.id
                if let id = entry.id { entries[id] = entry }
            }
        }

        guard hasHeader else { return nil }

        // Pi reopens at the last entry and renders the path through parentId.
        var messages: [(id: String, message: Message)] = []
        var visited = Set<String>()
        while let id = leaf, let entry = entries[id] {
            try Task.checkCancellation()
            guard visited.insert(id).inserted else { return nil }
            if let message = entry.message { messages.append((id, message)) }
            for record in (entry.records ?? []).reversed() {
                messages.append((record.id, Message(text: record.text, role: record.role)))
            }
            leaf = entry.parentID
        }
        return leaf == nil ? messages : nil
    }

    private struct Entry: Decodable {
        let type: String?
        let id: String?
        let version: Int?
        let parentID: String?
        let message: Message?
        /// The part of the thread an agent ran, in the entry worker.mjs keeps it in.
        let records: [AgentRecord]?

        private enum Field: String, CodingKey { case type, id, version, parentId, message, customType, data }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            type = try? fields.decode(String.self, forKey: .type)
            id = try? fields.decode(String.self, forKey: .id)
            version = type == "session" ? try? fields.decode(Int.self, forKey: .version) : nil
            parentID = try? fields.decode(String.self, forKey: .parentId)
            message = type == "message" ? try? fields.decode(Message.self, forKey: .message) : nil
            records = type == "custom" && (try? fields.decode(String.self, forKey: .customType)) == "tncode.agentHistory"
                ? (try? fields.decode(HeldRecords.self, forKey: .data))?.records : nil
        }
    }

    private struct Message: Decodable {
        let text: String
        let role: ChatMessage.Role

        var visibleText: String { String(TranscriptText.rendered(text, role: role).characters) }

        init(text: String, role: ChatMessage.Role) {
            self.text = text
            self.role = role
        }

        private enum Field: String, CodingKey { case role, content, workspaceInput }
        private struct WorkspaceInput: Decodable { let text: String }
        private struct Block: Decodable {
            let text: String?

            private enum Field: String, CodingKey { case type, text }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: Field.self)
                text = try fields.decode(String.self, forKey: .type) == "text"
                    ? try fields.decodeIfPresent(String.self, forKey: .text) : nil
            }
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            role = try fields.decode(ChatMessage.Role.self, forKey: .role)
            if let input = try? fields.decode(WorkspaceInput.self, forKey: .workspaceInput) {
                text = input.text
            } else if let plain = try? fields.decode(String.self, forKey: .content) {
                text = plain
            } else {
                text = try fields.decode([Block].self, forKey: .content).compactMap(\.text).joined()
            }
        }
    }
}
