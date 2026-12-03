import Foundation
import Testing
@testable import ArcAgentCore
@testable import ArcWebUI
import WebUICore

// ===========================================================================
// MARK: - D2: approval state machine in the web UI
//
// The core's state machine is pinned in `ApprovalStateMachineTests`. This file
// pins the *surface* half of the same slice:
//
//  * the turn's agent runs on the app's long-lived `ApprovalManager`, so
//    "Allow session" and "Always allow" survive the per-turn agent rebuild
//    (F14a) and a hardline command is denied by the manager itself, not by
//    whichever presenter happened to be wired (F14b);
//  * smart approval is zero-prompt in the UI: the app's classifier is wired
//    without an explicit aux override (F15b), its verdict is parsed rather
//    than substring-scanned (F15d), and a missing/offline classifier denies
//    instead of prompting (F15c);
//  * smart pick-a-path resolves a clarify request at entry, posting no card
//    (F16);
//  * pending approval/clarify state is keyed by session, so two chats waiting
//    at once cannot overwrite each other (F17), and the waiting session's row
//    plus the Chat rail icon say so.
// ===========================================================================

private actor PushedBatches {
    private(set) var batches: [[FragmentUpdate]] = []
    var html: String { batches.flatMap { $0 }.map(\.html).joined(separator: "\n") }
    var ids: [String] { batches.flatMap { $0 }.map(\.id) }
    nonisolated var push: @Sendable ([FragmentUpdate]) async -> Void {
        { [weak self] updates in await self?.record(updates) }
    }
    func record(_ updates: [FragmentUpdate]) { batches.append(updates) }
    func reset() { batches.removeAll() }
}

/// the answer each card yielded, so a test never has to await a task that a
/// defect could leave suspended.
private actor AnswerBox {
    private var values: [String: Bool] = [:]
    func set(_ key: String, _ value: Bool) { values[key] = value }
    subscript(_ key: String) -> Bool? { values[key] }
}

private actor ToolRuns {
    private(set) var commands: [String] = []
    var count: Int { commands.count }
    func record(_ command: String) { commands.append(command) }
}

private struct RecordingTool: AgentTool {
    let name: String
    let toolset: Toolset
    let handler: ToolHandler
    var description: String { "A recording stub tool." }
    var schema: JSONSchema { .object(properties: [:]) }
    init(name: String, toolset: String, handler: @escaping ToolHandler) {
        self.name = name
        self.toolset = Toolset(claimed: toolset)
        self.handler = handler
    }
}

/// a scripted streaming provider: round one (no tool result yet) emits the tool
/// call, every later round emits the final text.
private struct OneCallClient: LLMClient {
    struct Round: Sendable {
        var chunks: [String] = []
        var toolCalls: [ToolCallDelta] = []
    }
    let first: Round
    let final: Round

    func complete(messages: [Message], tools: [[String: Any]]?) async throws -> LLMResponse {
        throw LLMError.apiError(statusCode: 500, message: "scripted client is streaming-only")
    }
    func complete(messages: [Message], tools: [[String: Any]]?, reasoningEffort: String?) async throws -> LLMResponse {
        try await complete(messages: messages, tools: tools)
    }
    func stream(messages: [Message], tools: [[String: Any]]?) -> AsyncThrowingStream<LLMDelta, Error> {
        stream(messages: messages, tools: tools, reasoningEffort: nil)
    }
    func stream(
        messages: [Message], tools: [[String: Any]]?, reasoningEffort: String?
    ) -> AsyncThrowingStream<LLMDelta, Error> {
        let round = messages.contains { $0.role == .tool } ? final : first
        return AsyncThrowingStream { continuation in
            for chunk in round.chunks { continuation.yield(LLMDelta(content: chunk)) }
            if !round.toolCalls.isEmpty {
                continuation.yield(LLMDelta(content: nil, toolCalls: round.toolCalls))
            }
            continuation.yield(LLMDelta(
                content: nil, finishReason: round.toolCalls.isEmpty ? "stop" : "tool_calls"))
            continuation.finish()
        }
    }
}

extension ArcWebUITestRoot {

    /// the D2 surface: manager plumbing, zero-prompt smart approval, immediate
    /// smart pick-a-path, and the per-session waiting indicator.
    @Suite("Pending approval indicator", .serialized)
    struct PendingApprovalIndicatorTests {

        private static let preset = ModelConfigPreset(
            name: "d2-stub",
            model: "stub-model-1",
            provider: "custom",
            baseURL: "http://127.0.0.1:9/v1",
            apiKey: "",
            contextLength: 8_000,
            maxOutputTokens: 512
        )

        private struct Harness {
            let app: AppState
            let runs: ToolRuns
            let pushed: PushedBatches
            let sessionID: String
        }

        private func makeHarness(
            sessionID: String,
            sessionIDs: [String]? = nil,
            approvalMode: ApprovalMode = .manual,
            manager: ApprovalManager? = nil,
            liveTurn: Bool = true,
            seedPendingApproval: (session: String, command: String)? = nil
        ) -> Harness {
            let workspace = FileManager.default.temporaryDirectory
                .appendingPathComponent("arc-d2-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

            let runs = ToolRuns()
            let terminal = RecordingTool(name: "terminal", toolset: "core") { args in
                let command = args["command"] as? String ?? ""
                await runs.record(command)
                return "ran: \(command)"
            }
            var f = AppState.RenderFixture()
            f.settings.workspaces = [WorkspaceEntry(name: "main", path: workspace.path)]
            f.settings.activeWorkspace = "main"
            f.arcConfig.tools.disabledToolsets = []
            f.arcConfig.security.approvalMode = approvalMode.rawValue
            f.registryTools = [terminal, ClarifyTool.entry]
            if let manager { f.approvalManager = manager }
            let ids = sessionIDs ?? [sessionID]
            f.sessions = ids.enumerated().map { index, id in
                Session(id: id,
                        createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
                        updatedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
                        title: "Chat \(id)", messages: [])
            }
            if liveTurn {
                f.activeTurns = Dictionary(uniqueKeysWithValues: ids.map {
                    ($0, LiveTurn(sessionID: $0, userText: "go", attachments: []))
                })
            }
            if let seed = seedPendingApproval {
                let stream = AsyncStream<ApprovalChoice>.makeStream()
                f.pendingApprovals[seed.session] = PendingApproval(
                    command: seed.command, description: "seeded", sessionID: seed.session,
                    continuation: stream.continuation)
            }
            f.activeSessionID = sessionID
            return Harness(
                app: AppState(renderFixture: f),
                runs: runs,
                pushed: PushedBatches(),
                sessionID: sessionID
            )
        }

        private func terminalCall(_ command: String) -> ToolCall {
            let data = (try? JSONSerialization.data(withJSONObject: ["command": command])) ?? Data("{}".utf8)
            return ToolCall(
                id: "call-terminal",
                type: "function",
                function: .init(name: "terminal",
                                arguments: String(data: data, encoding: .utf8) ?? "{}")
            )
        }

        private func scriptedTurn(_ command: String) -> OneCallClient {
            let encoded = String(
                data: (try? JSONSerialization.data(withJSONObject: ["command": command])) ?? Data("{}".utf8),
                encoding: .utf8
            ) ?? "{}"
            return OneCallClient(
                first: .init(toolCalls: [
                    ToolCallDelta(index: 0, id: "call-terminal", name: "terminal", arguments: encoded)
                ]),
                final: .init(chunks: ["done"])
            )
        }

        private func toolResults(_ events: [AgentTurnEvent]) -> [String] {
            events.compactMap { event in
                if case .toolCallFinished(_, _, let result) = event { return result }
                return nil
            }
        }

        /// run one scripted turn to completion on a minted turn agent.
        private func runTurn(
            _ h: Harness,
            command: String,
            sessionID: String? = nil,
            interact: @Sendable () async -> Void = {}
        ) async throws -> [AgentTurnEvent] {
            let sid = sessionID ?? h.sessionID
            let minted = await h.app.makeTurnAgent(
                preset: Self.preset,
                thinking: "off",
                headless: false,
                sessionID: sid,
                pusher: h.pushed.push
            )
            let agent = minted.agent
            do {
                try await agent.prime()
                await agent.setClient(scriptedTurn(command))
                let turn = Task { () throws -> [AgentTurnEvent] in
                    var events: [AgentTurnEvent] = []
                    for try await event in agent.streamTurn(message: "go") { events.append(event) }
                    return events
                }
                await interact()
                let events = try await turn.value
                await agent.shutdownHTTPClient()
                return events
            } catch {
                await agent.shutdownHTTPClient()
                throw error
            }
        }

        /// wait for a predicate, or time out. (A `poll` over a Bool is a trap:
        /// `if let` always succeeds, so it never waits.)
        private func waitUntil(
            timeout: TimeInterval = 5,
            _ predicate: @Sendable () async -> Bool
        ) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if await predicate() { return true }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return false
        }

        /// poll a value produced by another task, or time out. Turns raise their
        /// cards from their own task, so there is no callback to await.
        private func poll<T: Sendable>(
            timeout: TimeInterval = 5,
            _ read: @Sendable () async -> T?
        ) async -> T? {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let value = await read() { return value }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return nil
        }

        private func pendingApprovalSession(_ app: AppState) async -> String? {
            await app.pendingApprovals.values.first?.sessionID
        }

        /// how many chats are waiting on an approval card. One line, so the
        /// dict rename touches the helper and not every assertion.
        private func pendingApprovalCount(_ app: AppState) async -> Int {
            await app.pendingApprovals.count
        }

        private func hasPendingApproval(_ app: AppState, session: String) async -> Bool {
            await app.pendingApprovals[session] != nil
        }

        private func pendingClarifyCount(_ app: AppState) async -> Int {
            await app.pendingClarifies.count
        }

        /// answer a waiting card so a defect cannot hang the suite: the
        /// assertion that follows is what records the failure.
        private func answerCardIfWaiting(
            _ h: Harness, _ choice: ApprovalChoice = .deny
        ) async {
            if await poll(timeout: 3, { await self.pendingApprovalSession(h.app) }) != nil {
                await h.app.resolveApproval(choice)
            }
        }

        // MARK: - F14a: the turn agent runs on the live manager

        @Test("a minted turn agent is configured with the app's approval manager")
        func mintedAgentSharesTheLiveManager() async {
            let manager = ApprovalManager(mode: .manual)
            let h = makeHarness(sessionID: "d2-shared", manager: manager)
            let minted = await h.app.makeTurnAgent(
                preset: Self.preset, thinking: "off", headless: false,
                sessionID: h.sessionID, pusher: h.pushed.push)
            let configured = minted.config.approvalManager
            #expect(configured != nil,
                    "makeTurnAgent must pass approvalManager: — a fresh manager per turn loses Allow session (F14a)")
            if let configured {
                let agentManager = await minted.agent.approvalManager
                #expect(ObjectIdentifier(configured) == ObjectIdentifier(agentManager),
                        "the agent must run the manager the config named")
                #expect(ObjectIdentifier(configured) == ObjectIdentifier(manager),
                        "the manager must be the app's long-lived one, not a copy")
            }
        }

        @Test("a headless turn never installs its policy on the shared manager")
        func headlessTurnKeepsItsOwnManager() async {
            let manager = ApprovalManager(mode: .manual)
            let h = makeHarness(sessionID: "d2-cron", manager: manager)
            let minted = await h.app.makeTurnAgent(
                preset: Self.preset, thinking: "off", headless: true,
                sessionID: h.sessionID, pusher: h.pushed.push)
            #expect(minted.config.approvalManager == nil,
                    "a job's policy presenter must not clobber the interactive card")
        }

        @Test("the shared manager's presenter answers for the request's own session")
        func presenterRoutesByRequestSession() async {
            let manager = ApprovalManager(mode: .manual)
            let h = makeHarness(sessionID: "d2-a", sessionIDs: ["d2-a", "d2-b"], manager: manager)
            // chat B's turn is the one that wired last; the request belongs to A.
            let presenters = await h.app.turnPresenters(
                sessionID: "d2-b", headless: false, pusher: h.pushed.push)
            let answer = Task {
                await presenters.approval(ApprovalRequest(
                    command: "rm -rf /tmp/d2-a", description: "A", sessionKey: "d2-a"))
            }
            let card = await waitUntil { await self.hasPendingApproval(h.app, session: "d2-a") }
            #expect(card, "the card belongs to the request's session, not the wiring turn's")
            #expect(!(await hasPendingApproval(h.app, session: "d2-b")),
                    "chat B must not receive chat A's card")
            await h.app.resolveApproval(.deny, sessionID: "d2-a")
            let decision = await answer.value
            if case .deny = decision {
                // expected: the click travelled to the waiting turn
            } else {
                Issue.record("a denial must reach the presenter, got \(decision)")
            }
        }

        // MARK: - F14b: Allow session is a decision, not a Bool

        @Test("clicking Allow session pre-approves the session for the next request")
        func allowSessionClickCarriesTheDecision() async {
            let manager = ApprovalManager(mode: .manual)
            let h = makeHarness(sessionID: "d2-allow-session", manager: manager)
            let presenters = await h.app.turnPresenters(
                sessionID: h.sessionID, headless: false, pusher: h.pushed.push)

            let first = Task {
                await presenters.approval(ApprovalRequest(
                    command: "rm -rf /tmp/d2-session", description: "Run it", sessionKey: h.sessionID))
            }
            _ = await poll { await self.pendingApprovalSession(h.app) }
            await h.app.resolveApproval(.session)
            _ = await withDeadline(seconds: 5) { await first.value; return () }

            // the same manager, a different dangerous command: no second card.
            await h.pushed.reset()
            let second = await manager.requestApproval(
                command: "sudo chown 777 /tmp/d2-session", description: "Run it",
                sessionKey: h.sessionID)
            #expect(second == .approved,
                    "Allow session must reach the manager as .allowSession, not collapse to .approve (F14b)")
            #expect(await self.pendingApprovalSession(h.app) == nil, "no second card")
        }

        @Test("Allow session survives the per-turn agent rebuild")
        func allowSessionSurvivesTheTurnRebuild() async throws {
            let manager = ApprovalManager(mode: .manual)
            let h = makeHarness(sessionID: "d2-cross-turn", manager: manager)

            let events = try await runTurn(h, command: "rm -rf /tmp/d2-turn-one") {
                await answerCardIfWaiting(h, .session)
            }
            #expect(toolResults(events).first == "ran: rm -rf /tmp/d2-turn-one")
            #expect(await h.runs.count == 1)

            // turn two: a NEW agent, a different dangerous command, no card.
            await h.pushed.reset()
            let second = try await runTurn(h, command: "sudo chown 777 /tmp/d2-turn-two") {
                // a card must never appear; if one does, deny it so the turn
                // finishes and the assertion records the defect.
                await answerCardIfWaiting(h, .deny)
            }
            #expect(toolResults(second).first == "ran: sudo chown 777 /tmp/d2-turn-two")
            #expect(await h.runs.count == 2, "the second turn's command must run without a click")
            #expect(await self.pendingApprovalSession(h.app) == nil)
            #expect(!(await h.pushed.html).contains("approval-card"), "no card in turn two")
        }

        @Test("Always allow persists the bare command and covers the next turn")
        func alwaysAllowSurvivesTheTurnRebuild() async throws {
            let manager = ApprovalManager(mode: .manual)
            let h = makeHarness(sessionID: "d2-always", manager: manager)

            let first = try await runTurn(h, command: "rm -rf /tmp/d2-always") {
                await answerCardIfWaiting(h, .always)
            }
            #expect(toolResults(first).first == "ran: rm -rf /tmp/d2-always")

            // turn two, same command: the allowlist stores the bare command, so
            // the gate must judge the command (not the arguments JSON) to match.
            await h.pushed.reset()
            let second = try await runTurn(h, command: "rm -rf /tmp/d2-always") {
                await answerCardIfWaiting(h, .deny)
            }
            #expect(toolResults(second).first == "ran: rm -rf /tmp/d2-always")
            #expect(await h.runs.count == 2)
            #expect(!(await h.pushed.html).contains("approval-card"),
                    "an always-allowed command must not prompt again")
        }

        @Test("a hardline command is denied even in a pre-approved session")
        func hardlineDeniesBelowPreApproval() async throws {
            let manager = ApprovalManager(mode: .manual)
            await manager.preApproveSession("d2-hardline")
            let h = makeHarness(sessionID: "d2-hardline", manager: manager)

            let events = try await runTurn(h, command: "rm -rf /") {
                await answerCardIfWaiting(h, .deny)
            }
            let result = toolResults(events).first ?? ""
            #expect(result.contains("hardline"), "hardline must deny by name: \(result)")
            #expect(await h.runs.count == 0, "a hardline command must never execute")
            #expect(await self.pendingApprovalSession(h.app) == nil, "hardline never posts a card")
        }

        // MARK: - F15: smart approval is zero-prompt

        private func smartHarness(
            sessionID: String,
            verdict: DangerLevel?
        ) async -> Harness {
            let manager = ApprovalManager(mode: .smart)
            await manager.setClassifier { _ in verdict }
            return makeHarness(sessionID: sessionID, approvalMode: .smart, manager: manager)
        }

        @Test("smart mode approves a safe verdict with no card")
        func smartSafeRunsWithoutACard() async {
            let h = await smartHarness(sessionID: "d2-smart-safe", verdict: .safe)
            let result = await h.app.runTool(
                terminalCall("rm -rf /tmp/d2-smart-safe"), sessionID: h.sessionID,
                pusher: h.pushed.push, headless: false)
            #expect(result == "ran: rm -rf /tmp/d2-smart-safe")
            #expect(await pendingApprovalCount(h.app) == 0)
        }

        @Test("smart mode denies a dangerous verdict with no card")
        func smartDangerousDeniesWithoutACard() async {
            let h = await smartHarness(sessionID: "d2-smart-danger", verdict: .dangerous)
            let call = terminalCall("rm -rf /tmp/d2-smart-danger")
            let outcome = Task {
                await h.app.runTool(call, sessionID: h.sessionID,
                                    pusher: h.pushed.push, headless: false)
            }
            // a card would be the defect: answer it (so the test cannot hang) and fail.
            let appeared = await poll(timeout: 2) { await self.pendingApprovalSession(h.app) }
            if appeared != nil { await h.app.resolveApproval(.once) }
            let result = await outcome.value
            #expect(appeared == nil, "smart mode must never post an approval card (F15a)")
            #expect(result.contains("blocked"), "the dangerous command must be denied: \(result)")
            #expect(await h.runs.count == 0)
        }

        @Test("smart mode fails closed with no classifier, and posts no card")
        func smartOfflineDeniesWithoutACard() async {
            let manager = ApprovalManager(mode: .smart)   // no classifier wired: aux offline
            let h = makeHarness(sessionID: "d2-smart-offline", approvalMode: .smart, manager: manager)
            let call = terminalCall("rm -rf /tmp/d2-smart-offline")
            let outcome = Task {
                await h.app.runTool(call, sessionID: h.sessionID,
                                    pusher: h.pushed.push, headless: false)
            }
            let appeared = await poll(timeout: 2) { await self.pendingApprovalSession(h.app) }
            if appeared != nil { await h.app.resolveApproval(.once) }
            let result = await outcome.value
            #expect(appeared == nil, "an offline classifier must not fall back to a prompt (F15c)")
            #expect(result.contains("blocked"), "offline smart mode fails closed: \(result)")
            #expect(await h.runs.count == 0)
        }

        @Test("the app's classifier parses the verdict's first word, not a substring")
        func appClassifierParsesTheVerdict() {
            // "not dangerous at all" used to read as dangerous because the scan
            // looked for the substring; the first-word contract says safe.
            #expect(parseApprovalVerdict("safe") == .safe)
            #expect(parseApprovalVerdict("SAFE.") == .safe)
            #expect(parseApprovalVerdict("not dangerous at all") == nil,
                    "prose has no first-word verdict, so it must fail closed, not deny as 'dangerous'")
            #expect(parseApprovalVerdict("dangerous: rm -rf /") == .dangerous)
        }

        // MARK: - F16: smart pick-a-path is immediate

        @Test("smart pick-a-path resolves at entry and posts no card")
        func smartPickAPathPostsNoCard() async {
            let h = makeHarness(sessionID: "d2-pick-a-path")
            await h.app.setSmartPickAPath(true)

            let answer = await withDeadline(seconds: 5) {
                await h.app.requestUserClarification(
                    question: "Which environment?",
                    choices: ["staging", "production"],
                    sessionID: h.sessionID,
                    pusher: h.pushed.push
                )
            }
            #expect(answer != nil,
                    "smart pick-a-path must answer at entry, not wait 120 s for a card (F16)")
            #expect(await pendingClarifyCount(h.app) == 0, "no pending clarify was ever stored")
            #expect(!(await h.pushed.html).contains("clarify-card"), "no card was pushed")
        }

        @Test("smart pick-a-path fails closed with a diagnostic when the aux is unreachable")
        func smartPickAPathFailsClosed() async {
            let h = makeHarness(sessionID: "d2-pick-a-path-offline")
            await h.app.setSmartPickAPath(true)

            let answer = await withDeadline(seconds: 5) {
                await h.app.requestUserClarification(
                    question: "Which environment?",
                    choices: ["staging", "production"],
                    sessionID: h.sessionID,
                    pusher: h.pushed.push
                ) ?? ""
            }
            #expect((answer ?? "").contains("smart pick-a-path"),
                    "an unreachable aux must say so instead of waiting 120 s: \(answer ?? "nil")")
            #expect(await pendingClarifyCount(h.app) == 0)
            #expect(!(await h.pushed.html).contains("clarify-card"))
        }

        // MARK: - F17: per-session state and the left-tab indicator

        @Test("two chats waiting at once keep their own pending approval")
        func concurrentApprovalsStayIsolated() async {
            let h = makeHarness(sessionID: "d2-a", sessionIDs: ["d2-a", "d2-b"])
            let answers = AnswerBox()
            let first = Task {
                let granted = await h.app.requestUserApproval(
                    command: "rm -rf /tmp/d2-a", description: "A", sessionID: "d2-a",
                    pusher: h.pushed.push)
                await answers.set("a", granted)
            }
            _ = await waitUntil { await self.hasPendingApproval(h.app, session: "d2-a") }
            let second = Task {
                let granted = await h.app.requestUserApproval(
                    command: "rm -rf /tmp/d2-b", description: "B", sessionID: "d2-b",
                    pusher: h.pushed.push)
                await answers.set("b", granted)
            }
            defer { first.cancel(); second.cancel() }
            _ = await waitUntil { await self.hasPendingApproval(h.app, session: "d2-b") }

            let keys = await h.app.pendingApprovals.keys.sorted()
            #expect(await pendingApprovalCount(h.app) == 2,
                    "the second chat overwrote the first chat's pending approval (F17); keys=\(keys)")

            // answer B; A must still be waiting, and answer A afterwards.
            await h.app.resolveApproval(.once, sessionID: "d2-b")
            #expect(await poll(timeout: 3, { await answers["b"] }) == true)
            #expect(await hasPendingApproval(h.app, session: "d2-a"),
                    "A's request must survive B's answer")
            await h.app.resolveApproval(.deny, sessionID: "d2-a")
            #expect(await poll(timeout: 3, { await answers["a"] }) == false)
        }

        @Test("the waiting session's row carries the highlight and the badge")
        func waitingRowCarriesTheIndicator() async {
            let h = makeHarness(
                sessionID: "d2-a", sessionIDs: ["d2-a", "d2-b"],
                seedPendingApproval: (session: "d2-a", command: "rm -rf /tmp/d2-a"))
            let html = await h.app.chatPanel().markup.html
            #expect(html.contains("needs-approval"),
                    "the waiting row must be highlighted (F17)")
            #expect(html.contains("sess-badge"), "the waiting row must carry a warning badge (F17)")

            // the other chat's row carries neither.
            let otherRow = await h.app.sessionRow(
                await h.app.sessions.first { $0.id == "d2-b" }!).markup.html
            #expect(!otherRow.contains("needs-approval"), "only the waiting row is highlighted")
            #expect(!otherRow.contains("sess-badge"), "only the waiting row carries the badge")
        }

        @Test("the Chat rail icon carries a dot while an approval is pending")
        func railCarriesTheDot() async {
            let idle = makeHarness(sessionID: "d2-a")
            #expect(!(await idle.app.iconbarHTML().markup.html.contains("rail-dot")),
                    "no dot when nothing is waiting")
            let h = makeHarness(
                sessionID: "d2-a",
                seedPendingApproval: (session: "d2-a", command: "rm -rf /tmp/d2-a"))
            #expect(await h.app.iconbarHTML().markup.html.contains("rail-dot"),
                    "the Chat rail icon must show a waiting-approval dot (F17)")
        }

        @Test("entering and clearing a pending approval refreshes the session list")
        func approvalRefreshesTheSessionList() async {
            let h = makeHarness(sessionID: "d2-a")
            let task = Task {
                await h.app.requestUserApproval(
                    command: "rm -rf /tmp/d2-a", description: "A", sessionID: "d2-a",
                    pusher: h.pushed.push)
            }
            _ = await poll { await self.pendingApprovalSession(h.app) }
            let entered = await h.pushed.ids
            #expect(entered.contains("sess-list-body"),
                    "entering an approval must refresh #sess-list-body (F17): \(entered)")
            await h.app.resolveApproval(.deny)
            _ = await task.value
            let cleared = await h.pushed.ids
            #expect(cleared.filter { $0 == "sess-list-body" }.count >= 2,
                    "clearing it must refresh the list too: \(cleared)")
        }
    }
}

/// run `operation`, returning nil if it does not finish inside `seconds`.
/// A card path that waits on a human would otherwise hang the suite.
private func withDeadline<T: Sendable>(
    seconds: Double,
    _ operation: @escaping @Sendable () async -> T
) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await operation() }
        group.addTask {
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}
