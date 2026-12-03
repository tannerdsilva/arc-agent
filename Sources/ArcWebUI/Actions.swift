import ArcAgentCore
import ArcSidebarTabs
import ArcTheme
import Foundation
import Logging
import Synchronization
import WebUI
import WebUIDesignSystem

// MARK: - AppState extensions (turn engine)

extension AppState {

    /// Execute one tool call and return its result string. Terminal commands
    /// are gated by ApprovalManager (reference smart approval): dangerous ones
    /// pause on a permission card until the user approves or denies.
    ///
    /// This is the **ambient** path only: `execute_code` children dispatch back
    /// into this session through `ambientToolHost`, which is bound as the turn
    /// agent's code host. Every agent-dispatched tool call goes through
    /// `ArcAgent` instead, which binds `WorkspacePath.$root` itself.
    ///
    /// The `withValue` wrappers below therefore **stay**: the ambient host is
    /// invoked from `ToolRPCServer`'s NIO channel handler
    /// (`makeFutureWithTask` on the event loop), so the dispatch task's
    /// `WorkspacePath.$root` TaskLocal does not reach it. Removing them would
    /// resolve the child's relative paths against the process cwd.
    func runTool(_ call: ToolCall, sessionID: String, pusher: @escaping @Sendable ([FragmentUpdate]) async -> Void, headless: Bool = false) async -> String {
        // Ambient dispatcher for execute_code: child Python processes dispatch
        // tools back into THIS webui session (same registry, guardrails, and
        // approval flows), bound to the session this tool call belongs to.
        // The process-wide box stays the single-agent fallback rung; a minted
        // turn agent gets its own host through `setCodeHost` (A6).
        await ExecuteCodeTool.dispatcher.setHost(
            ambientToolHost(sessionID: sessionID, headless: true, pusher: { _ in }))
        guard let tool = registry.lookup(name: call.function.name) else {
            return "Error: tool '\(call.function.name)' is not registered."
        }
        var args: [String: Any] = [:]
        if let data = call.function.arguments.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            args = obj
        }
        // Tool guardrails (reference tool_guardrails parity): per-turn budgets,
        // repeated-call detection, and synthetic results. `argsBox` carries the
        // non-Sendable args across the tool-handler boundary (the swift-6 idiom
        // ArcAgentCore already uses).
        let argsBox = NonSendableBox(args)
        switch await guardrails.decide(toolName: call.function.name, args: argsBox) {
        case .synthetic(let message):
            return message
        case .allow:
            break
        }
        // arc-parity approval gate for the terminal tool.
        if tool.name == "terminal",
           let command = args["command"] as? String,
           !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let manager = approvalManager,
           await manager.needsApproval(command: command, sessionKey: sessionID, yolo: isYolo(sessionID)) {
            if headless {
                // Scheduled jobs run autonomously: nobody can answer a card, so
                // the pure policy decides. A critical command is refused on the
                // detector's verdict alone — the manager is not consulted, so no
                // presenter can ever approve one. Everything else proceeds and
                // the run is logged to the job session.
                let level = await detectDangerLevel(command)
                if case .block(let message) = HeadlessApprovalPolicy.verdict(dangerLevel: level) {
                    LogCollector.shared.append(level: .warning, text: "[cron] blocked critical command: \(trunc(command, 120))")
                    return message
                }
                let approval = await manager.requestApproval(
                    command: command,
                    description: "Scheduled: `\(trunc(command, 100))`",
                    sessionKey: sessionID
                )
                if case .block(let message) = HeadlessApprovalPolicy.verdict(
                    dangerLevel: level, approval: approval
                ) {
                    LogCollector.shared.append(level: .warning, text: "[cron] blocked critical command: \(trunc(command, 120))")
                    return message
                }
                return (try? await WorkspacePath.$root.withValue(workspacePath(for: sessionID)) {
                    try await tool.handler(argsBox.value)
                }) ?? "Error: tool execution failed"
            }
            switch await manager.requestApproval(
                command: command,
                description: "Run `\(trunc(command, 100))`",
                sessionKey: sessionID
            ) {
            case .denied:
                if let reason = await manager.denialReason(sessionKey: sessionID) {
                    // Smart mode's fail-closed denial names its cause.
                    return "Error: command blocked by approval policy — \(reason)."
                }
                return "Error: command blocked by approval policy (classified dangerous)."
            case .requiresReview:
                let granted = await requestUserApproval(
                    command: command,
                    description: "Run `\(trunc(command, 100))`",
                    sessionID: sessionID,
                    pusher: pusher
                )
                if !granted {
                    return "Error: command rejected by user approval."
                }
            case .approved:
                break
            }
        }
        // arc-parity clarify tool: the webui intercepts the tool call and
        // renders the "Clarification needed" card above the composer. The
        // answer (or the 120 s best-judgement fallback) becomes the tool result.
        if tool.name == "clarify" {
            return await requestUserClarification(call: call, sessionID: sessionID, pusher: pusher)
        }
        do {
            let result = try await WorkspacePath.$root.withValue(workspacePath(for: sessionID)) {
                try await tool.handler(argsBox.value)
            }
            recordSkillToolUse(toolName: call.function.name, args: args)
            return result
        } catch {
            return "Error: \(error)"
        }
    }

    /// Pause the running turn on a permission card until the user clicks
    /// Approve / Deny (or stops the turn). Returns true when the command may
    /// run — i.e. anything but a denial.
    ///
    /// The card is stored **per session** and the batch carries the session
    /// list's node: with two chats waiting, each keeps its own card, and the
    /// left tab's highlight/badge repaints in the same push that raises the
    /// card (F17).
    func requestUserApproval(command: String, description: String, sessionID: String, pusher: @escaping @Sendable ([FragmentUpdate]) async -> Void) async -> Bool {
        await requestUserApprovalDecision(
            command: command, description: description, sessionID: sessionID, pusher: pusher
        ) != .deny
    }

    /// The card's answer as the choice the user actually made.
    ///
    /// This is the shape the core's presenter needs: collapsing it to a Bool
    /// threw away "Allow session" and "Always allow" before the manager could
    /// record them (F14b). A card that is never answered (dismissed, turn
    /// stopped, session ended) resolves to ``ApprovalChoice/deny``.
    func requestUserApprovalDecision(
        command: String,
        description: String,
        sessionID: String,
        pusher: @escaping @Sendable ([FragmentUpdate]) async -> Void
    ) async -> ApprovalChoice {
        guard activeTurns[sessionID] != nil else { return .deny }
        let stream = AsyncStream<ApprovalChoice>.makeStream()
        pendingApprovals[sessionID] = PendingApproval(
            command: command, description: description, sessionID: sessionID,
            continuation: stream.continuation)
        activeTurns[sessionID]?.status = "approval"
        let raised = await liveFragments()
        let raisedList = await sessionListFragments()
        await pusher(raised + raisedList)
        for await choice in stream.stream {
            activeTurns[sessionID]?.status = "running"
            let cleared = await liveFragments()
            let clearedList = await sessionListFragments()
            await pusher(cleared + clearedList)
            return choice
        }
        activeTurns[sessionID]?.status = "running"
        await pusher(await sessionListFragments())
        return .deny
    }

    /// arc-parity clarify request: the agent's `clarify` tool pauses the
    /// turn and the webui renders the "Clarification needed" card above the
    /// composer with a 120 s countdown. The answer (or the best-judgement
    /// timeout notice) is returned as the tool result.
    func requestUserClarification(call: ToolCall, sessionID: String, pusher: @escaping @Sendable ([FragmentUpdate]) async -> Void) async -> String {
        guard activeTurns[sessionID] != nil else {
            return "Error: no active turn to clarify in."
        }
        let args = (try? JSONSerialization.jsonObject(with: Data(call.function.arguments.utf8))) as? [String: Any]
        let question = (args?["question"] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        guard !question.isEmpty else {
            return "Error: clarify requires a question."
        }
        let choices = Array(((args?["choices"] as? [String]) ?? []).prefix(4))
        // the turn exists (checked above), so the card path answers.
        return await requestUserClarification(
            question: question,
            choices: choices,
            sessionID: sessionID,
            pusher: pusher
        ) ?? Self.clarifyTimeoutText
    }

    /// The clarify card itself, without the tool-call parsing — the shape a
    /// per-turn ``ClarifyTool`` presenter needs (CONVERGE A6).
    ///
    /// Smart pick-a-path is resolved **at entry**, not on the 120 s timeout
    /// (F16): with the setting on, the `clarify` auxiliary model chooses among
    /// the offered answers and no card is ever posted. When that model cannot
    /// be reached the request fails closed with a diagnostic string — waiting
    /// two minutes for a human who was never asked is the defect, not the
    /// safeguard.
    ///
    /// `nil` means there is no live turn to clarify in; ``ClarifyTool`` reads
    /// that as "use your best judgement and proceed", which is the honest
    /// answer when no human can be reached.
    func requestUserClarification(
        question rawQuestion: String,
        choices rawChoices: [String],
        sessionID: String,
        pusher: @escaping @Sendable ([FragmentUpdate]) async -> Void
    ) async -> String? {
        guard activeTurns[sessionID] != nil else {
            return nil
        }
        let question = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else {
            return "Error: clarify requires a question."
        }
        let choices = Array(rawChoices.prefix(4))

        // Smart pick-a-path: decide now. Zero card, zero wait.
        if settings.smartPickAPath {
            activeTurns[sessionID]?.status = "clarify"
            let choice = await smartClarifyChoice(question: question, choices: choices)
            activeTurns[sessionID]?.status = "running"
            await pusher(await liveFragments())
            return choice ?? Self.smartClarifyUnavailableText
        }

        let timeout = Self.clarifyTimeoutSeconds()

        let stream = AsyncStream<String>.makeStream()
        let now = Date()
        let expiresAt = now.addingTimeInterval(timeout)
        pendingClarifies[sessionID] = PendingClarify(
            question: question,
            choices: choices,
            sessionID: sessionID,
            continuation: stream.continuation,
            expiresAt: expiresAt
        )
        activeTurns[sessionID]?.status = "clarify"
        await pusher(await liveFragments())

        // 120 s deadline: on timeout, finish the request with the
        // best-judgement notice (reference smart-mode fallback). One timer per
        // session, so a second chat cannot cancel this one's deadline.
        clarifyTimerTasks[sessionID]?.cancel()
        clarifyTimerTasks[sessionID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard let self, !Task.isCancelled else { return }
            await self.finishClarifyTimeout(sessionID: sessionID, expiresAt: expiresAt)
        }

        var answer = Self.clarifyTimeoutText
        for await value in stream.stream {
            answer = value
            break
        }
        clarifyTimerTasks.removeValue(forKey: sessionID)?.cancel()
        activeTurns[sessionID]?.status = "running"
        await pusher(await liveFragments())
        return answer
    }

    /// Clarify timeout in seconds (reference default: 120). Overridable via the
    /// `ARC_CLARIFY_TIMEOUT` environment variable for tests.
    static func clarifyTimeoutSeconds() -> Double {
        if let raw = ProcessInfo.processInfo.environment["ARC_CLARIFY_TIMEOUT"],
           let v = Double(raw), v > 0 {
            return v
        }
        return 120
    }

    // MARK: - Turn presenter wiring (CONVERGE A6)

    /// Mint this turn's agent and wire the presenters it runs with: A5's
    /// factory plus the three bindings below. This is the entry point the turn
    /// loop uses once it runs on `streamTurn` — `makeTurnAgent` alone stays the
    /// configuration seam, so it can be pinned without a socket or a pusher.
    ///
    /// - Parameters:
    ///   - headless: Whether this turn runs without a human in the loop. It
    ///     decides the approval policy (card vs scheduler) and whether clarify
    ///     is bound at all.
    ///   - pusher: The turn's fragment pusher. The permission and clarify cards
    ///     are pushed through it, exactly as the UI's own gating does.
    ///   - maxIterations: The turn's tool-iteration budget (nil = session
    ///     policy). A scheduled job keeps its own cap through here.
    func makeTurnAgent(
        preset: ModelConfigPreset,
        endpoint: ProviderEndpoint? = nil,
        thinking: String,
        headless: Bool,
        sessionID: String,
        initialHistory: [Message]? = nil,
        maxIterations: Int? = nil,
        pusher: @escaping @Sendable ([FragmentUpdate]) async -> Void
    ) async -> (agent: ArcAgent, config: ArcAgent.Configuration) {
        let minted = await makeTurnAgent(
            preset: preset,
            endpoint: endpoint,
            thinking: thinking,
            headless: headless,
            sessionID: sessionID,
            initialHistory: initialHistory,
            maxIterations: maxIterations
        )
        await installTurnPresenters(
            on: minted.agent,
            sessionID: sessionID,
            headless: headless,
            pusher: pusher
        )
        return minted
    }

    /// Install the three per-turn bindings on a minted agent.
    ///
    /// `ArcAgent` binds `ClarifyTool.$presenter` and `ExecuteCodeTool.$host`
    /// around the turn from these stored values (A3), and consults the approval
    /// presenter from its own `ApprovalManager`. Handing them over here — rather
    /// than binding the TaskLocals at the call site — keeps the binding scoped to
    /// the turn the agent runs, so two concurrent turns cannot cross-talk.
    func installTurnPresenters(
        on agent: ArcAgent,
        sessionID: String,
        headless: Bool,
        pusher: @escaping @Sendable ([FragmentUpdate]) async -> Void
    ) async {
        let presenters = turnPresenters(sessionID: sessionID, headless: headless, pusher: pusher)
        await agent.setApprovalPresenter(presenters.approval)
        await agent.setClarifyPresenter(presenters.clarify)
        await agent.setCodeHost(presenters.codeHost)
    }

    /// The presenters a turn agent runs with, as values — so a test can drive
    /// them without an agent, a socket or an LLM.
    func turnPresenters(
        sessionID: String,
        headless: Bool,
        pusher: @escaping @Sendable ([FragmentUpdate]) async -> Void
    ) -> TurnPresenters {
        TurnPresenters(
            approval: turnApprovalPresenter(sessionID: sessionID, headless: headless, pusher: pusher),
            // headless: nobody can answer a clarify card, so the tool keeps its
            // historic "not available in this execution context" answer instead
            // of a binding that could pretend a human replied.
            clarify: headless ? nil : turnClarifyPresenter(sessionID: sessionID, pusher: pusher),
            codeHost: ambientToolHost(sessionID: sessionID, headless: headless, pusher: pusher)
        )
    }

    /// The approval presenter for this turn.
    ///
    /// Interactive: the existing permission card (`requestUserApproval`) — the
    /// turn pauses, the user clicks, the click becomes the decision. A turn with
    /// no live entry denies: nothing can answer the card, so the command must
    /// not run.
    ///
    /// The request is answered for **its own** session (`request.sessionKey`,
    /// which the agent sets to its session id), not for the session that
    /// happened to install this closure: the manager is long-lived, so the
    /// presenter a running chat sees is whichever turn wired last, and it must
    /// still put chat A's card in chat A (F17).
    ///
    /// Headless: `HeadlessApprovalPolicy` decides, and no card is ever posted —
    /// a scheduled job has nobody to ask, and a card it cannot answer is a hang,
    /// not a safeguard.
    func turnApprovalPresenter(
        sessionID: String,
        headless: Bool,
        pusher: @escaping @Sendable ([FragmentUpdate]) async -> Void
    ) -> ApprovalPresenter {
        if headless {
            return { request in
                // classify the command, not the arguments wrapper: the
                // detector's critical patterns include an anchored form
                // (`^rm\s+-rf\s+/\s*$`) that cannot match inside json, and a
                // headless turn has no second line of defence.
                let command = Self.approvalCommand(for: request)
                let decision = HeadlessApprovalPolicy.decision(
                    dangerLevel: await detectDangerLevel(command)
                )
                if case .deny = decision {
                    LogCollector.shared.append(level: .warning, text: "[cron] blocked critical command: \(trunc(command, 120))")
                }
                return decision
            }
        }
        return { [weak self] request in
            guard let self else { return .deny }
            // The decision, not a Bool: "Allow session" and "Always allow" are
            // choices the manager must see to keep their grants (F14b). A card
            // that is not answered resolves to deny (the card was dismissed or
            // the turn stopped), so the command must not run.
            let sid = request.sessionKey.isEmpty ? sessionID : request.sessionKey
            switch await self.requestUserApprovalDecision(
                command: Self.approvalCommand(for: request),
                description: request.description,
                sessionID: sid,
                pusher: pusher
            ) {
            case .once: return .approve
            case .session: return .allowSession
            case .always: return .alwaysAllow
            case .deny: return .deny
            }
        }
    }

    /// The command text a card shows for an approval request.
    ///
    /// `ApprovalRequest.command` is the tool call's raw arguments JSON (the core
    /// gates the whole call), so a `terminal` request arrives wrapped. The card
    /// is a command card, so unwrap it; anything unrecognised is shown verbatim,
    /// never hidden.
    static func approvalCommand(for request: ApprovalRequest) -> String {
        guard let data = request.command.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let command = object["command"] as? String,
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return request.command }
        return command
    }

    /// The clarify presenter for this turn: the existing clarify card, keyed to
    /// this turn's session.
    func turnClarifyPresenter(
        sessionID: String,
        pusher: @escaping @Sendable ([FragmentUpdate]) async -> Void
    ) -> ClarifyTool.Presenter {
        { [weak self] question, choices in
            guard let self else { return nil }
            return await self.requestUserClarification(
                question: question,
                choices: choices,
                sessionID: sessionID,
                pusher: pusher
            )
        }
    }

    /// The executor an `execute_code` child dispatches through: this session's
    /// registry, guardrails and approval path.
    ///
    /// The process-wide `ExecuteCodeTool.dispatcher` box is the single-agent
    /// fallback rung; a turn agent gets this one instead, so a child process
    /// cannot dispatch into a sibling turn's session, guardrails or approvals.
    func ambientToolHost(
        sessionID: String,
        headless: Bool,
        pusher: @escaping @Sendable ([FragmentUpdate]) async -> Void
    ) -> @Sendable (String, [String: Any]) async throws -> String {
        { [weak self] name, args in
            guard let self else {
                throw ToolError.execution("webui host deallocated")
            }
            let data = try JSONSerialization.data(withJSONObject: args)
            let ambient = ToolCall(
                id: "ambient-\(name)", type: "function",
                function: .init(
                    name: name,
                    arguments: String(data: data, encoding: .utf8) ?? "{}"))
            return await self.runTool(
                ambient, sessionID: sessionID, pusher: pusher, headless: headless)
        }
    }

    // MARK: - Core-service integrations (arc parity)

    /// Per-turn tool guardrails, rebuilt from the in-memory configuration at
    /// the start of every turn. The value comes from the same snapshot the
    /// turn agent is minted from, so the guardrails and the agent can never
    /// disagree about the cap.
    private func freshGuardrails() -> ToolGuardrails {
        ToolGuardrails(limits: .init(loopCap: arcConfig.toolCallLimit()))
    }

    // MARK: - Tool-iteration budget (reference `max_turns` parity)

    /// reference `AIAgent` default tool-calling iterations (agent_init.py:470).
    static let defaultMaxTurns = 90

    /// The tool-iteration budget for a turn, from the in-memory configuration
    /// (refreshed through the store at the start of every turn).
    func effectiveMaxTurns() -> Int {
        arcConfig.effectiveMaxTurns()
    }

    /// arc parity: when the tool-iteration budget is exhausted, append the
    /// same nudge reference uses (`chat_completion_helpers.py`), take ONE final
    /// no-tools call for the closing summary, and mark the reply with
    /// `terminalReason = "max_iterations"` so the UI shows the status card.
    /// Persist a message to the store, surfacing failures to the Logs panel AND
    /// healing the one recoverable case: a "ghost" session — the UI still renders
    /// it from the in-memory cache while its store file is gone, so every append
    /// fails `notFound` and the turn is lost silently. The heal rebuilds the
    /// store entry from the most complete in-memory snapshot (the running turn's
    /// `healWith` history when given, else the materialized cache) and retries
    /// the append once.
    func persistMessage(
        _ message: Message,
        sessionID: String,
        store: (any SessionStore)?,
        healWith history: [Message]? = nil
    ) async {
        guard let store else { return }
        do {
            try await store.appendMessage(sessionID: sessionID, message: message)
        } catch SessionError.notFound {
            switch await healGhostSession(sessionID: sessionID, store: store, history: history, pending: message) {
            case .landed:
                break
            case .retry:
                do {
                    try await store.appendMessage(sessionID: sessionID, message: message)
                } catch {
                    LogCollector.shared.append(level: .error, text: "[store] persist still failing after ghost recovery for session \(String(sessionID.prefix(8))): \(error)")
                    _ = toast("A message could not be saved — see Logs.", kind: "error")
                }
            case .dropped:
                LogCollector.shared.append(level: .error, text: "[store] ghost-session recovery failed for \(String(sessionID.prefix(8))) — message dropped: \(message.role.rawValue)")
                _ = toast("A message could not be saved — the chat's store file was missing and recovery failed. See Logs.", kind: "error")
            }
        } catch SessionShareError.sessionDeleted {
            // Terminal state: the session was deliberately deleted while a
            // turn was still finishing (e.g. a cron job removed mid-run).
            // The deletion wins — log quietly, no toast, no ghost heal
            // (healing a tombstoned session would resurrect it).
            LogCollector.shared.append(level: .info, text: "[store] dropped \(message.role.rawValue) for deleted session \(String(sessionID.prefix(8)))")
        } catch {
            LogCollector.shared.append(level: .error, text: "[store] failed to persist \(message.role.rawValue) message for session \(String(sessionID.prefix(8))): \(error)")
            _ = toast("A message could not be saved (store error) — see Logs.", kind: "error")
        }
    }

    /// Outcome of a ghost-session heal attempt.
    private enum GhostHealOutcome {
        /// The store entry exists again and already contains the pending message
        /// (the in-memory transcript included it) — nothing further to append.
        case landed
        /// The store entry exists again but lacks the pending message — retry the append.
        case retry
        /// The store entry could not be re-created.
        case dropped
    }

    /// Rebuild a missing session file from the best in-memory snapshot: the
    /// running turn's history when it is a superset of the cached transcript,
    /// else the materialized cache. Also keeps the session in `sessions` so its
    /// sidebar row does not vanish while the chat is open.
    private func healGhostSession(
        sessionID: String,
        store: any SessionStore,
        history: [Message]?,
        pending: Message
    ) async -> GhostHealOutcome {
        var snapshot = sessions.first(where: { $0.id == sessionID })
            ?? Session(id: sessionID, title: "Recovered chat")
        if let history, history.count >= snapshot.messages.count, !history.isEmpty {
            snapshot.messages = history
        }
        if snapshot.messages.isEmpty { snapshot.messages = [pending] }
        snapshot.updatedAt = Date()
        snapshot.messageCount = snapshot.messages.count
        // Callers append to their in-memory transcript before persisting, so the
        // snapshot usually already ends with the message that failed to land — a
        // retry would duplicate it. Only retry when it is genuinely absent.
        let alreadyLanded = snapshot.messages.last == pending
        do {
            try await store.create(snapshot)
            if !sessions.contains(where: { $0.id == sessionID }) {
                sessions.insert(snapshot, at: 0)
                sessionVersion += 1
            }
            LogCollector.shared.append(level: .warning, text: "[store] session \(String(sessionID.prefix(8))) was missing from the store — re-created from memory (\(snapshot.messages.count) messages)")
            return alreadyLanded ? .landed : .retry
        } catch {
            LogCollector.shared.append(level: .error, text: "[store] ghost-session re-create failed for \(String(sessionID.prefix(8))): \(error)")
            return .dropped
        }
    }

    /// The store's assistant message for a finished round (CONVERGE A7).
    ///
    /// `content`, `reasoning`, `usage` and `terminalReason` come from the round's
    /// ``TurnTranscript`` (the §3.3 mapping); `createdAt`, `tps` and
    /// `turnDuration` are the UI-side clock fields the core never sees. `tps` is
    /// the round's output tokens over its wall clock, the value the legacy loop
    /// computed for the same reply.
    static func storedAssistantMessage(
        transcript: TurnTranscript,
        createdAt: Date,
        tps: Double?,
        turnDuration: Double?
    ) -> Message {
        let mapped = transcript.assistantMessage()
        return Message(
            role: .assistant,
            content: mapped.content,
            createdAt: createdAt,
            reasoning: mapped.reasoning,
            usage: mapped.usage,
            tps: tps,
            terminalReason: mapped.terminalReason,
            turnDuration: turnDuration
        )
    }

    /// The core's notice when it honours an interrupt at an iteration boundary.
    /// The UI writes its own interruption message, so this text never becomes
    /// the stored reply's content.
    static let coreInterruptNotice = "Interrupted by user."

    /// Run a full agent turn for the active chat and push updates to the
    /// originating client throughout.
    ///
    /// The turn runs on a per-turn ``ArcAgent`` (CONVERGE A5/A6) and consumes its
    /// ``AgentTurnEvent`` stream on this same structured path: the UI keeps the
    /// live turn, the durable transcript, the fragments and the turn boundaries,
    /// while the core owns retry/backoff, recovery nudges, tool dispatch,
    /// approval/clarify presentation and usage accounting. Stored messages are
    /// rebuilt from the events (§3.3), so a turn persists what the legacy loop
    /// wrote — the golden transcript suite is the proof.
    func runTurn(
        userText raw: String,
        pusher: @escaping @Sendable ([FragmentUpdate]) async -> Void,
        sessionID: String,
        headless: Bool = false,
        selectAfter: Bool = true,
        displayText: String? = nil,
        consumesDraft: Bool = true,
        usePendingAttachments: Bool = true
    ) async {
        // Bind to the session the message was typed into — the active session
        // may change while the Task is queued or while another chat runs.
        guard activeTurns[sessionID] == nil,
              let idx = sessions.firstIndex(where: { $0.id == sessionID })
        else { return }
        // Lazy design: materialize this session's messages (they may have
        // been evicted from the cache when another chat was opened). The
        // array is only mutated in place, so `idx` stays valid.
        await ensureSessionMessages(sessionID)
        var session = sessions[idx]

        let atts = usePendingAttachments ? attachments : []
        var userContent = raw
        if !atts.isEmpty {
            // arc parity: image attachments are described by the active
            // vision model and injected into the turn as a description.
            var lines: [String] = []
            for a in atts {
                let ext = (a as NSString).pathExtension.lowercased()
                if ["png", "jpg", "jpeg", "gif", "webp", "heic"].contains(ext) {
                    let desc = await describeImage(at: a)
                    lines.append("[attachment: \(a)]" + (desc.isEmpty ? "" : "\n[Image description: \(desc)]"))
                } else {
                    lines.append("[attachment: \(a)]")
                }
            }
            userContent = lines.joined(separator: "\n") + "\n\n" + raw
        }

        let configName = configName(for: sessionID)

        // Store the user message before any pre-flight guard so the user's
        // words are never lost — even when no model configuration exists and
        // the turn cannot start, the transcript shows what was sent.
        let userMsg = Message(role: .user, content: userContent, createdAt: Date(), displayText: displayText)
        session.messages.append(userMsg)
        if let idx = sessions.firstIndex(where: { $0.id == sessionID }) {
            sessions[idx] = session
        }
        sessionVersion += 1
        if let store {
            await persistMessage(userMsg, sessionID: sessionID, store: store, healWith: session.messages)
        }

        // Remember what this submit consumed before clearing the draft: a
        // trailing input frame still carrying the sent text must not
        // resurrect it (the engine's debounce can land it after this clear).
        // Only a turn whose text came FROM the composer consumes the draft —
        // the queue drain and headless queue tasks run text that came from
        // the queue, so consuming the current draft there would delete the
        // text the user is typing (wave 4).
        if consumesDraft {
            noteSubmittedDraft(settings.composerDrafts[sessionID] ?? "", sessionID: sessionID)
            storeComposerDraft("", sessionID: sessionID)
        }

        guard let preset = settings.modelConfig(named: configName) else {
            _ = toast("No usable model configuration '\(configName)'. Add one in Settings → Preferences.", kind: "error")
            // Push the transcript so the user's message is visible even
            // though the turn cannot start.
            await pusher(await transcriptFragments())
            return
        }
        // Model parameters resolve from the chat's model configuration (per
        // model); the bound profile does not carry parameters.
        let effectivePreset = preset

        // Resolve the endpoint before any request is built: a preset whose base
        // URL is unusable fails here, naming the string, instead of becoming an
        // unexplained transport failure mid-turn.
        let endpoint: ProviderEndpoint
        do {
            endpoint = try ProviderEndpointResolver.resolve(
                choice: effectivePreset.endpointChoice, config: arcConfig.model
            )
        } catch {
            LogCollector.shared.append(level: .error, text: "[model] \(error)")
            _ = toast("\(error)", kind: "error")
            let notice = Message(role: .assistant, content: "\(error)", createdAt: Date())
            session.messages.append(notice)
            if let idx = sessions.firstIndex(where: { $0.id == sessionID }) {
                sessions[idx] = session
            }
            sessionVersion += 1
            if let store {
                await persistMessage(notice, sessionID: sessionID, store: store, healWith: session.messages)
            }
            await pusher(await transcriptFragments())
            return
        }

        // Record what this chat actually talks to (model + provider + source):
        // the store record was created before the preset was resolved, so
        // without this a transcript claims an endpoint its turns never used.
        await stampEndpoint(endpoint, on: sessionID)
        // The turn's agent builds its own provider client from the turn's
        // configuration. This pre-flight gate keeps the legacy behaviour for a
        // configuration that cannot build one at all (no http client), so the
        // user gets the toast instead of a turn that fails after the message is
        // stored.
        guard turnClientOverride != nil || makeClient(for: effectivePreset) != nil else {
            _ = toast("No usable model configuration '\(configName)'. Add one in Settings → Preferences.", kind: "error")
            await pusher(await transcriptFragments())
            return
        }

        // Begin the turn.
        let turn = LiveTurn(sessionID: sessionID, userText: raw, attachments: atts)
        activeTurns[sessionID] = turn
        pendingDelete = false
        // A regenerate asks an old prompt: the composer's staged attachments
        // are for the reader's NEXT message and must survive the turn.
        if usePendingAttachments {
            attachments = []
        }

        // arc-parity: when a title_gen auxiliary model is assigned, name the
        // chat with it (best-effort + fire-and-forget so streaming is never
        // delayed; without an assignment the first-message auto title stays).
        if settings.sessionTitles[sessionID] == nil,
           arcConfig.auxiliary.override(for: .titleGeneration)?.isSet == true {
            Task { await self.maybeGenerateTitle(sessionID: sessionID, pusher: pusher) }
        }

        // Turn-start boundary: chrome (composer flips to the red stop button, the
        // running chat's row swaps ⋮ for a spinner, the header meta) plus the
        // transcript (the new user message + the live turn block). NOT `#main`.
        let turnChrome = await turnChromeFragments()
        let transcript = await transcriptFragments()
        await pusher(turnChrome + transcript)

        // Streaming loop with ~90 ms push coalescing. Only push live
        // fragments while the user is viewing the chat that owns the turn —
        // otherwise the active chat's scroll container is needlessly replaced
        // every ~90 ms and its scroll position fights the user.
        //
        // Token pushes are text writes into the live block's stable spans
        // (`FragmentUpdate.text`): the only mutations during a text stream are
        // characterData writes. The node replace (`liveFragments`) is reserved
        // for structural changes — status, tool chips, an appearing/vanishing
        // thinking row, the quantized TPS chip.
        // shared by `throttle` and `flush`, both `@concurrent` local
        // functions, so it rides a `Mutex` rather than a captured `var`
        // (a plain capture is a swift-6 data-race error).
        let lastPush = Mutex(Date.distantPast)
        var lastStructure = ""
        var lastLiveText = ""
        var lastLiveThinking = ""
        func liveStructureSignature(_ live: LiveTurn) -> String {
            // toolActivity participates: a call starting (count change) or a
            // result landing (last entry's result state) re-renders the live
            // block's rows, like the chips and status do.
            "\(live.status)|\(live.toolChips.joined(separator: "|"))|\(live.thinking.isEmpty)|\(live.assistantText.isEmpty)|\(Int((live.tps ?? 0) / 10))|\(live.toolName ?? "")|\(live.toolActivity.count)|\(live.toolActivity.filter { $0.result != nil }.count)"
        }
        func pushLive() async {
            // The turn's own guard plus the visible view: the 90 ms live pushes
            // must only fire while the user is actually looking at the chat
            // that owns the turn. Without the tab check the engine logs
            // "[WebUIEngine] Element not found: #live-turn-thinking" every
            // coalesced tick once the user has navigated to another tab.
            guard let live = activeTurns[sessionID], activeSessionID == sessionID,
                  self.activeTabID == "chat" else { return }
            let sig = liveStructureSignature(live)
            if sig != lastStructure {
                lastStructure = sig
                lastLiveText = live.assistantText
                lastLiveThinking = live.thinking
                await pusher(await liveFragments())
                return
            }
            var ops: [FragmentUpdate] = []
            if live.assistantText != lastLiveText {
                lastLiveText = live.assistantText
                ops.append(FragmentUpdate.text(id: "live-turn-text", value: live.assistantText, transition: false))
            }
            if live.thinking != lastLiveThinking && !live.thinking.isEmpty {
                lastLiveThinking = live.thinking
                ops.append(FragmentUpdate.text(id: "live-turn-thinking", value: live.thinking, transition: false))
            }
            if !ops.isEmpty {
                await pusher(ops)
            }
        }
        let throttle: () async -> Void = {
            let now = Date()
            if now.timeIntervalSince(lastPush.withLock { $0 }) > 0.09, await self.activeSessionID == sessionID {
                lastPush.withLock { $0 = now }
                await pushLive()
            }
        }
        func flush() async {
            lastPush.withLock { $0 = .distantPast }
            await throttle()
        }

        var history = session.messages
        // Context compression is owned by the engine now (autoCompression on
        // the turn agent): the full-request budget is re-checked after every
        // round, the real provider count gates alongside the estimate, and
        // summaries fold iteratively instead of going stale. The transcript
        // below stays the DURABLE list — never the compressed view — so
        // ghost-heal and persistence see what was actually said.
        // the agent appends this turn's user message itself, so the seed is the
        // model-facing history the UI built minus the message stored above.
        let seed = Array(history.dropLast())

        await refreshConfig()
        // the ambient `execute_code` path still consults the shared guardrails;
        // the turn's own budget lives on the agent's configuration.
        guardrails = freshGuardrails()
        await guardrails.resetTurn()

        // A6's overload: the minted agent carries this turn's approval, clarify
        // and execute_code bindings — `headless` decides the approval policy, so
        // a queue run never waits on a card and an interactive run never
        // approves silently.
        let minted = await makeTurnAgent(
            preset: preset,
            endpoint: endpoint,
            thinking: thinkingLevel(for: sessionID),
            headless: headless,
            sessionID: sessionID,
            initialHistory: seed,
            pusher: pusher
        )
        let agent = minted.agent
        // the stop button reaches the turn's own agent through this handle.
        turnAgents[sessionID] = agent

        // One round's stored output: content, reasoning, usage and
        // terminalReason through A4's mapper, plus the UI-side clock and the
        // tool calls the mapper does not model. A tool round is held until the
        // next round begins, so its assistant message is written in one piece —
        // the shape the legacy loop stored.
        var round = TurnTranscript()
        var roundStart = Date()
        var roundTokensRecorded = false
        var pendingToolRound: PendingToolRound?
        var toolArguments: [String: String] = [:]
        var streamedText = ""
        var turnCompleted = false
        var finalError: String?
        var finalFailure: Error?

        /// The store's reply for a turn that finished normally.
        func storedFinalMessage() -> Message {
            let elapsed = max(0.2, Date().timeIntervalSince(roundStart))
            let tps = round.usage.flatMap { usage in
                usage.completionTokens > 0 ? Double(usage.completionTokens) / elapsed : nil
            }
            return Self.storedAssistantMessage(
                transcript: round,
                createdAt: Date(),
                tps: tps,
                turnDuration: max(0, Date().timeIntervalSince(turn.startedAt))
            )
        }

        /// Write this event into the live turn. The mapper is a pure function of
        /// the prior value, so re-reading the turn here keeps a stop click's flag.
        func applyLive(_ event: AgentTurnEvent) {
            guard let live = activeTurns[sessionID] else { return }
            activeTurns[sessionID] = TurnLiveState.apply(event, to: live)
        }

        /// Take the held tool round as the messages it stores: its assistant
        /// message (content, reasoning, tool calls) then one tool message per
        /// result, in the order the legacy loop wrote them.
        func takeToolRoundMessages() -> [Message] {
            guard let pending = pendingToolRound else { return [] }
            pendingToolRound = nil
            var messages = [Message(
                role: .assistant,
                content: pending.content.isEmpty ? nil : pending.content,
                toolCalls: pending.calls,
                createdAt: Date(),
                reasoning: pending.reasoning.isEmpty ? nil : pending.reasoning
            )]
            messages.append(contentsOf: pending.results.map { result in
                Message(
                    role: .tool,
                    content: result.result,
                    name: result.name,
                    toolCallID: result.id,
                    createdAt: Date()
                )
            })
            return messages
        }

        do {
            try await agent.prime()
            for try await event in agent.streamTurn(message: userContent) {
                // A round closes when the next round's stream begins: a text or
                // reasoning delta, the provider's usage report, or a terminal
                // event. The held tool round is written in one piece then.
                switch event {
                case .textDelta, .reasoningDelta, .usage, .completed, .failed:
                    let stored = takeToolRoundMessages()
                    if !stored.isEmpty {
                        for message in stored {
                            history.append(message)
                            if let store {
                                await persistMessage(message, sessionID: sessionID, store: store, healWith: history)
                            }
                        }
                        // commit boundary: the round's messages are stored, so
                        // the transcript block can show them.
                        if activeSessionID == sessionID {
                            await pusher(await transcriptFragments())
                        }
                    }
                case .toolCallStarted, .toolCallFinished, .compressing, .contextConstrained, .outputReservationExceedsWindow:
                    // a compression pass is mid-turn: it must not close the
                    // held tool round, since text and tools continue after it.
                    break
                }

                switch event {
                case .textDelta(let text):
                    round.apply(event)
                    // the core's own interrupt notice is not part of the reply —
                    // the UI writes its own interruption message below.
                    if !(activeTurns[sessionID]?.stopped == true && text == Self.coreInterruptNotice) {
                        streamedText += text
                    }
                    applyLive(event)
                    await throttle()
                case .reasoningDelta:
                    round.apply(event)
                    applyLive(event)
                    await throttle()
                case .usage(let usage):
                    round.apply(event)
                    if !roundTokensRecorded {
                        roundTokensRecorded = true
                        recordTokensBurned(usage.totalTokens > 0
                            ? usage.totalTokens
                            : usage.promptTokens + usage.completionTokens)
                    }
                    // Per-iteration context meter: every model API call in the
                    // tool loop reports usage; keep the latest where the meter
                    // snapshot and the pusher can see it.
                    liveTurnUsage[sessionID] = usage
                    ctxMeterDirty.insert(sessionID)
                    applyLive(event)
                    await flush()
                case .toolCallStarted(let id, let name, let arguments):
                    if pendingToolRound == nil {
                        pendingToolRound = PendingToolRound(content: round.content, reasoning: round.reasoning)
                        round = TurnTranscript()
                        roundStart = Date()
                        roundTokensRecorded = false
                    }
                    pendingToolRound?.calls.append(ToolCall(
                        id: id,
                        type: "function",
                        function: ToolCallFunction(name: name, arguments: arguments)
                    ))
                    toolArguments[id] = arguments
                    applyLive(event)
                    await flush()
                case .toolCallFinished(let id, let name, let result):
                    pendingToolRound?.results.append((id: id, name: name, result: result))
                    // skill telemetry moves to the result consumer (§3.5).
                    if let raw = toolArguments.removeValue(forKey: id),
                       let data = raw.data(using: .utf8),
                       let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        recordSkillToolUse(toolName: name, args: args)
                    }
                    applyLive(event)
                    await flush()
                case .compressing:
                    // display-only: a compression pass is running. no round
                    // mutation — the turn's text and tools continue after it.
                    applyLive(event)
                    await flush()
                case .contextConstrained(let scaffold, let limit):
                    // Persistent toast (the condition outlives the turn: the
                    // profile is over-committed until a human fixes it). The
                    // engine emits at most once per agent, but turn agents can
                    // be recreated per turn — dedupe on text so the bubble
                    // cannot stack.
                    let text = "Fixed context (~\(scaffold) tokens) exceeds the auto-compression limit (\(limit)) — compressing what it can; shrink the profile's toolset/system prompt or raise its context window"
                    if !toasts.contains(where: { $0.text == text }) {
                        _ = surfaceToast(text, kind: .error, persistent: true)
                        await pusher(toastFragments())
                    }
                    applyLive(event)
                case .outputReservationExceedsWindow(let maxTokens, let window):
                    // Persistent toast — same policy as .contextConstrained:
                    // the misconfiguration outlives the turn until fixed.
                    let text = "Max output tokens (\(maxTokens)) meets or exceeds the context window (\(window)) — the output reservation inverts the compression limit; set maxOutputTokens below the context window"
                    if !toasts.contains(where: { $0.text == text }) {
                        _ = surfaceToast(text, kind: .error, persistent: true)
                        await pusher(toastFragments())
                    }
                    applyLive(event)
                case .completed(let finalText, _):
                    round.apply(event)
                    if finalText != round.content {
                        LogCollector.shared.append(level: .warning, text: "[turn] completed text diverged from the streamed text (\(round.content.count) streamed, \(finalText.count) reported)")
                    }
                    // a stop that lands before the terminal event is what the
                    // user asked for: the turn is stored as interrupted with the
                    // UI's own wording, not as a completed reply (the core's
                    // "Interrupted by user." is its notice, not the reply).
                    turnCompleted = activeTurns[sessionID]?.stopped != true
                case .failed(let message):
                    finalError = message
                    applyLive(event)
                }
            }
        } catch {
            // a throwing stream is a transport failure: the same shape as `.failed`.
            // a tool round that finished before the failure is still real work,
            // so it lands in the transcript.
            for message in takeToolRoundMessages() {
                history.append(message)
                if let store {
                    await persistMessage(message, sessionID: sessionID, store: store, healWith: history)
                }
            }
            // a stopped turn is the outcome the user asked for, not a failure:
            // whatever the cancelled transport threw, the interruption branch
            // below writes the transcript notice.
            if activeTurns[sessionID]?.stopped != true {
                finalError = "\(error)"
                finalFailure = error
            }
        }
        // A cancelled stream can end without a terminal event; a tool round
        // that already executed is real work and must land in the transcript
        // before the turn is finalized. On the normal path the round was
        // already taken by the event above, so this is a no-op.
        for message in takeToolRoundMessages() {
            history.append(message)
            if let store {
                await persistMessage(message, sessionID: sessionID, store: store, healWith: history)
            }
        }
        await agent.shutdownHTTPClient()
        turnAgents[sessionID] = nil

        // Finalize: drop the live bubble, resync from the store, rebuild.
        let wasStopped = activeTurns[sessionID]?.stopped == true

        if turnCompleted {
            // the normal path: the round's mapper state is the stored reply and
            // `completed.terminalReason` is what the status card reads.
            let final = storedFinalMessage()
            history.append(final)
            if let store {
                await persistMessage(final, sessionID: sessionID, store: store, healWith: history)
            }
        } else {
            // Interrupted turns (user stop or provider disconnect) still leave a
            // real assistant reply + status card in the transcript, so the
            // turn's dropdown ("Processed Xm Ys"), any partial output, and the
            // interruption reason survive reloads exactly like a normal turn.
            let reason = wasStopped ? "user_stopped" : "disconnected"
            let partial = streamedText.trimmingCharacters(in: .whitespacesAndNewlines)
            // a dead endpoint is reported by name: "the connection was lost"
            // cannot be acted on, the address that did not answer can.
            let notice = TurnFailureNotice.text(stopped: wasStopped, failure: finalFailure)
            let interrupt = Message(
                role: .assistant,
                content: partial.isEmpty ? notice : partial,
                createdAt: Date(),
                reasoning: activeTurns[sessionID]?.thinking,
                terminalReason: reason,
                turnDuration: max(0, Date().timeIntervalSince(turn.startedAt))
            )
            history.append(interrupt)
            if let store {
                await persistMessage(interrupt, sessionID: sessionID, store: store, healWith: history)
            }
        }

        activeTurns[sessionID] = nil
        // The stored transcript now carries the turn's real usage; the live
        // copy's job (per-iteration meter) is done.
        liveTurnUsage.removeValue(forKey: sessionID)
        ctxMeterDirty.remove(sessionID)
        if let finalError {
            // the core's failure text is already prefixed; the toast is not.
            let reason = finalError.hasPrefix("Error: ") ? String(finalError.dropFirst(7)) : finalError
            _ = toast("Turn failed: \(trunc(reason, 140))", kind: "error")
        }
        await reloadSessions(selecting: selectAfter ? sessionID : nil)
        // Turn-end boundary: transcript (final message in, live block out), the
        // session row spinner cleared, composer back to send, header meta, toasts.
        // A nudge, not a batch: the server re-renders the pages it served and
        // ships only the regions that moved, so a boundary cannot drag `#main`
        // onto the wire.
        let endChrome = await turnChromeFragments()
        // The render that removes `#live-turn` and shows the persisted final
        // message always describes the chat that is actually on screen, so the
        // old "skip the transcript when another chat is active" hazard is gone by
        // construction: there is no session-scoped html to land in the wrong
        // list. The case is still logged — a turn ending off-screen is a fact an
        // operator wants in the Logs.
        if activeSessionID != sessionID {
            LogCollector.shared.append(level: .warning, text: "[turn] turn ended while another chat was on screen (session \(String(sessionID.prefix(8))), active \(activeSessionID.map { String($0.prefix(8)) } ?? "nil"))")
        }
        let endTranscript = await transcriptFragments()
        await pusher(endChrome + endTranscript)
        // UX-04: drain the honest queue one turn at a time — the next queued
        // message runs now, and runTurn's own end drains the one after that,
        // so order matches the chips. A stopped turn does not drain.
        if !wasStopped, let next = self.popQueuedSend(sessionID) {
            // The queued turn's text came from the queue, not the composer —
            // it must not consume the draft the user is typing (wave 4).
            Task { await self.runTurn(userText: next.text, pusher: pusher, sessionID: sessionID, consumesDraft: false) }
        }
    }

    /// Called by the red stop button: the live turn is flagged at once (the UI's
    /// own guard) and its agent cancels the stream's producer, which cancels the
    /// in-flight HTTP read instead of waiting for the next iteration boundary.
    /// The cooperative flag remains as a fallback for a stop that lands before
    /// the producer is attached.
    /// Scoped to the owning session so stopping one chat never affects another's.
    func requestStopTurn(sessionID: String) async {
        activeTurns[sessionID]?.stopped = true
        // the turn's own agent, minted for this session by `runTurn` (A7).
        await turnAgents[sessionID]?.cancelTurn()
        // Resolve any pending approval so a waiting turn can finish promptly.
        // Scoped to this session: stopping one chat must not answer another's card.
        if let pa = pendingApprovals.removeValue(forKey: sessionID) {
            pa.continuation.yield(.deny)
            pa.continuation.finish()
        }
        // Resolve any pending clarification the same way (card disappears).
        if let pc = pendingClarifies.removeValue(forKey: sessionID) {
            clarifyTimerTasks.removeValue(forKey: sessionID)?.cancel()
            pc.continuation.yield("Error: the turn was stopped by the user.")
            pc.continuation.finish()
        }
        activeTurns[sessionID]?.status = "done"
    }

    /// The session list's node, as a targeted fragment.
    ///
    /// The approval card and the row's "needs approval" highlight change in the
    /// same batch, so the left tab must repaint in that push rather than on the
    /// next unrelated render. `#sess-list-body` is rendered by the same builder
    /// the page uses, so the fragment and a fresh page render cannot drift.
    ///
    /// Empty when the chat list is not on screen (the same rule as
    /// `liveFragments()`): pushing a node the page does not carry is an
    /// "Element not found" log line per push, and the door's structural refresh
    /// already covers a page that is not showing this list.
    func sessionListFragments() async -> [FragmentUpdate] {
        guard activeTabID == "chat" || activeTabID == "todos" else { return [] }
        return [fragment("sess-list-body", sessListBody(todos: activeTabID == "todos"))]
    }

    /// Live-region signal: the in-progress turn node.
    ///
    /// The turn's own region is named explicitly, and only it: the door treats
    /// this batch as structural, so the producer's html is discarded and the
    /// server's re-render carries every region including `#live-turn`. The bytes
    /// stay here because the presenter wiring tests read the batch the pusher
    /// receives; nothing about it reaches the wire unchanged.
    ///
    /// (This is also why `fragment(_:_:)` survives — see its doc comment.)
    func liveFragments() async -> [FragmentUpdate] {
        // The live turn and composer only exist while the chat view is showing;
        // pushing them from another tab logs "[WebUIEngine] Element not found:
        // #live-turn…" on every coalesced tick. An empty batch still asks the
        // door to look, which is the answer here: nothing is live off-chat.
        guard activeTabID == "chat" else { return structuralChange() }
        var u: [FragmentUpdate] = []
        if let live = activeTurns[activeSessionID ?? ""] {
            u.append(FragmentUpdate(id: "live-turn", html: render(liveMessageHTML(live)), transition: false))
        }
        // The approval/clarify/yolo card is the other node the turn pauses on,
        // and it changes in the same batch (the pause and its release both push
        // through here). It stays explicit for the same reason as the live node:
        // the presenter wiring tests read the batch the pusher receives, and that
        // batch is this function's answer.
        u.append(fragment("composer-flyout", Div { composerFlyoutHTML() }.id("composer-flyout")))
        // Per-iteration context meter: a `.usage` event marks the session
        // dirty; the next coalesced tick re-renders just the meter node with
        // the latest prompt-token count. Consumed once — clean bytes on idle
        // ticks push nothing.
        if let sid = activeSessionID,
           activeTurns[sid] != nil,
           ctxMeterDirty.remove(sid) != nil,
           let s = activeSession() {
            u.append(fragment("ctx-meter", Div { ctxIndicatorHTML(s) }.id("ctx-meter")))
        }
        return u
    }

    /// The transcript node's change, as a nudge. It used to be the `#chat-inner`
    /// html rendered here; the server derives the regions that actually moved
    /// from the page it served, so an off-chat turn end has nothing to skip —
    /// the render always describes the chat that is on screen.
    func transcriptFragments() async -> [FragmentUpdate] {
        structuralChange()
    }

    /// The chrome that changes at turn boundaries: the session row spinner, the chat
    /// header meta, the composer (send ⇄ stop), the topbar, and the toasts
    /// (compression hints, turn-failure notices). A nudge, not a batch: the
    /// server re-renders the served pages once and ships only the regions whose
    /// bytes moved — which is also why a turn boundary can no longer drag `#main`
    /// onto the wire.
    func turnChromeFragments() async -> [FragmentUpdate] {
        structuralChange()
    }

    /// Reload sessions from the store, optionally selecting one.
    ///
    /// Ghost tolerance: a session the store list no longer carries but the
    /// in-memory cache still materializes is kept (its row stays, the selection
    /// survives) — the persist path re-creates its store entry. A list failure
    /// keeps the previous array instead of blanking the sidebar. With no
    /// selection at all, the newest real chat is opened rather than the blank
    /// canvas.
    func reloadSessions(selecting wanted: String? = nil) async {
        let previous = sessions
        if let store {
            do {
                sessions = try await store.list(limit: 500)
            } catch {
                LogCollector.shared.append(level: .error, text: "[store] session list failed: \(error) — keeping \(previous.count) cached sessions")
            }
        }
        sessionVersion += 1
        // list() returns metadata-only summaries: drop the lazy cache and
        // re-materialize whichever chat is now active.
        loadedSessionOrder.removeAll()
        if let wanted {
            if sessions.contains(where: { $0.id == wanted }) {
                activeSessionID = wanted
            }
        }
        if let current = activeSessionID, !sessions.contains(where: { $0.id == current }) {
            if let cached = previous.first(where: { $0.id == current }) {
                sessions.insert(cached, at: 0)
                LogCollector.shared.append(level: .warning, text: "[store] session \(String(current.prefix(8))) missing from the store list — kept from cache")
            } else {
                activeSessionID = nil
            }
        }
        if activeSessionID == nil, let newest = newestSessionID() {
            activeSessionID = newest
        }
        if let keep = activeSessionID {
            await ensureSessionMessages(keep)
        }
    }
}

// MARK: - Headless approval policy (CONVERGE A6)

/// One round's tool calls and their results, held until the round's boundary so
/// the assistant message that requested them is written in one piece — the shape
/// the legacy loop stored (CONVERGE A7).
///
/// The event stream reports a call's start and its result separately and gives
/// no explicit round boundary, so the turn loop closes a round when the next
/// round's stream begins (a text delta, a reasoning delta, or the provider's
/// usage report) and writes this value then.
private struct PendingToolRound {
    var content: String
    var reasoning: String
    var calls: [ToolCall] = []
    var results: [(id: String, name: String, result: String)] = []
}

/// The scheduler's approval policy for a turn with no human in the loop, as a
/// pure decision function: no agent, no socket and no turn are needed to test
/// it, and `runTool`'s live headless branch and a headless agent's presenter
/// both decide through it.
enum HeadlessApprovalPolicy {

    /// What a headless turn does with one gated command.
    enum Verdict: Equatable, Sendable {
        /// The command proceeds to execution (the caller logs the run).
        case proceed
        /// The command is refused; `message` is the tool result the model and
        /// the job transcript see.
        case block(String)
    }

    /// The scheduler's refusal text. Load-bearing: a user reads this instead of
    /// a silent run, and it is byte-for-byte the string the inline headless
    /// branch returned before this policy was extracted. Do not reword it.
    static let blockedCommandMessage =
        "Error: command blocked by approval policy (classified critical; scheduled jobs cannot run destructive commands)."

    /// Decide one command.
    ///
    /// - Parameters:
    ///   - dangerLevel: The classification from the built-in detector
    ///     (`detectDangerLevel`) — the same detector `ApprovalManager` gates
    ///     with, not a second classifier.
    ///   - approval: The manager's result, when it has been consulted. `nil`
    ///     lets a caller refuse a critical command before asking anyone.
    /// - Returns: `.block` for a critical command whatever `approval` says (an
    ///   approval can never resurrect a destructive command), and for a manager
    ///   denial (smart mode's hardline verdict); `.proceed` otherwise.
    static func verdict(dangerLevel: DangerLevel, approval: ApprovalResult? = nil) -> Verdict {
        if dangerLevel >= .critical {
            return .block(blockedCommandMessage)
        }
        if case .denied = approval {
            return .block(blockedCommandMessage)
        }
        return .proceed
    }

    /// The same policy as the decision an ``ApprovalPresenter`` returns.
    static func decision(dangerLevel: DangerLevel) -> ApprovalDecision {
        dangerLevel >= .critical ? .deny : .approve
    }
}

/// The approval and clarify presenters, plus the `execute_code` host, a minted
/// turn agent runs with.
///
/// A value type: the bindings are captured for one turn and never mutated, and
/// a test can drive each one directly instead of standing up a turn.
struct TurnPresenters: Sendable {

    /// The agent's approval gate: the permission card on an interactive turn,
    /// the scheduler policy when there is nobody to ask.
    let approval: ApprovalPresenter

    /// The agent's clarify tool. `nil` when headless — no one can answer a
    /// card, so the tool keeps its historic "not available" answer.
    let clarify: ClarifyTool.Presenter?

    /// The turn's `execute_code` host: child processes dispatch tools back into
    /// this session's registry, guardrails and approvals.
    let codeHost: @Sendable (String, [String: Any]) async throws -> String
}

// MARK: - Controller (event wiring)

final class Controller: Sendable {

    let app: AppState

    /// Pushes fragment updates to every connected page.
    ///
    /// arc keeps a single server-side `AppState`, so every connected page
    /// renders the same state: a push therefore fans out to all of them rather
    /// than to the originating connection. That also keeps multiple tabs in
    /// sync, which per-connection targeting did not.
    let push: @Sendable ([FragmentUpdate]) async -> Void

    init(app: AppState, push: @escaping @Sendable ([FragmentUpdate]) async -> Void) {
        self.app = app
        self.push = push
    }

    /// A handler's signal that structure changed: re-render the dispatch
    /// session's page and ship what moved.
    ///
    /// **The return type is the registration decision** (no-webui 2.12.0).
    /// The registrar that names a handler reads its own return type: a
    /// `[FragmentUpdate]` handler registers through the fragment door, a
    /// `HandlerOutcome` handler through `register(outcome:)`. So a structural
    /// handler declares `-> HandlerOutcome`, returns `.refresh`, and the server
    /// re-renders the page the event was dispatched in with
    /// `RenderIntent.refresh`, diffs it against that session's own baseline and
    /// fans the frames out to every socket the session holds. Two tabs of one
    /// page agree; a second session receives nothing — the outcome carries no
    /// session, deliberately.
    ///
    /// **There is no second differ and no second render.** The server already
    /// owns the baseline the page was served with, which is the whole reason
    /// this is a return value and not a push: the diff is against the bytes the
    /// client actually holds, not against whatever a producer's private differ
    /// last saw. A handler that changed nothing answers `.fragments([])` and
    /// stays silent — a refresh is not asked on a keystroke.
    ///
    /// **The re-render is the work.** A handler that returns `.refresh` must
    /// have moved the state the page reads, or the diff is empty and nothing
    /// ships.
    func changed() async -> HandlerOutcome {
        .refresh
    }

    // The literal-id escape: registers a fixed-id component with event-type
    // filtering (see the hover-equals-click advisory: handlers must not fire
    // on mouseover etc.).
    //
    // Every other boot registration is explicit, not generated. Each group's
    // handlers live in exactly one `wireGroup_<n>(_ router:)` method beside
    // them — one `wire` (an outcome handler) or `wireFragments` (a
    // `[FragmentUpdate]` handler) call per handler, in the handler's own
    // extension — and `wireAll` reaches every registrar through the panel
    // `wire*` functions. A handler is registered because a registrar names it,
    // so deleting that line is the only way to lose the registration;
    // `EventRouter.hostHandlerCount` is the honest way to observe the total: a
    // registration made without a session lands in the router's HOST table
    // (no-webui 2.8.0, §22.1/D1), so `handlerCount(in: .default)` reads zero for
    // a fully wired host.
    //
    // Two sanctioned escapes remain, each outside a group registrar:
    // 1. `sidebar-plugin-toggle` in `wireSidebarPluginToggles` — one fixed id
    //    covers every third-party plugin row, and the handler dispatches on
    //    the event's `targetId` (`sbpl-<key>`).
    // 2. `cat-pick` in `wireChat` — the one literal-id registration whose
    //    `click` and `contextmenu` arms share a body; it keeps the string-event
    //    overload below.
    //
    // Nav used to be a third (`nav-\(id)` from `app.railTabIDs()`); it now
    // registers at render time through the control's own id in `railButton`, so
    // the rail's controls carry their own ids and handlers.
    // Any other literal id here is a regression: add the handler to the owning
    // group's `wireGroup_<n>` registrar instead.
    func wire(
        _ router: EventRouter,
        id: String,
        events: Set<String> = ["click", "change", "submit", "input"],
        _ handler: @escaping @Sendable (EventData) async -> HandlerOutcome
    ) {
        router.register(outcome: { event in
            // same seam as `AppSidebarTabRegistrar`: the kit's filter speaks
            // strings, the frame is typed. a filtered event answers
            // `.fragments([])` — the outcome path's spelling of the empty batch.
            guard events.contains(event.event.rawValue) else { return .fragments([]) }
            return await handler(event)
        }, for: ComponentID(id))
    }

    /// The typed-event door for an explicit group registrar.
    ///
    /// `events` is a `Set<HTMLEvent>`, so `.custom("upload-complete")` stays a
    /// value the compiler checks instead of a hand-quoted string. A filtered
    /// event answers `.fragments([])` — the outcome path's empty batch.
    func wire(
        _ router: EventRouter,
        id: String,
        events: Set<HTMLEvent>,
        _ handler: @escaping @Sendable (EventData) async -> HandlerOutcome
    ) {
        router.register(outcome: { event in
            guard events.contains(event.event) else { return .fragments([]) }
            return await handler(event)
        }, for: ComponentID(id))
    }

    /// The fragment door for an explicit group registrar.
    ///
    /// A handler that returns `[FragmentUpdate]` keeps the 1.x registration
    /// shape: the router's fragment `register` adapts the batch into
    /// `.fragments(_)` itself, so wrapping such a body in an outcome would
    /// change the door it was written for. The two return types stay on the two
    /// doors the framework defines.
    func wireFragments(
        _ router: EventRouter,
        id: String,
        events: Set<HTMLEvent>,
        _ handler: @escaping @Sendable (EventData) async -> [FragmentUpdate]
    ) {
        router.register({ event in
            guard events.contains(event.event) else { return [] }
            return await handler(event)
        }, for: ComponentID(id))
    }

    func wireAll(_ router: EventRouter) async {
        // The change door for off-path work (Run-now completions): a job
        // finishing outside any handler still re-renders every open page.
        // Installed here because AppState is an actor and the init is sync.
        let app = self.app
        let push = self.push
        await app.installChangeDoor { await push(app.structuralChange()) }
        await app.installController(self)
        wireChat(router)
        wireChatMenu(router)
        wireSkills(router)
        wireProfiles(router)
        wireWorkspaces(router)
        wireSettings(router)
        wirePlugins(router)
        wireMCP(router)
        wireSidebarPluginToggles(router)
        wireGroup_todos(router)
        wireGroup_queue(router)
        // the cron group survives (schedule-editor drafts, task search, deliver
        // preset); only its `tasks` id moved to the render pass in
        // `tasksBoundary`, so the group stays wired here.
        wireGroup_cron(router)
        wireGroup_kanban_agent(router)
        wireGroup_regen(router)
        await installSidebarTabPlugins(router)
    }

    /// Install the event registrations of every third-party sidebar tab
    /// (see `SidebarTab.install`). Built-in tabs are wired natively in
    /// the functions above.
    private func installSidebarTabPlugins(_ router: EventRouter) async {
        let registrar = AppSidebarTabRegistrar(router: router)
        for id in app.pluginTabs.keys.sorted() {
            if let tab = app.pluginTabs[id] {
                await tab.install(SidebarTabRegistration(registrar))
            }
        }
    }

    // MARK: Sidebar plugins

    /// Settings → Sidebar plugins: show/hide toggles for third-party tabs.
    private func wireSidebarPluginToggles(_ router: EventRouter) {
        wire(router, id: "sidebar-plugin-toggle", events: Set<String>(["change"])) { event in
            let tid = event.string("targetId") ?? event.string("value") ?? ""
            guard tid.hasPrefix("sbpl-") else { return .fragments([]) }
            let key = dec(String(tid.dropFirst("sbpl-".count))) ?? ""
            let on = event.checked == true
            await self.app.setSidebarPluginHidden(key, hidden: !on)
            return await self.changed()
        }
    }

    // MARK: Logs

    // logs register at render time in `logsPanel` (`.control(id:)` for the
    // filter boundary, a typed `ControlBinding` on the `ArcButton` for the
    // clear button); there is no boot group to wire.

    // MARK: Insights

    // insights register at render time in `insightsPanel` (`.control(id:on:)`);
    // there is no boot group to wire.
}

extension Controller {

    func wireGroup_chat(_ router: EventRouter) {
        wire(router, id: "chat-new", events: [.click]) { event in await self.handleChatNew(event) }
        wire(router, id: "blank-chat-new", events: [.click]) { event in await self.handleBlankChatNew(event) }
        // the session rows register at render time in the list's `sess-list`
        // container (`.onAction`), so there is no `sess-list` boot wire.
        wire(router, id: "cat-menu-close", events: [.click]) { event in await self.handleCatMenuClose(event) }
        wire(router, id: "chat-del", events: [.click]) { event in await self.handleChatDel(event) }
        wireFragments(router, id: "composer-input", events: [.input]) { event in await self.handleComposerInput(event) }
        wire(router, id: "composer-form", events: [.submit, .custom("upload-complete")]) { event in await self.handleComposerForm(event) }
        wire(router, id: "selection-context-add", events: [.click]) { event in await self.handleSelectionContextAdd(event) }
        wire(router, id: "selection-context-del", events: [.click]) { event in await self.handleSelectionContextDel(event) }
        wireFragments(router, id: "stop-turn", events: [.click]) { event in await self.handleStopTurn(event) }
        wireFragments(router, id: "approval-once", events: [.click]) { event in await self.handleApprovalOnce(event) }
        wireFragments(router, id: "approval-session", events: [.click]) { event in await self.handleApprovalSession(event) }
        wireFragments(router, id: "approval-always", events: [.click]) { event in await self.handleApprovalAlways(event) }
        wireFragments(router, id: "approval-deny", events: [.click]) { event in await self.handleApprovalDeny(event) }
        wireFragments(router, id: "approval-dismiss", events: [.click]) { event in await self.handleApprovalDismiss(event) }
        wireFragments(router, id: "approval-yolo", events: [.click]) { event in await self.handleApprovalYolo(event) }
        wire(router, id: "yolo-off", events: [.click]) { event in await self.handleYoloOff(event) }
        wireFragments(router, id: "clarify-choice", events: [.click]) { event in await self.handleClarifyChoice(event) }
        wireFragments(router, id: "clarify-form", events: [.submit]) { event in await self.handleClarifyForm(event) }
        wire(router, id: "cb-file", events: [.click]) { event in await self.handleCbFile(event) }
        wire(router, id: "queued-sends", events: [.click]) { event in await self.handleQueuedSends(event) }
        wireFragments(router, id: "file-path-input", events: [.input]) { event in await self.handleFilePathInput(event) }
        wire(router, id: "file-attach", events: [.click]) { event in await self.handleFileAttach(event) }
        wire(router, id: "file-recents", events: [.click]) { event in await self.handleFileRecents(event) }
        wire(router, id: "att-chips", events: [.click]) { event in await self.handleAttChips(event) }
        wire(router, id: "cb-bookmark", events: [.click]) { event in await self.handleCbBookmark(event) }
        wire(router, id: "cb-ws-toggle", events: [.click]) { event in await self.handleCbWsToggle(event) }
        wire(router, id: "cb-profile-toggle", events: [.click]) { event in await self.handleCbProfileToggle(event) }
        wire(router, id: "cb-model-toggle", events: [.click]) { event in await self.handleCbModelToggle(event) }
        wire(router, id: "cb-think-toggle", events: [.click]) { event in await self.handleCbThinkToggle(event) }
        wire(router, id: "ws-search-input", events: [.input]) { event in await self.handleWsSearchInput(event) }
        wire(router, id: "ws-search-clear", events: [.click]) { event in await self.handleWsSearchClear(event) }
        wire(router, id: "model-search-input", events: [.input]) { event in await self.handleModelSearchInput(event) }
        wire(router, id: "model-search-clear", events: [.click]) { event in await self.handleModelSearchClear(event) }
        wire(router, id: "ws-pick", events: [.click]) { event in await self.handleWsPick(event) }
        wire(router, id: "profile-pick", events: [.click]) { event in await self.handleProfilePick(event) }
        wire(router, id: "model-pick", events: [.click]) { event in await self.handleModelPick(event) }
        wire(router, id: "think-pick", events: [.click]) { event in await self.handleThinkPick(event) }
        wire(router, id: "ws-choose-path", events: [.click]) { event in await self.handleWsChoosePath(event) }
        wire(router, id: "ws-manage", events: [.click]) { event in await self.handleWsManage(event) }
        wire(router, id: "pp-manage", events: [.click]) { event in await self.handlePpManage(event) }
        wire(router, id: "chat-search-input", events: [.input]) { event in await self.handleChatSearchInput(event) }
        wire(router, id: "cat-menu", events: [.click, .submit]) { event in await self.handleCatMenu(event) }
        wire(router, id: "cat-add-form", events: [.submit, .click]) { event in await self.handleCatAddForm(event) }
    }

    func handleChatNew(_ event: EventData) async -> HandlerOutcome {
        await self.newChat()
        return await self.changed()
    }

    func handleBlankChatNew(_ event: EventData) async -> HandlerOutcome {
        await self.newChat()
        return await self.changed()
    }

    func handleCatMenuClose(_ event: EventData) async -> HandlerOutcome {
        await self.app.closeCategoryMenu()
        return await self.changed()
    }

    func handleChatDel(_ event: EventData) async -> HandlerOutcome {
        await self.deleteActiveChat()
        return await self.changed()
    }

    func handleComposerInput(_ event: EventData) async -> [FragmentUpdate] {
        let sid = await self.app.activeSessionID ?? ""
        await self.app.storeComposerDraft(event.string("value") ?? "", sessionID: sid)
        return []
    }

    // the composer form is an upload zone in 2.11.0: the engine's transport
    // dispatches `upload-complete` on the zone's own component id with the
    // route's answer (`{name, path, bytes}`), and `path` is the workspace-
    // relative path the route wrote. One registration carries both events —
    // the form and its upload zone share the single `composer-form` id.
    func handleComposerForm(_ event: EventData) async -> HandlerOutcome {
        if event.event == "upload-complete" {
            guard let relPath = event.string("path"), !relPath.isEmpty else { return .fragments([]) }
            // the attach wire wants a real filesystem path; the render names
            // the same root the upload route resolved at request time.
            let absolute = await self.app.workspaceRootURL().appendingPathComponent(relPath).path
            return await self.attachFile(absolute)
        }
        let text = event.string("composer-input") ?? ""
        return await self.submitChat(text: text)
    }

    func handleSelectionContextAdd(_ event: EventData) async -> HandlerOutcome {
        // "Reply with selection" button: the selected chat text rides in
        // `payload` (dynamic button, reference `_addNamedContextBlock`).
        guard let sel = event.string("payload"), !sel.isEmpty else { return .fragments([]) }
        _ = await self.app.addPendingContext(sel)
        return await self.changed()
    }

    func handleSelectionContextDel(_ event: EventData) async -> HandlerOutcome {
        let tid = event.string("targetId") ?? ""
        await self.app.removePendingContext(tid)
        return await self.changed()
    }

    func handleStopTurn(_ event: EventData) async -> [FragmentUpdate] {
        let sid = await self.app.activeSessionID ?? ""
        await self.app.requestStopTurn(sessionID: sid)
        return await self.app.turnChromeFragments()
    }

    func handleApprovalOnce(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.resolveApproval(.once)
        return []
    }

    func handleApprovalSession(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.resolveApproval(.session)
        return []
    }

    func handleApprovalAlways(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.resolveApproval(.always)
        return []
    }

    func handleApprovalDeny(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.resolveApproval(.deny)
        return []
    }

    func handleApprovalDismiss(_ event: EventData) async -> [FragmentUpdate] {
        // X on the card = treat as deny (prevents a stuck turn).
        await self.app.resolveApproval(.deny)
        return []
    }

    func handleApprovalYolo(_ event: EventData) async -> [FragmentUpdate] {
        // "Skip all this session" (reference /api/session/yolo): enable the
        // session bypass and grant the current command.
        let sid = await self.app.activeSessionID ?? ""
        await self.app.setYolo(sid, true)
        await self.app.resolveApproval(.once)
        return await self.app.turnChromeFragments()
    }

    func handleYoloOff(_ event: EventData) async -> HandlerOutcome {
        let sid = await self.app.activeSessionID ?? ""
        await self.app.setYolo(sid, false)
        return await self.changed()
    }

    func handleClarifyChoice(_ event: EventData) async -> [FragmentUpdate] {
        // Element ids are clarify-choice-0..3; the index maps to the
        // pending request's choices array.
        let tid = event.string("targetId") ?? ""
        guard tid.hasPrefix("clarify-choice-"),
              let idx = Int(String(tid.dropFirst("clarify-choice-".count))),
              let sid = await self.app.activeSessionID,
              let pc = await self.app.pendingClarifies[sid],
              pc.choices.indices.contains(idx) else { return [] }
        await self.app.respondClarify(pc.choices[idx])
        return []
    }

    func handleClarifyForm(_ event: EventData) async -> [FragmentUpdate] {
        let ans = event.string("clarify-input") ?? ""
        guard !ans.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        await self.app.respondClarify(ans)
        return []
    }

    func handleCbFile(_ event: EventData) async -> HandlerOutcome {
        await self.app.openFilePop()
        return await self.changed()
    }

    func handleQueuedSends(_ event: EventData) async -> HandlerOutcome {
        // Mid-stream queue chip ✕: remove the message before it runs
        // (UX-04). The chip's whole surface is the remove affordance.
        guard let tid = event.string("targetId"), tid.hasPrefix("qs-del-"),
              let id = Int(tid.dropFirst("qs-del-".count)) else { return .fragments([]) }
        let sid = await self.app.activeSessionID ?? ""
        await self.app.removeQueuedSend(id, sessionID: sid)
        return await self.changed()
    }

    func handleFilePathInput(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("file-path-input", event.string("value") ?? "")
        return []
    }

    func handleFileAttach(_ event: EventData) async -> HandlerOutcome {
        let path = await self.app.readFormValue("file-path-input")
        return await self.attachFile(path)
    }

    func handleFileRecents(_ event: EventData) async -> HandlerOutcome {
        guard let tid = event.string("targetId"), let p = dec(tid.replacingOccurrences(of: "fr-", with: "")) else { return .fragments([]) }
        return await self.attachFile(p)
    }

    func handleAttChips(_ event: EventData) async -> HandlerOutcome {
        guard let tid = event.string("targetId"), tid.hasPrefix("att-del-"),
              let path = dec(String(tid.dropFirst("att-del-".count))) else { return .fragments([]) }
        await self.app.removeAttachment(path)
        return await self.changed()
    }

    func handleCbBookmark(_ event: EventData) async -> HandlerOutcome {
        await self.app.toggleBookmarkActive()
        return await self.changed()
    }

    // the four selector chips OPEN their popover: closing is the engine's
    // dismiss stack (Escape or a click outside), and a client-side dismissal
    // leaves the server no state to flip — see `AppState.composerPopover`.
    func handleCbWsToggle(_ event: EventData) async -> HandlerOutcome {
        await self.app.openWSSelect()
        return await self.changed()
    }

    func handleCbProfileToggle(_ event: EventData) async -> HandlerOutcome {
        await self.app.openProfileSelect()
        return await self.changed()
    }

    func handleCbModelToggle(_ event: EventData) async -> HandlerOutcome {
        await self.app.openModelSelect()
        return await self.changed()
    }

    func handleCbThinkToggle(_ event: EventData) async -> HandlerOutcome {
        await self.app.openThinkSelect()
        return await self.changed()
    }

    // a keystroke in a popover's own search field re-arms that popover: the
    // render this handler asks for is the one that must keep it open (the latch
    // would otherwise state it closed, and the field would dismiss the menu it
    // is filtering).
    func handleWsSearchInput(_ event: EventData) async -> HandlerOutcome {
        await self.app.setWSSelectQuery(event.string("value") ?? "")
        await self.app.openWSSelect()
        return await self.changed()
    }

    func handleWsSearchClear(_ event: EventData) async -> HandlerOutcome {
        await self.app.setWSSelectQuery("")
        await self.app.openWSSelect()
        return await self.changed()
    }

    func handleModelSearchInput(_ event: EventData) async -> HandlerOutcome {
        await self.app.setModelSelectQuery(event.string("value") ?? "")
        await self.app.openModelSelect()
        return await self.changed()
    }

    func handleModelSearchClear(_ event: EventData) async -> HandlerOutcome {
        await self.app.setModelSelectQuery("")
        await self.app.openModelSelect()
        return await self.changed()
    }

    func handleWsPick(_ event: EventData) async -> HandlerOutcome {
        guard let tid = event.string("targetId"), tid.hasPrefix("ws-pick-"),
              let name = dec(String(tid.dropFirst("ws-pick-".count))) else { return .fragments([]) }
        await self.app.closeComposerSelectors()
        await self.app.setChatWorkspace(name)
        return await self.changed()
    }

    func handleProfilePick(_ event: EventData) async -> HandlerOutcome {
        guard let tid = event.string("targetId"), tid.hasPrefix("pp-"),
              let name = dec(String(tid.dropFirst("pp-".count))) else { return .fragments([]) }
        await self.app.closeComposerSelectors()
        await self.app.setChatProfile(name)
        return await self.changed()
    }

    func handleModelPick(_ event: EventData) async -> HandlerOutcome {
        guard let tid = event.string("targetId"), tid.hasPrefix("mc-"),
              let name = dec(String(tid.dropFirst("mc-".count))) else { return .fragments([]) }
        await self.app.closeComposerSelectors()
        await self.app.setChatConfig(name)
        return await self.changed()
    }

    func handleThinkPick(_ event: EventData) async -> HandlerOutcome {
        guard let tid = event.string("targetId"), tid.hasPrefix("tp-") else { return .fragments([]) }
        await self.app.closeComposerSelectors()
        await self.app.setChatThinking(String(tid.dropFirst("tp-".count)))
        return await self.changed()
    }

    func handleWsChoosePath(_ event: EventData) async -> HandlerOutcome {
        await self.app.closeComposerSelectors()
        await self.app.openWorkspaceCreate(forChat: true)
        return await self.changed()
    }

    func handleWsManage(_ event: EventData) async -> HandlerOutcome {
        await self.app.closeComposerSelectors()
        await self.app.switchView(.workspaces)
        return await self.changed()
    }

    func handlePpManage(_ event: EventData) async -> HandlerOutcome {
        await self.app.closeComposerSelectors()
        await self.app.switchView(.profiles)
        return await self.changed()
    }

    func handleChatSearchInput(_ event: EventData) async -> HandlerOutcome {
        await self.app.setChatFilter(event.string("value") ?? "")
        return await self.changed()
    }

    func handleCatMenu(_ event: EventData) async -> HandlerOutcome {
        let tid = event.string("targetId") ?? ""
        if event.event == "submit" {
            guard let cid = await self.app.menuCategoryID(),
                  let name = event.string("cat-rename-input") else { return .fragments([]) }
            await self.app.renameCategory(cid, to: name)
            await self.app.closeCategoryMenu()
            return await self.changed()
        }
        if tid.hasPrefix("cm-rename-") {
            await self.app.setCategoryMenuRename(true)
            return await self.changed()
        }
        if tid.hasPrefix("cm-color-") {
            // The engine carries no attribute payloads, so the swatch's
            // colour rides its element id (`cm-color-<hex>`).
            let hex = String(tid.dropFirst("cm-color-".count))
            guard hex.allSatisfy({ $0.isHexDigit }),
                  let cid = await self.app.menuCategoryID() else { return .fragments([]) }
            await self.app.setCategoryColor(cid, color: "#" + hex)
            return await self.changed()
        }
        if tid.hasPrefix("cm-del-") {
            guard let cid = await self.app.menuCategoryID() else { return .fragments([]) }
            await self.app.deleteCategory(cid)
            return await self.changed()
        }
        return .fragments([])
    }

    func handleCatAddForm(_ event: EventData) async -> HandlerOutcome {
        if event.event == "submit" {
            let name = event.string("cat-name-input") ?? ""
            let color = event.string("cat-color-input") ?? ""
            await self.app.addCategory(name: name, color: color)
            await self.app.setAddingCategory(false)
        } else if event.string("targetId") != "cat-add-cancel" {
            // a swatch is a NATIVE RADIO (A17): the browser owns `:checked` and
            // the submit carries the checked value under `cat-color-input`, so a
            // click inside the form is presentation only — no round trip.
            return .fragments([])
        } else {
            await self.app.setAddingCategory(false)
        }
        return await self.changed()
    }

    /// `cat-pick` stays hand-written: it is the group's one literal-id escape,
    /// and its `click`/`contextmenu` arms share a body. See the
    /// `Controller.wire` doc comment for the documented escape.
}

extension Controller {

    func wireGroup_skills(_ router: EventRouter) {
        wire(router, id: "skill-new", events: [.click]) { event in await self.handleSkillNew(event) }
        wire(router, id: "skill-search-input", events: [.input]) { event in await self.handleSkillSearchInput(event) }
        wire(router, id: "tool-search-input", events: [.input]) { event in await self.handleToolSearchInput(event) }
        wire(router, id: "skill-list", events: [.click, .change]) { event in await self.handleSkillList(event) }
        wire(router, id: "skill-create-form", events: [.submit]) { event in await self.handleSkillCreateForm(event) }
        wire(router, id: "skill-cancel", events: [.click]) { event in await self.handleSkillCancel(event) }
        wire(router, id: "side-tab-chips", events: [.click]) { event in await self.handleSideTabChips(event) }
        wire(router, id: "sidebar-tab-order", events: [.change]) { event in await self.handleSidebarTabOrder(event) }
        wire(router, id: "skill-edit", events: [.click]) { event in await self.handleSkillEdit(event) }
        wire(router, id: "skill-delete", events: [.click]) { event in await self.handleSkillDelete(event) }
        wire(router, id: "sk-edit-form", events: [.submit, .click]) { event in await self.handleSkEditForm(event) }
        wire(router, id: "skill-name-input", events: [.input]) { event in await self.handleSkillNameInput(event) }
        wireFragments(router, id: "skill-cat-input", events: [.input]) { event in await self.handleSkillCatInput(event) }
        wire(router, id: "skill-desc-input", events: [.input]) { event in await self.handleSkillDescInput(event) }
        wireFragments(router, id: "skill-content-input", events: [.input]) { event in await self.handleSkillContentInput(event) }
    }

    func handleSkillNew(_ event: EventData) async -> HandlerOutcome {
        await self.app.setCreateSkill(true)
        return await self.changed()
    }

    func handleSkillSearchInput(_ event: EventData) async -> HandlerOutcome {
        await self.app.setSkillFilter(event.string("value") ?? "")
        return await self.changed()
    }

    func handleToolSearchInput(_ event: EventData) async -> HandlerOutcome {
        await self.app.setToolFilter(event.string("value") ?? "")
        return await self.changed()
    }

    func handleSkillList(_ event: EventData) async -> HandlerOutcome {
        // Clicks resolve the row from targetId (the id inside the boundary);
        // a checkbox change carries no targetId, so the row identity rides
        // the input's `value` instead.
        let tid = event.string("targetId") ?? event.string("value") ?? ""
        return await self.skillListAction(tid, checked: event.checked)
    }

    func handleSkillCreateForm(_ event: EventData) async -> HandlerOutcome {
        let name = (event.string("skill-name-input") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cat = (event.string("skill-cat-input") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let desc = event.string("skill-desc-input") ?? ""
        let content = event.string("skill-content-input") ?? ""
        return await self.createSkill(name: name, desc: desc, content: content, category: cat)
    }

    func handleSkillCancel(_ event: EventData) async -> HandlerOutcome {
        await self.app.setCreateSkill(false)
        return await self.changed()
    }

    func handleSideTabChips(_ event: EventData) async -> HandlerOutcome {
        let tid = event.string("targetId") ?? ""
        guard tid.hasPrefix("st-") else { return .fragments([]) }
        let key = dec(String(tid.dropFirst("st-".count))) ?? ""
        // UX-13: the chips are buttons now (no checkable state) — a click
        // flips the current visibility.
        let hidden = await self.app.settings.hiddenSidebarTabs.contains(key)
        await self.app.setSidebarTab(key, visible: hidden)
        return await self.changed()
    }

    func handleSidebarTabOrder(_ event: EventData) async -> HandlerOutcome {
        // 2.6.0 reorder: the engine writes the ids of the chips it moved, and a
        // chip's id is its wire identity (`st-<base64url key>`), so decode it
        // back to the tab key here. the decoded form is accepted unchanged so a
        // pre-2.6.0 client and the server agree on one input.
        let keys = (event.string("value") ?? "")
            .split(separator: ",")
            .map(String.init)
            .map { token in
                token.hasPrefix("st-") ? (dec(String(token.dropFirst(3))) ?? token) : token
            }
        await self.app.setSidebarTabOrder(keys)
        return await self.changed()
    }

    func handleSkillEdit(_ event: EventData) async -> HandlerOutcome {
        await self.app.startSkillEdit()
        return await self.changed()
    }

    func handleSkillDelete(_ event: EventData) async -> HandlerOutcome {
        // The handler (`deleteSkill`) has existed all along with no trigger
        // rendered anywhere: the detail pane's trash button is that trigger,
        // and it arms the shared dialog because it removes a folder on disk.
        guard let name = await self.app.selectedSkill, !name.isEmpty else { return .fragments([]) }
        await self.app.requestConfirm(ConfirmRequest(
            kind: "skill", id: name, title: "Delete skill?",
            body: "The skill “\(name)” and its folder under ~/.arc/skills will be removed. This cannot be undone."))
        return await self.changed()
    }

    func handleSkEditForm(_ event: EventData) async -> HandlerOutcome {
        // Clicks on form children (the id-less Save button resolves to the
        // form) carry NO field values: only handle the named action
        // buttons here. The Save button's real work arrives as a "submit".
        if event.event == "click" {
            if event.string("targetId") == "«redacted:sk-…»" {
                await self.app.cancelSkillEdit()
                return await self.changed()
            }
            return .fragments([])
        }
        let orig = event.string("sk-orig") ?? ""
        let name = (event.string("«redacted:sk-…»") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cat = (event.string("«redacted:sk-…»") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let desc = event.string("«redacted:sk-…»") ?? ""
        let content = event.string("«redacted:sk-…»") ?? ""
        return await self.saveSkill(original: orig, name: name, category: cat, desc: desc, content: content)
    }

    func handleSkillNameInput(_ event: EventData) async -> HandlerOutcome {
        await self.app.storeFormValue("skill-name-input", event.string("value") ?? "")
        // UX-26: clear the inline error as the user types in a field —
        // only pay for a fragment when an error was actually showing
        // (the engine restores the field's value and caret across the
        // patch, so the clear lands without disturbing the keystroke).
        if await self.app.clearSkillCreateError(for: "skill-name-input") {
            return await self.changed()
        }
        return .fragments([])
    }

    func handleSkillCatInput(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("skill-cat-input", event.string("value") ?? "")
        return []
    }

    func handleSkillDescInput(_ event: EventData) async -> HandlerOutcome {
        await self.app.storeFormValue("skill-desc-input", event.string("value") ?? "")
        if await self.app.clearSkillCreateError(for: "skill-desc-input") {
            return await self.changed()
        }
        return .fragments([])
    }

    func handleSkillContentInput(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("skill-content-input", event.string("value") ?? "")
        return []
    }
}

extension Controller {

    func wireGroup_profiles(_ router: EventRouter) {
        wire(router, id: "profile-new", events: [.click]) { event in await self.handleProfileNew(event) }
        wire(router, id: "profile-create-form", events: [.submit]) { event in await self.handleProfileCreateForm(event) }
        wire(router, id: "pcs-toggle", events: [.click]) { event in await self.handlePcsToggle(event) }
        wire(router, id: "pcs", events: [.click]) { event in await self.handlePcsPick(event) }
        wire(router, id: "pcs-rm", events: [.click]) { event in await self.handlePcsRm(event) }
        wireFragments(router, id: "profile-name-input", events: [.input]) { event in await self.handleProfileNameInput(event) }
        wireFragments(router, id: "profile-title-input", events: [.input]) { event in await self.handleProfileTitleInput(event) }
        wireFragments(router, id: "profile-desc-input", events: [.input]) { event in await self.handleProfileDescInput(event) }
        wire(router, id: "profile-cancel", events: [.click]) { event in await self.handleProfileCancel(event) }
        // the profile rows register at render time in the `profile-list`
        // container (`.onAction`), so there is no `profile-list` boot wire.
        wire(router, id: "profile-skills", events: [.change]) { event in await self.handleProfileSkills(event) }
    }

    func handleProfileNew(_ event: EventData) async -> HandlerOutcome {
        await self.app.setCreateProfile(true)
        return await self.changed()
    }

    func handleProfileCreateForm(_ event: EventData) async -> HandlerOutcome {
        let name = (event.string("profile-name-input") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = event.string("profile-title-input") ?? ""
        let desc = event.string("profile-desc-input") ?? ""
        let skillsDraft = await self.app.profileSkillsDraft
        return await self.submitProfileForm(
            name: name, title: title, desc: desc,
            contextSkills: skillsDraft.isEmpty ? nil : skillsDraft
        )
    }

    func handlePcsToggle(_ event: EventData) async -> HandlerOutcome {
        await self.app.setProfileSkillsPickerOpen(!(await self.app.profileSkillsPickerOpen))
        return await self.changed()
    }

    func handlePcsPick(_ event: EventData) async -> HandlerOutcome {
        guard let tid = event.string("targetId"), tid.hasPrefix("pcs-pick-") else { return .fragments([]) }
        guard let name = dec(String(tid.dropFirst("pcs-pick-".count))) else { return .fragments([]) }
        await self.app.profileSkillsDraftAdd(name)
        await self.app.setProfileSkillsPickerOpen(false)
        return await self.changed()
    }

    func handlePcsRm(_ event: EventData) async -> HandlerOutcome {
        guard let tid = event.string("targetId"), tid.hasPrefix("pcs-rm-") else { return .fragments([]) }
        guard let name = dec(String(tid.dropFirst("pcs-rm-".count))) else { return .fragments([]) }
        await self.app.profileSkillsDraftRemove(name)
        return await self.changed()
    }

    func handleProfileNameInput(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("profile-name-input", event.string("value") ?? "")
        return []
    }

    func handleProfileTitleInput(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("profile-title-input", event.string("value") ?? "")
        return []
    }

    func handleProfileDescInput(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("profile-desc-input", event.string("value") ?? "")
        return []
    }

    func handleProfileCancel(_ event: EventData) async -> HandlerOutcome {
        await self.app.setCreateProfile(false)
        await self.app.setEditingProfile(nil)
        return await self.changed()
    }

    /// a decoded profile action.
    func handleProfileAction(_ action: ProfileAction) async -> HandlerOutcome {
        switch action {
        case .open(let name):
            await self.app.selectProfile(name)
        case .edit(let name):
            await self.app.setEditingProfile(name)
        case .select(let name):
            guard await self.app.activeSessionID != nil else {
                _ = await app.hint("Open a chat first, then select the profile for it.", kind: "error")
                return await self.changed()
            }
            await self.app.setChatProfile(name)
            await self.app.selectProfile(name)
            _ = await app.hint("Profile '\(name)' selected for this chat.")
        case .delete(let name):
            if name == "default" {
                _ = await app.hint("The default profile cannot be deleted.", kind: "error")
                return await self.changed()
            }
            await self.app.requestProfileDelete(name)
        }
        return await self.changed()
    }

    func handleProfileSkills(_ event: EventData) async -> HandlerOutcome {
        let tid = event.string("targetId") ?? event.string("value") ?? ""
        guard tid.hasPrefix("ps-") else { return .fragments([]) }
        let rest = String(tid.dropFirst("ps-".count))
        let parts = rest.split(separator: "-", maxSplits: 1).map(String.init)
        guard parts.count == 2, let pname = dec(parts[0]) else { return .fragments([]) }
        let skillName = dec(parts[1]) ?? ""
        let on = event.checked == true
        await self.app.toggleProfileSkill(profile: pname, skill: skillName, on: on)
        return await self.changed()
    }
}

extension Controller {

    func wireGroup_chatmenu(_ router: EventRouter) {
        // the row menu and the rename dialog register at render time
        // (`chat-menu` / `rename-dialog` containers, the dialog form's submit);
        // the rest of this panel keeps its boot wires.
        wire(router, id: "modal", events: [.click]) { event in await self.handleModal(event) }
        wire(router, id: "chat-showarch", events: [.click]) { event in await self.handleChatShowArch(event) }
        wire(router, id: "chat-clear-empty", events: [.click]) { event in await self.handleChatClearEmpty(event) }
        wire(router, id: "outline-toggle", events: [.click]) { event in await self.handleOutlineToggle(event) }
        wire(router, id: "outline-close", events: [.click]) { event in await self.handleOutlineClose(event) }
    }

    /// the rename dialog's submit (`rename-id` / `rename-name`).
    func handleChatMenuSubmit(_ event: EventData) async -> HandlerOutcome {
        guard let sid = event.string("rename-id"), let name = event.string("rename-name") else { return .fragments([]) }
        await self.app.renameSession(sid, to: name)
        await self.app.cancelRenameDialog()
        return await self.changed()
    }

    /// the row menu's decoded verbs.
    func handleChatMenu(_ action: ChatMenuAction) async -> HandlerOutcome {
        // the ⋮ opens this row's menu (server-rendered open state, one-render
        // latch); closing is the engine's dismiss stack or a row action.
        switch action {
        case .menu(let id):
            await self.app.openRowMenu(id)
            return await self.changed()
        // "Move to Category" and its back chevron swap the OPEN menu's panel;
        // both re-arm the menu so the render that shows the panel keeps it open.
        case .categories(let id):
            await self.app.showRowMenuCategories(id)
            return await self.changed()
        case .categoryBack(let id):
            await self.app.hideRowMenuCategories(id)
            return await self.changed()
        case .rename(let id):
            // the rename dialog is SERVER state (A16a): arming it renders one
            // `.modal-overlay` card whose form posts `rename-id`/`rename-name`
            // straight back here. the menu closes on the same click, so its
            // "Rename" entry is gone by the time the card is on screen.
            await self.app.closeRowMenu()
            await self.app.openRenameDialog(id)
            return await self.changed()
        case .renameCancel:
            // Cancel is also the layer's `[data-dismiss]` control, so Escape
            // lands here too: one path for both.
            await self.app.cancelRenameDialog()
            return await self.changed()
        case .copy:
            // the clipboard write is the ENGINE's: the entry carries
            // `data-copy="<absolute share url>"` (A16b/F5), so the click copies
            // locally and this round trip only closes the menu.
            await self.app.closeRowMenu()
            return await self.changed()
        case .pin(let id):
            await self.app.closeRowMenu()
            await self.app.toggleBookmark(id)
        case .archive(let id):
            await self.app.closeRowMenu()
            await self.app.toggleArchive(id)
        case .duplicate(let id):
            await self.app.closeRowMenu()
            await self.app.duplicateSession(id)
        case .delete(let id):
            await self.app.closeRowMenu()
            await self.app.requestDeleteSession(id)
        case .uncategorize(let id):
            await self.app.closeRowMenu()
            await self.app.setChatCategory(id, to: nil)
        case .categorize(let categoryID, let sessionID):
            await self.app.closeRowMenu()
            await self.app.setChatCategory(sessionID, to: categoryID)
        }
        return await self.changed()
    }

    func handleModal(_ event: EventData) async -> HandlerOutcome {
        // One dialog, one dispatch: `activeConfirm` exposes whichever
        // destructive action is armed (profile / chat keep their original
        // state fields; workspaces arm `pendingConfirm`).
        let confirmed = event.string("targetId") == "modal-confirm"
        guard confirmed, let req = await self.app.activeConfirm else {
            await self.app.cancelDelete()
            await self.app.cancelProfileDelete()
            await self.app.cancelConfirm()
            return await self.changed()
        }
        switch req.kind {
        case "profile":
            await self.app.cancelProfileDelete()
            return await self.deleteProfile(req.id)
        case "chat":
            await self.app.confirmDeleteSession(req.id)
        case "workspace":
            await self.app.cancelConfirm()
            await self.deleteWorkspace(req.id)
        case "mcp":
            await self.app.cancelConfirm()
            await self.app.removeMCPServer(req.id)
        case "skill":
            await self.app.cancelConfirm()
            await self.deleteSkill(req.id)
        case "empty-drafts":
            await self.app.cancelConfirm()
            await self.app.clearEmptyDrafts()
        case "ws-delete":
            await self.app.cancelConfirm()
            await self.app.deleteWorkspaceEntry(req.id)
        case "kba-lane":
            await self.app.cancelConfirm()
            await self.app.kbApply { doc in doc.lanes.removeAll { $0.id == req.id } }
        case "kba-col":
            await self.app.cancelConfirm()
            await self.app.kbApply { doc in
                doc.columns.removeAll { $0.id == req.id }
                doc.edges.removeAll { $0.fromColumnID == req.id || $0.toColumnID == req.id }
            }
        case "kba-edge":
            await self.app.cancelConfirm()
            await self.app.kbApply { doc in doc.edges.removeAll { $0.id == req.id } }
        case "kba-root":
            await self.app.cancelConfirm()
            await self.app.kbDeleteRootCards(rootID: req.id)
            await self.app.kbApply { doc in doc.roots.removeAll { $0.id == req.id } }
        case "kba-resume":
            await self.app.cancelConfirm()
            await self.app.kbApply { doc in
                if let i = doc.roots.firstIndex(where: { $0.id == req.id }) {
                    doc.roots[i].state = .running
                    doc.roots[i].missingReport = nil
                }
            }
        case "kb-board":
            await self.app.cancelConfirm()
            await self.app.deleteKanbanBoard(req.id)
        case "kb-column":
            await self.app.cancelConfirm()
            await self.app.deleteKanbanColumn(req.id)
        case "kb-card":
            await self.app.cancelConfirm()
            await self.app.deleteKanbanCard(req.id)
        case "kb-lane":
            await self.app.cancelConfirm()
            await self.app.deleteKanbanLane(req.id)
        default:
            await self.app.cancelConfirm()
        }
        return await self.changed()
    }

    func handleChatShowArch(_ event: EventData) async -> HandlerOutcome {
        await self.app.setShowArchived(!self.app.showArchived)
        return await self.changed()
    }

    func handleChatClearEmpty(_ event: EventData) async -> HandlerOutcome {
        let n = await self.app.emptyDraftCount()
        guard n > 0 else { return await self.changed() }
        await self.app.requestConfirm(ConfirmRequest(
            kind: "empty-drafts", id: "",
            title: n == 1 ? "Clear the empty chat?" : "Clear \(n) empty chats?",
            body: n == 1
                ? "1 conversation with no messages will be deleted. This cannot be undone."
                : "\(n) conversations with no messages will be deleted. This cannot be undone."))
        return await self.changed()
    }

    func handleOutlineToggle(_ event: EventData) async -> HandlerOutcome {
        await self.app.toggleOutline()
        return await self.changed()
    }

    func handleOutlineClose(_ event: EventData) async -> HandlerOutcome {
        await self.app.closeOutline()
        return await self.changed()
    }
}

extension Controller {

    /// The footer actions under a message.
    ///
    /// copy never arrives here — the engine owns `[data-copy]`, so a copy click
    /// reaches no container. the server actions do: the decoded identity names
    /// the conversation and the cut point.
    func handleMessageAction(_ action: MessageActionRoute) async -> HandlerOutcome {
        switch action {
        case .fork(let sessionID, let messageIndex):
            return await forkAt(sessionID, messageIndex: messageIndex)
        case .regenerate(let sessionID, let messageIndex):
            return await regenerateAt(sessionID, messageIndex: messageIndex)
        }
    }

    /// fork-here: open a new chat that keeps the transcript through the clicked
    /// message. the source chat is never touched (see `AppState.forkSession`).
    private func forkAt(_ sessionID: String, messageIndex: Int) async -> HandlerOutcome {
        guard await self.app.forkSession(sessionID, throughMessageAt: messageIndex) != nil else {
            _ = await self.app.hint("Couldn't fork from that message.", kind: "error")
            return await self.changed()
        }
        return await self.changed()
    }

    /// regenerate: re-ask the prompt behind the clicked reply as a new turn.
    ///
    /// the checks run before the turn is spawned so a refusal can toast on this
    /// response; the turn itself is fire-and-forget like a normal send, or the
    /// click's response would wait for the whole streamed reply.
    private func regenerateAt(_ sessionID: String, messageIndex: Int) async -> HandlerOutcome {
        guard await self.app.activeSessionID == sessionID else {
            _ = await self.app.hint("Open that chat to regenerate its reply.", kind: "error")
            return await self.changed()
        }
        guard await !self.app.isTurnActive(sessionID: sessionID) else {
            _ = await self.app.hint("Stop the current response before regenerating.", kind: "error")
            return await self.changed()
        }
        guard let prompt = await self.app.regenerationPrompt(
            sessionID: sessionID, assistantIndex: messageIndex
        ) else {
            _ = await self.app.hint("Couldn't find the prompt for that reply.", kind: "error")
            return await self.changed()
        }
        let pusher = push
        Task {
            await self.app.startRegeneration(
                sessionID: sessionID, prompt: prompt, pusher: pusher
            )
        }
        return await self.changed()
    }
}

extension Controller {

    func wireGroup_workspaces(_ router: EventRouter) {
        wire(router, id: "ws-new", events: [.click]) { event in await self.handleWsNew(event) }
        wire(router, id: "ws-create-form", events: [.submit]) { event in await self.handleWsCreateForm(event) }
        wireFragments(router, id: "ws-name-input", events: [.input]) { event in await self.handleWsNameInput(event) }
        wireFragments(router, id: "ws-path-input", events: [.input]) { event in await self.handleWsPathInput(event) }
        wire(router, id: "ws-cancel", events: [.click]) { event in await self.handleWsCancel(event) }
        wire(router, id: "workspace-list", events: [.click]) { event in await self.handleWorkspaceList(event) }
    }

    func handleWsNew(_ event: EventData) async -> HandlerOutcome {
        await self.app.openWorkspaceCreate(forChat: false)
        return await self.changed()
    }

    func handleWsCreateForm(_ event: EventData) async -> HandlerOutcome {
        let name = event.string("ws-name-input") ?? ""
        let path = event.string("ws-path-input") ?? ""
        return await self.createWorkspace(name: name, path: path)
    }

    func handleWsNameInput(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("ws-name-input", event.string("value") ?? "")
        return []
    }

    func handleWsPathInput(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("ws-path-input", event.string("value") ?? "")
        return []
    }

    func handleWsCancel(_ event: EventData) async -> HandlerOutcome {
        await self.app.closeWorkspaceCreate()
        return await self.changed()
    }

    func handleWorkspaceList(_ event: EventData) async -> HandlerOutcome {
        guard let tid = event.string("targetId") else { return .fragments([]) }
        return await self.workspaceListAction(tid)
    }
}

extension Controller {

    func wireGroup_mcp(_ router: EventRouter) {
        wire(router, id: "mcp-add", events: [.click]) { event in await self.handleMcpAdd(event) }
        wire(router, id: "mcp-cancel", events: [.click]) { event in await self.handleMcpCancel(event) }
        wireFragments(router, id: "mcp-name-input", events: [.input]) { event in await self.handleMcpNameInput(event) }
        wireFragments(router, id: "mcp-command-input", events: [.input]) { event in await self.handleMcpCommandInput(event) }
        wireFragments(router, id: "mcp-args-input", events: [.input]) { event in await self.handleMcpArgsInput(event) }
        wireFragments(router, id: "mcp-env-input", events: [.input]) { event in await self.handleMcpEnvInput(event) }
        wire(router, id: "mcp-form", events: [.submit]) { event in await self.handleMcpForm(event) }
        wire(router, id: "mcp-list", events: [.click]) { event in await self.handleMcpList(event) }
    }

    func handleMcpAdd(_ event: EventData) async -> HandlerOutcome {
        await self.app.openMCPAdd()
        return await self.changed()
    }

    func handleMcpCancel(_ event: EventData) async -> HandlerOutcome {
        await self.app.closeMCPForm()
        return await self.changed()
    }

    func handleMcpNameInput(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("mcp-name-input", event.string("value") ?? "")
        return []
    }

    func handleMcpCommandInput(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("mcp-command-input", event.string("value") ?? "")
        return []
    }

    func handleMcpArgsInput(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("mcp-args-input", event.string("value") ?? "")
        return []
    }

    func handleMcpEnvInput(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("mcp-env-input", event.string("value") ?? "")
        return []
    }

    func handleMcpForm(_ event: EventData) async -> HandlerOutcome {
        return await self.saveMCPServer(
            name: event.string("mcp-name-input") ?? "",
            command: event.string("mcp-command-input") ?? "",
            argsText: event.string("mcp-args-input") ?? "",
            envText: event.string("mcp-env-input") ?? "")
    }

    func handleMcpList(_ event: EventData) async -> HandlerOutcome {
        guard let tid = event.string("targetId") else { return .fragments([]) }
        return await self.mcpListAction(tid)
    }
}

extension Controller {

    func wireGroup_plugins(_ router: EventRouter) {
        wire(router, id: "plugin-toggle", events: [.change]) { event in await self.handlePluginToggle(event) }
        wire(router, id: "plugin-rescan", events: [.click]) { event in await self.handlePluginRescan(event) }
    }

    func handlePluginToggle(_ event: EventData) async -> HandlerOutcome {
        let tid = event.string("targetId") ?? event.string("value") ?? ""
        guard tid.hasPrefix("plgl-") else { return .fragments([]) }
        let name = dec(String(tid.dropFirst("plgl-".count))) ?? ""
        let on = event.checked == true
        await self.app.setPluginEnabled(name, enabled: on)
        return await self.changed()
    }

    func handlePluginRescan(_ event: EventData) async -> HandlerOutcome {
        await self.app.refreshPlugins()
        return await self.changed()
    }
}

extension Controller {

    private func wireSkills(_ router: EventRouter) {
        wireGroup_skills(router)
        // The redacted/interpolated `«redacted:sk-…»` ids stay hand-written
        // (documented escape): they are not static literals the macro can
        // register, and the 4-field input loop reuses one id for each field.
    }

    private func wireChat(_ router: EventRouter) {
        wireGroup_chat(router)
        // `cat-pick` stays hand-written: it is the only literal-id `wire` site
        // in this function, and its `click`/`contextmenu` arms share a body
        // through the string-event overload.
        wire(router, id: "cat-pick", events: Set<String>(["click", "contextmenu"])) { event in
            guard let tid = event.string("targetId") else { return .fragments([]) }
            if event.event == "contextmenu" {
                // Right-click on a category chip opens its edit menu.
                guard tid.hasPrefix("cat-"),
                      let id = dec(String(tid.dropFirst("cat-".count))),
                      await self.app.categoryExists(id)
                else { return .fragments([]) }
                let x = Int(event.string("mouseX") ?? "") ?? 0
                let y = Int(event.string("mouseY") ?? "") ?? 0
                await self.app.openCategoryMenu(id: id, x: x, y: y)
                return await self.changed()
            }
            return await self.categoryAction(tid)
        }
    }

    /// Category chip + add/delete actions above the chat list.
    private func categoryAction(_ tid: String) async -> HandlerOutcome {
        if tid == "cat-all" {
            await app.setActiveCategory("all")
        } else if tid == "cat-unassigned" {
            await app.setActiveCategory("unassigned")
        } else if tid == "cat-add" {
            await app.setAddingCategory(!app.addingCategory)
        } else if tid.hasPrefix("cat-del-") {
            if let id = dec(String(tid.dropFirst("cat-del-".count))) {
                await app.deleteCategory(id)
            }
        } else if tid.hasPrefix("cat-") {
            if let id = dec(String(tid.dropFirst("cat-".count))) {
                await app.setActiveCategory(id)
            }
        }
        return await self.changed()
    }

    /// Chat row “⋮” menu (copy link / rename / pin / archive / duplicate /
    /// delete), the centered delete-confirmation modal, and the archived list
    /// toggle. The context-breakdown pane registers at render time (see
    /// `contextPaneHTML` and `ctxIndicatorHTML`).
    private func wireChatMenu(_ router: EventRouter) {
        wireGroup_chatmenu(router)
    }

    // User-message footer actions (fork-here / regenerate) register at render
    // time in `messageActionsHTML` (`.onAction` on the row), so there is no
    // boot group for them.

    private func newChat() async {
        await app.ensureRuntime()
        // Reuse the current chat when it is still a pristine "New chat":
        // a double-click on + (or pressing + while the fresh chat is already
        // open) used to mint duplicate empty rows. A pristine empty chat is
        // indistinguishable from the one already on screen, so keep it.
        if let activeID = await app.activeSessionID,
           await app.isPristineNewChat(activeID) {
            await app.setActiveSession(activeID)
            return
        }
        // UX-10: do not persist an untouched new chat. Create a client-side
        // draft instead — it only hits the store on the first send.
        let session = Session()
        await app.bindDefaultWorkspace(session.id)
        // the new chat's render is the one that puts the caret in the composer
        // (`data-focus-into`, A16d); a pristine-chat `+` has nothing to patch.
        await app.armComposerFocus()
        await app.setDraftSession(session)
        await app.setActiveSession(session.id)
        _ = await app.hint("New chat.")
    }

    /// a decoded chat-row action: the row body opens its conversation.
    func handleChatRow(_ action: ChatRowAction) async -> HandlerOutcome {
        switch action {
        case .open(let id):
            await app.setActiveSession(id)
            await app.clearPendingDelete()
            return await self.changed()
        }
    }

    private func deleteActiveChat() async {
        guard let id = await app.activeSessionID else { return }
        await app.requestDeleteSession(id)
    }

    func submitChat(text raw: String) async -> HandlerOutcome {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Context-only turns: an empty prompt is allowed when context blocks
        // are attached ("Reply with selection" chips) — the inlined contexts
        // become the message the agent receives (send contexts alone).
        if trimmed.isEmpty {
            if await app.pendingContexts.isEmpty { return .fragments([]) }
        }

        // Builtin slash commands are resolved locally (arc agent webui
        // COMMANDS) before anything else, including while a turn is running.
        if trimmed.hasPrefix("/") {
            // The session the command was typed in, captured before the command
            // runs (`/new` switches to a different one).
            let slashSession = await app.activeSessionID
            if let updates = await handleBuiltinSlashCommand(trimmed) {
                // A builtin runs locally, so there is no turn to consume the
                // draft the way `runTurn` and the queued-send branch do. Left
                // alone, the command stays in the composer and the next Enter
                // runs it a second time — `/help` twice produced two transcript
                // rows in the browser. Same two calls as the queued path, so a
                // trailing input frame (the engine debounces) cannot resurrect
                // the text either.
                if let slashSession {
                    await app.noteSubmittedDraft(trimmed, sessionID: slashSession)
                    await app.storeComposerDraft("", sessionID: slashSession)
                }
                return updates
            }
        }

        // reference `agent/skill_commands.py`: `/skill-name [instruction]` (and
        // stacked `/skill-a /skill-b do X`) expands into the model-facing
        // user message that embeds the full skill bodies. The transcript
        // shows the typed line via `displayText` (reference
        // `_slashDisplayTextOverride` pattern).
        var displayOverride: String? = nil
        var dispatchText = trimmed
        if let expanded = SkillCommands.expandSlashCommand(trimmed) {
            displayOverride = trimmed
            dispatchText = expanded
            await recordSlashSkillUse(trimmed)
        }

        // "Reply with selection" context blocks (reference
        // `_composerTextWithPendingSelections`): inline them as
        // `**Context N:**` + blockquote sections, then clear the chips.
        let withContexts = await app.composeWithPendingContexts(dispatchText)
        await app.clearPendingContexts()

        // arc parity (UX-04): while a turn in THIS chat is running, a
        // submitted message is QUEUED — it shows as a "Queued · N" chip above
        // the composer, runs as its own turn after the current reply, and can
        // be removed before it runs. A message typed in a different chat is
        // not queued: it starts its own concurrent turn (the two runs are
        // independent).
        let sid = await app.activeSessionID ?? ""
        // UX-10: if this chat is still a client-side draft (created by `+` and
        // never sent), persist it to the store on the first send so the
        // conversation survives past this page. A draft that is navigated away
        // from before any send is simply dropped (see setActiveSession).
        if await app.isDraftSession(sid) {
            await app.persistDraftSession(sid)
        }
        if await app.isTurnActive(sessionID: sid) {
            await app.queueSend(withContexts, sessionID: sid)
            // Consume the draft exactly like the direct path does inside
            // `runTurn`: a queued message that leaves its text in the composer
            // is one Enter away from a double send, and the ghost-draft guard
            // needs the same note to keep a trailing input frame (the engine's
            // debounce can land after this clear) from resurrecting it.
            await app.noteSubmittedDraft(trimmed, sessionID: sid)
            await app.storeComposerDraft("", sessionID: sid)
            return await self.changed()
        }
        let pusher = push
        Task {
            await self.app.runTurn(userText: withContexts, pusher: pusher, sessionID: sid, displayText: displayOverride)
        }
        // Sender-side response: clear the composer. The transcript and the turn
        // chrome reach every page through the turn-start push a moment later
        // (runTurn), and the server ships only the regions whose bytes moved — so
        // the sender keeps its scroll and selection instead of a `#main` replace.
        return await self.changed()
    }

    /// Resolve the skill a typed invocation refers to and bump its usage
    /// counter (reference `tools.skill_usage.bump_use`).
    private func recordSlashSkillUse(_ typed: String) async {
        let tokens = typed.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let first = tokens.first,
              let key = SkillCommands.resolveSkillCommandKey(first),
              let info = SkillCommands.getSkillCommands()[key]
        else { return }
        await app.recordSkillEvent(name: info.name, uses: 1)
    }

    /// Append a user message to the active session and persist it (for local
    /// slash-command echoes).
    private func echoUserMessage(_ text: String) async {
        guard let sid = await app.activeSessionID,
              let idx = await app.sessions.firstIndex(where: { $0.id == sid })
        else { return }
        let msg = Message(role: .user, content: text, createdAt: Date())
        await app.appendToSession(idx: idx, message: msg)
    }

    /// Append an assistant note to the active session and persist it (for
    /// local slash-command responses).
    private func pushAssistantNote(_ text: String) async {
        guard let sid = await app.activeSessionID,
              let idx = await app.sessions.firstIndex(where: { $0.id == sid })
        else { return }
        let msg = Message(role: .assistant, content: text, createdAt: Date())
        await app.appendToSession(idx: idx, message: msg)
    }

    /// Local slash-command dispatch. Returns `nil` when the text is not a
    /// recognized builtin (fall through to skill expansion / normal send).
    private func handleBuiltinSlashCommand(_ text: String) async -> HandlerOutcome? {
        let parts = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let nameToken = parts.first else { return nil }
        let name = String(nameToken.dropFirst()).lowercased()
        let args = parts.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespaces)
        let builtins = AppState.slashBuiltins.map { $0.name }
        guard builtins.contains(name) else { return nil }

        // /usage — existing arc-parity toggle, kept verbatim.
        if name == "usage" {
            await app.toggleShowTokenUsage()
            let on = await app.settings.showTokenUsage
            _ = await app.hint(on ? "Token usage on." : "Token usage off.")
            return await self.changed()
        }
        if name == "stop" {
            let sid = await app.activeSessionID ?? ""
            await app.requestStopTurn(sessionID: sid)
            _ = await app.hint("Stopping current response…")
            return await self.changed()
        }
        if name == "new" {
            await self.newChat()
            _ = await app.hint("Started a new chat.")
            return await self.changed()
        }
        if name == "title" {
            if args.isEmpty {
                _ = await app.hint("Usage: /title <new title>", kind: "error")
                return await self.changed()
            }
            let sid = await app.activeSessionID ?? ""
            await app.renameSession(sid, to: args)
            _ = await app.hint("Renamed chat to \(trunc(args, 60)).")
            return await self.changed()
        }
        if name == "workspace" {
            if args.isEmpty {
                _ = await app.hint("Usage: /workspace <name>", kind: "error")
                return await self.changed()
            }
            let workspaces = await app.settings.workspaces
            guard workspaces.contains(where: { $0.name == args }) else {
                _ = await app.hint("No workspace named '\(args)'.", kind: "error")
                return await self.changed()
            }
            await app.setChatWorkspace(args)
            _ = await app.hint("Chat workspace is now '\(args)'.")
            return await self.changed()
        }
        if name == "model" {
            if args.isEmpty {
                _ = await app.hint("Usage: /model <name>", kind: "error")
                return await self.changed()
            }
            let configs = await app.settings.modelConfigs
            guard configs.contains(where: { $0.name == args }) else {
                _ = await app.hint("No model configuration '\(args)'.", kind: "error")
                return await self.changed()
            }
            await app.useModelConfig(args)
            _ = await app.hint("Model '\(trunc(args, 40))'.")
            return await self.changed()
        }
        if name == "theme" {
            if args.isEmpty {
                let names = ArcThemeCatalog.entries.map { $0.id }
                await echoUserMessage(text)
                await pushAssistantNote("Available color schemes:\n\n" + names.map { "  `\($0)`" }.joined(separator: "\n"))
                return await self.changed()
            }
            // Resolve by id first, then by label, case-insensitively.
            let byID = ArcThemeCatalog.entries.first { $0.id.lowercased() == args.lowercased() }
            let byLabel = byID == nil ? ArcThemeCatalog.entries.first { $0.label.lowercased() == args.lowercased() } : nil
            guard let scheme = byID ?? byLabel else {
                _ = await app.hint("No scheme named '\(args)'. Use /theme to list.", kind: "error")
                return await self.changed()
            }
            await app.setColorScheme(scheme.id)
            _ = await app.hint("Theme '\(scheme.label)'.")
            return await self.changed()
        }
        if name == "help" {
            await echoUserMessage(text)
            var lines: [String] = []
            for b in AppState.slashBuiltins {
                let usage = b.arg.map { ($0.hasPrefix("[") || $0.hasPrefix("<")) ? " \($0)" : " <\($0)>" } ?? ""
                lines.append("  /`\(b.name)`\(usage) — \(b.desc)")
            }
            lines.append("")
            lines.append("Any installed skill can also be invoked directly: type `/` and autocomplete, or `/skill-name <instruction>` (stacked skills allowed: `/a /b do X`).")
            await pushAssistantNote("Available slash commands:\n\n" + lines.joined(separator: "\n"))
            return await self.changed()
        }
        if name == "skills" {
            await echoUserMessage(text)
            let q = args.lowercased()
            let skills = await app.skills
            let filtered = q.isEmpty
                ? skills
                : skills.filter {
                    $0.name.lowercased().contains(q) || $0.description.lowercased().contains(q)
                }
            guard !filtered.isEmpty else {
                await pushAssistantNote("No skills matching \"\(args)\".")
                return await self.changed()
            }
            let grouped = Dictionary(grouping: filtered) { ($0.category?.isEmpty == false ? $0.category! : "General") }
            var out: [String] = []
            out.append(q.isEmpty ? "Available skills (\(filtered.count)):\n" : "Skills matching \"\(args)\" (\(filtered.count)):\n")
            for cat in grouped.keys.sorted() {
                out.append("**\(cat)**")
                for skill in grouped[cat]!.sorted(by: { $0.name < $1.name }) {
                    let d = skill.description.count > 80 ? String(skill.description.prefix(80)) + "..." : skill.description
                    out.append("  `\(skill.name)` — \(d)")
                }
                out.append("")
            }
            await pushAssistantNote(out.joined(separator: "\n"))
            return await self.changed()
        }
        if name == "use" {
            guard !args.isEmpty else {
                await pushAssistantNote("Usage: `/use <skill-name>` — forces the agent to consult that skill before its next response.")
                return await self.changed()
            }
            guard let key = SkillCommands.resolveSkillCommandKey(args),
                  let info = SkillCommands.getSkillCommands()[key],
                  let content = try? String(contentsOf: info.skillMDURL, encoding: .utf8)
            else {
                await echoUserMessage(text)
                await pushAssistantNote("No skill named `\(args)`. Use `/skills` to see available skills.")
                return await self.changed()
            }
            await echoUserMessage(text)
            await pushAssistantNote("Next turn: skill `\(info.name)` will be forced.")
            let directive = "[USER OVERRIDE] You MUST follow the skill '\(info.name)' content provided below before responding to the next message."
            let forced = "[FORCED SKILL CONTEXT: \(info.name)]\n\(content)\n[/FORCED SKILL CONTEXT]"
            let sid = await app.activeSessionID ?? ""
            let pusher = push
            Task {
                await self.app.runTurn(
                    userText: directive + "\n\n" + forced + "\n\n" + (args.split(separator: " ", maxSplits: 1).dropFirst().joined(separator: " ")),
                    pusher: pusher, sessionID: sid, displayText: text
                )
            }
            return await self.changed()
        }
        return nil
    }

    private func attachFile(_ path: String) async -> HandlerOutcome {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            _ = await app.hint("Enter a file path to attach.", kind: "error")
            return await self.changed()
        }
        let exists = FileManager.default.fileExists(atPath: NSString(string: trimmed).expandingTildeInPath)
        guard exists else {
            _ = await app.hint("No such file: \(trunc(trimmed, 60))", kind: "error")
            return await self.changed()
        }
        await app.addAttachment(trimmed)
        _ = await app.hint("Attached \(trunc(trimmed, 60))")
        return await self.changed()
    }

    // MARK: Skills

    /// Rewrite the SKILL.md of an existing skill (renaming its directory when
    /// the name changes), mirroring createSkill's file format.
    private func saveSkill(original: String, name: String, category: String, desc: String, content: String) async -> HandlerOutcome {
        guard !name.isEmpty, !desc.isEmpty else {
            _ = await app.hint("Skill needs at least a name and a description.", kind: "error")
            return await self.changed()
        }
        guard let current = await app.skill(named: original) else { return await self.changed() }
        let fm = FileManager.default
        do {
            let oldDir = current.path.deletingLastPathComponent()
            var target = current.path
            if name != original {
                let newDir = oldDir.deletingLastPathComponent().appendingPathComponent(name)
                try fm.moveItem(at: oldDir, to: newDir)
                target = newDir.appendingPathComponent("SKILL.md")
            }
            var frontmatter = "---\nname: \(name)\ndescription: \(desc)\n"
            if !category.isEmpty { frontmatter += "category: \(category)\n" }
            frontmatter += "---\n\n"
            let body = await app.skillBody(content)
            try (frontmatter + body).write(to: target, atomically: true, encoding: .utf8)
        } catch {
            _ = await app.hint("Failed to save skill: \(error)", kind: "error")
            return await self.changed()
        }
        await app.reloadSkills()
        await app.cancelSkillEdit()
        await app.selectSkill(name)
        _ = await app.hint("Skill '\(name)' saved.")
        return await self.changed()
    }

    private func skillListAction(_ tid: String, checked: Bool? = nil) async -> HandlerOutcome {
        if tid.hasPrefix("sk-open-"), let name = dec(String(tid.dropFirst("sk-open-".count))) {
            await self.app.selectSkill(name)
            await self.app.recordSkillEvent(name: name, views: 1)
            return await self.changed()
        }
        if tid.hasPrefix("sk-toggle-"), let name = dec(String(tid.dropFirst("sk-toggle-".count))) {
            await self.app.toggleSkill(name, enable: checked == true)
            return await self.changed()
        }
        if tid.hasPrefix("sk-del-"), let name = dec(String(tid.dropFirst("sk-del-".count))) {
            await self.deleteSkill(name)
            return await self.changed()
        }
        return .fragments([])
    }

    private func createSkill(name: String, desc: String, content: String, category: String = "") async -> HandlerOutcome {
        var errors: [String: String] = [:]
        if name.isEmpty { errors["skill-name-input"] = "Skill needs a name." }
        if desc.isEmpty { errors["skill-desc-input"] = "Skill needs a description." }
        if !errors.isEmpty {
            await self.app.setSkillCreateErrors(errors)
            _ = await self.app.hint("Skill needs at least a name and a description.", kind: "error")
            return await self.changed()
        }
        await self.app.setSkillCreateErrors([:])
        guard let dir = await self.app.skillsDir() else {
            _ = await self.app.hint("No skills directory available.", kind: "error")
            return await self.changed()
        }
        let skillDir = dir.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
            var body = "---\nname: \(name)\ndescription: \(desc)\n"
            if !category.isEmpty { body += "category: \(category)\n" }
            body += "---\n\n\(content)"
            try body.write(to: skillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        } catch {
            _ = await self.app.hint("Failed to create skill: \(error)", kind: "error")
            return await self.changed()
        }
        await self.app.reloadSkills()
        await self.app.setCreateSkill(false)
        await self.app.selectSkill(name)
        _ = await self.app.hint("Skill '\(name)' created.")
        return await self.changed()
    }

    private func deleteSkill(_ name: String) async {
        guard let skill = await app.skill(named: name) else { return }
        // Remove the skill's own directory (SKILL.md lives inside it); a bare
        // file removal would leave an empty folder behind.
        try? FileManager.default.removeItem(at: skill.path.deletingLastPathComponent())
        await app.reloadSkills()
        _ = await app.hint("Skill '\(name)' deleted.")
    }

    // MARK: Profiles

    private func wireProfiles(_ router: EventRouter) {
        wireGroup_profiles(router)
    }

    /// Delete a non-default profile after the confirmation modal is confirmed,
    /// cleaning up session bindings and the profile's skills override.
    private func deleteProfile(_ name: String) async -> HandlerOutcome {
        guard name != "default" else {
            _ = await app.hint("The default profile cannot be deleted.", kind: "error")
            return await self.changed()
        }
        let pm = ProfileManager()
        do {
            try await pm.delete(name: name)
        } catch {
            _ = await app.hint("Failed to delete profile: \(error)", kind: "error")
            return await self.changed()
        }
        await self.app.reloadProfiles()
        await self.app.removeProfileRefs(name)
        _ = await app.hint("Profile '\(name)' deleted.")
        return await self.changed()
    }

    /// Create or update a profile from the profile form (the form doubles as
    /// the edit form; `editingProfile` selects the mode). Model parameters are
    /// configured per model in the model configuration — the profile carries
    /// identity, toolsets, and pinned skills only.
    private func submitProfileForm(
        name: String,
        title: String,
        desc: String,
        contextSkills: [String]? = nil
    ) async -> HandlerOutcome {
        let pm = ProfileManager()
        do {
            if let editName = await self.app.editingProfile {
                guard var p = try await pm.get(name: editName) else {
                    _ = await app.hint("Profile '\(editName)' no longer exists.", kind: "error")
                    return await self.changed()
                }
                p.title = title
                p.description = desc
                p.contextSkills = contextSkills
                try await pm.update(p)
                await self.app.setEditingProfile(nil)
                await app.reloadProfiles()
                await app.selectProfile(p.name)
                _ = await app.hint("Profile '\(p.name)' updated.")
            } else {
                guard !name.isEmpty else {
                    _ = await app.hint("Profile needs a name.", kind: "error")
                    return await self.changed()
                }
                var p = try await pm.create(name: name)
                p.title = title
                p.description = desc
                p.contextSkills = contextSkills
                try await pm.update(p)
                await app.reloadProfiles()
                await app.setCreateProfile(false)
                await app.selectProfile(name)
                _ = await app.hint("Profile '\(name)' created.")
            }
        } catch {
            app.crumb("profile save failed: \(error)")
            _ = await app.hint("Failed to save profile: \(error)", kind: "error")
            return await self.changed()
        }
        return await self.changed()
    }

    // MARK: Tools

    // tools register at render time in `toolsPanel` (`.control(id:on:)` for the
    // row boundary, a typed `ControlBinding` on each `ArcSwitch` for the
    // toolset toggles); there is no boot group to wire.

    // MARK: Tool plugins (Settings)

    private func wirePlugins(_ router: EventRouter) {
        wireGroup_plugins(router)
    }

    // MARK: MCP servers (Settings)

    /// Settings → MCP servers: the `mcp_servers` block of `~/.arc/config.json`.
    /// The row buttons need the server name, so they ride `targetId` from the
    /// `mcp-list` boundary (the form controls carry their own component ids —
    /// `extractFormData` keys the submit payload by their `name`).
    private func wireMCP(_ router: EventRouter) {
        wireGroup_mcp(router)
    }

    private func mcpListAction(_ tid: String) async -> HandlerOutcome {
        if tid.hasPrefix("mcp-test-"), let name = dec(String(tid.dropFirst("mcp-test-".count))) {
            await app.testMCPServer(name)
            return await self.changed()
        }
        if tid.hasPrefix("mcp-edit-"), let name = dec(String(tid.dropFirst("mcp-edit-".count))) {
            await app.openMCPEdit(name)
            return await self.changed()
        }
        if tid.hasPrefix("mcp-del-"), let name = dec(String(tid.dropFirst("mcp-del-".count))) {
            await app.requestConfirm(ConfirmRequest(
                kind: "mcp", id: name, title: "Delete MCP server?",
                body: "“\(name)” will be removed from the server list. Its process stops and the agent loses whatever tools it exposed; nothing inside the server's own directory is touched."))
            return await self.changed()
        }
        return .fragments([])
    }

    private func saveMCPServer(name: String, command: String, argsText: String, envText: String) async -> HandlerOutcome {
        let previous = await app.editingMCPServer
        var previousConfig: MCPServerConfig?
        if let previous { previousConfig = await app.mcpServerConfig(previous) }
        do {
            let planned = try MCPRules.planEntry(
                name: name, command: command, argsText: argsText, envText: envText,
                previousName: previous, previous: previousConfig,
                existingNames: await app.mcpServerNames())
            await app.upsertMCPServer(name: planned.name, config: planned.config, previousName: previous)
            await app.closeMCPForm()
            _ = await app.hint("MCP server '\(planned.name)' saved — press Test to start it and list its tools.")
        } catch let e as MCPRuleError {
            // Re-render exactly what was submitted: the form restores from
            // `formValues`, which the debounced input wire may lag behind.
            await app.storeMCPFormValues(name: name, command: command, argsText: argsText, envText: envText)
            _ = await app.hint(e.description, kind: "error")
        } catch {
            await app.storeMCPFormValues(name: name, command: command, argsText: argsText, envText: envText)
            _ = await app.hint("Could not save the MCP server: \(error)", kind: "error")
        }
        return await self.changed()
    }

    // MARK: Workspaces

    private func wireWorkspaces(_ router: EventRouter) {
        wireGroup_workspaces(router)
    }

    private func workspaceListAction(_ tid: String) async -> HandlerOutcome {
        if tid.hasPrefix("ws-del-"), let name = dec(String(tid.dropFirst("ws-del-".count))) {
            // Confirmed like every other named-thing delete (profiles, chats):
            // the row's ✕ arms the dialog instead of removing the workspace.
            await app.requestConfirm(ConfirmRequest(
                kind: "workspace", id: name, title: "Delete workspace?",
                body: "“\(name)” will be removed from the workspace list. The folder on disk is not touched."))
            return await self.changed()
        }
        return .fragments([])
    }

    private func createWorkspace(name rawName: String, path rawPath: String) async -> HandlerOutcome {
        let existing = await app.workspaceEntries()
        let entry: WorkspaceEntry
        do {
            entry = try WorkspaceRules.planEntry(name: rawName, path: rawPath, existing: existing)
        } catch let e as WorkspaceRuleError {
            // Re-render exactly what was submitted: the form restores from
            // `formValues`, which the debounced input wire may lag behind.
            await app.storeFormValue("ws-name-input", rawName)
            await app.storeFormValue("ws-path-input", rawPath)
            _ = await app.hint(e.description, kind: "error")
            return await self.changed()
        } catch {
            await app.storeFormValue("ws-name-input", rawName)
            await app.storeFormValue("ws-path-input", rawPath)
            _ = await app.hint("Could not add the workspace: \(error)", kind: "error")
            return await self.changed()
        }

        // Intent: the composer flow binds THIS chat (falling back to the
        // default when no chat is open); the panel flow makes the preset the
        // new global default.
        let forChat = await app.workspaceCreateForChat
        let hasChat = (await app.activeSessionID) != nil
        let bindToChat = forChat && hasChat
        await app.addWorkspace(entry, makeDefault: !bindToChat)
        if bindToChat {
            await app.setChatWorkspace(entry.name)
        }
        await app.rebuildAndReload()
        await app.closeWorkspaceCreate()
        await app.clearWorkspaceCreateFields()
        let effect = bindToChat ? "this chat now uses it" : "it is now the default"
        _ = await app.hint("Workspace '\(entry.name)' created at \(entry.path) — \(effect).")
        return await self.changed()
    }

    private func deleteWorkspace(_ name: String) async {
        guard name != "main" else {
            _ = await app.hint("The main workspace cannot be deleted.", kind: "error")
            return
        }
        await app.removeWorkspace(name)
        await app.rebuildAndReload()
        _ = await app.hint("Removed workspace '\(name)'. Its folder was kept on disk.")
    }

    // MARK: Settings — register at render time (no boot group)

}

// The settings surface used to be split across two extensions because the
// file's first settings block was already long. The 24-handler `settings` group
// now registers at render time; the remaining `settings_admin` group keeps its
// explicit registrar, and `wireSettings` wires it. Without that registrar these
// handlers have no registration at all — there is no annotation to fall back on.
extension Controller {

    func wireGroup_settings_admin(_ router: EventRouter) {
        wire(router, id: "storage-edit", events: [.click]) { event in await self.handleStorageEdit(event) }
        wire(router, id: "storage-del", events: [.click]) { event in await self.handleStorageDel(event) }
        wire(router, id: "storage-cancel-edit", events: [.click]) { event in await self.handleStorageCancelEdit(event) }
        wire(router, id: "ap-skills-global", events: [.change]) { event in await self.handleApSkillsGlobal(event) }
        wire(router, id: "ap-profile-global", events: [.change]) { event in await self.handleApProfileGlobal(event) }
        wire(router, id: "ap-skill-locks", events: [.change]) { event in await self.handleApSkillLocks(event) }
        wire(router, id: "ap-profilefile-locks", events: [.change]) { event in await self.handleApProfileFileLocks(event) }
        wire(router, id: "al-max-turns", events: [.change]) { event in await self.handleAlMaxTurns(event) }
        wire(router, id: "al-max-turns-unlimited", events: [.change]) { event in await self.handleAlMaxTurnsUnlimited(event) }
        wire(router, id: "al-tool-cap", events: [.change]) { event in await self.handleAlToolCap(event) }
        wire(router, id: "al-tool-cap-unlimited", events: [.change]) { event in await self.handleAlToolCapUnlimited(event) }
        wire(router, id: "al-turn-duration", events: [.change]) { event in await self.handleAlTurnDuration(event) }
        wire(router, id: "al-turn-duration-unlimited", events: [.change]) { event in await self.handleAlTurnDurationUnlimited(event) }
        wire(router, id: "modelcfg-add-form", events: [.submit]) { event in await self.handleModelCfgAddForm(event) }
        wire(router, id: "modelcfg-list", events: [.click]) { event in await self.handleModelCfgList(event) }
        wire(router, id: "modelcfg-edit-form", events: [.submit]) { event in await self.handleModelCfgEditForm(event) }
        wire(router, id: "mc-edit-cancel", events: [.click]) { event in await self.handleModelCfgEditCancel(event) }
        wire(router, id: "kanban", events: [.click, .submit]) { event in await self.handleKanban(event) }
        wire(router, id: "kb-addcol", events: [.click]) { event in await self.handleKbAddCol(event) }
        wire(router, id: "kb-addlane", events: [.click]) { event in await self.handleKbAddLane(event) }
        wire(router, id: "kb-addcol-form", events: [.submit, .click]) { event in await self.handleKbAddColForm(event) }
        wire(router, id: "kb-addlane-form", events: [.submit, .click]) { event in await self.handleKbAddLaneForm(event) }
        wire(router, id: "kb-lane-ren-form", events: [.submit, .click]) { event in await self.handleKbLaneRenForm(event) }
        wire(router, id: "kb-addboard", events: [.click]) { event in await self.handleKbAddBoard(event) }
        wire(router, id: "kb-board-form", events: [.submit, .click]) { event in await self.handleKbBoardForm(event) }
        wire(router, id: "kb-board-ren-form", events: [.submit, .click]) { event in await self.handleKbBoardRenForm(event) }
        wire(router, id: "kb-addcard-form", events: [.submit, .click]) { event in await self.handleKbAddCardForm(event) }
        wire(router, id: "memory", events: [.click]) { event in await self.handleMemory(event) }
        wire(router, id: "mem-edit", events: [.click]) { event in await self.handleMemEdit(event) }
        wire(router, id: "mem-save-form", events: [.submit, .click]) { event in await self.handleMemSaveForm(event) }
        wire(router, id: "workspace", events: [.click, .custom("upload-complete")]) { event in await self.handleWorkspace(event) }
        wire(router, id: "ws-drop", events: [.custom("upload-complete")]) { event in await self.handleWsDrop(event) }
        wire(router, id: "ws-new-form", events: [.submit, .click]) { event in await self.handleWsNewForm(event) }
        wireFragments(router, id: "mc-name", events: [.input]) { event in await self.handleMcName(event) }
        wireFragments(router, id: "mc-model", events: [.input]) { event in await self.handleMcModel(event) }
        wireFragments(router, id: "mc-provider", events: [.input]) { event in await self.handleMcProvider(event) }
        wireFragments(router, id: "mc-baseurl", events: [.input]) { event in await self.handleMcBaseUrl(event) }
        wireFragments(router, id: "mc-apikey", events: [.input]) { event in await self.handleMcApiKey(event) }
        wireFragments(router, id: "mc-ctx", events: [.input]) { event in await self.handleMcCtx(event) }
        wireFragments(router, id: "mc-maxtok", events: [.input]) { event in await self.handleMcMaxTok(event) }
    }

    /// the storage row's edit control. the row carries `storage-edit-<base64url id>`
    /// as its id, so the handler reads the connection id off `targetId` — the shape
    /// the typed action family replaced, restored when no-webui removed the family.
    func handleStorageEdit(_ event: EventData) async -> HandlerOutcome {
        guard let tid = event.string("targetId"),
              let cid = dec(String(tid.dropFirst("storage-edit-".count))) else { return .fragments([]) }
        await self.app.beginStorageEdit(id: cid)
        return await self.changed()
    }

    /// the storage row's remove control; the confirmation is the row's own hint.
    func handleStorageDel(_ event: EventData) async -> HandlerOutcome {
        guard let tid = event.string("targetId"),
              let cid = dec(String(tid.dropFirst("storage-del-".count))) else { return .fragments([]) }
        await self.app.removeStorageConnection(id: cid)
        _ = await self.app.hint("Tessera storage removed.", kind: "success")
        return await self.changed()
    }

    func handleStorageCancelEdit(_ event: EventData) async -> HandlerOutcome {
        await self.app.cancelStorageEdit()
        return await self.changed()
    }

    func handleApSkillsGlobal(_ event: EventData) async -> HandlerOutcome {
        let on = event.checked == true
        await self.app.updateAgentPowers { $0.skillsManage = on }
        _ = await self.app.hint(
            on ? "Agent can create/edit skills." : "Skill creation/editing locked — only skill_creation / skill_edit while unlocked.",
            kind: "success")
        return await self.changed()
    }

    func handleApProfileGlobal(_ event: EventData) async -> HandlerOutcome {
        let on = event.checked == true
        await self.app.updateAgentPowers { $0.profileEdit = on }
        _ = await self.app.hint(
            on ? "Agent can edit MEMORY/USER/SOUL/AGENTS." : "Profile editing locked — only profile_edit while unlocked.",
            kind: "success")
        return await self.changed()
    }

    func handleApSkillLocks(_ event: EventData) async -> HandlerOutcome {
        let tid = event.string("targetId") ?? event.string("value") ?? ""
        guard tid.hasPrefix("ap-skill-lock-") else { return .fragments([]) }
        let name = String(tid.dropFirst("ap-skill-lock-".count))
        let locked = event.checked == true
        await self.app.updateAgentPowers { cfg in
            if locked {
                if !cfg.lockedSkills.contains(name) { cfg.lockedSkills.append(name) }

            } else {
                cfg.lockedSkills.removeAll { $0 == name }
            }
        }
        return await self.changed()
    }

    func handleApProfileFileLocks(_ event: EventData) async -> HandlerOutcome {
        let tid = event.string("targetId") ?? event.string("value") ?? ""
        guard tid.hasPrefix("ap-profilefile-lock-") else { return .fragments([]) }
        let key = String(tid.dropFirst("ap-profilefile-lock-".count))
        guard ["memory", "user", "soul", "agents"].contains(key) else { return .fragments([]) }
        let locked = event.checked == true
        await self.app.updateAgentPowers { cfg in
            if locked {
                if !cfg.lockedProfileFiles.contains(key) { cfg.lockedProfileFiles.append(key) }
            } else {
                cfg.lockedProfileFiles.removeAll { $0 == key }
            }
        }
        return await self.changed()
    }

    func handleAlMaxTurns(_ event: EventData) async -> HandlerOutcome {
        guard let v = Int(event.string("value") ?? ""), v > 0 else { return .fragments([]) }
        await self.app.setToolIterationLimit(.bounded(v))
        _ = await self.app.hint("Tool iterations per turn set to \(v).", kind: "success")
        return await self.changed()
    }

    func handleAlMaxTurnsUnlimited(_ event: EventData) async -> HandlerOutcome {
        let on = event.checked == true
        if on {
            await self.app.setToolIterationLimit(.unlimited)
            _ = await self.app.hint("Tool iterations are unlimited — a turn runs until the agent finishes.", kind: "success")
        } else {
            let restore = await self.app.settings.lastTurnLimit
            await self.app.setToolIterationLimit(.bounded(restore))
            _ = await self.app.hint("Tool iterations limited to \(restore) per turn.", kind: "success")
        }
        return await self.changed()
    }

    func handleAlToolCap(_ event: EventData) async -> HandlerOutcome {
        guard let v = Int(event.string("value") ?? ""), v > 0 else { return .fragments([]) }
        await self.app.setToolLoopCap(.bounded(v))
        _ = await self.app.hint("Each tool may run \(v) times per turn.", kind: "success")
        return await self.changed()
    }

    func handleAlToolCapUnlimited(_ event: EventData) async -> HandlerOutcome {
        let on = event.checked == true
        if on {
            await self.app.setToolLoopCap(.unlimited)
            _ = await self.app.hint("No per-tool call cap; identical repeats are still caught.", kind: "success")
        } else {
            let restore = await self.app.settings.lastToolCallLimit
            await self.app.setToolLoopCap(.bounded(restore))
            _ = await self.app.hint("Each tool may run \(restore) times per turn.", kind: "success")
        }
        return await self.changed()
    }

    func handleAlTurnDuration(_ event: EventData) async -> HandlerOutcome {
        guard let v = Int(event.string("value") ?? ""), v > 0 else { return .fragments([]) }
        await self.app.setTurnDuration(.bounded(v))
        _ = await self.app.hint("Turns are capped at \(v) seconds.", kind: "success")
        return await self.changed()
    }

    func handleAlTurnDurationUnlimited(_ event: EventData) async -> HandlerOutcome {
        let on = event.checked == true
        if on {
            await self.app.setTurnDuration(.unlimited)
            _ = await self.app.hint("No wall-clock cap on a turn (the default).", kind: "success")
        } else {
            let restore = await self.app.settings.lastTurnDurationSeconds
            await self.app.setTurnDuration(.bounded(restore))
            _ = await self.app.hint("Turns are capped at \(restore) seconds.", kind: "success")
        }
        return await self.changed()
    }

    func handleModelCfgAddForm(_ event: EventData) async -> HandlerOutcome {
        let name = (event.string("mc-name") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let model = (event.string("mc-model") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let provider = (event.string("mc-provider") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let base = (event.string("mc-baseurl") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let key = event.string("mc-apikey") ?? ""
        let ctx = Int((event.string("mc-ctx") ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        let maxtok = Int((event.string("mc-maxtok") ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        let budget = Int((event.string("mc-budget") ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        let rawEffort = (event.string("mc-effort") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effort = rawEffort.isEmpty ? nil : rawEffort
        return await self.addModelConfig(name: name, model: model, provider: provider, baseURL: base, apiKey: key, contextLength: ctx, maxOutputTokens: maxtok, compressionBudget: budget, reasoningEffort: effort)
    }

    func handleModelCfgList(_ event: EventData) async -> HandlerOutcome {
        guard let tid = event.string("targetId") else { return .fragments([]) }
        return await self.modelConfigAction(tid)
    }

    /// The edit form's save. The form's field names are the submit payload keys
    /// the engine builds (`extractFormData` keys by `name`), so a renamed field
    /// silently kills Save — the contract test pins them.
    func handleModelCfgEditForm(_ event: EventData) async -> HandlerOutcome {
        guard let original = await self.app.editingModelConfig else { return .fragments([]) }
        let draft = ModelConfigDraft(
            name: (event.string("mce-name") ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            model: (event.string("mce-model") ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            provider: (event.string("mce-provider") ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: (event.string("mce-baseurl") ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            apiKey: event.string("mce-apikey") ?? "",
            clearAPIKey: event.string("mce-clear-key") != nil,
            contextLength: Int((event.string("mce-ctx") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)),
            maxOutputTokens: Int((event.string("mce-maxtok") ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        )
        if let failure = await self.app.saveModelConfigEdit(originalName: original, draft: draft) {
            _ = await self.app.hint(failure.message, kind: "error")
        } else {
            _ = await self.app.hint("Model configuration saved.")
        }
        return await self.changed()
    }

    func handleModelCfgEditCancel(_ event: EventData) async -> HandlerOutcome {
        await self.app.closeModelConfigEdit()
        return await self.changed()
    }

    func handleKanban(_ event: EventData) async -> HandlerOutcome {
        if event.event == "submit" {
            // both inline-edit forms ride this wire: the column form carries
            // `kb-col-id` + `kb-col-name`, the card form `kb-card-id` +
            // `kb-card-title`, so the pair that is populated names the edit.
            if let cid = event.string("kb-col-id"), !cid.isEmpty,
               let name = event.string("kb-col-name"), !name.isEmpty {
                await self.app.renameKanbanColumn(cid, to: name)
            } else if let cardid = event.string("kb-card-id"), !cardid.isEmpty,
                      let title = event.string("kb-card-title"), !title.isEmpty {
                await self.app.renameKanbanCard(cardid, to: title)
            } else {
                return .fragments([])
            }
            return await self.changed()
        }
        guard let tid = event.string("targetId") else { return .fragments([]) }
        return await self.kanbanAction(tid)
    }

    func handleKbAddCol(_ event: EventData) async -> HandlerOutcome {
        await self.app.setAddingColumn(!self.app.addingColumn)
        return await self.changed()
    }

    func handleKbAddLane(_ event: EventData) async -> HandlerOutcome {
        await self.app.setAddingLane(!self.app.addingLane)
        return await self.changed()
    }

    func handleKbAddColForm(_ event: EventData) async -> HandlerOutcome {
        if event.event == "submit" {
            let name = event.string("kb-addcol-name") ?? ""
            let color = event.string("kb-addcol-color") ?? ""
            await self.app.addKanbanColumn(name: name, color: color)
        } else if event.string("targetId") != "kb-addcol-cancel" {
            // the swatch group is a native radio group (A17) — presentation only.
            return .fragments([])
        }
        // the form is the panel's own, so it closes itself: a submit and a
        // cancel both leave add mode (a stray click on the swatch group returned
        // above, before this line).
        await self.app.setAddingColumn(false)
        return await self.changed()
    }

    func handleKbAddLaneForm(_ event: EventData) async -> HandlerOutcome {
        if event.event == "submit" {
            await self.app.addKanbanLane(named: event.string("kb-addlane-name") ?? "")
        }
        // submit and cancel both leave add mode: the form is the panel's, so
        // closing it is this handler's job — there is no popover to dismiss.
        await self.app.setAddingLane(false)
        return await self.changed()
    }

    func handleKbLaneRenForm(_ event: EventData) async -> HandlerOutcome {
        if event.event == "submit" {
            let id = event.string("kb-lane-ren-id") ?? ""
            await self.app.renameKanbanLane(id, to: event.string("kb-lane-ren-name") ?? "")
        } else if event.string("targetId") != "kb-lane-ren-cancel" {
            return .fragments([])
        } else {
            await self.app.setRenamingLane(nil)
        }
        return await self.changed()
    }

    func handleKbAddBoard(_ event: EventData) async -> HandlerOutcome {
        await self.app.setAddingBoard(!self.app.addingBoard)
        return await self.changed()
    }

    func handleKbBoardForm(_ event: EventData) async -> HandlerOutcome {
        if event.event == "submit" {
            await self.app.addKanbanBoard(name: event.string("kb-board-name") ?? "")
        } else if event.string("targetId") != "kb-board-cancel" {
            return .fragments([])
        } else {
            await self.app.setAddingBoard(false)
        }
        return await self.changed()
    }

    func handleKbBoardRenForm(_ event: EventData) async -> HandlerOutcome {
        if event.event == "submit" {
            let id = event.string("kb-board-ren-id") ?? ""
            await self.app.renameKanbanBoard(id, to: event.string("kb-board-ren-name") ?? "")
        } else if event.string("targetId") != "kb-board-ren-cancel" {
            return .fragments([])
        } else {
            await self.app.setRenamingBoard(nil)
        }
        return await self.changed()
    }

    func handleKbAddCardForm(_ event: EventData) async -> HandlerOutcome {
        if event.event == "submit" {
            let title = event.string("kb-addcard-name") ?? ""
            let col = event.string("kb-addcard-col") ?? ""
            let lane = event.string("kb-addcard-lane")
            await self.app.addKanbanCard(title, in: col, lane: lane)
        } else if event.string("targetId") != "kb-addcard-cancel" {
            return .fragments([])
        } else {
            await self.app.setAddingCard(nil)
        }
        return await self.changed()
    }

    func handleMemory(_ event: EventData) async -> HandlerOutcome {
        guard let tid = event.string("targetId") else { return .fragments([]) }
        if tid.hasPrefix("mem-open-") {
            await self.app.openMemoryDoc(String(tid.dropFirst("mem-open-".count)))
        } else if tid == "mem-edit" {
            await self.app.startMemoryEdit()
        } else {
            return .fragments([])
        }
        return await self.changed()
    }

    func handleMemEdit(_ event: EventData) async -> HandlerOutcome {
        await self.app.startMemoryEdit()
        return await self.changed()
    }

    func handleMemSaveForm(_ event: EventData) async -> HandlerOutcome {
        if event.event == "submit" {
            let key = event.string("mem-key") ?? "memory"
            // The editor renders one textarea per §-delimited entry section
            // (mem-content-0, mem-content-1, …) with a visible separator
            // between them. Reassemble in index order with the canonical
            // "\n§\n" delimiter so the stored file keeps the exact entry
            // shape (view-layer split is display-only).
            let indexed: [(Int, String)] = event.data.compactMap { (k, v) in
                guard k.hasPrefix("mem-content-"), case .string(let s) = v,
                      let i = Int(k.dropFirst("mem-content-".count)) else { return nil }
                return (i, s)
            }.sorted { $0.0 < $1.0 }
            let content = indexed.isEmpty
                ? (event.string("mem-content") ?? "")
                : MemorySections.joinSections(indexed.map(\.1))
            await self.app.saveMemoryDoc(key, content: content)
        } else if event.string("targetId") == "mem-cancel" {
            await self.app.cancelMemoryEdit()
        } else {
            return .fragments([])

        }
        return await self.changed()
    }

    // the dock is an upload zone whose only routing anchor is `workspace` (the
    // collapse tab's click), so its `upload-complete` arrives here: the file is
    // already on disk — the tree cache was cleared by the route — and the server
    // has only to render.
    func handleWorkspace(_ event: EventData) async -> HandlerOutcome {
        if event.event == "upload-complete" { return await self.changed() }
        guard let tid = event.string("targetId") else { return .fragments([]) }
        return await self.workspaceAction(tid)
    }

    /// A workspace-panel upload landed (`data-upload-into` on `#ws-panel`). The
    /// route wrote the file and cleared the tree cache; an HTTP route returns no
    /// `FragmentUpdate`, so the zone's `upload-complete` is the only thing that
    /// repaints the panel. No payload work, one render.
    func handleWsDrop(_ event: EventData) async -> HandlerOutcome {
        return await self.changed()
    }

    func handleWsNewForm(_ event: EventData) async -> HandlerOutcome {
        if event.event == "submit" {
            let name = event.string("ws-new-name") ?? ""
            let kind = event.string("ws-new-kind") ?? "file"
            await self.app.createWorkspaceEntry(name: name, kind: kind)
        } else if event.string("targetId") == "ws-new-cancel" {
            await self.app.setWsNewMode("")
        } else {
            return .fragments([])
        }
        return await self.changed()
    }

    func handleMcName(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("mc-name", event.string("value") ?? "")
        return []
    }

    func handleMcModel(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("mc-model", event.string("value") ?? "")
        return []
    }

    func handleMcProvider(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("mc-provider", event.string("value") ?? "")
        return []
    }

    func handleMcBaseUrl(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("mc-baseurl", event.string("value") ?? "")
        return []
    }

    func handleMcApiKey(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("mc-apikey", event.string("value") ?? "")
        return []
    }

    func handleMcCtx(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("mc-ctx", event.string("value") ?? "")
        return []
    }

    func handleMcMaxTok(_ event: EventData) async -> [FragmentUpdate] {
        await self.app.storeFormValue("mc-maxtok", event.string("value") ?? "")
        return []
    }
}

extension Controller {

    private func wireSettings(_ router: EventRouter) {
        // the `settings` group registers at render time in `settingsMain`'s
        // sections; only `settings_admin` still has a boot group.
        wireGroup_settings_admin(router)
    }

    /// Kanban chip/row/board actions.
    private func kanbanAction(_ tid: String) async -> HandlerOutcome {
        if tid == "kb-addboard" {
            await app.setAddingBoard(!app.addingBoard)
        } else if tid.hasPrefix("kb-sel-"), let id = dec(String(tid.dropFirst("kb-sel-".count))) {
            await app.selectKanbanBoard(id)
        } else if tid.hasPrefix("kb-dboard-"), let id = dec(String(tid.dropFirst("kb-dboard-".count))) {
            // shared centered modal: one click arms, Delete in the dialog fires
            let name = await app.settings.kanbanBoards.first(where: { $0.id == id })?.name ?? "board"
            await app.setRenamingBoard(nil)
            await app.requestConfirm(ConfirmRequest(
                kind: "kb-board", id: id, title: "Delete board?",
                body: "The board \u{201C}\(name)\u{201D}, its columns, and all of its cards will be permanently deleted."))
        } else if tid.hasPrefix("kb-renboard-"), let id = dec(String(tid.dropFirst("kb-renboard-".count))) {
            await app.setRenamingBoard(app.renamingBoardID == id ? nil : id)
        } else if tid.hasPrefix("kb-pdel-"), let id = dec(String(tid.dropFirst("kb-pdel-".count))) {
            await self.armKanbanColumnConfirm(id)
        } else if tid.hasPrefix("kb-bdel-"), let id = dec(String(tid.dropFirst("kb-bdel-".count))) {
            await self.armKanbanColumnConfirm(id)
        } else if tid.hasPrefix("kb-ldel-"), let id = dec(String(tid.dropFirst("kb-ldel-".count))) {
            let lane = await app.settings.kanbanLanes.first(where: { $0.id == id })
            let name = lane?.name ?? "lane"
            await app.requestConfirm(ConfirmRequest(
                kind: "kb-lane", id: id, title: "Delete lane?",
                body: "The lane “\(name)” will be removed. Its cards move to the board's primary lane."))
        } else if tid.hasPrefix("kb-movel-"), let id = dec(String(tid.dropFirst("kb-movel-".count))) {
            await app.moveKanbanCard(id, by: -1)
        } else if tid.hasPrefix("kb-mover-"), let id = dec(String(tid.dropFirst("kb-mover-".count))) {
            await app.moveKanbanCard(id, by: 1)
        } else if tid.hasPrefix("kb-del-"), let id = dec(String(tid.dropFirst("kb-del-".count))) {
            let title = await app.settings.kanbanCards.first(where: { $0.id == id })?.title ?? "card"
            await app.requestConfirm(ConfirmRequest(
                kind: "kb-card", id: id, title: "Delete card?",
                body: "The card \u{201C}\(title)\u{201D} will be permanently deleted."))
        } else if tid == "kb-addlane" {
            await app.addKanbanLane()
        } else if tid.hasPrefix("kb-renlane-"), let id = dec(String(tid.dropFirst("kb-renlane-".count))) {
            await app.setRenamingLane(id)
        } else if tid.hasPrefix("kb-addcard-"),
                  let id = dec(String(tid.dropFirst("kb-addcard-".count))) {
            // "<columnID>|<laneID>" from a lane row; a plain column id from
            // legacy surfaces — both land on the add-card form.
            let parts = id.components(separatedBy: "|")
            if parts.count == 2 {
                await app.setAddingCard(parts[0], lane: parts[1])
            } else {
                await app.setAddingCard(id)
            }
        } else {
            return .fragments([])
        }
        return await self.changed()
    }

    private func armKanbanColumnConfirm(_ id: String) async {
        let col = await app.settings.kanbanColumns.first(where: { $0.id == id })
        let name = col?.name ?? "column"
        let count = await app.settings.kanbanCards.filter { $0.columnID == id }.count
        await app.requestConfirm(ConfirmRequest(
            kind: "kb-column", id: id, title: "Delete column?",
            body: "The column \u{201C}\(name)\u{201D} and its \(count) card\(count == 1 ? "" : "s") will be permanently deleted."))
    }

    /// Right-hand workspace panel actions (dock toggle, create, hidden files,
    /// folder expand/collapse, preview). The ⋮ menu's open state is the
    /// server's one-render latch (`data-open`, A16d); uploads arrive as the
    /// zone's `upload-complete` event, not a click (the `#w-upload` control
    /// retired with A16c — the zone opens the picker from its own surface).
    private func workspaceAction(_ tid: String) async -> HandlerOutcome {
        if tid == "w-dock" {
            // the dock's tab is only on screen while the panel is closed (the
            // sheet hides it on `#ws-panel[data-open]`), so the click can only
            // mean OPEN — and open re-arms the serial, which is what re-ships a
            // panel the engine dismissed (A17).
            await app.openWorkspace()
        } else if tid == "w-close" {
            await app.closeWorkspace()
        } else if tid == "w-new" {
            await app.setWsNewMode("file")
        } else if tid == "w-newfolder" {
            await app.setWsNewMode("folder")
        } else if tid == "w-menu" {
            // the ⋮ is an opener: arm the one-render latch and let the render
            // state `data-open`; the engine's dismiss stack closes it.
            await app.armWsMenu()
        } else if tid == "w-hidden" {
            await app.toggleShowHiddenFiles()
        } else if tid.hasPrefix("w-del-"), let path = dec(String(tid.dropFirst("w-del-".count))) {
            // the hover X: arm the shared confirmation dialog; nothing is
            // deleted until "Delete" is pressed in the modal
            await app.armWorkspaceEntryDelete(path)
        } else if tid.hasPrefix("w-toggle-"), let path = dec(String(tid.dropFirst("w-toggle-".count))) {
            await app.togglePath(path)
        } else if tid.hasPrefix("w-file-"), let path = dec(String(tid.dropFirst("w-file-".count))) {
            await app.openWorkspaceFile(path)
        } else if tid == "w-preview-back" {
            await app.closeWorkspacePreview()
        } else {
            return .fragments([])
        }
        return await self.changed()
    }

    private func addModelConfig(name: String, model: String, provider: String, baseURL: String, apiKey: String, contextLength ctx: Int?, maxOutputTokens maxtok: Int? = nil, compressionBudget: Int? = nil, reasoningEffort: String? = nil) async -> HandlerOutcome {
        guard !name.isEmpty, !model.isEmpty, !baseURL.isEmpty else {
            _ = await app.hint("Name, model and base URL are required.", kind: "error")
            return await self.changed()
        }
        guard AppState.isEndpointURL(baseURL) else {
            _ = await app.hint("Base URL is not a valid URL.", kind: "error")
            return await self.changed()
        }
        let preset = ModelConfigPreset(name: name, model: model, provider: provider.isEmpty ? "custom" : provider, baseURL: baseURL, apiKey: apiKey, contextLength: ctx, maxOutputTokens: maxtok, reasoningEffort: reasoningEffort, compressionBudget: compressionBudget, source: "ui")
        await app.addModelConfig(preset)
        _ = await app.hint("Configuration '\(name)' added.")
        return await self.changed()
    }

    private func modelConfigAction(_ tid: String) async -> HandlerOutcome {
        if tid.hasPrefix("mc-edit-"), let name = dec(String(tid.dropFirst("mc-edit-".count))) {
            await self.app.openModelConfigEdit(name)
        } else if tid.hasPrefix("mc-del-") {
            if let name = dec(String(tid.dropFirst("mc-del-".count))) {
                await self.app.removeModelConfig(name)
                _ = await self.app.hint("Removed configuration '\(name)'.")
            }
        }
        return await self.changed()
    }
}

extension Controller {

    func wireGroup_kanban_agent(_ router: EventRouter) {
        // the page's click actions register at render time in `kanbanAgentPage`
        // (`.onAction` on the `kanban` container); the popover forms' Cancel
        // buttons keep their own wire because each form is a submit boundary the
        // outer container cannot see through.
        wire(router, id: "kba-pop-close", events: [.click]) { event in await self.handleKbaPopClose(event) }
        wire(router, id: "kba-sheet-close", events: [.click]) { event in await self.handleKbaSheetClose(event) }
        wire(router, id: "kba-col-form", events: [.submit]) { event in await self.handleKbaColForm(event) }
        wire(router, id: "kba-newboard-form", events: [.submit]) { event in await self.handleKbaNewBoardForm(event) }
        wire(router, id: "cards-tab", events: [.click]) { event in await self.handleCardsTab(event) }
        wire(router, id: "kba-lane-form", events: [.submit]) { event in await self.handleKbaLaneForm(event) }
        wire(router, id: "kba-card-form", events: [.submit]) { event in await self.handleKbaCardForm(event) }
        wire(router, id: "kba-root-form", events: [.submit]) { event in await self.handleKbaRootForm(event) }
        wire(router, id: "kba-settings-form", events: [.submit]) { event in await self.handleKbaSettings(event) }
        wire(router, id: "kba-sheet", events: [.click]) { event in await self.handleKbaSheet(event) }
    }

    func handleKbaClick(_ action: KanbanAgentAction) async -> HandlerOutcome {
        switch action {
        case .addColumn, .addRow, .addRoot, .settings:
            // the popover latch is keyed by the legacy element id the popovers
            // are rendered under.
            let popover: String
            switch action {
            case .addColumn: popover = "kba-addcol"
            case .addRow: popover = "kba-addrow"
            case .addRoot: popover = "kba-addroot"
            default: popover = "kba-settings"
            }
            await self.app.kbTogglePopover(popover)
        case .selectBoard(let id):
            await self.app.kbSelect(boardID: id)
        case .card(let id):
            await self.app.kbSetSheet(id)
        case .columnPopover(let id):
            await self.app.kbTogglePopover("kba-col-\(enc(id))")
        case .addCard(let columnID, let laneID):
            // the add-card form is addressed by the legacy two-segment key; the
            // action carries the ids themselves so neither one is re-parsed.
            await self.app.kbSetPopover("kba-addcard-\(enc(columnID))-\(enc(laneID))")
        case .deleteLane(let id):
            await self.app.kbArmConfirm(ConfirmRequest(kind: "kba-lane", id: id,
                title: "Delete row?", body: "The row and its lane assignment will be removed. Cards in it are kept and must be re-homed."))
        case .deleteColumn(let id):
            await self.app.kbArmConfirm(ConfirmRequest(kind: "kba-col", id: id,
                title: "Delete column?", body: "The column and its outgoing edges will be permanently deleted."))
        case .deleteEdge(let id):
            await self.app.kbArmConfirm(ConfirmRequest(kind: "kba-edge", id: id,
                title: "Delete edge?", body: "Cards can no longer move along this edge."))
        case .deleteRoot(let id):
            await self.app.kbArmConfirm(ConfirmRequest(kind: "kba-root", id: id,
                title: "Delete root?", body: "The root and its whole card tree will be permanently deleted."))
        case .resumeRoot(let id):
            await self.app.kbArmConfirm(ConfirmRequest(kind: "kba-resume", id: id,
                title: "Resume root?", body: "The root returns to running; the next evaluation receives your resume context."))
        }
        return await self.changed()
    }

    func handleKbaPopClose(_ event: EventData) async -> HandlerOutcome {
        await self.app.kbSetPopover(nil)
        await self.app.kbSetSheet(nil)
        return await self.changed()
    }

    func handleKbaSheetClose(_ event: EventData) async -> HandlerOutcome {
        await self.app.kbSetSheet(nil)
        return await self.changed()
    }

    func handleKbaColForm(_ event: EventData) async -> HandlerOutcome {
        let name = event.string("kba-col-name") ?? ""
        guard !name.isEmpty else { return .fragments([]) }
        let kind = event.string("kba-col-kind") ?? "agentWork"
        await self.app.kbSetPopover(nil)
        await self.app.kbApply { doc in
            var col = KanbanAgent.Column(name: name, kind: .agentWork)
            if let parsed = KanbanAgent.ColumnKind(rawValue: kind) { col.kind = parsed }
            doc.columns.append(col)
            // Rule 4: seed the mandatory ask-the-user edge to the board's
            // humanWait column, so a new column is legal immediately.
            if col.kind != .terminal, let human = doc.columns.first(where: { $0.kind == .humanWait }) {
                doc.edges.append(KanbanAgent.Edge(fromColumnID: col.id, toColumnID: human.id,
                    decision: .policy, policy: .agent, isAskTheUser: true))
            }
        }
        return await self.changed()
    }

    func handleKbaNewBoardForm(_ event: EventData) async -> HandlerOutcome {
        let name = event.string("kba-newboard-name") ?? ""
        guard !name.isEmpty else { return .fragments([]) }
        await self.app.kbSetPopover(nil)
        await self.app.kbCreateBoard(named: name)
        return await self.changed()
    }

    func handleCardsTab(_ event: EventData) async -> HandlerOutcome {
        // Element ids are cards-tab-<board>-<tab>; board ids are slugified
        // (enc) so the suffix after the final "-" is the tab name.
        let tid = event.string("targetId") ?? ""
        guard tid.hasPrefix("cards-tab-") else { return .fragments([]) }
        let rest = tid.dropFirst("cards-tab-".count)
        guard let sep = rest.lastIndex(of: "-") else { return .fragments([]) }
        // The board segment is base64url (enc) — decode it back to the id.
        guard let board = dec(String(rest[..<sep])) else { return .fragments([]) }
        let tab = String(rest[rest.index(after: sep)...])
        guard tab == "board" || tab == "completed" else { return .fragments([]) }
        await self.app.setCardTab(tab, for: board)
        return await self.changed()
    }

    func handleKbaLaneForm(_ event: EventData) async -> HandlerOutcome {
        let name = event.string("kba-lane-name") ?? ""
        guard !name.isEmpty else { return .fragments([]) }
        await self.app.kbSetPopover(nil)
        await self.app.kbApply { doc in
            doc.lanes.append(KanbanAgent.Lane(name: name))
        }
        return await self.changed()
    }

    func handleKbaCardForm(_ event: EventData) async -> HandlerOutcome {
        await self.app.kbSetPopover(nil)
        guard let goal = event.string("kba-card-goal"), !goal.trimmingCharacters(in: .whitespaces).isEmpty,
              let colID = event.string("kba-card-col"), !colID.isEmpty,
              let laneID = event.string("kba-card-lane"), !laneID.isEmpty,
              let rootID = event.string("kba-card-root"), !rootID.isEmpty else {
            if event.string("kba-card-root")?.isEmpty == true {
                await self.app.kbSetError("No roots on this board — add a root first (+ Root).")
            }
            return await self.changed()
        }
        let done = event.string("kba-card-done") ?? ""
        await self.app.kbAddCard(goal: goal, doneCondition: done, columnID: colID, laneID: laneID, rootID: rootID)
        return await self.changed()
    }

    func handleKbaRootForm(_ event: EventData) async -> HandlerOutcome {
        let title = event.string("kba-root-title") ?? ""
        let dod = event.string("kba-root-dod") ?? ""
        let dodOrTitle = dod.isEmpty ? title : dod
        guard !title.isEmpty else { return .fragments([]) }
        await self.app.kbSetPopover(nil)
        let newRoot = KanbanAgent.Root(title: title, definitionOfDone: dodOrTitle, firstCardID: "")
        let firstCard = KanbanAgent.Card(laneID: "", columnID: "",
            readiness: .runnable, goal: title, doneCondition: dodOrTitle, parentID: nil, rootID: newRoot.id)
        // Lane/column placement is fixed inside the mutation; the card is
        // persisted after the doc save by the state helper.
        await self.app.kbCreateRoot(newRoot, firstCard: firstCard)
        return await self.changed()
    }

    func handleKbaSettings(_ event: EventData) async -> HandlerOutcome {
        await self.app.kbSetPopover(nil)
        await self.app.kbApply { doc in
            func int(_ key: String, _ def: Int) -> Int { Int(event.string(key) ?? "") ?? def }
            doc.settings.cycleBudget = int("kba-set-cycle", doc.settings.cycleBudget)
            doc.settings.maxDepth = int("kba-set-depth", doc.settings.maxDepth)
            doc.settings.mintAllowance = int("kba-set-mint", doc.settings.mintAllowance)
            doc.settings.staleMotionTimeoutSeconds = Double(int("kba-set-stale", Int(doc.settings.staleMotionTimeoutSeconds)))
            doc.settings.triageCooldownSeconds = Double(int("kba-set-cool", Int(doc.settings.triageCooldownSeconds)))
        }
        return await self.changed()
    }

    func handleKbaSheet(_ event: EventData) async -> HandlerOutcome {
        if event.string("targetId") == "kba-sheet-close" {
            await self.app.kbSetSheet(nil)
            return await self.changed()
        }
        return .fragments([])
    }
}
