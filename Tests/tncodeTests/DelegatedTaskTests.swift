import XCTest
@testable import tncode

@MainActor
final class DelegatedTaskTests: XCTestCase {
    func testOpenCodeDoesNotOfferAutomaticReviewAndInheritsItAsSupervised() async throws {
        let fixture = try Fixture(permission: .auto, provider: .codex,
                                  providers: ["opencode": .init(enabled: true)])
        defer { fixture.close() }
        let (model, parent, prompt) = try fixture.start()
        let capabilities = try XCTUnwrap(model.delegationCapabilities().providers.first { $0.driverKind == "opencode" })
        XCTAssertEqual(capabilities.runtimeModes, [.approvalRequired, .autoAcceptEdits, .fullAccess])

        let args: [String: Any] = ["task": "Review the source", "target": ["providerInstanceId": "opencode"]]
        let explicit = try parent.invoke(.delegate, args.merging(["runtimeMode": "auto"]) { _, new in new }, turn: prompt)
        try await until { parent.result(explicit) != nil }
        XCTAssertNotNil(parent.result(explicit)?.error)

        let inherited = try parent.invoke(.delegate, args, turn: prompt)
        try await until { parent.result(inherited) != nil && fixture.workers.count == 2 }
        XCTAssertNil(parent.result(inherited)?.error)
        XCTAssertEqual(fixture.workers[1].open?.toolPermission, .supervised)
    }

    func testOpenCodeOverrideCannotExceedTheDelegatedGrant() async throws {
        let fixture = try Fixture(permission: .auto, provider: .codex,
                                  providers: ["opencode": .init(enabled: true, toolPermission: .fullAccess)])
        defer { fixture.close() }
        let (model, parent, prompt) = try fixture.start()
        let discovery = try parent.invoke(.capabilities, [:], turn: prompt)
        try await until { parent.result(discovery) != nil }
        let providers = try parent.value(discovery)["providers"] as? [[String: Any]]
        let openCode = try XCTUnwrap(providers?.first { $0["providerInstanceId"] as? String == "opencode" })
        XCTAssertEqual(openCode["runtimeModes"] as? [String], ["approval-required", "auto-accept-edits"])

        let delegated = try parent.invoke(.delegate, ["task": "Review the source", "runtimeMode": "approval-required",
            "target": ["providerInstanceId": "opencode"]], turn: prompt)
        try await until { parent.result(delegated) != nil && fixture.workers.count == 2 }
        XCTAssertNil(parent.result(delegated)?.error)
        let child = try XCTUnwrap(model.delegatedTasks(for: fixture.parentID).first?.childThreadID)
        model.selectConversation(child, in: fixture.projectID)
        XCTAssertEqual(fixture.workers[1].open?.toolPermission, .supervised)
        XCTAssertEqual(model.offeredThreadPermissions(by: .opencode), [.supervised])
    }

    func testPiDelegationUsesAutoAcceptEditsWhenItInheritsAutomaticReview() async throws {
        let fixture = try Fixture(permission: .fullAccess, provider: .codex,
                                  providers: ["codex": .init(toolPermission: .auto)])
        defer { fixture.close() }
        let (_, parent, prompt) = try fixture.start()
        let delegated = try parent.invoke(.delegate, ["task": "Review the source",
            "target": ["providerInstanceId": Provider.openai.rawValue]], turn: prompt)
        try await until { parent.result(delegated) != nil && fixture.workers.count == 2 }
        XCTAssertNil(parent.result(delegated)?.error)
        XCTAssertEqual(fixture.workers[1].open?.toolPermission, .autoAcceptEdits)
    }

    func testDelegatedWorkerUsesTheProviderPermissionInEffectWhenItsPromptStarts() async throws {
        let fixture = try Fixture(permission: .auto, provider: .codex,
                                  providers: ["opencode": .init(enabled: true, toolPermission: .autoAcceptEdits)])
        defer { fixture.close() }
        let (model, parent, prompt) = try fixture.start()
        let args: [String: Any] = ["task": "Review the source", "target": ["providerInstanceId": "opencode"]]
        let delegated = try parent.invoke(.delegate, args, turn: prompt)
        try await until { parent.result(delegated) != nil && fixture.workers.count == 2 }
        let child = fixture.workers[1]
        XCTAssertNil(parent.result(delegated)?.error)
        XCTAssertEqual(child.open?.toolPermission, .autoAcceptEdits)

        try model.updateProviderPreferences(.opencode) { $0.toolPermission = .supervised }
        child.emit(.ready([]))
        XCTAssertTrue(child.closed)
        XCTAssertTrue(child.prompts.isEmpty)
        let reopened = try XCTUnwrap(fixture.workers.last)
        XCTAssertEqual(reopened.open?.toolPermission, .supervised)
        reopened.emit(.ready([]))
        XCTAssertEqual(reopened.prompts.map(\.text), ["Review the source"])
    }

    func testOpeningAnAgentWithBackgroundWorkAppliesNewPermissionAtTheNextSend() throws {
        let fixture = try Fixture(permission: .auto, provider: .codex)
        defer { fixture.close() }
        let (model, parent, prompt) = try fixture.start()
        parent.emit(.backgroundTasks([AgentBackgroundTask(id: "build", kind: .monitor, label: "Watch the build")]))
        parent.finish(prompt, reply: "Watching.")

        try model.updateToolPermission(.supervised, for: .codex, inProject: fixture.projectID)
        XCTAssertFalse(parent.closed)
        model.selectConversation(fixture.otherID, in: fixture.projectID)
        fixture.workers.last?.emit(.ready([]))
        model.selectConversation(fixture.parentID, in: fixture.projectID)
        XCTAssertFalse(parent.closed)
        XCTAssertEqual(model.phase, .ready)

        model.draft = "Another question"
        model.send()
        XCTAssertTrue(parent.closed)
        let worker = try XCTUnwrap(fixture.workers.last)
        XCTAssertEqual(worker.open?.toolPermission, .supervised)
        worker.emit(.ready(parent.history))
        XCTAssertEqual(worker.prompts.map(\.text), ["Another question"])
    }

    func testDifferentProviderAndWorktreeDeliverToParkedParentOnce() async throws {
        let fixture = try Fixture(permission: .fullAccess)
        defer { fixture.close() }
        let (model, parent, prompt) = try fixture.start()
        let capabilities = try parent.invoke(.capabilities, [:], turn: prompt)
        try await until { parent.result(capabilities) != nil }
        let providers = try parent.value(capabilities)["providers"] as? [[String: Any]]
        XCTAssertTrue(providers?.contains { $0["providerInstanceId"] as? String == "codex" } == true)

        let args: [String: Any] = ["task": "Read the committed file", "title": "Read source", "isolation": "worktree",
            "target": ["providerInstanceId": "codex", "model": "test-child", "options": ["reasoningEffort": "high"]],
            "runtimeMode": "approval-required", "clientRequestId": "worktree"]
        let launch = try parent.invoke(.delegate, args, turn: prompt)
        let retry = try parent.invoke(.delegate, args, turn: prompt)
        try await until { parent.result(launch) != nil && parent.result(retry) != nil && fixture.workers.count == 2 }
        let task = try XCTUnwrap(model.delegatedTasks(for: fixture.parentID).first)
        XCTAssertEqual(try parent.value(launch)["taskId"] as? String, task.id.uuidString)
        XCTAssertEqual(try parent.value(retry)["taskId"] as? String, task.id.uuidString)
        XCTAssertEqual(try parent.value(launch)["next"] as? String, DelegatedTask.next)

        let child = fixture.workers[1]
        let open = try XCTUnwrap(child.open)
        XCTAssertEqual(open.config?.provider, .codex)
        XCTAssertEqual(open.config?.model, "test-child")
        XCTAssertEqual(open.config?.thinkingLevel, .high)
        XCTAssertEqual(open.toolPermission, .supervised)
        XCTAssertEqual(open.readableThreads, [])
        XCTAssertNotEqual(open.cwd, parent.open?.cwd)
        XCTAssertEqual(try String(contentsOfFile: open.cwd + "/sample", encoding: .utf8), "base")
        XCTAssertEqual(try String(contentsOf: fixture.checkout.appendingPathComponent("sample"), encoding: .utf8), "dirty")

        child.emit(.ready([]))
        let work = try XCTUnwrap(child.prompts.last)
        XCTAssertEqual(work.text, "Read the committed file")
        model.selectConversation(fixture.otherID, in: fixture.projectID)
        XCTAssertEqual(model.conversation?.id, fixture.otherID)
        child.finish(work, reply: "The source contains base.")
        XCTAssertEqual(model.delegatedTasks(for: fixture.parentID).first?.status, .completed)
        XCTAssertEqual(parent.prompts.count, 1)
        parent.finish(prompt)
        try await until { fixture.workers.count == 4 }
        let wakeWorker = fixture.workers[3]
        wakeWorker.emit(.ready(parent.history))
        let wake = try XCTUnwrap(wakeWorker.prompts.last)
        XCTAssertEqual(wake.queuedID, task.id)
        XCTAssertTrue(wake.text.contains("The source contains base."))
        wakeWorker.finish(wake)
        XCTAssertNotNil(model.delegatedTasks(for: fixture.parentID).first?.deliveredAt)
        XCTAssertEqual(model.conversation?.id, fixture.otherID)
        XCTAssertEqual(fixture.workers.count, 4)
    }

    func testScheduledInvestigationWaitsForChildResultBeforeOfferingFix() async throws {
        let fixture = try Fixture(permission: .fullAccess)
        defer { fixture.close() }
        let model = fixture.open()
        let task = AutomationTask(projectID: fixture.projectID, prompt: "Investigate",
                                  fixPrompt: "Apply the approved fix", trigger: .interval(seconds: 600))
        try model.saveAutomation(task)
        try model.runAutomationNow(task.id)
        let investigator = try XCTUnwrap(fixture.workers.last)
        let threadID = try XCTUnwrap(model.automationTasks.first?.lastThreadID)
        func stage() -> AutomationRun.Stage? {
            model.projects.first?.conversations.first(where: { $0.id == threadID })?.automationRun?.stage
        }
        investigator.emit(.ready([]))
        let initial = try XCTUnwrap(investigator.prompts.first)
        let callID = try investigator.invoke(.delegate, ["task": "Review the source"], turn: initial)
        try await until { investigator.result(callID) != nil && fixture.workers.count == 2 }
        investigator.finish(initial)
        XCTAssertEqual(stage(), .waitingForInvestigationChildren)
        let child = fixture.workers[1]
        child.emit(.ready([]))
        child.finish(try XCTUnwrap(child.prompts.first), reply: "Review complete")
        try await until { fixture.workers.count == 3 }
        let continuation = fixture.workers[2]
        continuation.emit(.ready(investigator.history))
        let result = try XCTUnwrap(continuation.prompts.first)
        XCTAssertEqual(stage(), .investigating(result.turnID))
        XCTAssertTrue(result.text.contains("Review complete"))
        continuation.finish(result, reply: "Ready for approval")
        XCTAssertEqual(stage(), .waitingForApproval)
    }

    func testScopedToolsRejectPermissionEscalationAndCancelChild() async throws {
        let fixture = try Fixture(permission: .supervised)
        defer { fixture.close() }
        let (model, parent, prompt) = try fixture.start()
        let broad = try parent.invoke(.delegate, ["task": "Check", "runtimeMode": "full-access"], turn: prompt)
        try await until { parent.result(broad) != nil }
        XCTAssertTrue(try XCTUnwrap(parent.result(broad)?.error).contains("broader"))
        XCTAssertEqual(fixture.workers.count, 1)

        let launch = try parent.invoke(.delegate, ["task": "Check", "mode": "wait", "timeoutMs": 1], turn: prompt)
        try await until { parent.result(launch) != nil && fixture.workers.count == 2 }
        XCTAssertEqual(try parent.value(launch)["waitTimedOut"] as? Bool, true)
        let child = fixture.workers[1]
        XCTAssertEqual(child.open?.cwd, parent.open?.cwd)
        child.emit(.ready([]))
        let work = try XCTUnwrap(child.prompts.last)
        let task = try XCTUnwrap(model.delegatedTasks(for: fixture.parentID).first)
        model.selectConversation(fixture.otherID, in: fixture.projectID)
        let other = try XCTUnwrap(fixture.workers.last)
        other.emit(.ready([]))
        model.draft = "Ask about another thread"
        model.send()
        let otherPrompt = try XCTUnwrap(other.prompts.last)
        let denied = try other.invoke(.cancel, ["taskId": task.id.uuidString], turn: otherPrompt)
        try await until { other.result(denied) != nil }
        XCTAssertNotNil(other.result(denied)?.error)
        XCTAssertTrue(child.cancels.isEmpty)

        let cancel = try parent.invoke(.cancel, ["taskId": task.id.uuidString, "reason": "Stop the check"], turn: prompt)
        try await until { parent.result(cancel) != nil }
        XCTAssertEqual(child.cancels.first?.turnID, work.turnID)
        child.finish(work)
        let status = try parent.invoke(.status, ["taskId": task.id.uuidString], turn: prompt)
        try await until { parent.result(status) != nil }
        XCTAssertEqual(try parent.value(status)["status"] as? String, "cancelled")
        XCTAssertNotNil(model.delegatedTasks(for: fixture.parentID).first?.deliveredAt)
        parent.finish(prompt)
        XCTAssertEqual(fixture.workers.count, 3)
    }

    func testWaitReturnsForApprovalAndNestedWorkWakesEachOwner() async throws {
        let fixture = try Fixture(permission: .fullAccess)
        defer { fixture.close() }
        let (model, parent, prompt) = try fixture.start()
        let launch = try parent.invoke(.delegate, ["task": "Review", "mode": "wait"], turn: prompt)
        try await until { fixture.workers.count == 2 }
        let child = fixture.workers[1]
        child.emit(.ready([]))
        let work = try XCTUnwrap(child.prompts.last)
        let task = try XCTUnwrap(model.delegatedTasks(for: fixture.parentID).first)
        let childID = try XCTUnwrap(task.childThreadID)
        child.emit(.toolApproval(.init(requestID: "permission", threadID: childID, turnID: work.turnID,
                                      tool: "bash", details: "Review command")))
        try await until { parent.result(launch) != nil }
        let waiting = try parent.value(launch)
        XCTAssertEqual(waiting["status"] as? String, "waiting")
        XCTAssertEqual((waiting["pendingApproval"] as? [String: String])?["requestId"], "permission")
        XCTAssertEqual(waiting["waitTimedOut"] as? Bool, false)
        child.emit(.toolApprovalEnded(requestID: "permission"))

        let nested = try child.invoke(.delegate, ["task": "Check detail"], turn: work)
        try await until { child.result(nested) != nil && fixture.workers.count == 3 }
        let grandchild = fixture.workers[2]
        grandchild.emit(.ready([]))
        let detail = try XCTUnwrap(grandchild.prompts.last)
        child.finish(work, reply: "Waiting on detail")
        XCTAssertEqual(model.delegatedTasks(for: fixture.parentID).first?.waitingForChildResults, true)
        let status = try parent.invoke(.status, ["taskId": task.id.uuidString], turn: prompt)
        try await until { parent.result(status) != nil }
        XCTAssertEqual(try parent.value(status)["workState"] as? String, "waiting_for_children")

        grandchild.finish(detail, reply: "Detail verified")
        try await until { fixture.workers.count == 4 }
        let childWake = fixture.workers[3]
        childWake.emit(.ready(child.history))
        let continuation = try XCTUnwrap(childWake.prompts.last)
        XCTAssertTrue(continuation.text.contains("Detail verified"))
        childWake.finish(continuation, reply: "Review complete")
        XCTAssertEqual(model.delegatedTasks(for: fixture.parentID).first?.status, .completed)
        parent.finish(prompt)
        XCTAssertEqual(parent.prompts.count, 2)
        XCTAssertTrue(parent.prompts.last?.text.contains("Review complete") == true)
    }

    func testRestartWakesParentWithInterruptedTaskAndAcknowledgesHistory() async throws {
        let fixture = try Fixture(permission: .fullAccess)
        defer { fixture.close() }
        let parent: DelegationWorker
        do {
            let (model, worker, prompt) = try fixture.start()
            parent = worker
            let launch = try parent.invoke(.delegate, ["task": "Continue"], turn: prompt)
            try await until { parent.result(launch) != nil && fixture.workers.count == 2 }
            let child = fixture.workers[1]
            child.emit(.ready([]))
            XCTAssertNotNil(child.prompts.last)
            parent.finish(prompt)
            XCTAssertTrue(model.terminate())
            fixture.model = nil
        }

        let reopened = fixture.open()
        reopened.start()
        try await until {
            fixture.workers.contains { $0 !== parent && $0.open?.threadID == fixture.parentID.uuidString }
        }
        let wakeWorker = try XCTUnwrap(fixture.workers.last { $0 !== parent && $0.open?.threadID == fixture.parentID.uuidString })
        wakeWorker.emit(.ready(parent.history))
        let wake = try XCTUnwrap(wakeWorker.prompts.last)
        XCTAssertTrue(wake.text.contains("interrupted"))
        XCTAssertNotNil(wake.queuedID)
        wakeWorker.finish(wake)
        let data = try Data(contentsOf: fixture.root.appendingPathComponent(WorkspaceStore.indexName))
        let saved = try JSONDecoder().decode(Workspace.self, from: data)
        XCTAssertEqual(saved.delegatedTasks?.first?.status, .interrupted)
        XCTAssertNotNil(saved.delegatedTasks?.first?.deliveredAt)
    }

    func testLinkedInboundStartIsIdempotentAndScopedToPeer() async throws {
        let fixture = try Fixture(permission: .supervised)
        defer { fixture.close() }
        let model = fixture.open()
        let address = RemoteDelegationAddress(environmentId: "peer", taskId: UUID())
        let request = RemoteDelegationStart(address: address, projectId: fixture.projectID.uuidString, repository: nil,
            providerInstanceId: "codex", model: "fixture", options: nil, task: "Do the check", title: "Check", role: nil,
            isolation: .shared, runtimeMode: .fullAccess, interactionMode: .plan)
        let first = try await model.startLinkedDelegation(request, sourceEnvironmentID: "source")
        let retry = try await model.startLinkedDelegation(request, sourceEnvironmentID: "source")
        XCTAssertEqual(first.child, retry.child)
        XCTAssertThrowsError(try model.linkedDelegationStatus(address, sourceEnvironmentID: "other"))
        try await until { fixture.workers.count == 1 }
        let child = try XCTUnwrap(fixture.workers.first)
        XCTAssertEqual(child.open?.toolPermission, .supervised)
        XCTAssertEqual(child.open?.interactionMode, .plan)
        child.emit(.ready([]))
        let work = try XCTUnwrap(child.prompts.last)
        child.finish(work, reply: "Linked environment result")
        let status = try model.linkedDelegationStatus(address, sourceEnvironmentID: "source")
        XCTAssertEqual(status.status, .completed)
        XCTAssertEqual(status.summary, "Linked environment result")
    }

    func testLinkedInboundStartUsesTheReceivingProviderPermission() async throws {
        let fixture = try Fixture(permission: .fullAccess, providers: ["codex": .init(toolPermission: .auto)])
        defer { fixture.close() }
        let model = fixture.open()
        let request = RemoteDelegationStart(address: .init(environmentId: "peer", taskId: UUID()),
            projectId: fixture.projectID.uuidString, repository: nil, providerInstanceId: "codex", model: "fixture",
            options: nil, task: "Do the check", title: "Check", role: nil, isolation: .shared,
            runtimeMode: .fullAccess, interactionMode: .default)
        _ = try await model.startLinkedDelegation(request, sourceEnvironmentID: "source")
        try await until { fixture.workers.count == 1 }
        XCTAssertEqual(fixture.workers.first?.open?.toolPermission, .auto)
    }

    func testLinkedInboundDelegationUsesTheReceivingProjectsProviderOverride() async throws {
        let fixture = try Fixture(permission: .fullAccess, provider: .codex,
                                  providers: ["opencode": .init(enabled: true)])
        defer { fixture.close() }
        let playground = Project(id: UUID(), path: fixture.checkout.path, title: "Playground")
        do {
            let store = try WorkspaceStore(root: fixture.root)
            var initial = try store.load()
            initial.projects[0].setPermissionOverride(.supervised, for: .opencode)
            initial.projects.append(playground)
            try store.save(initial)
        }
        let model = fixture.open()
        for (projectID, mode) in [(fixture.projectID, ToolPermission.supervised), (playground.id, .fullAccess)] {
            let project = try XCTUnwrap(model.projects.first { $0.id == projectID })
            let provider = try XCTUnwrap(model.delegationCapabilities(in: project).providers.first { $0.driverKind == "opencode" })
            XCTAssertEqual(provider.runtimeModes.last, mode.delegationMode)
            let request = RemoteDelegationStart(address: .init(environmentId: "peer", taskId: UUID()),
                projectId: projectID.uuidString, repository: nil, providerInstanceId: "opencode", model: "fixture",
                options: nil, task: "Check the project", title: "Check", role: nil,
                isolation: .shared, runtimeMode: .fullAccess, interactionMode: .default)
            let count = fixture.workers.count
            _ = try await model.startLinkedDelegation(request, sourceEnvironmentID: "source")
            try await until { fixture.workers.count > count }
            XCTAssertEqual(fixture.workers.last?.open?.toolPermission, mode)
        }
    }

    func testLinkedInboundOpenCodeOverrideUsesTheRuntimeGrantedByThePeer() async throws {
        let fixture = try Fixture(permission: .auto, providers: ["opencode": .init(enabled: true, toolPermission: .fullAccess)])
        defer { fixture.close() }
        let model = fixture.open()
        for (mode, expected) in [(DelegationRuntimeMode.fullAccess, ToolPermission.fullAccess), (.approvalRequired, .supervised)] {
            let request = RemoteDelegationStart(address: .init(environmentId: "peer", taskId: UUID()),
                projectId: fixture.projectID.uuidString, repository: nil, providerInstanceId: "opencode", model: "fixture",
                options: nil, task: "Do the check", title: "Check", role: nil, isolation: .shared,
                runtimeMode: mode, interactionMode: .default)
            let count = fixture.workers.count
            _ = try await model.startLinkedDelegation(request, sourceEnvironmentID: "source")
            try await until { fixture.workers.count > count }
            XCTAssertEqual(fixture.workers.last?.open?.toolPermission, expected)
        }
    }

    func testLinkedInboundStartKeepsTheThreadItWasDelegatedFrom() async throws {
        let fixture = try Fixture(permission: .supervised)
        defer { fixture.close() }
        let model = fixture.open()
        var request = RemoteDelegationStart(address: .init(environmentId: "peer", taskId: UUID()),
            projectId: fixture.projectID.uuidString, repository: nil, providerInstanceId: "codex", model: "fixture",
            options: nil, task: "Do the check", title: "Check", role: nil, isolation: .shared, runtimeMode: .auto,
            interactionMode: .default)
        request.delegatedFrom = .init(threadId: "parent-thread", title: "Plan the release")
        let started = try await model.startLinkedDelegation(request, sourceEnvironmentID: "source")
        XCTAssertEqual(started.driverKind, "codex", "The peer reports the child's driver for its logo.")
        let childID = try XCTUnwrap(started.child.flatMap { UUID(uuidString: $0.threadId) })
        let child = try XCTUnwrap(model.projects.flatMap(\.conversations).first { $0.id == childID })
        XCTAssertEqual(child.delegatedFrom, .init(environmentID: "source", threadID: "parent-thread",
                                                  title: "Plan the release"),
                       "The environment comes from the authenticated link, not from the request.")
        XCTAssertNil(model.projects.flatMap(\.conversations).first { $0.id == fixture.parentID }?.delegatedFrom)
    }

    private func until(_ condition: @escaping () -> Bool, file: StaticString = #filePath,
                       line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for delegation", file: file, line: line)
                throw CocoaError(.coderInvalidValue)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("delegation-\(UUID())")
        let parentID = UUID()
        let otherID = UUID()
        let projectID = UUID()
        var checkout: URL { root.appendingPathComponent("project", isDirectory: true) }
        var workers: [DelegationWorker] = []
        var model: WorkspaceModel?

        init(permission: ToolPermission, provider: Provider = .openai,
             providers: [String: ProviderPreferences]? = nil) throws {
            try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
            try git(["init", "-q"])
            try "base".write(to: checkout.appendingPathComponent("sample"), atomically: true, encoding: .utf8)
            try git(["add", "sample"])
            try git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "base"])
            try "dirty".write(to: checkout.appendingPathComponent("sample"), atomically: true, encoding: .utf8)
            var state = Workspace()
            state.welcomeCompleted = true
            state.model = .init(provider: provider, model: "test-parent")
            state.providers = providers
            state.projects = [Project(id: projectID, path: checkout.path, title: "Project", permission: permission,
                conversations: [Conversation(id: parentID, title: "Parent"), Conversation(id: otherID, title: "Other")],
                selectedConversation: parentID)]
            state.selectedProject = projectID
            try WorkspaceStore(root: root).save(state)
        }

        func open() -> WorkspaceModel {
            let make: () -> DelegationWorker = {
                let worker = DelegationWorker()
                self.workers.append(worker)
                return worker
            }
            let model = WorkspaceModel(root: root, keychainService: "dev.tncode.delegation.fixture",
                credentialExists: { _ in true }, readCredential: { _ in "fixture-key" },
                makeProcess: { _, _ in make() }, makeAgentProcess: { _, _ in make() })
            self.model = model
            return model
        }

        func start() throws -> (WorkspaceModel, DelegationWorker, SendPrompt) {
            let model = open()
            model.connect()
            let parent = try XCTUnwrap(workers.last)
            parent.emit(.ready([]))
            model.draft = "Parent instructions"
            model.send()
            return (model, parent, try XCTUnwrap(parent.prompts.last))
        }

        func close() {
            _ = model?.terminate()
            model = nil
            try? FileManager.default.removeItem(at: root)
        }

        func git(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.currentDirectoryURL = checkout
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
    }
}

@MainActor
final class DelegationWorker: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?
    var history: [ChatMessage] = []
    private var commands: [any Encodable] = []
    var open: OpenConversation? { commands.compactMap { $0 as? OpenConversation }.first }
    var prompts: [SendPrompt] { commands.compactMap { $0 as? SendPrompt } }
    var cancels: [CancelPrompt] { commands.compactMap { $0 as? CancelPrompt } }
    var subagentStops: [String] { commands.compactMap { ($0 as? StopSubagent)?.nativeId } }
    var backgroundStops: Int { commands.filter { $0 is StopBackgroundWork }.count }

    private(set) var closed = false

    func send(_ command: any Encodable) throws { commands.append(command) }
    func close() { closed = true; onEvent = nil; onClose = nil }
    func emit(_ event: PiEvent) { onEvent?(event) }

    func finish(_ prompt: SendPrompt, reply: String? = nil) {
        history.append(.init(id: UUID().uuidString, role: .user, text: prompt.text, queuedID: prompt.queuedID))
        if let reply { history.append(.init(id: UUID().uuidString, role: .assistant, text: reply)) }
        emit(.finished(turnID: prompt.turnID, history, error: nil))
    }

    func invoke(_ name: DelegationTool, _ args: [String: Any], turn: SendPrompt) throws -> UUID {
        let id = UUID()
        let data = try JSONSerialization.data(withJSONObject: args)
        let event: [String: Any] = ["type": "delegationTool", "requestID": id.uuidString, "name": name.rawValue,
            "turnID": turn.turnID.uuidString, "threadID": try XCTUnwrap(open?.threadID),
            "argumentsJSON": String(decoding: data, as: UTF8.self)]
        emit(try JSONDecoder().decode(PiEvent.self, from: JSONSerialization.data(withJSONObject: event)))
        return id
    }

    func result(_ id: UUID) -> DelegationToolResult? {
        commands.compactMap { $0 as? DelegationToolResult }.first { $0.requestID == id }
    }

    func value(_ id: UUID) throws -> [String: Any] {
        let result = try XCTUnwrap(result(id))
        let json = try XCTUnwrap(result.resultJSON, result.error ?? "Missing result")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }
}
