import ArcToolKit
import Foundation
import AsyncHTTPClient
import Logging
import ServiceLifecycle
import SwiftSlash

/// The central agent loop that drives one user turn through the agent.
///
/// ``ArcAgent`` is an **actor** conforming to Swift Service Lifecycle's
/// ``Service`` protocol. All state mutations are serialized by the actor.
/// The HTTP client is created in ``run()`` and torn down after all work
/// completes — no ad-hoc shutdown methods, no resource leaks.
///
/// ## Turn Loop
///
/// 1. Build system prompt (identity, skills index, memory, context files)
/// 2. Build turn context (messages + tool schemas)
/// 3. Call LLM with retry logic and fallback models
/// 4. Parse response — if text, return; if tool_calls, dispatch
/// 5. Append results to history, repeat from step 2
/// 6. Post-turn hooks (memory write, session persistence)
public actor ArcAgent: Service {

    // MARK: - Configuration

    /// Configuration for the agent.
    public struct Configuration: Sendable {
        /// The model to use.
        public var model: String
        /// The provider name.
        public var provider: String
        /// The API base URL.
        public var baseURL: URL
        /// The API key.
        public var apiKey: String
        /// Preflight reachability for `baseURL`.
        ///
        /// When set, `prime()` asks the endpoint for `/models` (memoized per
        /// process by ``EndpointReachability``) and throws
        /// ``LLMError/endpointUnreachable(endpoint:detail:)`` when it does not
        /// answer — a dead base URL then costs one probe instead of a retry
        /// cycle. `nil` (tests, fixtures) skips the check.
        public var endpointProbe: (any EndpointProbing)? = nil
        /// The tool registry (built-ins plus any runtime-discovered plugin
        /// tools; see ``MutableToolRegistry``).
        public var registry: any ToolRegistry
        /// The per-agent dependency slots this agent fills.
        ///
        /// These are the late-bound resources the tool surface captures
        /// (GROUNDZERO slice 6): the session's todo list, the delegation
        /// manager, the session store, the tool-search self-reference. `nil` —
        /// the default — means **adopt the registry's**: a surface built by
        /// ``ArcAgentCore/buildRegistry(…)`` carries the slots its tools were
        /// built with, so the agent fills exactly the ones they read. Pass a
        /// bundle explicitly only when the registry was assembled some other
        /// way and its tools captured a bundle you hold.
        public var toolDependencies: ToolDependencies? = nil
        /// The session store.
        public var sessionStore: SessionStore
        /// The memory provider for persistent memory injection.
        public var memoryProvider: MemoryProvider?
        /// Discovered skills for the skills index.
        public var skills: [Skill]
        /// Maximum iterations per conversation.
        public var maxIterations: Int
        /// Per-tool call cap override (`nil` = default 25).
        /// Mirrors `limits.perToolCalls` in `~/.arc/config.json`.
        public var toolLoopCap: Limit?
        /// Maximum duration per turn in seconds. `0` (or negative) = unlimited —
        /// the default; set a positive value to bound each turn's wall clock.
        public var maxTurnDuration: Int
        /// Whether to persist sessions.
        public var persistSessions: Bool
        /// Whether the stored transcript is restored into the context on the
        /// first turn. `false` = fresh-context mode: the transcript keeps
        /// appending to the store (the job's chat stays complete) but never
        /// re-enters the model's context — each run starts clean. Cron
        /// sessions set this so a recurring job's earlier runs don't leak
        /// into later ones.
        public var restoreHistoryOnStart: Bool
        /// The approval mode for dangerous commands.
        public var approvalMode: ApprovalMode

        /// How flagged commands behave when THIS session is a cron job's
        /// persistent session (`cron-<jobID>`, set by the cron runner).
        /// Binary deny/smart — see ``CronApprovalMode``. Only read when
        /// `isCronSession` is true.
        public var cronMode: CronApprovalMode = .deny

        /// Whether this agent's turns are unattended cron runs. Set by the
        /// cron runner's session construction; NEVER inferred from platform
        /// strings (one job must not taint an unrelated session).
        public var isCronSession: Bool = false

        /// Injected, long-lived approval manager. When set it **replaces** the
        /// agent's own manager — used by surfaces that rebuild the agent per
        /// turn (web UI) so "Allow session"/"Allow always" outlive a single
        /// turn. When nil a fresh manager is built from `approvalMode` and
        /// `alwaysAllowedCommands`.
        public var approvalManager: ApprovalManager?

        /// Commands pre-exempted from approval (persisted allowlist), used
        /// only when `approvalManager` is nil.
        public var alwaysAllowedCommands: [String]
        /// Single query mode. If set, the agent processes one query and exits.
        public var query: String?
        /// Approximate max context tokens before auto-compression.
        public var maxContextTokens: Int
        /// arc-parity auxiliary-model overrides (`auxiliary.<task>`), used
        /// for smart approval, LLM compression, and task routing.
        public var auxiliary: AuxiliaryModelSet

        /// Personality overlay text (`/personality <name>`), appended to the
        /// system prompt as a `## Personality` section. Empty = no overlay.
        public var personalityPrompt: String = ""

        /// SOUL identity block (profile-scoped `SOUL.md`). When non-empty it
        /// *replaces* the hardcoded ARC Agent identity at the top of the system
        /// prompt, mirroring Hermes' `load_soul_md` identity slot. Nil/empty =
        /// default ARC Agent identity. This is the identity slot only — it does
        /// not disable the personality overlay (`personalityPrompt`).
        public var soulMD: String? = nil

        /// Inject the "Finishing the job" task-completion guidance (arc
        /// parity: reference `agent.task_completion_guidance`). Default ON.
        public var taskCompletionGuidance: Bool = true
        /// Inject the "Parallel tool calls" batching guidance (arc parity:
        /// reference `agent.parallel_tool_call_guidance`). Default ON.
        public var parallelToolCallGuidance: Bool = true
        /// Inject tool-aware guidance for memory/session_search/skills tools
        /// (arc parity: reference `agent.tool_aware_guidance`). Default ON.
        public var toolAwareGuidance: Bool = true
        /// Inject the tool-use-enforcement guidance (arc parity: reference
        /// `agent.tool_use_enforcement`), with per-model discipline notes.
        /// Default ON.
        public var toolUseEnforcement: Bool = true

        /// reference micro-compaction (docs/micro-compaction.md): after each
        /// completed turn, absorb one exchange into a rolling summary. Off by
        /// default; enabled via `compression.micro_compact`.
        public var microCompact: MicroCompactConfig = MicroCompactConfig()

        /// Whether the agent may run the automatic compression pass at the top
        /// of each turn loop iteration. Default ON; set false to disable
        /// auto-compression entirely (a manual `/compress` still works).
        public var autoCompression: Bool = true

        /// Agent-powers lockdown gate (skills + profile files). All locks
        /// default to OFF; the running agent installs this into
        /// ``AgentPowers`` at init so tools refuse locked surfaces.
        public var agentPowers: AgentPowersConfig = AgentPowersConfig()

        /// Mixture-of-Agents configuration (reference `moa` config block).
        public var moa: MoAConfig
        /// Tool policy rules for dispatch (reference managed tool scope).
        public var toolPolicy: ToolPolicyConfig = ToolPolicyConfig()
        /// Progressive tool disclosure (reference `tools.tool_search`): which
        /// tools are deferred behind tool_search/tool_describe/tool_call.
        public var toolSearch: ToolSearchConfig = ToolSearchConfig()

        /// Run inline `!`cmd`` blocks in skill content at load time (reference
        /// `skill_preprocessing.py`). Templates are always expanded; this
        /// gates the shell-execution half. Default ON (skills are trusted).
        public var skillInlineCommands: Bool = true

        /// Periodic background review of recent tool calls by an auxiliary
        /// model (reference `background_review`). Default off
        /// (`afterToolCalls: 0` = disabled).
        public var backgroundReview: BackgroundReview.Settings = BackgroundReview.Settings()

        /// Verify work at turn end (reference `verify_on_stop`): evidence nudge
        /// plus an aux verification pass appended to the response.
        public var verifyOnStop: Bool = false

        /// The session ID to restore persisted history from. `nil` starts a
        /// fresh session with a new UUID.
        public var sessionID: String?

        /// Reasoning effort sent to the provider (reference `reasoning_effort`).
        public var reasoningEffort: String?

        /// Sampling temperature (0.0 - 2.0) sent to the provider.
        public var temperature: Double?

        /// Nucleus sampling threshold (0.0 - 1.0) sent to the provider.
        public var topP: Double?

        /// Explicit generation budget (max_tokens); nil = metadata/registry.
        public var maxOutputTokens: Int?

        /// The model's context length in tokens (used to derive the
        /// compression threshold; arc parity: threshold = context / 2).
        /// `nil` falls back to ``maxContextTokens``.
        public var contextLength: Int?

        /// Explicit auto-compression threshold in tokens (per-profile
        /// `context.compression_budget` / `ARC_COMPRESSION_BUDGET`). When set,
        /// this is THE compression limit — single source of truth shared with
        /// the UI's context meter. `nil` = arc-parity default (context/2).
        public var compressionBudget: Int?

        /// Additional API keys for the same endpoint, tried in order when a
        /// key returns 401 (CredentialPool rotation).
        public var fallbackAPIKeys: [String]

        /// Inject project context files (AGENTS.md, .arc.md, CLAUDE.md,
        /// .cursorrules) from the working directory into the system prompt.
        public var injectProjectContext: Bool

        /// Directory scanned for project context files. `nil` = current
        /// working directory (the default for the CLI).
        public var contextDirectory: URL?

        /// The workspace root bound to `WorkspacePath.$root` at every tool
        /// dispatch. `nil` = fall back to the process working directory.
        /// Two agents in one process with different roots see different
        /// resolutions for the same relative path.
        public var workspaceRoot: String?

        /// Initial conversation history seeded once at the start of the first
        /// turn. Applied in the `streamTurn` prelude before the user message is
        /// appended, then cleared so it is never re-applied on a retry or a
        /// second `streamTurn`.
        public var initialHistory: [Message]? = nil

        /// Platform label for the prompt's session line (arc parity).
        public var platformHint: String

        /// Active ARC profile name (`nil` = default). Rendered in the prompt's
        /// active-profile hint (arc parity with Hermes).
        public var profileName: String?

        public init(
            model: String,
            provider: String = "openai",
            baseURL: URL = URL(string: "https://api.openai.com/v1")!,
            apiKey: String,
            endpointProbe: (any EndpointProbing)? = nil,
            registry: any ToolRegistry,
            sessionStore: SessionStore = FileSessionStore(),
            memoryProvider: MemoryProvider? = FileMemoryProvider(),
            skills: [Skill] = [],
            maxIterations: Int = 25,
            toolLoopCap: Limit? = nil,
            maxTurnDuration: Int = 0,
            persistSessions: Bool = true,
            restoreHistoryOnStart: Bool = true,
            approvalMode: ApprovalMode = .manual,
            cronMode: CronApprovalMode = .deny,
            isCronSession: Bool = false,
            approvalManager: ApprovalManager? = nil,
            alwaysAllowedCommands: [String] = [],
            query: String? = nil,
            maxContextTokens: Int = 64_000,
            auxiliary: AuxiliaryModelSet = AuxiliaryModelSet(),
            personalityPrompt: String = "",
            taskCompletionGuidance: Bool = true,
            parallelToolCallGuidance: Bool = true,
            toolAwareGuidance: Bool = true,
            toolUseEnforcement: Bool = true,
            microCompact: MicroCompactConfig = MicroCompactConfig(),
            sessionID: String? = nil,
            contextLength: Int? = nil,
            compressionBudget: Int? = nil,
            fallbackAPIKeys: [String] = [],
            injectProjectContext: Bool = true,
            contextDirectory: URL? = nil,
            workspaceRoot: String? = nil,
            platformHint: String = "cli",
            initialHistory: [Message]? = nil,
            moa: MoAConfig = MoAConfig(),
            toolSearch: ToolSearchConfig = ToolSearchConfig(),
            skillInlineCommands: Bool = true,
            backgroundReview: BackgroundReview.Settings = BackgroundReview.Settings(),
            verifyOnStop: Bool = false,
            autoCompression: Bool = true,
            reasoningEffort: String? = nil,
            temperature: Double? = nil,
            topP: Double? = nil,
            maxOutputTokens: Int? = nil,
            agentPowers: AgentPowersConfig = AgentPowersConfig(),
            mcpServers: [String: MCPServerConfig] = [:],
            disabledToolsets: Set<String> = [],
            disabledTools: Set<String> = [],
            enabledTools: Set<String> = [],
            delegation: DelegationConfig = DelegationConfig(),
            llmClient: (any LLMClient)? = nil,
            contextRecipe: ResolvedContextRecipe? = nil,
            soulMD: String? = nil,
            profileName: String? = nil,
            toolDependencies: ToolDependencies? = nil
        ) {
            self.model = model
            self.provider = provider
            self.baseURL = baseURL
            self.apiKey = apiKey
            self.endpointProbe = endpointProbe
            self.registry = registry
            self.sessionStore = sessionStore
            self.memoryProvider = memoryProvider
            self.skills = skills
            self.maxIterations = maxIterations
            self.toolLoopCap = toolLoopCap
            self.maxTurnDuration = maxTurnDuration
            self.persistSessions = persistSessions
            self.restoreHistoryOnStart = restoreHistoryOnStart
            self.approvalMode = approvalMode
            self.cronMode = cronMode
            self.isCronSession = isCronSession
            self.approvalManager = approvalManager
            self.alwaysAllowedCommands = alwaysAllowedCommands
            self.query = query
            self.maxContextTokens = maxContextTokens
            self.auxiliary = auxiliary
            self.personalityPrompt = personalityPrompt
            self.soulMD = soulMD
            self.taskCompletionGuidance = taskCompletionGuidance
            self.parallelToolCallGuidance = parallelToolCallGuidance
            self.toolAwareGuidance = toolAwareGuidance
            self.toolUseEnforcement = toolUseEnforcement
            self.microCompact = microCompact
            self.agentPowers = agentPowers
            self.sessionID = sessionID
            self.reasoningEffort = reasoningEffort
            self.temperature = temperature
            self.topP = topP
            self.maxOutputTokens = maxOutputTokens
            self.contextLength = contextLength
            self.compressionBudget = compressionBudget
            self.fallbackAPIKeys = fallbackAPIKeys
            self.injectProjectContext = injectProjectContext
            self.contextDirectory = contextDirectory
            self.workspaceRoot = workspaceRoot
            self.platformHint = platformHint
            self.initialHistory = initialHistory
            self.profileName = profileName
            self.moa = moa
            self.toolSearch = toolSearch
            self.skillInlineCommands = skillInlineCommands
            self.backgroundReview = backgroundReview
            self.verifyOnStop = verifyOnStop
            self.autoCompression = autoCompression
            self.mcpServers = mcpServers
            self.disabledToolsets = disabledToolsets
            self.disabledTools = disabledTools
            self.enabledTools = enabledTools
            self.delegation = delegation
            self.llmClient = llmClient
            self.contextRecipe = contextRecipe
            self.toolDependencies = toolDependencies
        }

        /// External MCP servers (reference `mcp_servers`).
        public var mcpServers: [String: MCPServerConfig]

        /// Toolsets to disable for this agent run (reference `--toolsets`).
        public var disabledToolsets: Set<String>

        /// Individual tools removed from this run, on top of the toolset
        /// switch (`tools.disabledTools`).
        public var disabledTools: Set<String>

        /// Individual tools pinned on (`tools.enabledTools`). Beats
        /// ``disabledTools`` for the same name — never a disabled toolset.
        public var enabledTools: Set<String>

        /// The three lists as the one value the schema renderer and dispatch
        /// both read. Built on demand from the fields above so there is no
        /// second copy of the enablement policy to keep in step.
        public var toolEnablement: ToolEnablementConfig {
            ToolEnablementConfig(
                disabledToolsets: disabledToolsets,
                disabledTools: disabledTools,
                enabledTools: enabledTools
            )
        }

        /// Delegation settings (child concurrency, turn budget, timeout).
        public var delegation: DelegationConfig

        /// Optional pre-built LLM client (tests, delegation children).
        /// When set, ``prime()`` uses it instead of building one from the
        /// config's baseURL/apiKey.
        public var llmClient: (any LLMClient)?
    /// Resolved per-session context segment recipe; nil means all-on (default).
    public var contextRecipe: ResolvedContextRecipe?
    }

    // MARK: - State

    private let config: Configuration
    /// The per-agent dependency slots this agent's tools read (GROUNDZERO
    /// slice 6). Resolved at init from the configuration, else from the
    /// registry the tools were built with.
    private let toolDependencies: ToolDependencies
    private var llmClient: (any LLMClient)?
    private var httpClient: HTTPClient?
    private var auxRouter: AuxiliaryModelRouter?
    private var messageHistory: [Message]

    /// Observability/test seam: how many messages are in the live context.
    var contextMessageCount: Int { messageHistory.count }

    /// Observability/test seam: whether the store session is known to
    /// already exist (append path vs create path in persistence).
    var storeSessionKnown: Bool { sessionCreatedInStore }
    private let sessionID: String
    /// How many messages of `messageHistory` have been persisted to the
    /// session store. Reset by a compression rewrite (see
    /// ``commitCompactedHistory(_:)``), otherwise grows across turns.
    private var persistedMessageCount = 0
    /// Set when a compression rewrote the in-memory transcript but the store
    /// rewrite failed: the positional append watermark no longer describes a
    /// stored prefix, so the next persist must rewrite before appending.
    private var pendingStoreRewrite = false
    /// Whether the session metadata event has been created in the store.
    private var sessionCreatedInStore = false
    /// Manual `/title` (reference: applied immediately; survives persistence).
    private var sessionTitle: String = ""
    /// Whether persisted history has been loaded for this session. Guards the
    /// one-shot restore so repeated turns never re-read the store.
    private var sessionRestored = false
    private let retryHandler = RetryHandler(maxRetries: 3, baseDelay: 1.0)
    /// Circuit breaker for the primary LLM endpoint.
    private let circuitBreaker = CircuitBreaker(label: "primary-llm", threshold: 3, resetTimeout: 30)

    /// Local usage ledger (reference usage_pricing/credits parity).
    private let usageLedger = UsageLedger()
    /// Pluggable context engine (reference context_engine; ARC_CONTEXT_ENGINE).
    private let contextEngine: any ContextEngine = ContextEngineRouter.resolve()

    /// Per-turn recovery counters (reference conversation-loop parity).
    private var turnRecoveryState = TurnRecoveryState()
    /// Changed paths observed from terminal-tool evidence during the current
    /// turn (feeds the verify-on-stop nudge).
    private var turnChangedPaths: [String] = []
    /// The session-keyed todo map this agent's surface serves (reference
    /// `todo_tool.py`).
    ///
    /// Not one store per agent: a surface can serve many chats, and a per-turn
    /// agent is minted fresh every turn. The map therefore belongs to the
    /// surface, and this reference exists only for a surface that supplied no
    /// slot of its own (see ``wireToolDependencies()``). The tool resolves the
    /// calling session's store from it at call time.
    private let todoStores = TodoStoreRegistry()
    /// Clarify presenter for this agent's turns (bound to ``ClarifyTool/presenter``
    /// TaskLocal during the turn via ``withSkillContext``).
    private var clarifyPresenter: ClarifyTool.Presenter? = nil
    /// Code-execution host for this agent's turns (bound to
    /// ``ExecuteCodeTool/host`` TaskLocal during the turn via ``withSkillContext``).
    private var codeHost: (@Sendable (String, [String: Any]) async throws -> String)? = nil
    /// Streaming reasoning-tag scrubber (reference `think_scrubber.py`
    /// `StreamingThinkScrubber`). Re-entrant per stream — reset at the top
    /// of every new streamed turn so a hung block from an interrupted prior
    /// stream cannot taint the next turn's output.
    private var streamThinkScrubber = StreamingThinkScrubber()
    /// Tool calls issued in the current turn (background-review cadence).
    private var toolCallsThisTurn = 0
    /// Per-tool usage stats for the current turn (batch trajectories).
    private var turnToolStats: [String: ToolCallStat] = [:]
    /// Guidance from a background review, injected at the start of the next
    /// user turn (reference `background_review`: reviews inject only on issues).
    private var pendingBackgroundGuidance: String?
    /// Rate-limit buckets per route (reference rate_limit_tracker parity).
    private let rateLimitTracker = RateLimitTracker()
    /// Consecutive stale-stream giveups (reference staleness watchdog parity).
    private let staleTracker = StaleStreakTracker()
    /// Per-turn tool loop caps + repeat/synthetic results (reference
    /// tool_guardrails parity).
    private let toolGuardrails: ToolGuardrails
    /// Mixture-of-Agents service (reference moa_loop parity; built from config).
    private var _moaService: MoAService?
    private var moaService: MoAService {
        if let existing = _moaService { return existing }
        let baseProfile = BundledProviders.resolve(config.provider)
        let built = MoAService(config: config.moa, aggregatorModelName: currentModelName) { [weak self] role, apiKey in
            guard let self else { return nil }
            guard let hc = await self.httpClient else { return nil }
            let profile = role.provider.flatMap { BundledProviders.resolve($0) } ?? baseProfile
            guard let profile else { return nil }
            let key = apiKey.isEmpty ? await self.currentAPIKey : apiKey
            return ClientFactory.makeClient(
                profile: profile, model: role.model, apiKey: key, httpClient: hc
            )
        }
        _moaService = built
        return built
    }
    /// Structured logger for diagnostic output.
    private let logger = Logger(label: "com.arc-agent.agent")
    /// Internal (not private) so tests can verify injected-manager adoption.
    let approvalManager: ApprovalManager
    private let delegationManager: DelegationManager
    /// Cached system prompt, rebuilt only when memory or skills change.
    private var cachedSystemPrompt: String?
    /// Version counter for cache invalidation. Incremented when memory or
    /// skills change; the cache is only rebuilt when this version changes.
    private var systemPromptVersion: Int = 0
    private var lastBuiltVersion: Int = -1
    /// Credential pool for 401 rotation (built in ``setupClient``/``run``).
    private var credentialPool: CredentialPool?
    /// The API key the current client was built with.
    private var currentAPIKey: String = ""
    /// The model the current client targets (tracks /model + fallback swaps).
    private var currentModelName: String = ""
    /// Effective reasoning effort for this run (reference `reasoning_effort`).
    private var currentReasoningEffort: String?
    /// Cached token estimate for the tool schemas (static per agent).
    private var toolSchemaTokenEstimate: Int?
    /// Cached ``(builtin, mcp)`` schema-token split for the breakdown pane.
    private var toolSchemaSplitEstimate: (builtin: Int, mcp: Int)?
    /// Warned once that the fixed scaffold alone exceeds the compression
    /// limit — the condition is permanent for the profile, so say it once.
    private var warnedFixedOverheadExceedsLimit = false
    private var warnedOutputReservationExceedsWindow = false
    /// Cached project context files (static per agent/working directory).
    private var contextFilesCache: [(name: String, content: String)]?
    /// Compression cool-down: summary-LLM rate limit parks us until this date.
    private var compressionCooldownUntil: Date?
    /// Anti-thrash: after two consecutive low-savings compressions, suspend
    /// compression for the remainder of the turn.
    private var compressionThrottled = false
    /// Provider-reported prompt tokens of the previous request (real-token
    /// gate — the strongest signal of context pressure when available).
    private var lastRecordedPromptTokens: Int? = nil

    /// Micro-compaction session state (cursor, rolling summary, failure
    /// tracking). Lives across turns; the transcript is the source of truth
    /// for cursor recovery after a restart.
    private var microState = MicroCompactState()
    private var lastTwoCompressionSavings: [Int] = []
    /// Successful big-compression run count — drives head-protection decay
    /// (reference #11996: protect_first_n applies only before the first
    /// compaction) and the feasibility skip.
    private var compressionRuns = 0
    /// Set when a pass records "ineffective" (nothing compressible); the
    /// next pass skips the expensive LLM call if the middle is <10% of the
    /// threshold (reference feasibility skip).
    private var lastCompressionIneffective = false
    /// Mid-turn steering messages, drained before the next LLM request.
    private var pendingSteers: [String] = []
    /// One-shot ``Configuration/initialHistory`` seed, applied before the first
    /// user message and cleared so a retry never re-applies it.
    private var pendingInitialHistory: [Message]?
    /// Cooperative interrupt flag, honored at iteration boundaries.
    private var turnInterrupted = false
    /// The live stream's producer, so a stop can cancel the in-flight request
    /// instead of waiting for the next iteration boundary.
    private var turnTask: Task<Void, Never>?

    // MARK: - Init

    public init(config: Configuration) {
        // Install the lockdown gate so every tool consults the same live
        // config (skills, profile files). AgentPowers is a process-global
        // gate, so only apply a *non-default* powers config here — an agent
        // constructed with default (all-unlocked) powers must not clobber a
        // lockdown active in another session.
        if config.agentPowers != AgentPowersConfig() {
            AgentPowers.configure(config.agentPowers)
        }
        self.config = config
        self.messageHistory = []
        self.sessionID = config.sessionID ?? UUID().uuidString
        self.pendingInitialHistory = config.initialHistory
        // The smart-approval classifier is wired from `wireSmartApproval()`
        // (once the agent's own state is fully initialized). An injected
        // manager (web UI turn loop) replaces the agent-local one entirely —
        // it carries the persisted allowlist and session pre-approvals across
        // turn-scoped agent rebuilds.
        self.approvalManager = config.approvalManager
            ?? ApprovalManager(
                mode: config.approvalMode,
                cronMode: config.cronMode,
                alwaysAllowedCommands: config.alwaysAllowedCommands)
        self.toolGuardrails = ToolGuardrails(limits: .init(loopCap: config.toolLoopCap))
        self.delegationManager = DelegationManager(
            maxChildren: config.delegation.maxConcurrentChildren,
            parentConfiguration: config,
            childMaxTurns: config.delegation.maxTurns,
            childTimeout: config.delegation.defaultTimeout
        )
        // Resolve this agent's dependency slots before any tool can run.
        //
        // The registry carries the slots its tools captured (GROUNDZERO slice
        // 6), so adopting its bundle — rather than inventing a second one — is
        // what makes `todo`'s store and this agent's store the same slot. An
        // explicit bundle in the configuration wins: it is how a surface that
        // assembled its registry another way still names the slots to fill.
        self.toolDependencies = config.toolDependencies
            ?? (config.registry as? any ToolDependencyCarrying)?.toolDependencies
            ?? ToolDependencies()
        wireToolDependencies()
    }

    /// Bind this agent's own resources into the slots its tool surface reads.
    ///
    /// These are the lines that used to read `TodoTool.store = todoStore`,
    /// `DelegateTaskTool.manager = delegationManager` and
    /// `SessionSearchTool.store = config.sessionStore`: the same late binding,
    /// moved from a process global to this agent's slots. Called from `init`,
    /// so a tool can never observe an empty slot this agent owns.
    ///
    /// **The todo slot is filled only when empty.** A surface may serve many
    /// chats and outlive every agent minted over it (the web UI builds one
    /// registry and mints an agent per turn); its `TodoStoreRegistry` holds
    /// each chat's list, and overwriting it here would hand this agent's fresh
    /// empty map to every chat. A surface that supplied its own map keeps it —
    /// that is the whole point of the slot being the surface's, not the
    /// agent's.
    private nonisolated func wireToolDependencies() {
        // fill only an empty slot: a surface that serves many chats owns one
        // session-keyed map for its life, and the per-turn agent minted over it
        // must never replace it (or every other chat loses its list).
        if toolDependencies.todoStores.get() == nil {
            toolDependencies.todoStores.set(todoStores)
        }
        toolDependencies.sessionStore.set(config.sessionStore)
        toolDependencies.delegationManager.set(delegationManager)
        // `tool_search` must search the surface the agent actually dispatches
        // through — the registry it was configured with, which may carry plugin
        // tools the builder had not installed when it filled the slot.
        toolDependencies.toolSearchRegistry.set(config.registry)
    }

    /// Wire the `approval` auxiliary model into smart approval mode.
    ///
    /// Keyed on the manager's own mode, not the configuration's: the web UI
    /// injects a long-lived manager (which may be `.smart` while the turn's
    /// config is not, or the reverse), and the classifier must follow the
    /// policy the gate actually runs under.
    private func wireSmartApproval() async {
        guard await approvalManager.mode == .smart else { return }
        await approvalManager.setClassifier { [weak self] command in
            guard let self else { return nil }
            return await self.classifyApprovalRisk(command)
        }
    }

    /// Register the human-approval presenter for this agent's turns.
    ///
    /// The presenter is consulted for dangerous commands in
    /// ``ApprovalMode/manual`` and suspicious-or-worse commands in
    /// ``ApprovalMode/smart``. It belongs to the renderer: the web UI wires a
    /// permission card, a TUI wires a prompt. Without one the historic
    /// headless behaviour stands — the tool result reports that manual
    /// approval is required. The agent is per-session, so the presenter can
    /// route its request to the right surface.
    public func setApprovalPresenter(_ presenter: ApprovalPresenter?) async {
        await approvalManager.setPresenter(presenter)
    }

    /// Smart-approval risk classification via the `approval` auxiliary model.
    ///
    /// The `approval` task resolves through the aux router: an explicit
    /// override targets that endpoint, and **no override falls back to the main
    /// model** (reference parity). It used to require an explicit override,
    /// which left `classifier == nil` on the default aux configuration — the
    /// reason smart mode fell back to a prompt. Returns nil only when the call
    /// fails or its first word is not a verdict; the manager then fails closed.
    private func classifyApprovalRisk(_ command: String) async -> DangerLevel? {
        guard let router = auxRouter, let hc = httpClient,
              let client = router.makeClient(task: .approval, httpClient: hc) else { return nil }
        let prompt = approvalClassifierPrompt(command)
        do {
            let resp = try await client.complete(
                messages: [Message(role: .user, content: prompt)],
                tools: nil,
                reasoningEffort: nil
            )
            let verdict = (resp.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            logger.debug("approval classifier raw verdict: \(verdict)")
            return parseApprovalVerdict(verdict)
        } catch {
            return nil
        }
    }

    /// End-of-turn verification (reference `verify_on_stop`): an aux pass that
    /// checks whether the work is actually complete/consistent. Fail-open.
    public func runVerificationCheck(lastResponse: String) async -> String? {
        guard let router = auxRouter, let hc = httpClient,
              let client = router.makeClient(task: .verification, httpClient: hc) else {
            return nil
        }
        do {
            // Changed-file evidence (reference filter_non_code_change_paths +
            // verify_on_stop nudge) frames the aux verification pass.
            let nudge = Verification.verifyNudge(changedPaths: turnChangedPaths)
            let prompt = (nudge.isEmpty ? "" : nudge + "\n\n") + """
            The assistant just finished responding to the user. Independently verify \
            the work: is anything claimed but missing, broken, or unverified? \
            If all is well reply "verified". If something needs attention, say \
            exactly what (max 3 sentences).\n\nResponse:\n\(lastResponse)
            """
            let resp = try await client.complete(
                messages: [Message(role: .user, content: prompt)],
                tools: nil,
                reasoningEffort: nil
            )
            let content = (resp.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty, content.lowercased() != "verified" else { return nil }
            return "⚠️ Verify-on-stop: \(content)"
        } catch {
            return nil
        }
    }

    /// Run the standing-goal judge (reference `goal_judge` auxiliary task).
    /// Fail-open: returns nil on any error (caller treats as `continue`).
    public func runGoalJudge(goal: GoalState, lastResponse: String) async -> GoalJudgeResult? {
        guard let router = auxRouter, let hc = httpClient,
              let client = router.makeClient(task: .goalJudge, httpClient: hc) else {
            return nil
        }
        do {
            let resp = try await client.complete(
                messages: [Message(role: .user, content: GoalLoop.judgePrompt(goal: goal, finalResponse: lastResponse))],
                tools: nil,
                reasoningEffort: nil
            )
            return GoalJudgeResult.parse(resp.content ?? "")
        } catch {
            return nil
        }
    }

    /// Build the auxiliary-model router once a client HTTP stack exists.
    private func makeAuxRouter() {
        auxRouter = AuxiliaryModelRouter(
            set: config.auxiliary,
            main: ModelConfig(
                defaultModel: config.model,
                provider: config.provider,
                baseURL: config.baseURL.absoluteString
            ),
            mainAPIKey: config.apiKey
        )
    }

    /// Set up the LLM client for session-host use (without calling `run()`).
    /// The caller owns the HTTPClient lifecycle.
    public func setupClient(httpClient: HTTPClient) async {
        self.httpClient = httpClient
        makeAuxRouter()
        await wireSmartApproval()
        let pool = CredentialPool(credentials: [config.apiKey] + config.fallbackAPIKeys)
        self.credentialPool = pool
        self.currentAPIKey = config.apiKey
        self.currentModelName = config.model
        let resolvedKey = await pool.acquireLease() ?? config.apiKey
        self.llmClient = OpenAICompatibleClient(
            baseURL: config.baseURL,
            apiKey: resolvedKey,
            model: config.model,
            httpClient: httpClient,
            defaultParameters: RequestParameters(
                temperature: config.temperature,
                maxTokens: config.maxOutputTokens,
                topP: config.topP
            )
        )
        // The memory tool's provider is captured at registry construction
        // (`buildRegistry(context:memory:)`), not re-pointed here: a second
        // process-wide assignment is exactly the ambient addressing slice 4
        // deleted. The session-scoped slots (`session_search`, `todo`) are
        // filled once in `init` — per agent, not per process (slice 6).
    }

    /// Replace the LLM client for this agent.
    ///
    /// Lets callers substitute a client built for a specific conversation
    /// (profile model, provider, or a mock in tests) instead of the
    /// configuration-derived default.
    func setClient(_ client: any LLMClient) {
        self.llmClient = client
    }

    /// Inject a system message at the beginning of the conversation.
    /// Used by the session host to inject profile-specific SOUL.md content.
    public func injectSystemMessage(_ content: String) async {
        // Remove any existing system messages with the same prefix
        messageHistory.removeAll { msg in
            msg.role == .system && (msg.content?.hasPrefix("[Profile:") ?? false)
        }
        messageHistory.insert(Message(role: .system, content: "[Profile: \(config.model)]\n\(content)"), at: 0)
        systemPromptVersion += 1
    }

    // MARK: - Service

        /// One-time setup: HTTP client, auth pool, provider client, and tool
    /// wiring. Idempotent — safe to call from `run()` and `streamConversation`.
    public func prime() async throws {
        if httpClient != nil { return }
        // preflight: a base URL that cannot answer must be reported by name
        // before a turn is built on it. Failures are never memoized, so a
        // repaired endpoint works on the very next turn.
        //
        // an injected client (`config.llmClient`) means the transport is decided
        // elsewhere — the URL will never be dialed, so probing it would refuse
        // turns that a stub or a router serves perfectly well.
        if config.llmClient == nil, let probe = config.endpointProbe {
            let endpoint = ProviderEndpoint(
                baseURL: config.baseURL,
                model: config.model,
                provider: config.provider,
                source: .config
            )
            let reachability = await EndpointReachability.shared.result(
                for: endpoint, apiKey: config.apiKey, probe: probe
            )
            if case .unreachable(let detail) = reachability.outcome {
                throw LLMError.endpointUnreachable(
                    endpoint: config.baseURL.absoluteString, detail: detail
                )
            }
        }
        let httpClient = HTTPClient(eventLoopGroupProvider: .singleton)
        self.httpClient = httpClient
        makeAuxRouter()
        await wireSmartApproval()

        // Wire the credential pool (multi-key rotation on 401)
        let pool = CredentialPool(credentials: [config.apiKey] + config.fallbackAPIKeys)
        self.credentialPool = pool
        self.currentAPIKey = config.apiKey
        self.currentModelName = config.model
        self.currentReasoningEffort = config.reasoningEffort
        let resolvedKey = await pool.acquireLease() ?? config.apiKey

        let client = OpenAICompatibleClient(
            baseURL: config.baseURL,
            apiKey: resolvedKey,
            model: config.model,
            httpClient: httpClient,
            // arc parity: always declare a generation budget. Without an
            // explicit max_tokens some OpenAI-compatible servers silently
            // cap output at their default (often 4096), truncating long
            // answers with finish_reason == "length" and no error.
            defaultParameters: RequestParameters(
                maxTokens: config.maxOutputTokens
                    ?? ModelMetadataRegistry.shared.metadata(
                        for: config.model,
                        provider: config.provider
                    ).maxOutputTokens
                    ?? 32_768
            )
        )
        self.llmClient = config.llmClient ?? client

        // Delegation, session-search and todo slots are filled in `init`
        // (`wireToolDependencies()`), against this agent's own manager, store
        // and list — no process global left to assign here.
    }

    /// Tear the HTTP client down (streaming callers own their client).
    public func shutdownHTTPClient() async {
        try? await httpClient?.shutdown()
        httpClient = nil
    }

    public func run() async throws {
        await MCPClientManager.shared.configure(config.mcpServers)
        try await prime()

        do {
            if let q = config.query {
                let response = try await runConversation(message: q)
                print(response)
            } else {
                try await runInteractive()
            }
        } catch {
            // Release the primed client before propagating: the caller (a CLI
            // command or a ServiceGroup) releases this agent on the way out, and
            // an un-shutdown AsyncHTTPClient traps in its deinit.
            await shutdownHTTPClient()
            throw error
        }
        await shutdownHTTPClient()
    }

    /// One-shot execution for delegation children: prime (idempotent), run
    /// the conversation, and return the final response text without
    /// printing. The caller owns teardown (`shutdownHTTPClient()`).
    func runOneShot(query: String) async throws -> String {
        try await prime()
        return try await runConversation(message: query)
    }

    // MARK: - Interactive REPL

    /// Readline handle for async stdin access.
    private let stdinHandle = FileHandle.standardInput

    /// Cross-platform async line reader for interactive stdin. `FileHandle.bytes`
    /// (macOS) is unavailable on Linux; `readLine()` reads fd 0 on both.
    private func arcStdinLines() -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                while let line = readLine() {
                    continuation.yield(line)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }


    /// Run the interactive readline REPL with slash commands.
    private func runInteractive() async throws {
        print("⚡ ARC Agent — interactive mode")
        print("   Type your message, or /quit to exit.")
        print("   Commands: /model, /retry, /help, /compress, /skills, /memory, /session, /tokens, /status, /clear, /tools, /profiles, /quit")
        print("   Prefix with ! to run a shell command directly.\n")
        print("> ", terminator: "")

        for try await input in arcStdinLines() {
            if input.hasPrefix("/") {
                let handled = try await handleSlashCommand(input)
                if handled {
                    print("> ", terminator: "")
                    continue
                } else {
                    break
                }
            }

            // reference `!` shell mode: run the rest as a shell command and show
            // its output without involving the model.
            if input.hasPrefix("!") {
                await runShellPassthrough(String(input.dropFirst()).trimmingCharacters(in: .whitespaces))
                print("> ", terminator: "")
                continue
            }

            let response = try await runConversation(message: input)
            print(response)
            print("")
            print("> ", terminator: "")
        }
    }

    /// Execute a shell command via the sanctioned subprocess runner (reference
    /// bang-shell mode: no model round-trip, output shown verbatim).
    private func runShellPassthrough(_ command: String) async {
        guard !command.isEmpty else {
            print("(empty command)")
            return
        }
        do {
            let shell = Command(absolutePath: Path("/bin/bash"), arguments: ["-c", command])
            let outcome = try await SubprocessRunner.runBytes(shell, timeout: 60)
            if !outcome.stdout.isEmpty {
                print(String(decoding: outcome.stdout, as: UTF8.self), terminator: "")
            }
            if !outcome.stderr.isEmpty {
                print(String(decoding: outcome.stderr, as: UTF8.self), terminator: "")
            }
            if outcome.exitCode != 0 {
                print("[exit \(outcome.exitCode ?? -1)]")
            }
        } catch {
            print("shell error: \(error)")
        }
    }

    /// Handle a slash command. Returns `false` if the command should exit.
    private func handleSlashCommand(_ input: String) async throws -> Bool {
        let parts = input.split(separator: " ", maxSplits: 1).map(String.init)
        let command = parts.first?.lowercased() ?? ""
        let args = parts.count > 1 ? parts[1] : ""

        // Reference event: `command:*` (wildcard subscription).
        await HookBus.shared.emit("command:" + command, [
            "command": .string(command),
            "args": .string(args),
            "platform": .string(config.platformHint),
            "session_id": .string(sessionID),
            "user_id": .string(sessionID),
        ])

        switch command {
        case "/title":
            // Reference § Session Naming: `/title <name>` sets immediately;
            // `/title` shows the current title.
            let title = SessionTitle.sanitized(args)
            if title.isEmpty {
                print(sessionTitle.isEmpty ? "Current title: (none)" : "Current title: \(sessionTitle)")
                print("")
                return true
            }
            sessionTitle = title
            print("Title set. \(sessionCreatedInStore ? "" : "(will be applied when the session is created)")")
            print("")
            return true

        case "/rollback":
            // Reference `/rollback [diff <N> | <N> [<file>]]` (checkpoints doc).
            let root = WorkspacePath.root ?? FileManager.default.currentDirectoryPath
            guard let store = try? CheckpointStore() else {
                print("Checkpoint store unavailable.")
                print("")
                return true
            }
            let list = await store.list(projectPath: root)
            let words = args.split(separator: " ").map(String.init)

            func restoreTurnUndo() async {
                // Reference: rollback also undoes the last conversation turn so
                // the agent's context matches the restored filesystem.
                if messageHistory.count >= 2 {
                    let last = messageHistory[messageHistory.count - 1]
                    if last.role == .assistant {
                        messageHistory.removeLast()
                    }
                    if let lastUser = messageHistory.lastIndex(where: { $0.role == .user }) {
                        messageHistory.removeSubrange(lastUser...)
                    }
                    invalidatePersistWatermark()
                }
                await persistConversationIfNeeded()
            }

            if words.first == "diff" {
                guard words.count > 1, let n = Int(words[1]), list.indices.contains(n - 1) else {
                    print("Usage: /rollback diff <N>")
                    print("")
                    return true
                }
                let stat = await CheckpointMaker.diffStat(checkpoint: list[n - 1], directory: root)
                print(stat.isEmpty ? "No diff — working tree matches that checkpoint." : stat)
                print("")
                return true
            }
            if let n = Int(words.first ?? "") {
                guard list.indices.contains(n - 1) else {
                    print("No checkpoint #\(n) for \(root).")
                    print("")
                    return true
                }
                let checkpoint = list[n - 1]
                if words.count > 1 {
                    let (ok, msg) = await CheckpointMaker.restoreFile(
                        checkpoint: checkpoint, directory: root, file: words[1])
                    print(ok ? msg : "Restore failed: " + msg)
                } else {
                    // Pre-rollback snapshot of the current state so the undo
                    // itself can be undone (reference behavior).
                    _ = await CheckpointGuard.shared.ensure(directory: root, label: "before rollback \(n)")
                    let (ok, msg) = await CheckpointMaker.restore(checkpoint: checkpoint, directory: root)
                    print(ok ? msg : "Restore failed: " + msg)
                    if ok {
                        await restoreTurnUndo()
                    }
                }
                print("")
                return true
            }
            print(await RollbackFormatter.listText(list, root: root))
            print("")
            return true

        case "/quit", "/exit":
            return false

        case "/help":
            print("""
            Available commands:
              /help            — Show this help
              /model <name>    — Switch model (e.g. /model gpt-4o)
              /retry           — Retry the last message
              /compress [focus]— Compress conversation history
              /skills          — List loaded skills
              /memory          — Show the memory block
              /session         — Show the current session ID
              /tokens          — Show estimated token usage
              /status          — Show agent status
              /clear           — Clear conversation history
              /rollback        — List checkpoints; /rollback <N> restores
              /tools           — List available tools
              /profiles        — List agent profiles
              /quit            — Exit
            """)
            print("")
            return true

        case "/model":
            guard !args.isEmpty else {
                print("Usage: /model <model-name>")
                print("")
                return true
            }
            if var client = self.llmClient, let hc = self.httpClient {
                client = OpenAICompatibleClient(
                    baseURL: config.baseURL,
                    apiKey: config.apiKey,
                    model: args,
                    httpClient: hc
                )
                self.llmClient = client
                self.currentModelName = args
            }
            print("Switched to model: \(args)")
            print("")
            return true

        case "/retry":
            if let lastMsg = messageHistory.last, lastMsg.role == .assistant {
                messageHistory.removeLast()
                invalidatePersistWatermark()
            }
            if let lastUserIndex = messageHistory.lastIndex(where: { $0.role == .user }) {
                let lastUserMessage = messageHistory[lastUserIndex].content ?? ""
                let response = try await runConversation(message: lastUserMessage)
                print(response)
                print("")
            } else {
                print("No previous message to retry.")
                print("")
            }
            return true

        case "/compress":
            // reference `/compress [focus]`: run the compression engine with an
            // optional focus topic (prioritised detail) and force=True so a
            // manual request bypasses throttling and the summary cooldown.
            let parts = input.split(separator: " ", maxSplits: 1).map(String.init)
            let focus = parts.count > 1 ? parts[1] : nil
            await autoCompressIfNeeded(focus: focus, force: true)
            print("Compressed: history now \(messageHistory.count) messages.")
            print("")
            return true

        case "/skills":
            if config.skills.isEmpty {
                print("No skills loaded.")
            } else {
                print("Loaded skills:")
                for skill in config.skills {
                    print("  \(skill.name) — \(skill.description.prefix(90))")
                }
            }
            print("")
            return true

        case "/memory":
            do {
                let content = try await config.memoryProvider?.readMemory() ?? ""
                print(content.isEmpty ? "(memory empty)" : content)
            } catch {
                print("memory error: \(error)")
            }
            print("")
            return true

        case "/session":
            print(config.sessionID ?? "(no session ID — a new one is created per run)")
            print("")
            return true

        case "/tokens":
            let historyTokens = tokenCounter.count(
                messageHistory.compactMap(\.content).joined(separator: "\n"),
                model: currentModelName
            )
            let schemas = toolSchemaTokens()
            let systemTokens: Int
            do {
                systemTokens = tokenCounter.count(try await buildSystemPrompt(), model: currentModelName)
            } catch {
                systemTokens = 0
            }
            print("Context estimate: system \(systemTokens) + schemas \(schemas) + history \(historyTokens) tokens")
            print("")
            return true

        case "/status":
            print("Model: \(currentModelName) (\(config.provider))")
            print("Session: \(config.sessionID ?? "(new)")")
            print("Messages: \(messageHistory.count) (persisted: \(persistedMessageCount))")
            print("Skills: \(config.skills.count) loaded")
            print("Toolsets disabled: \(config.disabledToolsets.sorted().isEmpty ? "(none)" : config.disabledToolsets.sorted().joined(separator: ", "))")
            print("")
            return true

        case "/clear":
            messageHistory.removeAll()
            // The transcript is now shorter than the stored one: the next
            // persist must rewrite the session, not append past a stale index.
            invalidatePersistWatermark()
            print("Conversation history cleared.")
            print("")
            return true

        case "/tools":
            print(buildToolsIndex())
            print("")
            return true

        case "/profiles":
            do {
                let manager = ProfileManager()
                let profiles = try await manager.list()
                if profiles.isEmpty {
                    print("No profiles.")
                } else {
                    print("Profiles:")
                    for p in profiles {
                        print("  \(p.name) — \(p.model ?? "(default model)") [\(p.provider ?? "(default provider)")]")
                    }
                }
            } catch {
                print("profile error: \(error)")
            }
            print("")
            return true

        default:
            print("Unknown command: \(command). Type /help for available commands.")
            print("")
            return true
        }
    }

    // MARK: - Conversation

    /// Restore persisted history for this session from the session store.
    ///
    /// One-shot and best-effort: a configured ``Configuration.sessionID``
    /// loads the stored messages into ``messageHistory`` so a restarted
    /// agent continues where it left off. Load failures are logged and the
    /// agent starts fresh — persistence must never fail a turn.
    func restoreSessionIfNeeded() async {
        guard !sessionRestored else { return }
        sessionRestored = true
        guard let sid = config.sessionID else { return }
        // Fresh-context mode (cron): the stored transcript stays in the
        // store — the job's chat keeps every run — but it must not enter
        // this run's context. Only probe existence so later appends hit
        // the existing session instead of trying to create it again.
        if !config.restoreHistoryOnStart {
            do {
                if try await config.sessionStore.get(id: sid) != nil {
                    sessionCreatedInStore = true
                }
                logger.info("fresh-context session \(sid): stored history not restored")
            } catch {
                logger.error("failed to probe session \(sid): \(error)")
            }
            return
        }
        do {
            if let session = try await config.sessionStore.get(id: sid) {
                messageHistory = Self.sanitizeMessages(session.messages)
                persistedMessageCount = messageHistory.count
                pendingStoreRewrite = false
                sessionCreatedInStore = true
                logger.info("restored \(session.messages.count) message(s) for session \(sid)")
            } else {
                logger.info("session \(sid) not found in store; starting fresh")
            }
        } catch {
            logger.error("failed to restore session \(sid): \(error)")
        }
    }

    /// Reset per-turn recovery/interruption state at the start of a turn.
    /// ``turnInterrupted`` is intentionally NOT reset here: an interrupt
    /// request is sticky until a turn boundary consumes it.
    private func resetTurnState() async {
        compressionThrottled = false
        lastTwoCompressionSavings = []
        turnRecoveryState = TurnRecoveryState()
        turnChangedPaths = []
        toolCallsThisTurn = 0
        turnToolStats = [:]
        // Checkpoints: fresh per-turn snapshot scope (once per dir per turn).
        await CheckpointGuard.shared.beginTurn()
    }

    /// Apply the one-shot ``Configuration/initialHistory`` seed, if any.
    ///
    /// Runs in the `streamTurn` prelude before the user message is appended and
    /// clears the pending seed, so a retry or a second turn never re-applies it.
    private func applyInitialHistoryIfNeeded() {
        guard let initial = pendingInitialHistory else { return }
        pendingInitialHistory = nil
        messageHistory.append(contentsOf: initial)
    }

    /// Seed the history of a headless minted agent (context-breakdown pane).
    /// The ``Configuration/initialHistory`` seed only lands in `streamTurn`'s
    /// prelude, which an agent that never turns never reaches. No-op when the
    /// agent already has history — the seed is for empty agents only.
    public func seedHistory(_ messages: [Message]) {
        guard messageHistory.isEmpty, !messages.isEmpty else { return }
        messageHistory.append(contentsOf: messages)
    }

    private func appendUserMessage(_ message: Message) {
        messageHistory.append(message)
    }

    /// Inject a mid-turn steering instruction. Drained before the next LLM
    /// request so the model sees it on this iteration (reference `/steer`
    /// parity). Rendered as a distinct `[steer: …]` user turn.
    func steer(_ message: String) {
        pendingSteers.append(message)
    }

    /// Request cooperative interruption of the current turn. Honored at the
    /// next iteration boundary — in-flight API calls finish first.
    public func interruptTurn() {
        turnInterrupted = true
    }

    /// Cancel the live turn immediately.
    ///
    /// ``interruptTurn()`` is cooperative and only observed at an iteration
    /// boundary; this cancels the stream's producer task, which propagates
    /// through the client stream to the in-flight HTTP read (AsyncHTTPClient
    /// cancels its request on task cancellation). The sticky flag still covers
    /// a stop that arrives before the producer is attached.
    public func cancelTurn() {
        turnInterrupted = true
        turnTask?.cancel()
    }

    /// Drain pending steering messages into the history.
    private func drainSteers() {
        guard !pendingSteers.isEmpty else { return }
        let steers = pendingSteers
        pendingSteers.removeAll()
        for s in steers {
            messageHistory.append(Message(role: .user, content: "[steer: \(s)]"))
        }
    }

    /// Generate a session title in the background via the `title_generation`
    /// auxiliary model (arc parity). No-op when no override is configured
    /// or persistence is off; best-effort by design.
    private func maybeGenerateTitle() async {
        guard config.persistSessions, sessionCreatedInStore else { return }
        guard let router = auxRouter, router.hasOverride(.titleGeneration) else { return }
        guard let hc = httpClient,
              let client = router.makeClient(task: .titleGeneration, httpClient: hc) else { return }
        let recent = messageHistory.suffix(6).compactMap { $0.content }.joined(separator: "\n")
        guard !recent.isEmpty else { return }
        let prompt = "Generate a short title (max 6 words) for this conversation:\n\n\(recent)"
        do {
            let resp = try await client.complete(
                messages: [Message(role: .user, content: prompt)],
                tools: nil,
                reasoningEffort: nil
            )
            guard let title = resp.content?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty, title.count <= 60 else { return }
            if var session = try? await config.sessionStore.get(id: sessionID) {
                // The session may have been deleted while the title request
                // was in flight; updating it would republish a non-deleted
                // meta over the terminal one and resurrect the chat.
                guard session.deleted != true else { return }
                session.title = (session.title?.isEmpty == false ? session.title : title)
                try? await config.sessionStore.update(session)
            }
        } catch {
            logger.debug("title generation failed: \(error)")
        }
    }

    /// Run a single conversation turn with the given user message.
    func runConversation(message: String) async throws -> String {
        try await withSkillContext {
            guard let llmClient else {
                return "Error: Agent not started. Call run() first."
            }

            // Sticky interrupt: a queued interrupt cancels this turn before any
            // work (including restore) happens.
            if turnInterrupted {
                turnInterrupted = false
                return "Interrupted by user."
            }

            await restoreSessionIfNeeded()
            await resetTurnState()
            let composed = await self.composeUserContent(self.effectiveUserText(message))
            messageHistory.append(Message(role: .user, content: composed, apiContent: composed))

            let response = try await runTurnLoop(client: llmClient)

            // Reference event: `agent:end` fires once per turn.
            let endMessage = String((messageHistory.last { $0.role == Message.Role.user })?.content ?? "").prefix(500)
            let endResponse = String(response).prefix(500)
            await HookBus.shared.emit("agent:end", [
                "session_id": .string(sessionID),
                "platform": .string(config.platformHint),
                "message": .string(String(endMessage)),
                "response": .string(String(endResponse)),
            ])

            await persistConversationIfNeeded()

            // arc parity (docs/micro-compaction.md): after each completed turn,
            // absorb the oldest un-absorbed exchange into the rolling summary.
            // Best-effort — a failure leaves the transcript unchanged and the
            // turn standing; the user's messages are never touched.
            await maybeMicroCompact()

            // arc parity: background title generation via the auxiliary router.
            Task { await self.maybeGenerateTitle() }

            // Verify-on-stop (reference `verify_on_stop`): evidence nudge first,
            // then the aux verification pass; both appended when enabled.
            if config.verifyOnStop,
               let verification = await runVerificationCheck(lastResponse: response) {
                return response + "\n\n" + verification
            }

            return response
        }
    }

    // MARK: - Batch processing (reference `batch_runner.py`)

    /// Tool index text for the ShareGPT trajectory system preamble.
    public func toolsIndexText() async -> String {
        config.registry.allTools
            .filter { ToolEnablement.isEnabled(tool: $0.name, toolset: $0.toolset, config: config.toolEnablement) }
            .map { "\($0.name): \($0.description)" }
            .joined(separator: "\n")
    }

    /// Run one prompt to completion for batch/trajectory export: primes the
    /// runtime, runs the normal turn loop, and returns the full history plus
    /// per-tool stats. No session persistence — trajectories belong to the
    /// batch runner, not the session archive.
    public func runForBatch(prompt: String) async throws -> BatchTurnResult {
        try await withSkillContext {
            try await prime()
        }
        _ = try await runConversation(message: prompt)
        let lastAssistant = messageHistory.last { $0.role == .assistant }
        let terminalReason = lastAssistant?.terminalReason
            ?? (messageHistory.last?.role == .tool ? "max_iterations" : nil)
        return BatchTurnResult(
            messages: messageHistory,
            toolStats: turnToolStats,
            terminalReason: terminalReason
        )
    }

    /// Prepend pending background-review guidance to the next user turn
    /// (consumed once; reviews inject only when they found an issue).
    private func effectiveUserText(_ message: String) -> String {
        guard let guidance = pendingBackgroundGuidance else { return message }
        pendingBackgroundGuidance = nil
        return guidance + "\n\n" + message
    }

    /// Run `body` with the skill-context TaskLocals anchored to this agent's
    /// session (reference skill_preprocessing needs the session for `${ARC_SESSION_ID}`).
    /// Register the UI's clarify presenter for this agent's turns.
    ///
    /// The presenter is bound to ``ClarifyTool/presenter`` inside
    /// ``withSkillContext``, so a parallel tool batch dispatched by this agent
    /// resolves *its own* presenter rather than a sibling agent's.
    public func setClarifyPresenter(_ presenter: ClarifyTool.Presenter?) async {
        self.clarifyPresenter = presenter
    }

    /// Register the host tool-executor closure for this agent's turns.
    ///
    /// The host is bound to ``ExecuteCodeTool/host`` inside
    /// ``withSkillContext``, so host tools reach the surface that spawned the
    /// turn. `nil` = no host: `execute_code` runs unhosted.
    public func setCodeHost(_ host: (@Sendable (String, [String: Any]) async throws -> String)?) async {
        self.codeHost = host
    }

    private func withSkillContext<T>(
        _ body: () async throws -> T
    ) async rethrows -> T {
        try await SkillContext.$sessionID.withValue(config.sessionID ?? "") {
            try await SkillContext.$allowInlineCommands.withValue(config.skillInlineCommands) {
                // bind the per-turn presenters so any tool dispatched inside
                // this turn (including parallel tool batches) sees its own
                // agent's presenter, not a sibling's.
                try await ClarifyTool.$presenter.withValue(clarifyPresenter) {
                    try await ExecuteCodeTool.$host.withValue(codeHost) {
                        try await body()
                    }
                }
            }
        }
    }

    /// Compose the API-bound user content for a turn: the clean message plus
    /// optional memory-provider recall (reference `turn_context` external-memory
    /// prefetch). Trivial prompts are skipped; recall is wrapped in the
    /// fenced `<memory-context>` block with the system note. Best-effort —
    /// a missing/stuck provider never blocks the turn.
    private func composeUserContent(_ message: String) async -> String {
        guard !MemoryRecall.isTrivialPrompt(message) else { return message }
        guard let provider = config.memoryProvider else { return message }
        let raw = await MemoryRecall.prefetchWithTimeout {
            try await provider.prefetch(query: message)
        }
        guard let block = MemoryManager.recallBlock(raw) else { return message }
        return message + "\n\n" + block
    }

    /// Persist any messages not yet stored for this session.
    ///
    /// The first persist creates the session (metadata + messages in one
    /// event batch); later turns append new messages and bump the metadata.
    /// Storage failures are logged but never fail the turn — the agent and
    /// the conversation must stay alive even if a server is briefly down.
    private func persistConversationIfNeeded() async {
        let store = config.sessionStore
        guard config.persistSessions else { return }
        // A compression rewrote the transcript and its store write failed:
        // the positional watermark no longer describes a stored prefix, so
        // retry the full rewrite before appending anything.
        if pendingStoreRewrite {
            if await commitCompactedHistory(messageHistory) {
                pendingStoreRewrite = false
            }
            return
        }
        guard messageHistory.count > persistedMessageCount else { return }
        let history = messageHistory
        let newMessages = Array(history[persistedMessageCount...])
        guard !newMessages.isEmpty else { return }

        // The watermark advances only for messages that actually landed.
        // Advancing it up front would silently drop a slice on a transient
        // store failure (and, if the initial create fails, orphan the whole
        // conversation — later appends would target a session that was
        // never created).
        var persisted = 0
        do {
            if !sessionCreatedInStore {
                try await store.create(Session(
                    id: sessionID,
                    createdAt: Date(),
                    updatedAt: Date(),
                    model: config.model,
                    provider: config.provider,
                    title: sessionTitle.isEmpty ? nil : SessionTitle.sanitized(sessionTitle),
                    messages: newMessages,
                    source: "cli",
                    workspaceKey: WorkspacePath.root
                ))
                sessionCreatedInStore = true
            } else {
                for message in newMessages {
                    try await store.appendMessage(sessionID: sessionID, message: message)
                    persisted += 1
                }
            }
            persistedMessageCount = history.count
            logger.info("persisted \(persisted) message(s) to session store")
        } catch {
            // Resume where the last successful write left off: the next call
            // re-attempts only the messages that never landed (no gaps, no
            // duplicates — the stores do not dedupe).
            persistedMessageCount += persisted
            logger.error("failed to persist conversation to session store: \(error)")
        }
    }

    // MARK: - Token Counting

    /// Calibrated token counter for estimating context usage.
    private let tokenCounter = TokenCounter()

    /// Estimate the token count of the FULL request: system prompt (cached),
    /// conversation history, and tool schemas. The old history-only estimate
    /// hid a whole scaffold of tokens and under-fired compression.
    private func estimateRequestTokens() async -> Int {
        tokenCounter.count(messages: messageHistory, model: config.model)
            + (await fixedOverheadTokens())
    }

    /// Tokens no compression pass can reclaim: the system prompt (cached) and
    /// the tool schemas. Compression budgets the history against what is left
    /// of the request limit once these are accounted for.
    private func fixedOverheadTokens() async -> Int {
        var total = 0
        if let prompt = cachedSystemPrompt {
            total += tokenCounter.count(prompt, model: config.model)
        } else if let prompt = try? await buildSystemPrompt() {
            total += tokenCounter.count(prompt, model: config.model)
        }
        total += toolSchemaTokens()
        return total
    }

    /// Token estimate for the request *scaffold* — system prompt (cached or
    /// built) plus tool schemas — without any message history. This is the
    /// complement of a messages-only estimate: UIs that fall back to a
    /// heuristic when no provider usage has been recorded yet can add this so
    /// the meter reflects everything the model will actually receive.
    public func estimateScaffoldTokens() async -> Int {
        var total = toolSchemaTokens()
        if let prompt = cachedSystemPrompt {
            total += tokenCounter.count(prompt, model: config.model)
        } else if let prompt = try? await buildSystemPrompt() {
            total += tokenCounter.count(prompt, model: config.model)
        }
        return total
    }

    // MARK: Context breakdown (web UI pane)

    /// One row of the context-breakdown pane.
    public struct ContextBreakdownPart: Sendable, Equatable {
        public var label: String
        public var tokens: Int
        /// Short preview or note (e.g. the message text head).
        public var detail: String?
        public init(label: String, tokens: Int, detail: String? = nil) {
            self.label = label
            self.tokens = tokens
            self.detail = detail
        }
    }

    /// What the next request would look like, decomposed. `scaffold` lists
    /// the fixed parts no compression can reclaim; `history` aggregates the
    /// compressible message history by role; `largestMessages` names the top
    /// individual contributors. Totals use the same estimator as
    /// ``estimateRequestTokens`` (chars/4 + 60 per message) so the rows sum
    /// to the number the compression gate acts on.
    public struct ContextBreakdown: Sendable {
        public var scaffold: [ContextBreakdownPart]
        public var history: [ContextBreakdownPart]
        public var largestMessages: [ContextBreakdownPart]
        public var totalTokens: Int
        public var contextLength: Int
        public var threshold: Int
    }

    /// Decompose the pending request: scaffold (system prompt + tool
    /// schemas), history by role, and the largest individual messages. Pure
    /// accounting — no request is sent.
    public func contextBreakdown() async -> ContextBreakdown {
        let model = config.model
        func count(_ text: String) -> Int { tokenCounter.count(text, model: model) }

        var scaffold: [ContextBreakdownPart] = []
        let prompt: String?
        if let cached = cachedSystemPrompt {
            prompt = cached
        } else {
            prompt = try? await buildSystemPrompt()
        }

        // Hermes parity (`agent/context_breakdown.py`): pull the skills index,
        // memory, and rules blocks out of the prompt so each gets its own row
        // instead of hiding inside "System prompt". `_SKILLS_BLOCK_RE` is the
        // reference pattern; here the sections are line-delimited `## ` blocks.
        var remainder = prompt
        var rulesTokens = 0, skillsTokens = 0, memoryTokens = 0
        if var p = prompt {
            let sections = Self.splitPromptSections(p, headers: [
                "## Workspace & Project Context",
                "## Skills (mandatory)",
                "## Memory (Your Persistent Notes)",
                "## User Profile",
            ])
            let rules = sections["## Workspace & Project Context"] ?? ""
            let skills = sections["## Skills (mandatory)"] ?? ""
            let memory = (sections["## Memory (Your Persistent Notes)"] ?? "")
                + "\n\n" + (sections["## User Profile"] ?? "")
            rulesTokens = rules.isEmpty ? 0 : count(rules)
            skillsTokens = skills.isEmpty ? 0 : count(skills)
            memoryTokens = memory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? 0 : count(memory)
            p = sections["__remainder__"] ?? p
            remainder = p
        }

        // Tool schemas split by source (reference `_split_tools`): builtin
        // toolsets vs MCP. MCP tools usually defer, so their wire cost is the
        // manifest slice inside `tool_search` — attributed by manifest diff.
        let split = toolSchemaTokensSplit()

        if let remainder, !remainder.isEmpty {
            scaffold.append(ContextBreakdownPart(label: "System prompt", tokens: count(remainder)))
        }
        if split.builtin > 0 {
            scaffold.append(ContextBreakdownPart(label: "Tool schemas", tokens: split.builtin))
        }
        if rulesTokens > 0 {
            scaffold.append(ContextBreakdownPart(label: "Rules (context files)", tokens: rulesTokens))
        }
        if skillsTokens > 0 {
            scaffold.append(ContextBreakdownPart(label: "Skills index", tokens: skillsTokens))
        }
        if split.mcp > 0 {
            scaffold.append(ContextBreakdownPart(label: "MCP tools", tokens: split.mcp))
        }
        if memoryTokens > 0 {
            scaffold.append(ContextBreakdownPart(label: "Memory", tokens: memoryTokens))
        }

        // History aggregated by role. Reasoning is counted separately: it
        // rides assistant messages but is its own lever (provider-side
        // reasoning is not re-sent; this is the stored text we do send).
        var byRole: [Message.Role: Int] = [:]
        var reasoningTokens = 0
        var perMessage: [(role: Message.Role, tokens: Int, preview: String)] = []
        for m in messageHistory {
            var tokens = 60 // per-message overhead, same as the estimator
            if let content = m.content { tokens += count(content) }
            if let reasoning = m.reasoning, !reasoning.isEmpty {
                let r = count(reasoning)
                tokens += r
                reasoningTokens += r
            }
            byRole[m.role, default: 0] += tokens
            let preview = (m.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            perMessage.append((m.role, tokens, String(preview.prefix(80))))
        }

        var history: [ContextBreakdownPart] = []
        let roleLabels: [(Message.Role, String)] = [
            (.system, "System messages"),
            (.user, "User messages"),
            (.assistant, "Assistant messages"),
            (.tool, "Tool results"),
        ]
        for (role, label) in roleLabels where byRole[role] != nil {
            history.append(ContextBreakdownPart(label: label, tokens: byRole[role]!))
        }
        if reasoningTokens > 0 {
            history.append(ContextBreakdownPart(label: "Stored reasoning", tokens: reasoningTokens))
        }

        let largest = perMessage
            .sorted { $0.tokens > $1.tokens }
            .prefix(8)
            .map { pm in
                ContextBreakdownPart(
                    label: roleLabels.first(where: { $0.0 == pm.role })?.1 ?? "message",
                    tokens: pm.tokens,
                    detail: pm.preview.isEmpty ? nil : pm.preview
                )
            }

        return ContextBreakdown(
            scaffold: scaffold,
            history: history,
            largestMessages: largest,
            totalTokens: await estimateRequestTokens(),
            contextLength: config.contextLength ?? config.maxContextTokens,
            threshold: effectiveContextLimit()
        )
    }

    /// Effective compression threshold. Order: explicit ``Configuration/compressionBudget``
    /// (per-profile budget — the same value the UI meter shows), else 50% of
    /// the model context length when known (arc parity), else ``maxContextTokens``.
    ///
    /// The provider reserves ``Configuration/maxOutputTokens`` of the same
    /// window for the completion, so the usable *input* budget is the window
    /// minus that reservation; a threshold computed against the raw window can
    /// never be reached when the reservation is large (the request hits the
    /// provider limit first). When the base threshold meets or exceeds the
    /// usable window it is clamped to 85% of it, so compaction always fires
    /// before the provider rejects the request.
    nonisolated func effectiveContextLimit() -> Int {
        let base: Int
        if let budget = config.compressionBudget, budget > 0 {
            base = budget
        } else if let ctx = config.contextLength, ctx > 0 {
            base = ctx / 2
        } else {
            base = config.maxContextTokens
        }
        let window = config.contextLength ?? config.maxContextTokens
        guard let reserved = config.maxOutputTokens, reserved > 0 else { return base }
        let usable = window - reserved
        guard usable > 0 else { return max(1, base / 2) }
        return base >= usable ? max(1, usable * 85 / 100) : base
    }

    /// The inverted-reservation check: `maxOutputTokens` ≥ the context window
    /// means the output reservation consumes the entire window — the
    /// effective limit falls into the collapsed half-budget fallback and
    /// every compression decision plans against a nonsense threshold. Uses
    /// the same window derivation as ``effectiveContextLimit``.
    nonisolated func invertedOutputReservation() -> (maxOutputTokens: Int, contextWindow: Int)? {
        let window = config.contextLength ?? config.maxContextTokens
        guard let reserved = config.maxOutputTokens, reserved > 0,
              window > 0, reserved >= window else { return nil }
        return (reserved, window)
    }

    /// Warn (and surface as a turn event) about an inverted output
    /// reservation. Called at turn-loop start; the event is emitted at most
    /// once per agent — the condition is static config, not per-turn state.
    private func noteOutputReservation(emit: ((AgentTurnEvent) -> Void)? = nil) {
        guard let inverted = invertedOutputReservation(),
              !warnedOutputReservationExceedsWindow else { return }
        warnedOutputReservationExceedsWindow = true
        logger.warning("config: maxOutputTokens (\(inverted.maxOutputTokens)) meets or exceeds the context window (\(inverted.contextWindow)); the output reservation inverts the compression limit — set maxOutputTokens below the context window")
        emit?(.outputReservationExceedsWindow(
            maxOutputTokens: inverted.maxOutputTokens,
            contextWindow: inverted.contextWindow))
    }

    /// Test hook for the once-only reservation warning.
    func noteOutputReservationForTest(emit: @escaping @Sendable (AgentTurnEvent) -> Void) async {
        noteOutputReservation(emit: emit)
    }

    /// Token estimate for the tool schemas, cached (schema set is static).
    private func toolSchemaTokens() -> Int {
        if let cached = toolSchemaTokenEstimate { return cached }
        let schemas = ToolSchemaRenderer.promptSchemas(
            registry: config.registry,
            enablement: config.toolEnablement,
            config: config.toolSearch,
            contextLength: config.maxContextTokens
        )
        guard let data = try? JSONSerialization.data(withJSONObject: schemas),
              let text = String(data: data, encoding: .utf8) else { return 0 }
        let estimate = tokenCounter.count(text, model: config.model)
        toolSchemaTokenEstimate = estimate
        return estimate
    }

    /// Split the wire tool-schema cost into builtin vs MCP (reference
    /// `_split_tools` in `agent/context_breakdown.py`). Uses the same chars/4
    /// heuristic as ``ProgressiveToolDisclosure/estimateTokens`` so the two
    /// rows sum to approximately ``toolSchemaTokens``.
    ///
    /// Deferred tools cost nothing as schemas — their listing rides in the
    /// `tool_search` description manifest. That manifest mixes deferred
    /// toolsets, so the MCP slice is attributed by diffing the full manifest
    /// against a manifest built without MCP tools.
    func toolSchemaTokensSplit() -> (builtin: Int, mcp: Int) {
        if let cached = toolSchemaSplitEstimate { return cached }
        func est(_ schemas: [[String: Any]]) -> Int {
            ProgressiveToolDisclosure.estimateTokens(schemas: schemas)
        }
        func schemaTokens(_ tool: any AgentTool) -> Int {
            est([ToolSchemaRenderer.schema(for: tool)])
        }

        let candidates = config.registry.allTools
            .filter { ToolEnablement.isEnabled(tool: $0.name, toolset: $0.toolset, config: config.toolEnablement) }
            .map { $0.tool }
        let (visible, deferred) = DeferredToolPolicy.plan(entries: candidates, config: config.toolSearch)

        var builtin = 0
        var mcp = 0
        for tool in visible {
            if tool.toolsetName == "mcp" { mcp += schemaTokens(tool) } else { builtin += schemaTokens(tool) }
        }

        if !deferred.isEmpty, config.toolSearch.enabled != "off" {
            // Bridge trio envelope (tool_search without its manifest rides in
            // builtin; the manifest is split by diff below).
            builtin += est([
                ToolSchemaRenderer.toolSearchSchema(manifest: nil),
                ToolSchemaRenderer.toolDescribeSchema(),
                ToolSchemaRenderer.toolCallSchema(),
            ])
            let nonMCP = deferred.filter { $0.toolsetName != "mcp" }
            if let full = ProgressiveToolDisclosure.manifest(
                deferred: deferred, config: config.toolSearch, contextLength: config.maxContextTokens
            ) {
                let fullTokens = est([["m": full]])
                let restTokens: Int
                if nonMCP.isEmpty {
                    restTokens = 0
                } else if let rest = ProgressiveToolDisclosure.manifest(
                    deferred: nonMCP, config: config.toolSearch, contextLength: config.maxContextTokens
                ) {
                    restTokens = est([["m": rest]])
                } else {
                    // The shortened manifest dropped everything (budget too
                    // small) — attribute nothing to the remainder.
                    restTokens = 0
                }
                builtin += min(restTokens, fullTokens)
                mcp += max(0, fullTokens - restTokens)
            }
        }

        let result = (builtin, mcp)
        toolSchemaSplitEstimate = result
        return result
    }

    /// Pull `## Header`-delimited blocks out of the system prompt (reference
    /// `_SKILLS_BLOCK_RE` extraction in `agent/context_breakdown.py`). A
    /// section starts at a line whose trimmed text equals `header` and ends at
    /// the next line starting with `## ` (two hashes, not three — `###`
    /// subheaders inside a block belong to it). Returns each requested header's
    /// block plus the remaining prompt under `"__remainder__"`.
    nonisolated static func splitPromptSections(
        _ prompt: String,
        headers: [String]
    ) -> [String: String] {
        let target = Set(headers)
        var found: [String: String] = [:]
        var remainderLines: [String] = []
        var currentHeader: String?
        var currentBuffer: [String] = []
        func close() {
            guard let header = currentHeader else { return }
            let block = currentBuffer.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if target.contains(header) {
                found[header] = block
            } else if !block.isEmpty {
                remainderLines.append(block)
            }
            currentHeader = nil
            currentBuffer = []
        }
        for line in prompt.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "##" || (trimmed.hasPrefix("## ") && !trimmed.hasPrefix("### ")) {
                // a top-level header — close whatever section was open
                close()
                if target.contains(trimmed) {
                    currentHeader = trimmed
                    continue
                }
                remainderLines.append(line)
                continue
            }
            if currentHeader != nil {
                currentBuffer.append(line)
            } else {
                remainderLines.append(line)
            }
        }
        close()
        let remainder = remainderLines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var result = found
        result["__remainder__"] = remainder
        return result
    }

    /// Auto-compress history if the FULL estimated request (system prompt +
    /// history + tool schemas) exceeds the effective context limit.
    ///
    /// arc-parity guards: head protection (first exchange is never
    /// summarized), token-budget tail (~20K), iterative summary updates,
    /// summary-model cool-down after rate limits, and anti-thrash that
    /// suspends compression after two consecutive low-savings rounds.
    /// Compression decision (extracted for testability): compress when the
    /// FULL *estimated* request exceeds the limit OR the provider-reported
    /// prompt-token count of the previous request already did (real-token
    /// gate — estimates can undershoot tool-heavy history, so the reference
    /// gates on actual `prompt_tokens`, not only estimates). `force` bypasses
    /// everything; anti-thrash throttling blocks only non-forced runs.
    static func shouldAutoCompress(
        estimated: Int,
        lastRealPromptTokens: Int?,
        limit: Int,
        throttled: Bool,
        force: Bool
    ) -> Bool {
        if force { return true }
        if throttled { return false }
        return estimated > limit || (lastRealPromptTokens ?? 0) > limit
    }

    func autoCompressIfNeeded(
        emit: (@Sendable (AgentTurnEvent) -> Void)? = nil,
        focus: String? = nil,
        force: Bool = false
    ) async {
        guard config.autoCompression || force else { return }
        let limit = effectiveContextLimit()
        let estimated = await estimateRequestTokens()
        let overThreshold = estimated > limit || (lastRecordedPromptTokens ?? 0) > limit
        // Blocked-while-over-budget warning (reference: the caller surfaces
        // that the model may silently stop answering as context grows to the
        // hard provider limit).
        if overThreshold && compressionThrottled && !force {
            logger.warning("compression blocked by anti-thrash while over budget (~\(estimated)/\(limit) tokens); the model may stop answering as context grows toward the provider's hard limit")
        }
        guard Self.shouldAutoCompress(
            estimated: estimated,
            lastRealPromptTokens: lastRecordedPromptTokens,
            limit: limit,
            throttled: compressionThrottled,
            force: force
        ) else { return }

        // Visible while it runs (Hermes parity: "Compressing context…").
        emit?(.compressing)
        logger.info("compression: running (estimated ~\(estimated) tokens, limit \(limit))")

        // The fixed part of the request (system prompt + tool schemas) is the
        // one quantity compression cannot touch. When it ALONE meets the
        // effective limit, no compression result can ever FIT the limit — but
        // the request can still be made smaller. Instead of refusing, the
        // engine runs an emergency minimize pass: head protection is dropped,
        // everything except the latest user turn is summarized, and the
        // zero-budget clamp is skipped (it would erase the tail). The request
        // may remain over the limit — the provider is still the hard ceiling —
        // but it is as small as the scaffold allows.
        let scaffoldOverhead = await fixedOverheadTokens()
        let overheadWall = scaffoldOverhead >= limit
        if overheadWall, !warnedFixedOverheadExceedsLimit {
            warnedFixedOverheadExceedsLimit = true
            logger.warning("compression constrained: fixed overhead (~\(scaffoldOverhead) tokens) meets or exceeds the effective limit (\(limit)); compressing what it can, but the request can never fit the limit — shrink the profile's toolset/system prompt or raise its context window")
            // Surface outside the logs too: the web UI renders this as a
            // persistent toast, other surfaces log it once.
            emit?(.contextConstrained(scaffold: scaffoldOverhead, limit: limit))
        }

        // Pluggable context engines (reference context_engine): the
        // prune-tool-results variant trims tool output only; everything else
        // uses the default summarize-and-window engine below.
        if contextEngine.name == "prune_tool_results" {
            messageHistory = contextEngine.pruneToolResultsOnly(
                messages: messageHistory,
                maxBytes: 32_000
            )
            return
        }

        // Budget the history against what the FIXED part of the request
        // leaves: the system prompt and tool schemas are never compressed, so
        // a window sized off `limit` alone has no room for the summary and
        // leaves the request over budget — which re-fires compression on
        // `fixedOverheadTokens` is the same quantity
        // `estimateRequestTokens` adds, so the two always agree.
        let overhead = scaffoldOverhead
        let historyBudget = overheadWall
            ? 0
            : ContextCompression.RequestBudget(limit: limit, overhead: overhead).historyBudget
        // Blank platform-echo user rows trailing the latest actionable turn
        // are stripped first — before any abort point, so even an aborted
        // compression keeps this win (reference Phase 1 tail).
        let stripped = ContextCompression.stripTrailingBlankUserRows(messageHistory)
        if stripped.count != messageHistory.count {
            messageHistory = stripped
        }
        let systemMessages = messageHistory.filter { $0.role == .system }
        let nonSystem = messageHistory.filter { $0.role != .system }
        let historyTokens = tokenCounter.count(messages: messageHistory, model: config.model)
        let nonSystemTokens = tokenCounter.count(messages: nonSystem, model: config.model)
        // An overage that is entirely fixed overhead cannot be summarized
        // away; compressing then only destroys detail. A real provider count
        // above the limit still gates (estimates can undershoot).
        guard historyTokens > historyBudget || (lastRecordedPromptTokens ?? 0) > limit else { return }

        // Head protection: never summarize the first exchange — but the
        // protection decays to zero after the first successful compression
        // (reference #11996: early conversation is not fossilized forever).
        // Tail and summary protection: both are carved out of the history
        // budget so head + summary + tail always fit it (reference compress()
        // steps 2-4, made overhead-aware).
        // Emergency passes drop head protection entirely — the goal is to
        // minimize, not to fit.
        let protectFirst = overheadWall ? 0 : (compressionRuns == 0 ? 2 : 0)
        let headTokens = tokenCounter.count(
            messages: Array(nonSystem.prefix(min(protectFirst, nonSystem.count))),
            model: config.model
        )
        // Under the wall there is no tail budget (the tail is just the pinned
        // latest user turn) and the summary takes the normal ceiling, bounded
        // by the material it replaces.
        let sizes = overheadWall
            ? (tail: 0, summary: min(6_000, nonSystemTokens))
            : ContextCompression.budgets(
                historyBudget: historyBudget,
                headTokens: headTokens,
                compressibleTokens: nonSystemTokens
            )
        let window: (head: [Message], middle: [Message], tail: [Message])
        if overheadWall {
            // Split manually: everything before the latest user message is
            // summarized; the latest user turn (plus any trailing tool rows
            // of its turn) is the tail. Head protection is already zero.
            let lastUser = nonSystem.lastIndex(where: { $0.role == .user }) ?? nonSystem.count
            window = (
                head: [],
                middle: Array(nonSystem.prefix(lastUser)),
                tail: Array(nonSystem.suffix(nonSystem.count - lastUser))
            )
        } else {
            window = ContextCompression.window(
                nonSystem,
                tailBudget: sizes.tail,
                protectFirst: protectFirst,
                countTokens: { [config] text in tokenCounter.count(text, model: config.model) }
            )
        }
        var head = window.head
        var middle = window.middle
        var tail = window.tail

        // Phase 1 (reference): deterministic prune applied everywhere EXCEPT
        // the protected tail — informative one-line summaries, duplicate
        // demotion, bulky-argument truncation, skill tombstones. Persisted
        // BEFORE any abort point so the win survives a later skip/failure.
        let prunedHeadMiddle = ContextCompression.pruneOutsideTail(head + middle)
        if prunedHeadMiddle != head + middle {
            let prunedHead = Array(prunedHeadMiddle.prefix(head.count))
            let prunedMiddle = Array(prunedHeadMiddle.dropFirst(head.count))
            messageHistory = systemMessages + prunedHead + prunedMiddle + tail
            await applyCompactedHistory()
            head = prunedHead
            middle = prunedMiddle
        }

        // Pass 4 — pressure demotion: fires only when the protected region
        // alone exceeds tail budget × 1.5; overrides skill protections and
        // keeps a short recent floor verbatim. Emergency passes skip it —
        // there is nothing protected left to demote.
        if !overheadWall {
            let pressure = ContextCompression.pressureDemote(
                head,
                tail,
                tailBudget: sizes.tail,
                countTokens: { [config] text in tokenCounter.count(text, model: config.model) }
            )
            if pressure.fired {
                head = pressure.head
                tail = pressure.tail
                messageHistory = systemMessages + head + middle + tail
                await applyCompactedHistory()
            }
        }

        // Record "ineffective" when nothing compressible remains
        // (reference: compress_start >= compress_end → anti-thrash engages
        // rather than looping forever).
        guard !middle.isEmpty else {
            // Even the protected window alone exceeds the budget.
            lastCompressionIneffective = true
            lastTwoCompressionSavings.append(0)
            if lastTwoCompressionSavings.count > 2 { lastTwoCompressionSavings.removeFirst() }
            if lastTwoCompressionSavings.count == 2,
               lastTwoCompressionSavings.allSatisfy({ $0 < limit / 10 }) {
                compressionThrottled = true
                logger.warning("compression throttled: last two compressions saved <10% each")
            }
            messageHistory = systemMessages + Array(nonSystem.suffix(min(8, nonSystem.count)))
            messageHistory = ContextCompression.orphanCleanup(messageHistory)
            await applyCompactedHistory()
            return
        }

        let beforeTokens = tokenCounter.count(messages: messageHistory, model: config.model)

        // Iterative: fold the existing summary into the material so a
        // re-compression updates the summary instead of starting over
        // (reference: previous summary + new turns, bounded).
        var existingSummary: String?
        for msg in systemMessages where (msg.content ?? "").hasPrefix(Self.compressionSummaryPrefix) {
            existingSummary = msg.content
            break
        }
        let memoryContext = (try? await config.memoryProvider?.readMemory()) ?? ""

        let prompt: ContextCompression.SummaryPrompt?
        let previousSummaryBody: String
        // A summary may never exceed the material it replaces — that is the
        // whole point of the pass.
        let middleTokens = tokenCounter.count(messages: middle, model: config.model)
        let summaryBudget = min(sizes.summary, max(0, middleTokens))
        if let existing = existingSummary {
            let body = String(existing.dropFirst(Self.compressionSummaryPrefix.count))
            previousSummaryBody = body
            prompt = ContextCompression.updateSummaryPrompt(
                previousSummary: body,
                newTurns: middle,
                focus: focus,
                memoryContext: memoryContext,
                summaryBudget: summaryBudget
            )
        } else {
            previousSummaryBody = ""
            prompt = ContextCompression.firstSummaryPrompt(
                material: middle,
                focus: focus,
                memoryContext: memoryContext,
                summaryBudget: summaryBudget
            )
        }

        // Ghost-skill defense: collect the exact [SKILL_PRUNED:] markers
        // deterministically BEFORE the call — the summarizer would paraphrase
        // them away, erasing the reload instruction.
        let skillMarkers = ContextCompression.collectSkillMarkers(middle)

        let summaryText: String
        // Feasibility skip (reference): after an "ineffective" strike, a
        // middle that is <10% of the threshold never gets the LLM call —
        // the bounded extractive record handles it.
        let skipLLM = lastCompressionIneffective && middleTokens < limit / 10
        if skipLLM {
            logger.info("compression: middle \(middleTokens) tokens after an ineffective strike; skipping the summary LLM")
        }
        if skipLLM {
            summaryText = ContextCompression.extractiveSummary(
                previous: previousSummaryBody,
                material: middle,
                budget: summaryBudget,
                countTokens: { [config] text in tokenCounter.count(text, model: config.model) }
            )
        } else if let prompt,
           let summarized = await summarizeForCompression(prompt.userContent),
           !summarized.isEmpty {
            // The prompt asks for ~`summaryBudget` tokens; the model is never
            // trusted to obey it.
            summaryText = ContextCompression.boundToTokenBudget(
                summarized,
                budget: summaryBudget,
                countTokens: { [config] text in tokenCounter.count(text, model: config.model) }
            )
        } else {
            // Bounded extractive fallback that folds the previous summary.
            // It must be SMALLER than the middle it replaces: an unbounded
            // copy leaves the request over budget, re-fires compression on
            // the next iteration, and drops the older summary on the floor.
            summaryText = ContextCompression.extractiveSummary(
                previous: previousSummaryBody,
                material: middle,
                budget: summaryBudget,
                countTokens: { [config] text in tokenCounter.count(text, model: config.model) }
            )
            logger.warning("compression: aux summary unavailable; using bounded extractive record")
        }
        // Restore the exact pruned-skill markers the summary may have lost.
        let finalSummary = ContextCompression.reinjectSkillMarkers(summaryText, markers: skillMarkers)
        lastCompressionIneffective = false

        let newSystem = systemMessages.filter { !($0.content ?? "").hasPrefix(Self.compressionSummaryPrefix) }
        let summaryMessage = Message(
            role: .system,
            content: "\(Self.compressionSummaryPrefix)\n\n\(finalSummary)"
        )
        let candidate = ContextCompression.orphanCleanup(
            newSystem + [summaryMessage] + head + tail
        )
        // Hard guarantee (normal passes): the result fits the full request
        // budget so the next iteration does not compress again. The tail
        // budget can overshoot by one large message; this trims the oldest.
        // Cleanup runs again afterwards: a trimmed assistant tool-call row
        // would otherwise leave its tool result orphaned on the wire.
        // Emergency passes skip the clamp — their budget is zero by
        // definition and clamping would erase the pinned latest-user tail.
        let clamped: [Message]
        if overheadWall {
            clamped = candidate
        } else {
            clamped = ContextCompression.clampToBudget(
                candidate,
                protectedPrefix: newSystem.count + 1 + head.count,
                budget: historyBudget,
                countTokens: { [config] text in tokenCounter.count(text, model: config.model) }
            )
        }
        messageHistory = ContextCompression.orphanCleanup(clamped)
        // The provider count measured the PRE-compression request; keeping it
        // would re-fire compression on the next iteration no matter how small
        // the new history is. The next successful request repopulates it.
        lastRecordedPromptTokens = nil
        // A successful pass: head protection decays and feasibility windows
        // key off the run count from here on (reference compression_count++).
        compressionRuns += 1
        // The transcript was rewritten: move the store and its append
        // watermark with it, or every later append silently disappears.
        await applyCompactedHistory()

        // Anti-thrash: two consecutive compressions that each saved less than
        // 10% of the limit suspend compression for the rest of the turn.
        let afterTokens = tokenCounter.count(messages: messageHistory, model: config.model)
        let saved = beforeTokens - afterTokens
        lastTwoCompressionSavings.append(saved)
        if lastTwoCompressionSavings.count > 2 { lastTwoCompressionSavings.removeFirst() }
        if lastTwoCompressionSavings.count == 2,
           lastTwoCompressionSavings.allSatisfy({ $0 < limit / 10 }) {
            compressionThrottled = true
            logger.warning("compression throttled: last two compressions saved <10% each")
        }

        // Rebuild the system prompt with fresh memory/skills (arc parity).
        invalidateSystemPrompt()
    }

    /// Attempt an LLM summarization using the `compression` auxiliary model
    /// with the given reference-structured prompt. Returns nil when no override
    /// is configured, when the summary model is in cool-down, or when the
    /// call fails — callers fall back to the bounded extractive record.
    private func summarizeForCompression(_ userContent: String) async -> String? {
        // Cool-down after the summary model was rate-limited (arc parity).
        if let until = compressionCooldownUntil, Date() < until { return nil }
        guard let router = auxRouter, router.hasOverride(.compression) else { return nil }
        guard let hc = httpClient,
              let client = router.makeClient(task: .compression, httpClient: hc) else { return nil }
        do {
            let resp = try await client.complete(
                messages: [Message(role: .user, content: userContent)],
                tools: nil,
                reasoningEffort: nil
            )
            let text = (resp.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                if (resp.reasoning ?? "").isEmpty {
                    logger.warning("compression: aux model returned an empty summary (no content, no reasoning)")
                } else {
                    // Thinking models answer in `reasoning_content` with an
                    // empty `content` unless thinking is disabled — name the
                    // cause instead of the generic "unavailable" fallback.
                    logger.warning("compression: aux model returned reasoning-only output (empty content with reasoning); configure extra_body for this task, e.g. {\"chat_template_kwargs\": {\"enable_thinking\": false}}")
                }
                return nil
            }
            return text
        } catch {
            if case LLMError.rateLimited = error {
                compressionCooldownUntil = Date().addingTimeInterval(60)
                logger.warning("compression aux model rate-limited; cool-down 60s")
            } else {
                logger.warning("compression aux model failed: \(error)")
            }
            return nil
        }
    }

    // MARK: - Micro-compaction (reference docs/micro-compaction.md)

    /// Run one micro-compaction pass after a completed turn. Best-effort by
    /// contract: every failure path keeps the conversation unchanged and the
    /// turn stands. Off unless `compression.micro_compact` is enabled.
    private func maybeMicroCompact() async {
        guard config.microCompact.enabled else { return }
        guard let hc = httpClient,
              let router = auxRouter,
              router.hasOverride(.compression),
              let client = router.makeClient(task: .compression, httpClient: hc) else {
            // No compression aux model: passes cannot run (batch-only, reference
            // parity — micro-compaction uses `auxiliary.compression`).
            return
        }
        var state = microState
        let limit = effectiveContextLimit()
        let run = await MicroCompactor.run(
            messages: messageHistory,
            state: &state,
            config: config.microCompact,
            limit: limit,
            countTokens: { [self, config] text in self.tokenCounter.count(text, model: config.model) },
            summarize: { existing, exchange in
                let prompt = await self.microSummaryPrompt(existing: existing, exchange: exchange)
                return await self.microAuxComplete(client: client, prompt: prompt)
            },
            defragSummarize: { baggy in
                let prompt = await self.microSummaryPrompt(existing: "", exchange: baggy)
                return await self.microAuxComplete(client: client, prompt: prompt)
            }
        )
        microState = state

        if run.outcome == .absorbed || run.outcome == .defrag {
            if run.messages != messageHistory {
                messageHistory = run.messages
                invalidateSystemPrompt()
                await applyCompactedHistory()
            }
        }
        emitMicroTelemetry(run, limit: limit)
    }

    /// reference `_build_micro_summary_prompt`: merge one exchange into the
    /// running summary. The same builder serves defrag (empty base + the
    /// baggy summary as the "exchange").
    private func microSummaryPrompt(existing: String, exchange: String) -> [Message] {
        let summaryBlock = existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "(No previous summary yet.)" : existing
        let user = "You are a summarization agent creating a compact record of an ongoing conversation.  "
            + "You are given a running summary and the next exchange from the conversation.  "
            + "Merge the exchange's key decisions, requirements, file paths, and open questions into the "
            + "summary.  Preserve the summary's structure.  Drop resolved details that are no longer "
            + "relevant.  Add new decisions, file paths, and open questions.\n\n"
            + "NEVER include API keys, tokens, passwords, secrets, credentials, or connection strings "
            + "in the summary — replace any that appear with [REDACTED].\n\n"
            + "## Current Running Summary\n" + summaryBlock + "\n\n"
            + "## Next Exchange to Merge\n" + exchange + "\n\n"
            + "Return ONLY the updated summary text, no preamble or explanation.  "
            + "Do not include this instruction block in your output."
        return [
            Message(role: .system, content: "You are a conversation summarization assistant."),
            Message(role: .user, content: user)
        ]
    }

    /// One aux call to the `auxiliary.compression` model (mirrors
    /// ``summarizeForCompression``'s call shape).
    private func microAuxComplete(client: any LLMClient, prompt: [Message]) async -> String? {
        do {
            let resp = try await client.complete(messages: prompt, tools: nil, reasoningEffort: nil)
            let text = (resp.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        } catch {
            logger.warning("micro-compaction aux model failed: \(error)")
            return nil
        }
    }

    /// Record an in-memory transcript rewrite (compression splice or defrag)
    /// in the session store and move the append watermark with it.
    ///
    /// Compression replaces a span of the history, so the positional
    /// watermark no longer describes a stored prefix. Left alone it makes
    /// every later append a no-op (the history never grows past it) or
    /// slices the rewritten transcript at a meaningless index — silent
    /// message loss for the rest of a long-lived session. Rewriting the
    /// stored session restores the invariant.
    ///
    /// Metadata-preserving: the stored record is read back and only its
    /// `messages` (and `updatedAt`) are replaced, so a rewrite never drops
    /// `source`, `workspaceKey`, `owner`, or context overrides.
    ///
    /// - Returns: `false` only when the write itself failed; the caller then
    ///   parks the rewrite (`pendingStoreRewrite`) so the next persist
    ///   retries instead of appending against a stale watermark.
    @discardableResult
    private func commitCompactedHistory(_ messages: [Message]) async -> Bool {
        guard config.persistSessions else { return true }
        guard sessionCreatedInStore else {
            // Nothing stored yet: the eventual create() writes this
            // transcript, so the watermark must stay at the start.
            persistedMessageCount = 0
            return true
        }
        do {
            guard var stored = try await config.sessionStore.get(id: sessionID) else {
                // Deleted underneath the turn: do not resurrect it with a write.
                persistedMessageCount = messages.count
                return true
            }
            stored.messages = messages
            stored.updatedAt = Date()
            if !sessionTitle.isEmpty {
                // A manual `/title` is the newest intent; carry it through the
                // rewrite the way the create path does.
                stored.title = SessionTitle.sanitized(sessionTitle)
            }
            try await config.sessionStore.update(stored)
            persistedMessageCount = messages.count
            logger.info("compaction: session store rewritten (\(messages.count) messages)")
            return true
        } catch {
            logger.warning("compaction: session store rewrite failed: \(error)")
            return false
        }
    }

    /// Apply the current `messageHistory` to the store after a compression
    /// rewrite, parking a retry when the write fails.
    private func applyCompactedHistory() async {
        pendingStoreRewrite = !(await commitCompactedHistory(messageHistory))
    }

    /// Mark the in-memory transcript as no longer append-aligned with the
    /// store (any edit that is not an append: retry, rollback, compaction).
    /// The next persist rewrites the stored session from memory instead of
    /// appending at an index that now points at the wrong message.
    private func invalidatePersistWatermark() {
        pendingStoreRewrite = true
    }

    /// One content-free telemetry JSON line, same shape as the batch path
    /// (docs: occupancy_pct is the headroom figure; tokens_delta negative when
    /// the pass shrank the transcript).
    private func emitMicroTelemetry(_ run: MicroCompactRun, limit: Int) {
        let delta = run.tokensAfter - run.tokensBefore
        var occupancy: Double? = nil
        if limit > 0, run.tokensAfter > 0 {
            occupancy = Double(run.tokensAfter) / Double(limit) * 100
        }
        let payload: [String: Any] = [
            "event": "micro_compaction",
            "session_id": sessionID,
            "outcome": run.outcome.rawValue,
            "tokens_before": run.tokensBefore,
            "tokens_after": run.tokensAfter,
            "tokens_delta": delta,
            "exchange_tokens": run.exchangeTokens ?? -1,
            "rolling_summary_tokens": tokenCounter.count(microState.rollingSummary, model: config.model),
            "cursor": microState.cursor,
            "passes_total": microState.passes,
            "tokens_saved_total": microState.tokensSavedTotal,
            "duration_ms": run.durationMs ?? -1,
            "threshold_tokens": limit,
            "context_limit": config.contextLength ?? config.maxContextTokens,
            "occupancy_pct": occupancy ?? -1,
            "main_model": config.model,
            "aux_model": config.auxiliary.override(for: .compression)?.model ?? ""
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            logger.info("micro compaction telemetry: \(json)")
        }
    }

    /// Extractive compression record: concatenate older messages with context
    /// markers (the fallback when no compression auxiliary model is set).
    private static func compressedRecord(_ messages: [Message]) -> String {
        messages.compactMap { msg -> String? in
            guard let content = msg.content, !content.isEmpty else { return nil }
            let roleLabel: String
            switch msg.role {
            case .user: roleLabel = "User"
            case .assistant: roleLabel = "Assistant"
            case .system: roleLabel = "System"
            case .tool: roleLabel = "Tool"
            }
            return "[\(roleLabel)]: \(content)"
        }.joined(separator: "\n\n---\n\n")
    }

    // MARK: - Turn Loop

    /// The core turn loop with retry logic, fallback models, and timeout.
    private func runTurnLoop(client: any LLMClient) async throws -> String {
        noteOutputReservation()
        await toolGuardrails.resetTurn()
        guard let hc = self.httpClient else {
            return "Error: Agent HTTP client not initialized."
        }
        var currentClient = client
        let fallbackClient = client
        var fallbackIndex = 0
        let fallbacks = BundledProviders.resolve(config.provider)?.fallbackModels ?? []
        var emptyAfterToolsNudges = 0
        var emptyToolCallsNudges = 0
        var truncationContinuations = 0
        /// Whether the *previous* iteration appended tool results — used by
        /// the empty-response recovery on the following iteration. Persists
        /// across iterations (per-turn state), not per-iteration.
        var appendedToolResults = false

        let maxIters = config.maxIterations > 0 ? config.maxIterations : Int.max
        // Reference event: `agent:start` fires once per turn.
        let startSummary = String((messageHistory.last { $0.role == Message.Role.user })?.content ?? "").prefix(500)
        await HookBus.shared.emit("agent:start", [
            "session_id": .string(sessionID),
            "platform": .string(config.platformHint),
            "message": .string(String(startSummary)),
        ])
        for iteration in 0..<maxIters {
            if turnInterrupted {
                turnInterrupted = false
                return "Interrupted by user."
            }
            drainSteers()
            // Reference event: `agent:step` per tool-loop iteration.
            let lastToolNames = (messageHistory.last { $0.toolCalls != nil })?.toolCalls?.map { $0.function.name } ?? []
            await HookBus.shared.emit("agent:step", [
                "session_id": .string(sessionID),
                "iteration": .int(iteration + 1),
                "tool_names": .array(lastToolNames),
            ])

            // Auto-compress if context is too large
            await autoCompressIfNeeded()

            // 1. Build system prompt with memory and skills (cached)
            let systemPrompt = try await buildSystemPrompt()

            // 2. Build messages array
            var messages: [Message] = [Message(role: .system, content: systemPrompt)]
            messages.append(contentsOf: Self.sanitizeMessages(messageHistory).map { $0.replayAPI() })

            // 2b. Plugin `pre_llm_call`: inject hook context into the current
            // user message (reference: Hermes injects into the user message
            // only, so the cached system prompt stays byte-stable).
            if let decision = await HookBus.shared.queryBlocking("pre_llm_call", [
                "session_id": .string(sessionID),
            ]), case .context(let injection) = decision, !injection.isEmpty {
                Self.injectTurnAdvisories(into: &messages, blocks: ["Hook context:\n\(injection)"])
            }

            // 3. Build tool schemas (progressive disclosure: deferred tools
            // appear as tool_search/tool_describe/tool_call + manifest).
            let toolSchemas = ToolSchemaRenderer.promptSchemas(
                registry: config.registry,
                enablement: config.toolEnablement,
                config: config.toolSearch,
                contextLength: config.maxContextTokens
            )

            // 3b. Mixture-of-Agents advisory context (reference moa_loop: the
            // acting model sees synthesized reference advice before it acts).
            if config.moa.enabled {
                let moaResult = await moaService.aggregate(
                    userPrompt: messageHistory.last(where: { $0.role == .user })?.content ?? "",
                    apiMessages: Self.apiForm(messages)
                )
                if !moaResult.advisoryBlock.isEmpty {
                    Self.injectTurnAdvisories(into: &messages, blocks: ["Advisory context from reference models (Mixture of Agents):\n\(moaResult.advisoryBlock)"])
                }
            }

            // 4. Call LLM with retry logic and per-turn timeout
            let response: LLMResponse
            do {
                response = try await callWithRetry(
                    client: currentClient,
                    makeClient: { await self.freshClient() ?? fallbackClient },
                    // Snapshot each message's wire content (api_content sidecar)
                    // so the exact bytes sent are recorded for replay fidelity.
                    messages: messages.map { $0.snapshotAPI() },
                    tools: toolSchemas,
                    timeout: config.maxTurnDuration,
                    reasoningEffort: currentReasoningEffort
                )
            } catch {
                let errorClass = classifyError(error)

                // Rate-limit recovery: honor Retry-After, bounded per turn.
                if case LLMError.rateLimited(let retryAfter) = error,
                   turnRecoveryState.rateLimitRecoveries < TurnRecoveryState.maxRateLimitRecoveries {
                    turnRecoveryState.rateLimitRecoveries += 1
                    await rateLimitTracker.recordThrottle(route: rateLimitRoute(), retryAfter: retryAfter)
                    let delay = FailureBackoff.delay(for: .rateLimit, attempt: 0, retryAfter: retryAfter)
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    continue
                }

                // Credential rotation: an auth failure means this key is bad.
                if case LLMError.authenticationFailed = error,
                   let rotated = await rotatedClient() {
                    currentClient = rotated
                    continue
                }

                // Try fallback models on permanent or retryable errors
                if errorClass == .permanent || errorClass == .retryable {
                    if fallbackIndex < fallbacks.count {
                        let fallbackModel = fallbacks[fallbackIndex]
                        fallbackIndex += 1
                        logger.warning("Falling back to \(fallbackModel)")
                        currentModelName = fallbackModel
                        currentClient = OpenAICompatibleClient(
                            baseURL: config.baseURL,
                            apiKey: config.apiKey,
                            model: fallbackModel,
                            httpClient: hc
                        )
                        continue
                    }
                }

                return "Error: \(error.localizedDescription)"
            }

            // 4b. Non-streaming parity: the streaming loop scrubs reasoning
            // tags per-delta (StreamingThinkScrubber); on this path the whole
            // response arrives at once, so run the batch scrubber
            // (ThinkScrubber.scrub) on the content before it is persisted or
            // classified. Tool calls are unaffected (schema keeps its
            // arguments intact; only visible text is scrubbed).
            let response2: LLMResponse
            if let rawContent = response.content, !rawContent.isEmpty {
                let scrubbed = ThinkScrubber.scrub(rawContent)
                if scrubbed != rawContent {
                    response2 = LLMResponse(
                        content: scrubbed.isEmpty ? nil : scrubbed,
                        toolCalls: response.toolCalls,
                        finishReason: response.finishReason,
                        usage: response.usage,
                        reasoning: response.reasoning
                    )
                } else {
                    response2 = response
                }
            } else {
                response2 = response
            }
            // 5. Truncation recovery — "length"/"max_tokens" means the answer
            // was cut off. Keep the partial, nudge a bounded continuation,
            // and loop instead of returning a half answer.
            let finishReason = response2.finishReason ?? ""
            if (finishReason == "length" || finishReason == "max_tokens"),
               (response2.toolCalls ?? []).isEmpty,
               let partial = response2.content, !partial.isEmpty,
               truncationContinuations < Self.maxTruncationContinuations {
                messageHistory.append(Message(role: .assistant, content: partial, apiContent: partial))
                messageHistory.append(Message(role: .system, content: Self.truncationNudge))
                truncationContinuations += 1
                continue
            }

            // 6. Parse response — tool calls take precedence over content.
            switch Self.classifyTurn(content: response2.content, toolCalls: response2.toolCalls) {
            case .text(let content):
                messageHistory.append(Message(role: .assistant, content: content, reasoning: response2.reasoning, apiContent: content))
                turnRecoveryState.markProviderSuccess()
                return content

            case .toolCalls(let toolCalls):
                messageHistory.append(Message(
                    role: .assistant,
                    content: response2.content,
                    toolCalls: toolCalls,
                    reasoning: response2.reasoning,
                    apiContent: response2.content
                ))

                let outcomes = await executeToolCalls(toolCalls)
                for (call, result) in outcomes {
                    messageHistory.append(Message(
                        role: .tool,
                        content: result,
                        name: call.function.name,
                        toolCallID: call.id,
                        apiContent: result
                    ))
                }
                appendedToolResults = !outcomes.isEmpty
                turnRecoveryState.markProviderSuccess()

                continue

            case .empty:
                // Neither real content nor tool calls. Two known model
                // failures get bounded synthetic nudges before plain
                // re-prompting: an empty tool-calls array under
                // finish_reason == "tool_calls", and silence right after
                // tool results were delivered.
                if finishReason == "tool_calls",
                   emptyToolCallsNudges < Self.maxEmptyToolCallsNudges {
                    messageHistory.append(Message(role: .system, content: Self.emptyToolCallsNudge))
                    emptyToolCallsNudges += 1
                    continue
                }
                if appendedToolResults,
                   emptyAfterToolsNudges < Self.maxEmptyAfterToolsNudges {
                    messageHistory.append(Message(role: .system, content: Self.emptyAfterToolsNudge))
                    emptyAfterToolsNudges += 1
                    continue
                }
                // Empty-response storm guard (reference bounded empty responses):
                // after N consecutive empty replies, stop re-prompting.
                turnRecoveryState.emptyStormStreak += 1
                if turnRecoveryState.emptyStormStreak >= TurnRecoveryState.emptyStormThreshold {
                    return RecoveryNudges.emptyStormExhaustedMessage
                }
                // Reasoning models can emit a whitespace-only prefix — loop.
                continue
            }

        }
        return "The conversation reached the maximum iteration limit. Please start a new session."
    }

    // MARK: - Streaming Turn Loop

    /// Run the agent loop and stream structured ``AgentTurnEvent`` values.
    ///
    /// This is the primary streaming surface: text deltas, reasoning deltas,
    /// tool-call lifecycle, usage, and the terminal completion or error
    /// notice. Text-only consumers (CLI, daemon, TUI) use
    /// ``streamConversation(message:)`` — a projection over this same
    /// execution, so both surfaces observe identical turns.
    nonisolated public func streamTurn(message: String) -> AsyncThrowingStream<AgentTurnEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await withSkillContext {
                        try await prime()
                        await restoreSessionIfNeeded()
                        await resetTurnState()
                        await self.applyInitialHistoryIfNeeded()
                        await self.appendUserMessage(Message(role: .user, content: self.effectiveUserText(message)))
                        try await runStreamingTurnLoop(emit: { event in continuation.yield(event) })
                    }
                    continuation.finish()
                } catch {
                    // a stopped turn ends without an error: the caller asked for
                    // it and writes its own interruption notice. `Task.isCancelled`
                    // covers transport errors that surface as a provider failure
                    // rather than CancellationError.
                    if Task.isCancelled || error is CancellationError {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            // the producer is a separate task: a consumer that stops iterating
            // (cancelled turn, closed page) must cancel it, or the HTTP request
            // keeps running to completion in the background.
            continuation.onTermination = { @Sendable _ in task.cancel() }
            Task { await self.attachTurnTask(task) }
        }
    }

    /// Remember the live stream's producer so ``cancelTurn()`` can reach it.
    private func attachTurnTask(_ task: Task<Void, Never>) {
        turnTask = task
    }

    /// Run the agent loop with streaming responses, yielding plain text.
    ///
    /// A projection of ``streamTurn(message:)``: forwards ``AgentTurnEvent/textDelta(_:)``
    /// and ``AgentTurnEvent/failed(_:)`` verbatim, and synthesises the historic
    /// `[Tool: name] result` lines from ``AgentTurnEvent/toolCallFinished(id:name:result:)``.
    /// Byte-compatible with the pre-event implementation for CLI and daemon
    /// consumers.
    nonisolated public func streamConversation(message: String) -> AsyncThrowingStream<String, Error> {
        let events = streamTurn(message: message)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in events {
                        switch event {
                        case .textDelta(let text), .failed(let text):
                            continuation.yield(text)
                        case .toolCallFinished(_, let name, let result):
                            continuation.yield("[Tool: \(name)] \(result)\n")
                        case .compressing, .contextConstrained, .outputReservationExceedsWindow, .reasoningDelta, .toolCallStarted, .usage, .completed:
                            break
                        }
                    }
                    continuation.finish()
                } catch {
                    if Task.isCancelled || error is CancellationError {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    /// The core streaming turn loop.
    private func runStreamingTurnLoop(
        emit: @escaping @Sendable (AgentTurnEvent) -> Void
    ) async throws {
        await toolGuardrails.resetTurn()
        noteOutputReservation(emit: emit)
        guard let hc = self.httpClient else {
            emit(.failed("Error: Agent HTTP client not initialized."))
            return
        }
        let fallbackClient = self.llmClient ?? OpenAICompatibleClient(
            baseURL: config.baseURL,
            apiKey: config.apiKey,
            model: config.model,
            httpClient: hc
        )
        var currentClient = fallbackClient
        var fallbackIndex = 0
        let fallbacks = BundledProviders.resolve(config.provider)?.fallbackModels ?? []
        var emptyAfterToolsNudges = 0
        var emptyToolCallsNudges = 0
        var truncationContinuations = 0
        /// Whether the *previous* iteration appended tool results (see
        /// runTurnLoop) — per-turn state that survives the iteration boundary.
        var appendedToolResults = false

        let maxIters = config.maxIterations > 0 ? config.maxIterations : Int.max
        // Reference event: `agent:start` fires once per turn.
        let startSummary = String((messageHistory.last { $0.role == Message.Role.user })?.content ?? "").prefix(500)
        await HookBus.shared.emit("agent:start", [
            "session_id": .string(sessionID),
            "platform": .string(config.platformHint),
            "message": .string(String(startSummary)),
        ])
        for iteration in 0..<maxIters {
            if Task.isCancelled {
                turnInterrupted = false
                return
            }
            if turnInterrupted {
                turnInterrupted = false
                emit(.textDelta("Interrupted by user."))
                emit(.completed(finalText: "Interrupted by user."))
                await persistConversationIfNeeded()
                return
            }
            // Reference event: `agent:step` per tool-loop iteration.
            let lastToolNames = (messageHistory.last { $0.toolCalls != nil })?.toolCalls?.map { $0.function.name } ?? []
            await HookBus.shared.emit("agent:step", [
                "session_id": .string(sessionID),
                "iteration": .int(iteration + 1),
                "tool_names": .array(lastToolNames),
            ])
            drainSteers()
            await autoCompressIfNeeded(emit: emit)
            var streamFinishReason: String? = nil

            let systemPrompt = try await buildSystemPrompt()
            var messages: [Message] = [Message(role: .system, content: systemPrompt)]
            messages.append(contentsOf: Self.sanitizeMessages(messageHistory).map { $0.replayAPI() })

            let toolSchemas = ToolSchemaRenderer.promptSchemas(
                registry: config.registry,
                enablement: config.toolEnablement,
                config: config.toolSearch,
                contextLength: config.maxContextTokens
            )

            // 2b. Plugin `pre_llm_call`: inject hook context into the current
            // user message (reference: Hermes injects into the user message
            // only, so the cached system prompt stays byte-stable).
            if let decision = await HookBus.shared.queryBlocking("pre_llm_call", [
                "session_id": .string(sessionID),
            ]), case .context(let injection) = decision, !injection.isEmpty {
                Self.injectTurnAdvisories(into: &messages, blocks: ["Hook context:\n\(injection)"])
            }

            // MoA advisory context (reference moa_loop parity) — injected into
            // the current user message, not an extra system message.
            if config.moa.enabled {
                let moaResult = await moaService.aggregate(
                    userPrompt: messageHistory.last(where: { $0.role == .user })?.content ?? "",
                    apiMessages: Self.apiForm(messages)
                )
                if !moaResult.advisoryBlock.isEmpty {
                    Self.injectTurnAdvisories(into: &messages, blocks: ["Advisory context from reference models (Mixture of Agents):\n\(moaResult.advisoryBlock)"])
                }
            }

            var accumulatedContent = ""
            var streamUsage: Usage?
            var accumulatedToolCalls: [ToolCall] = []
            // Fresh stream → fresh scrubber state (a hung thinking block from
            // an interrupted prior stream must not taint this turn's output).
            streamThinkScrubber.reset()

            do {
                let stream = try await callStreamWithRetry(
                    client: currentClient,
                    makeClient: { await self.freshClient() ?? fallbackClient },
                    // Snapshot each message's wire content (api_content sidecar)
                    // so the exact bytes sent are recorded for replay fidelity.
                    messages: messages.map { $0.snapshotAPI() },
                    tools: toolSchemas,
                    timeout: config.maxTurnDuration,
                    reasoningEffort: currentReasoningEffort,
                    emit: emit
                )

                for try await delta in stream {
                    if let usage = delta.usage {
                        streamUsage = usage
                        emit(.usage(usage))
                    }
                    if let reasoning = delta.reasoning, !reasoning.isEmpty {
                        emit(.reasoningDelta(reasoning))
                    }
                    if let content = delta.content {
                        // Strip streamed reasoning blocks with a stateful
                        // scrubber (reference `StreamingThinkScrubber`): a
                        // batch per-delta regex erases the open tag and
                        // leaks the reasoning that follows. Partial tags at
                        // delta boundaries are held back until resolved;
                        // flushed by `finishReason`/end-of-stream.
                        let visible = streamThinkScrubber.feed(content)
                        accumulatedContent += visible
                        if !visible.isEmpty {
                            emit(.textDelta(visible))
                        }
                    }
                    if let toolCallDeltas = delta.toolCalls {
                        for tcd in toolCallDeltas {
                            if tcd.index < accumulatedToolCalls.count {
                                let existing = accumulatedToolCalls[tcd.index]
                                let newArgs = (existing.function.arguments) + (tcd.arguments ?? "")
                                accumulatedToolCalls[tcd.index] = ToolCall(
                                    id: tcd.id ?? existing.id,
                                    type: "function",
                                    function: ToolCallFunction(
                                        name: tcd.name ?? existing.function.name,
                                        arguments: newArgs
                                    )
                                )
                            } else if let id = tcd.id, let name = tcd.name {
                                let tc = ToolCall(
                                    id: id,
                                    type: "function",
                                    function: ToolCallFunction(
                                        name: name,
                                        arguments: tcd.arguments ?? ""
                                    )
                                )
                                accumulatedToolCalls.append(tc)
                            }
                        }
                    }
                    if let finish = delta.finishReason {
                        streamFinishReason = finish
                        break
                    }
                }
                // a cancelled turn's stream may end normally (AsyncSequence
                // cancellation surfaces as end-of-sequence in some paths), so
                // check before the partial is classified and reported as a
                // completed answer.
                if Task.isCancelled {
                    turnInterrupted = false
                    return
                }
                // End of stream: flush any held-back partial-tag prose that
                // turned out not to be a real tag (reference flush()). If
                // still inside an unterminated block, flush() discards it.
                let tail = streamThinkScrubber.flush()
                if !tail.isEmpty {
                    accumulatedContent += tail
                    emit(.textDelta(tail))
                }
            } catch {
                if Task.isCancelled || error is CancellationError {
                    turnInterrupted = false
                    return
                }
                let errorClass = classifyError(error)

                // Wall-clock budget exceeded (maxTurnDuration): the stream
                // lived too long even while making progress. Unlike a stale
                // stream this is terminal for the turn — reconnecting restarts
                // the same clock.
                if error is StreamTotalTimeoutError {
                    let text = "The model request exceeded the maximum turn duration. Please try again or shorten the context."
                    emit(.textDelta(text))
                    emit(.completed(finalText: text))
                    await persistConversationIfNeeded()
                    return
                }

                // Stale-stream recovery (reference staleness watchdog with
                // patience budget + give-up streak): reconnect once per turn,
                // then give up after the streak threshold.
                if error is StaleStreamError {
                    _ = await staleTracker.recordStale()
                    if await staleTracker.shouldGiveUp {
                        let text = "The model stream stalled repeatedly. Please try again."
                        emit(.textDelta(text))
                        emit(.completed(finalText: text))
                        await persistConversationIfNeeded()
                        return
                    }
                    if !turnRecoveryState.primaryRecoveryAttempted {
                        turnRecoveryState.primaryRecoveryAttempted = true
                        logger.warning("stale stream detected; reconnecting")
                        currentClient = freshClient() ?? currentClient
                        continue
                    }
                }

                // Rate-limit recovery: honor Retry-After, bounded per turn.
                if case LLMError.rateLimited(let retryAfter) = error,
                   turnRecoveryState.rateLimitRecoveries < TurnRecoveryState.maxRateLimitRecoveries {
                    turnRecoveryState.rateLimitRecoveries += 1
                    await rateLimitTracker.recordThrottle(route: rateLimitRoute(), retryAfter: retryAfter)
                    let delay = FailureBackoff.delay(for: .rateLimit, attempt: 0, retryAfter: retryAfter)
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    continue
                }

                // Credential rotation: an auth failure means this key is bad.
                if case LLMError.authenticationFailed = error,
                   let rotated = await rotatedClient() {
                    currentClient = rotated
                    continue
                }

                if errorClass == .permanent || errorClass == .retryable {
                    if fallbackIndex < fallbacks.count {
                        let fallbackModel = fallbacks[fallbackIndex]
                        fallbackIndex += 1
                        currentModelName = fallbackModel
                        currentClient = OpenAICompatibleClient(
                            baseURL: config.baseURL,
                            apiKey: config.apiKey,
                            model: fallbackModel,
                            httpClient: hc
                        )
                        continue
                    }
                }
                emit(.failed("Error: \(error.localizedDescription)"))
                await persistConversationIfNeeded()
                return
            }

            // Truncation recovery (same contract as runTurnLoop).
            let streamFinish = streamFinishReason ?? ""
            if (streamFinish == "length" || streamFinish == "max_tokens"),
               accumulatedToolCalls.isEmpty,
               !accumulatedContent.isEmpty,
               truncationContinuations < Self.maxTruncationContinuations {
                messageHistory.append(Message(role: .assistant, content: accumulatedContent))
                messageHistory.append(Message(role: .system, content: Self.truncationNudge))
                truncationContinuations += 1
                continue
            }

            // Tool calls take precedence over content — classify with the
            // same rules as runTurnLoop (see classifyTurn).
            switch Self.classifyTurn(
                content: accumulatedContent,
                toolCalls: accumulatedToolCalls.isEmpty ? nil : accumulatedToolCalls
            ) {
            case .text(let content):
                messageHistory.append(Message(role: .assistant, content: content, apiContent: content))
                turnRecoveryState.markProviderSuccess()
                if let streamUsage { await recordUsage(streamUsage) }
                emit(.completed(finalText: content))
                await persistConversationIfNeeded()
                return

            case .toolCalls(let toolCalls):
                messageHistory.append(Message(
                    role: .assistant,
                    content: accumulatedContent.isEmpty ? nil : accumulatedContent,
                    toolCalls: toolCalls,
                    apiContent: accumulatedContent.isEmpty ? nil : accumulatedContent
                ))

                let outcomes = await executeToolCalls(toolCalls, emit: emit)
                for (call, result) in outcomes {
                    messageHistory.append(Message(
                        role: .tool,
                        content: result,
                        name: call.function.name,
                        toolCallID: call.id,
                        apiContent: result
                    ))
                }
                appendedToolResults = !outcomes.isEmpty
                turnRecoveryState.markProviderSuccess()
                if let streamUsage { await recordUsage(streamUsage) }
                continue

            case .empty:
                // Bounded nudges for the same two failure modes as
                // runTurnLoop, then plain re-prompting.
                if streamFinish == "tool_calls",
                   emptyToolCallsNudges < Self.maxEmptyToolCallsNudges {
                    messageHistory.append(Message(role: .system, content: Self.emptyToolCallsNudge))
                    emptyToolCallsNudges += 1
                    continue
                }
                if appendedToolResults,
                   emptyAfterToolsNudges < Self.maxEmptyAfterToolsNudges {
                    messageHistory.append(Message(role: .system, content: Self.emptyAfterToolsNudge))
                    emptyAfterToolsNudges += 1
                    continue
                }
                // Whitespace-only prefix — keep the loop going, but bounded by
                // the empty-response storm guard (reference).
                turnRecoveryState.emptyStormStreak += 1
                if turnRecoveryState.emptyStormStreak >= TurnRecoveryState.emptyStormThreshold {
                    emit(.textDelta(RecoveryNudges.emptyStormExhaustedMessage))
                    emit(.completed(finalText: RecoveryNudges.emptyStormExhaustedMessage))
                    await persistConversationIfNeeded()
                    return
                }
                continue
            }

        }

        let limitText = "The conversation reached the maximum iteration limit. Please start a new session."
        emit(.textDelta(limitText))
        emit(.completed(finalText: limitText, terminalReason: "max_iterations"))
        await persistConversationIfNeeded()
    }

    /// Call the LLM with retry logic, circuit breaker, and exponential backoff.
    ///
    /// - Parameters:
    ///   - client: The LLM client to use.
    ///   - messages: The message history to send.
    ///   - tools: The tool schemas to include.
    ///   - timeout: Per-call timeout in seconds (default: 120).
    /// - Returns: The LLM response.
    /// - Throws: ``LLMError`` if all retries are exhausted or the error is permanent.
    ///   Throws ``CircuitBreakerError.open`` if the circuit is open.
    private func callWithRetry(
        client: any LLMClient,
        makeClient: @escaping @Sendable () async -> any LLMClient,
        messages: [Message],
        tools: [[String: Any]]?,
        timeout: Int = 120,
        reasoningEffort: String? = nil
    ) async throws -> LLMResponse {
        // Admission, not a state read: `admit()` performs the open → half-open
        // transition once the reset window elapses. Gating on `currentState()`
        // left a tripped breaker rejecting every call until the process
        // restarted — a 30-second outage disabled the agent for good.
        try await circuitBreaker.admit()

        var lastError: Error? = nil
        /// Client rebuilt by PRIMARY transport recovery (used only after a
        /// transport-level failure; the injected client stays authoritative).
        var recoveredClient: (any LLMClient)? = nil
        let toolsData: Data?
        if let tools, !tools.isEmpty {
            toolsData = try JSONSerialization.data(withJSONObject: tools)
        } else {
            toolsData = nil
        }

        for attempt in 0..<retryHandler.maxRetries {
            do {
                // a stopped turn must not start (or retry) a model request.
                try Task.checkCancellation()
                let activeClient = recoveredClient ?? client
                let toolsArg: [[String: Any]]?
                if let toolsData {
                    toolsArg = try JSONSerialization.jsonObject(with: toolsData) as? [[String: Any]]
                } else {
                    toolsArg = nil
                }

                let toolsPayload: Data
                if let toolsArg {
                    toolsPayload = try JSONSerialization.data(withJSONObject: toolsArg)
                } else {
                    toolsPayload = Data()
                }

                let result = try await withThrowingTaskGroup(of: LLMResponse.self) { group in
                    group.addTask {
                        let deserialized: [[String: Any]]?
                        if toolsPayload.isEmpty {
                            deserialized = nil
                        } else {
                            deserialized = try JSONSerialization.jsonObject(
                                with: toolsPayload
                            ) as? [[String: Any]]
                        }
                        return try await activeClient.complete(
                            messages: messages,
                            tools: deserialized,
                            reasoningEffort: reasoningEffort
                        )
                    }

                    if timeout > 0 {
                        group.addTask {
                            try await Task.sleep(
                                nanoseconds: UInt64(timeout) * 1_000_000_000
                            )
                            throw LLMError.timeout(TimeInterval(timeout))
                        }
                    }

                    let result = try await group.next()
                    group.cancelAll()

                    guard let response = result else {
                        throw LLMError.timeout(TimeInterval(timeout))
                    }

                    // Record metrics using the calibrated counter, not /4
                    await Metrics.shared.recordTokens(self.tokenCounter.count(response.content ?? ""))
                    return response
                }

                // Success — reset circuit breaker
                await circuitBreaker.reset()
                await rateLimitTracker.recordSuccess(route: rateLimitRoute())
                turnRecoveryState.markProviderSuccess()
                await recordUsage(result.usage)
                return result
            } catch {
                if Task.isCancelled || error is CancellationError {
                    throw CancellationError()
                }
                lastError = error
                let errorClass = classifyError(error)
                await Metrics.shared.recordError("\(errorClass)")
                let failure = ErrorClassifier.classify(error)

                // Rate-limit backoff honoring Retry-After (reference).
                if case LLMError.rateLimited(let retryAfter) = error {
                    await rateLimitTracker.recordThrottle(route: rateLimitRoute(), retryAfter: retryAfter)
                    let delay = FailureBackoff.delay(for: .rateLimit, attempt: attempt, retryAfter: retryAfter)
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    continue
                }

                // Empty-response storm guard (reference `_check_empty_storm`):
                // empty 200s retry, but a streak means the provider is stuck —
                // stop with a visible reason instead of looping.
                if case LLMError.emptyResponse = error {
                    turnRecoveryState.emptyStormStreak += 1
                    logger.warning("empty response \(turnRecoveryState.emptyStormStreak)/\(TurnRecoveryState.emptyStormThreshold) from provider")
                    if turnRecoveryState.emptyStormStreak > TurnRecoveryState.emptyStormThreshold {
                        throw error
                    }
                }

                // Primary transport recovery: rebuild the connection once per
                // turn on transport-level failures (reference
                // `_try_recover_primary_transport`).
                if !turnRecoveryState.primaryRecoveryAttempted,
                   failure.reason == .timeout || failure.reason == .tls {
                    turnRecoveryState.primaryRecoveryAttempted = true
                    logger.warning("recovering primary transport after \(failure.reason.rawValue)")
                    recoveredClient = await makeClient()
                    continue
                }

                switch errorClass {
                case .permanent:
                    throw error
                case .retryable:
                    if retryHandler.shouldRetry(attempt) {
                        try await retryHandler.wait(for: attempt)
                        continue
                    }
                case .contextOverflow:
                    // the provider just told us the request is too large —
                    // no gate: an estimate that says otherwise is wrong.
                    await autoCompressIfNeeded(force: true)
                    if retryHandler.shouldRetry(attempt) {
                        try await retryHandler.wait(for: attempt)
                        continue
                    }
                }
            }
        }

        // All retries exhausted — record failure with circuit breaker
        if let last = lastError {
            await circuitBreaker.recordFailure(last)
        }

        throw lastError ?? LLMError.networkError("Request failed after \(retryHandler.maxRetries) retries")
    }

    /// Call the LLM with streaming response, retry logic, and circuit breaker.
    private func callStreamWithRetry(
        client: any LLMClient,
        makeClient: @escaping @Sendable () async -> any LLMClient,
        messages: [Message],
        tools: [[String: Any]]?,
        timeout: Int = 120,
        reasoningEffort: String? = nil,
        emit: (@Sendable (AgentTurnEvent) -> Void)? = nil
    ) async throws -> any AsyncSequence<LLMDelta, Error> {
        // Admission, not a state read — see `callWithRetry`.
        try await circuitBreaker.admit()

        var lastError: Error? = nil
        /// Client rebuilt by PRIMARY transport recovery (used only after a
        /// transport-level failure; the injected client stays authoritative).
        var recoveredClient: (any LLMClient)? = nil
        let toolsData: Data?
        if let tools, !tools.isEmpty {
            toolsData = try JSONSerialization.data(withJSONObject: tools)
        } else {
            toolsData = nil
        }

        // Staleness patience for this request (reference stream stale watchdog).
        let patience = streamPatience(for: messages)

        for attempt in 0..<retryHandler.maxRetries {
            do {
                // a stopped turn must not start (or retry) a model request.
                try Task.checkCancellation()
                let activeClient = recoveredClient ?? client
                let toolsArg: [[String: Any]]?
                if let toolsData {
                    toolsArg = try JSONSerialization.jsonObject(with: toolsData) as? [[String: Any]]
                } else {
                    toolsArg = nil
                }

                let stream = activeClient.stream(
                    messages: messages,
                    tools: toolsArg,
                    reasoningEffort: reasoningEffort
                )

                await circuitBreaker.reset()
                await rateLimitTracker.recordSuccess(route: rateLimitRoute())
                turnRecoveryState.markProviderSuccess()
                // Apply the per-provider stale watchdog (reference
                // stream-stale patience budget) and the caller's wall-clock
                // budget (`timeout`, i.e. maxTurnDuration): a stream that
                // trickles forever must still be bounded.
                return IdleTimeoutStream(
                    stream,
                    idleSeconds: patience,
                    totalSeconds: timeout > 0 ? Double(timeout) : nil
                )
            } catch {
                if Task.isCancelled || error is CancellationError {
                    throw CancellationError()
                }
                lastError = error
                let errorClass = classifyError(error)
                let failure = ErrorClassifier.classify(error)

                // Rate-limit backoff honoring Retry-After (reference).
                if case LLMError.rateLimited(let retryAfter) = error {
                    await rateLimitTracker.recordThrottle(route: rateLimitRoute(), retryAfter: retryAfter)
                    let delay = FailureBackoff.delay(for: .rateLimit, attempt: attempt, retryAfter: retryAfter)
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    continue
                }

                // Empty-response storm guard (reference `_check_empty_storm`).
                if case LLMError.emptyResponse = error {
                    turnRecoveryState.emptyStormStreak += 1
                    logger.warning("empty response \(turnRecoveryState.emptyStormStreak)/\(TurnRecoveryState.emptyStormThreshold) from provider (stream)")
                    if turnRecoveryState.emptyStormStreak > TurnRecoveryState.emptyStormThreshold {
                        throw error
                    }
                }

                // Primary transport recovery on transport failures.
                if !turnRecoveryState.primaryRecoveryAttempted,
                   failure.reason == .timeout || failure.reason == .tls {
                    turnRecoveryState.primaryRecoveryAttempted = true
                    logger.warning("recovering primary transport after \(failure.reason.rawValue)")
                    recoveredClient = await makeClient()
                    continue
                }

                switch errorClass {
                case .permanent:
                    throw error
                case .retryable:
                    if retryHandler.shouldRetry(attempt) {
                        try await retryHandler.wait(for: attempt)
                        continue
                    }
                case .contextOverflow:
                    // the provider just told us the request is too large —
                    // no gate: an estimate that says otherwise is wrong.
                    await autoCompressIfNeeded(emit: emit, force: true)
                    if retryHandler.shouldRetry(attempt) {
                        try await retryHandler.wait(for: attempt)
                        continue
                    }
                }
            }
        }

        if let last = lastError {
            await circuitBreaker.recordFailure(last)
        }
        throw lastError ?? LLMError.networkError("Request failed after \(retryHandler.maxRetries) retries")
    }

    // MARK: - Credential Rotation

    /// Park the current API key (it just failed auth) and build a client with
    /// the next available key. Returns nil when no rotation is possible.
    private func rotatedClient() async -> OpenAICompatibleClient? {
        guard let pool = credentialPool, await pool.count > 1, let hc = httpClient else { return nil }
        await pool.reportExhaustion(key: currentAPIKey)
        guard let next = await pool.acquireLease(), next != currentAPIKey else { return nil }
        currentAPIKey = next
        logger.warning("rotating API key after authentication failure")
        return OpenAICompatibleClient(
            baseURL: config.baseURL,
            apiKey: next,
            model: currentModelName,
            httpClient: hc
        )
    }

    /// Record a turn's usage into the local ledger (reference usage_pricing +
    /// credits_tracker parity; local JSON — usage is not session data).
    private func recordUsage(_ usage: Usage?) async {
        guard let usage else { return }
        // Real-token gate: the previous request's actual prompt tokens are the
        // strongest available signal (estimates can undershoot).
        lastRecordedPromptTokens = usage.promptTokens
        let route = BillingRoute(
            provider: config.provider,
            model: currentModelName,
            baseURL: config.baseURL.absoluteString
        )
        await usageLedger.record(
            route: route,
            usage: CanonicalUsage(
                inputTokens: usage.promptTokens,
                outputTokens: usage.completionTokens,
                cacheReadTokens: usage.cachedPromptTokens ?? 0,
                cacheWriteTokens: 0,
                reasoningTokens: 0,
                requestCount: 1
            )
        )
    }

    /// Rebuild the primary transport client from current state (reference
    /// `_try_recover_primary_transport`: fresh connection, fresh credentials
    /// — once per turn). Used when the transport itself went bad (timeout,
    /// TLS, reset) rather than the model or key.
    private func freshClient() -> OpenAICompatibleClient? {
        guard let hc = self.httpClient else { return nil }
        return OpenAICompatibleClient(
            baseURL: config.baseURL,
            apiKey: currentAPIKey,
            model: currentModelName,
            httpClient: hc
        )
    }

    /// Route label for rate-limit tracking (provider/model), matching reference'
    /// per-route buckets.
    private func rateLimitRoute() -> String {
        "\(config.provider)/\(currentModelName)"
    }

    /// Stream patience for the current model (reference staleness watchdog).
    private func streamPatience(for messages: [Message]) -> Double {
        let estimated = messages.reduce(0) { $0 + self.tokenCounter.count($1.content ?? "") }
        let meta = ModelMetadataRegistry.shared.metadata(for: currentModelName, provider: config.provider)
        return StalenessPolicy.streamPatience(estimatedTokens: estimated, metadata: meta)
    }

    // MARK: - Wire Laundering

    /// Redact likely secrets from text before it enters model context.
    /// NSRegularExpression is thread-safe, so these are safe static patterns.
    private static let secretPatterns: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"\bsk-[A-Za-z0-9_-]{16,}\b"#),
        try! NSRegularExpression(pattern: #"\bgh[pousr]_[A-Za-z0-9]{20,}\b"#),
        try! NSRegularExpression(pattern: #"\bAKIA[0-9A-Z]{16}\b"#),
        try! NSRegularExpression(pattern: #"\bBearer\s+[A-Za-z0-9._\-]{16,}\b"#),
        try! NSRegularExpression(pattern: #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#),
    ]

    static func redactSecrets(_ text: String) -> String {
        var result = text
        for pattern in secretPatterns {
            let full = NSRange(result.startIndex..<result.endIndex, in: result)
            result = pattern.stringByReplacingMatches(
                in: result, options: [], range: full, withTemplate: "***REDACTED***"
            )
        }
        return result
    }

    /// Convert `[Message]` to the wire API form (reference api_messages shape)
    /// so MoA advisory views can preserve tool calls and results.
    static func apiForm(_ messages: [Message]) -> [[String: Any]] {
        messages.map { message in
            var dict: [String: Any] = ["role": message.role.rawValue]
            if let content = message.content { dict["content"] = content }
            if let calls = message.toolCalls, !calls.isEmpty {
                dict["tool_calls"] = calls.map { call in
                    [
                        "id": call.id,
                        "type": "function",
                        "function": [
                            "name": call.function.name,
                            "arguments": call.function.arguments,
                        ],
                    ]
                }
            }
            return dict
        }
    }

    /// Inject per-turn advisory context (plugin `pre_llm_call` context, MoA
    /// advisory) into the LAST user message rather than as an extra system
    /// message — keeping the cached system prompt byte-stable (reference:
    /// Hermes injects these into the user message only). Advisories are
    /// per-turn and deliberately NOT persisted into messageHistory.
    static func injectTurnAdvisories(into messages: inout [Message], blocks: [String]) {
        let joined = blocks
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        guard !joined.isEmpty, let idx = messages.lastIndex(where: { $0.role == .user }) else { return }
        let existing = messages[idx].content ?? ""
        let combined = existing.isEmpty ? joined : existing + "\n\n" + joined
        messages[idx] = Message(role: .user, content: combined)
    }

    /// Post-execution laundering (reference `redact.py` parity): terminal tool
    /// output is scrubbed for secret shapes before it is shown to the model.
    static func launderToolResult(_ call: ToolCall, _ result: String) async -> String {
        if call.function.name == "terminal" {
            return Redactor.redact(Redactor.redactTerminalOutput(result))
        }
        return result
    }

    /// Canonicalize a tool call's arguments JSON (parse + re-serialize). A
    /// corrupted payload becomes `{}` so the tool gets a clean, parseable
    /// shape instead of an unparseable one.
    private static func canonicalizeToolCall(_ call: ToolCall) -> ToolCall {
        let args = call.function.arguments
        let canonical: String
        if let data = args.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data),
           let reparsed = try? JSONSerialization.data(withJSONObject: obj) {
            canonical = String(data: reparsed, encoding: .utf8) ?? args
        } else {
            canonical = "{}"
        }
        return ToolCall(
            id: call.id,
            type: call.type,
            function: ToolCallFunction(name: call.function.name, arguments: canonical)
        )
    }

    /// Launder a message array before sending it to the provider or before
    /// restoring it into history (reference api_messages parity):
    /// - drop orphaned tool results (no matching preceding assistant call);
    /// - add missing stubs so every assistant tool call has a result;
    /// - drop thinking-only assistant turns, merging a user message that
    ///   becomes adjacent *because of the drop* (never across turn
    ///   boundaries — those must stay visible to the model);
    /// - canonicalize tool-call argument JSON;
    /// - redact secrets from tool contents.
    static func sanitizeMessages(_ messages: [Message]) -> [Message] {
        // Precompute the set of tool-call IDs declared by assistant messages
        // in one pass. Every assistant message with tool calls survives Pass 1
        // (only thinking-only — content empty AND no tool calls — assistants
        // are dropped), so "does an accepted assistant carry this call id" is
        // exactly "does any input assistant carry it" — an O(1) membership
        // test instead of the previous O(n²) scan of `cleaned` for every tool
        // message. This is the dominant allocation in long tool-heavy
        // transcripts; the old scan made each round O(n²) in history length.
        var validToolCallIDs: Set<String> = []
        validToolCallIDs.reserveCapacity(messages.count / 2)
        for msg in messages where msg.role == .assistant {
            for call in msg.toolCalls ?? [] {
                validToolCallIDs.insert(call.id)
            }
        }
        // Pass 1: drop orphans, canonicalize, strip thinking-only, redact,
        // and repair only the adjacency the drop itself creates.
        var cleaned: [Message] = []
        var mergeNextUser = false
        for msg in messages {
            switch msg.role {
            case .tool:
                guard let id = msg.toolCallID,
                      validToolCallIDs.contains(id)
                else { continue } // orphaned result with no preceding call — drop
                mergeNextUser = false
                let content = msg.content.map { redactSecrets($0) }
                cleaned.append(Message(
                    role: .tool, content: content, name: msg.name,
                    toolCallID: msg.toolCallID, createdAt: msg.createdAt
                ))
            case .assistant:
                let thinkingOnly = (msg.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && (msg.toolCalls ?? []).isEmpty
                if thinkingOnly {
                    // Only a drop directly after a user message creates an
                    // adjacency that needs repair.
                    mergeNextUser = (cleaned.last?.role == .user)
                    continue
                }
                mergeNextUser = false
                if let calls = msg.toolCalls {
                    cleaned.append(Message(
                        role: .assistant, content: msg.content, name: msg.name,
                        toolCalls: calls.map { canonicalizeToolCall($0) },
                        toolCallID: msg.toolCallID, createdAt: msg.createdAt,
                        reasoning: msg.reasoning, usage: msg.usage, tps: msg.tps
                    ))
                } else {
                    cleaned.append(msg)
                }
            case .user:
                if mergeNextUser, cleaned.last?.role == .user {
                    let last = cleaned[cleaned.count - 1]
                    let combined = (last.content ?? "") + "\n\n" + (msg.content ?? "")
                    cleaned[cleaned.count - 1] = Message(role: .user, content: combined, createdAt: last.createdAt)
                } else {
                    cleaned.append(msg)
                }
                mergeNextUser = false
            default:
                mergeNextUser = false
                cleaned.append(msg)
            }
        }
        // Pass 2: missing stubs — every assistant tool call needs a result.
        // Equivalent O(1) formulation of the old `following.contains(...)`
        // scan: a result exists AFTER index `idx` iff the LAST position of a
        // tool message with that id is > idx. One dictionary pass, then
        // O(1) per call instead of O(n) per call (previously O(n²) overall).
        var lastToolResultPosition: [String: Int] = [:]
        for (idx, msg) in cleaned.enumerated() where msg.role == .tool {
            if let id = msg.toolCallID {
                lastToolResultPosition[id] = idx
            }
        }
        var withStubs: [Message] = []
        for (idx, msg) in cleaned.enumerated() {
            withStubs.append(msg)
            guard msg.role == .assistant, let calls = msg.toolCalls else { continue }
            for call in calls {
                guard let last = lastToolResultPosition[call.id], last > idx else {
                    withStubs.append(Message(
                        role: .tool,
                        content: "<no result - tool call was never executed>",
                        name: call.function.name,
                        toolCallID: call.id
                    ))
                    continue
                }
            }
        }
        // Pass 3: reference message sanitization — unicode/control cleanup and
        // interrupted tool-sequence closing (synthetic results for unpaired
        // trailing calls; a no-op for well-formed transcripts).
        return MessageSanitizer.sanitize(withStubs)
    }

    // MARK: - Tool Dispatch

    /// Tools that can execute arbitrary code or shell commands. These are the
    /// tools the approval manager gates: a manual/smart approval policy is
    /// meaningless if a process-execution path can sidestep it entirely.
    /// (Read-only tools deliberately stay ungated.)
    /// Which tools route through the approval gate. Control actions on
    /// processes (agent-owned `process kill`, machine `process_watch
    /// signal`) are gated like destructive shell commands.
    static func requiresApprovalForTool(named name: String, arguments: String) -> Bool {
        switch name {
        case "terminal", "execute_code":
            return true
        case "process":
            return actionIs("kill", in: arguments)
        case "process_watch":
            return actionIs("signal", in: arguments)
        default:
            return false
        }
    }

    /// The text the approval gate judges for one tool call.
    ///
    /// `ApprovalRequest.command` carries the tool call's payload, and for the
    /// process-execution tools the meaningful text is a field of it: `command`
    /// for `terminal`, `code` for `execute_code`. Passing the raw arguments
    /// JSON hid the command from the hardline patterns (whose forms are
    /// anchored to a bare command) and from the persisted allowlist (which
    /// stores bare commands), so both bypasses only worked by accident of the
    /// presenter unwrapping. Anything unrecognised is judged verbatim.
    static func approvalSubject(for call: ToolCall) -> String {
        let arguments = call.function.arguments
        guard let data = arguments.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return arguments }
        let field: String?
        switch call.function.name {
        case "terminal": field = object["command"] as? String
        case "execute_code": field = object["code"] as? String
        default: field = nil
        }
        guard let field, !field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return arguments
        }
        return field
    }

    /// Tolerant scan of a tool-arguments JSON string for
    /// `"action" : "signal"` (any whitespace between tokens).
    static func actionIs(_ action: String, in arguments: String) -> Bool {
        guard let range = arguments.range(of: "\"action\"") else { return false }
        let i = range.upperBound
        let chars = arguments[i...]
        var idx = chars.startIndex
        func skipWhitespace() {
            while idx < chars.endIndex, chars[idx].isWhitespace { idx = chars.index(after: idx) }
        }
        skipWhitespace()
        guard idx < chars.endIndex, chars[idx] == ":" else { return false }
        idx = chars.index(after: idx)
        skipWhitespace()
        guard idx < chars.endIndex, chars[idx] == "\"" else { return false }
        idx = chars.index(after: idx)
        let valueStart = idx
        while idx < chars.endIndex, chars[idx] != "\"" { idx = chars.index(after: idx) }
        let value = String(chars[valueStart..<min(idx, chars.endIndex)])
        return value == action
    }

    /// Bounded recovery budgets. Each limits how many times a synthetic nudge
    /// is injected for a failure mode before the loop falls through to plain
    /// re-prompting (overall bounded by ``Configuration.maxIterations``).
    static let maxEmptyAfterToolsNudges = 2
    static let maxEmptyToolCallsNudges = 3
    static let maxTruncationContinuations = 2

    /// Nudge injected after tool results produced no response content.
    static let emptyAfterToolsNudge =
        "The previous turn ended without any response content. Using the tool results above, provide your answer now."
    /// Nudge injected when finish_reason is `tool_calls` but no calls arrived.
    static let emptyToolCallsNudge =
        "You requested tool calls but did not specify any. Call a tool with valid arguments, or answer directly."
    /// Nudge injected when output was truncated (finish_reason is "length").
    static let truncationNudge =
        "Your previous response was truncated. Continue exactly where it ended, without repeating yourself."

    /// Prefix marking the compression summary system message (also used to
    /// find and fold the previous summary on re-compression).
    static let compressionSummaryPrefix =
        "The following is a compressed record of earlier conversation context."

    /// Keep the system messages plus the most recent `maxMessages - systems`
    /// non-system messages (the `/compress` REPL window).
    ///
    /// The count is clamped to `>= 0` so a history whose system messages
    /// alone exceed the cap degrades to "system messages only" instead of
    /// trapping (`Array.suffix(_:)` raises "Can't take a suffix of negative
    /// length" for a negative argument — a process crash).
    static func compressWindow(
        history: [Message],
        systemMessages: [Message],
        maxMessages: Int
    ) -> [Message] {
        let limit = max(0, maxMessages - systemMessages.count)
        return systemMessages + Array(history.suffix(limit))
    }

    /// Floor cap for injected project context files (chars).
    static let contextFileBudgetChars = 16_000

    /// arc-parity mandatory skills framing that precedes the index.
    /// Moved to ``SkillsPrompt`` so the CLI harness and the webui turn engine
    /// share one block (the webui was drifting — bare list, no instruction).
    static let skillsMandatoryFraming = SkillsPrompt.mandatoryFraming
    /// The outcome of parsing a single LLM turn.
    ///
    /// Tool calls always take precedence over content: some providers
    /// (notably Qwen3-family reasoning models) emit a small content prefix
    /// (e.g. `"\n\n"`) alongside `tool_calls`. Returning that prefix as the
    /// final answer would silently discard the tool calls.
    enum TurnOutcome {
        case toolCalls([ToolCall])
        case text(String)
        case empty
    }

    /// Classify a parsed LLM response into a ``TurnOutcome``.
    ///
    /// - Tool calls win over content, even when both are present.
    /// - Content that is empty or whitespace-only is treated as `.empty`
    ///   (reasoning models emit `"\n\n"` prefixes that are not answers).
    static func classifyTurn(content: String?, toolCalls: [ToolCall]?) -> TurnOutcome {
        if let toolCalls, !toolCalls.isEmpty {
            return .toolCalls(toolCalls)
        }
        if let content,
           !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .text(content)
        }
        return .empty
    }

    /// Bridge translation for tool_describe / tool_call (arc parity).
    private func handleBridgeCall(name: String, argumentsJSON: String) async -> String {
        guard let data = argumentsJSON.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "Error: Invalid arguments for '\(name)'."
        }
        guard let tool = args["tool"] as? String, !tool.isEmpty else {
            return "Error: 'tool' (string) is required."
        }
        // Disabled-toolset enforcement for the bridge: tool_describe/tool_call
        // accept ANY registry tool by name (never the enabled/deferred manifest),
        // so a model can address a disabled tool and burn a turn on the rejection.
        // Reject disabled targets here, before routing into full dispatch — with
        // the same verdict and text dispatch uses.
        guard let entry = config.registry.lookup(name: tool) else {
            return "Error: Unknown tool '\(tool)'."
        }
        if let refusal = disabledToolRefusal(tool: tool, entry: entry) {
            return refusal
        }
        if name == "tool_describe" {
            let schema = ToolSchemaRenderer.schema(for: entry.tool)
            guard let pretty = try? JSONSerialization.data(withJSONObject: schema, options: [.prettyPrinted, .sortedKeys]),
                  let text = String(data: pretty, encoding: .utf8) else {
                return "Error: could not serialize schema for '\(tool)'."
            }
            return "## \(tool)\n\n\(text)"
        }
        // tool_call
        guard tool != "tool_call", tool != "tool_describe", tool != "tool_search" else {
            return "Error: cannot invoke bridge tool '\(tool)' through tool_call."
        }
        let inner: String
        if let innerArgs = args["arguments"] as? [String: Any] {
            guard let d = try? JSONSerialization.data(withJSONObject: innerArgs) else {
                return "Error: invalid 'arguments' for '\(tool)'."
            }
            inner = String(data: d, encoding: .utf8) ?? "{}"
        } else if let raw = args["arguments"] as? String, !raw.isEmpty {
            inner = raw
        } else {
            inner = "{}"
        }
        return (try? await dispatchToolCall(ToolCall(
            id: "bridge-\(UUID().uuidString)",
            function: ToolCallFunction(name: tool, arguments: inner)
        ))) ?? "Error: bridge dispatch failed for '\(tool)'."
    }

    // MARK: Tool invocation

    /// The refusal text for a tool the enablement policy removed, or nil when
    /// the tool is on.
    ///
    /// ``dispatchToolCall`` and the `tool_describe`/`tool_call` bridge both
    /// route through this, so the two paths cannot disagree about either the
    /// verdict (``ToolEnablement/isEnabled(tool:toolset:config:)``) or the
    /// wording — and the wording names the rule that actually fired: the
    /// toolset switch, or the per-tool entry.
    private func disabledToolRefusal(tool: String, entry: RegisteredTool) -> String? {
        let enablement = config.toolEnablement
        guard !ToolEnablement.isEnabled(tool: tool, toolset: entry.toolset, config: enablement) else {
            return nil
        }
        if enablement.disabledToolsets.contains(entry.toolsetName) {
            return "Error: Tool '\(tool)' is disabled (toolset '\(entry.toolsetName)' is disabled by configuration)."
        }
        return "Error: Tool '\(tool)' is disabled (the tool itself is disabled by configuration)."
    }

    // Workspace anchoring (arc parity): every handler runs with
    // `WorkspacePath.root` bound to the CLI's launch directory (the CLI has
    // no per-conversation workspace registry — reference' CLI equivalent is
    // `$TERMINAL_CWD`, also the launch cwd). The webui binds its per-session
    // workspace instead. File tools anchor relative paths to this root and
    // warn when one escapes it.
    private func dispatchToolCall(_ toolCall: ToolCall) async throws -> String {
        // ── Progressive tool disclosure bridge (reference `tools/tool_search.py`):
        // tool_describe/tool_call are not registered tools; the bridge
        // translates them and routes the target through THIS dispatch, so
        // guardrails, approvals, and tool policy all fire normally.
        if toolCall.function.name == "tool_describe" || toolCall.function.name == "tool_call" {
            return await handleBridgeCall(name: toolCall.function.name, argumentsJSON: toolCall.function.arguments)
        }

        guard let entry = config.registry.lookup(name: toolCall.function.name) else {
            return "Error: Unknown tool '\(toolCall.function.name)'."
        }
        // Disabled-tool enforcement (reference `--toolsets`: disabled toolsets
        // are removed from the registry, and `tools.disabledTools` narrows one
        // tool further). Schemas are filtered by ToolSchemaRenderer through the
        // same `ToolEnablement` verdict; dispatch must enforce it so a disabled
        // tool can never execute even when the model names it. The refusal
        // names which of the two rules fired.
        if let refusal = disabledToolRefusal(tool: toolCall.function.name, entry: entry) {
            return refusal
        }

        // ── Tool policy (reference managed tool scope): policy is
        // evaluated before any approval/danger logic and before execution. ──
        let gate = ToolPolicy.decide(
            toolName: toolCall.function.name,
            toolset: entry.toolsetName,
            config: config.toolPolicy
        )
        switch gate.action {
        case .deny:
            return "[BLOCKED by tool policy: \(toolCall.function.name) is not permitted\(gate.reason.map { " — \($0)" } ?? "")]"
        case .denyWithHint:
            // no approval prompt exists for a tool invocation: the seam is
            // command-shaped and resolves an unflagged tool name `.approved`
            // without asking anyone. Refuse, and say what the rule wanted.
            return "[BLOCKED by tool policy: \(toolCall.function.name) matches a rule that requires human approval, which this runtime cannot request\(gate.reason.map { " — \($0)" } ?? "") — switch the rule to allow, or deny it explicitly]"
        case .allow:
            break
        }

        guard let data = toolCall.function.arguments.data(using: .utf8) else {
            return "Error: Invalid arguments JSON for tool '\(toolCall.function.name)'."
        }
        var args: [String: Any]
        do {
            args = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        } catch {
            // reference `repair_tool_call_arguments`: recover corrupted JSON
            // (unescaped newlines/quotes, bare keys) before failing.
            let rawArgs = String(data: data, encoding: .utf8) ?? ""
            let repair = MessageSanitizer.repairToolCallArguments(rawArgs)
            if repair.repaired,
               let repairedArgs = try? JSONSerialization.jsonObject(
                   with: Data(repair.json.utf8)) as? [String: Any] {
                args = repairedArgs
            } else {
                // Invalid-JSON recovery (reference `_invalid_json_retries`): feed
                // the parse failure back as a tool result and let the model
                // retry — bounded per turn so a broken model cannot loop.
                turnRecoveryState.invalidJSONRetries += 1
                if turnRecoveryState.invalidJSONRetries <= TurnRecoveryState.maxInvalidJSONRetries {
                    return RecoveryNudges.invalidJSONToolResult(
                        toolName: toolCall.function.name,
                        error: String(describing: error)
                    )
                }
                return "Error: Invalid arguments JSON for tool '\(toolCall.function.name)'."
            }
        }

        // Tool guardrails (reference tool_guardrails): loop caps, per-turn
        // budgets, and repeated-call synthetic results.
        let argsBox = NonSendableBox(args)
        switch await toolGuardrails.decide(toolName: toolCall.function.name, args: argsBox) {
        case .synthetic(let message):
            return message
        case .allow:
            break
        }

        do {
            // Ambient tool dispatcher for execute_code: child Python processes
            // dispatch tools back into THIS agent (same registry, guardrails,
            // and session) via the loopback RPC server.
            await ExecuteCodeTool.dispatcher.setHost { [weak self] name, args in
                guard let self else {
                    throw ToolError.execution("execute_code host agent no longer active")
                }
                return try await self.dispatchAmbientTool(name: name, args: NonSendableBox(args))
            }
            return try await WorkspacePath.$root.withValue(config.workspaceRoot ?? FileManager.default.currentDirectoryPath) {
                try await entry.handler(argsBox.value)
            }
        } catch {
            return "Error executing tool '\(toolCall.function.name)': \(error.localizedDescription)"
        }
    }

    /// Re-enter the tool pipeline from execute_code's RPC dispatcher (returns
    /// the tool result text, same as a direct tool call).
    private func dispatchAmbientTool(name: String, args: NonSendableBox<[String: Any]>) async throws -> String {
        let data = try JSONSerialization.data(withJSONObject: args.value)
        let call = ToolCall(
            id: "ambient-\(name)",
            function: ToolCallFunction(
                name: name,
                arguments: String(data: data, encoding: .utf8) ?? "{}"))
        return try await dispatchToolCall(call)
    }

    /// Split a tool-call batch into ordered execution segments: maximal runs
    /// of parallel-safe calls, with every other call as its own single-call
    /// segment. Callers execute segments sequentially and the calls within a
    /// parallel segment concurrently, preserving emission order of results.
    ///
    /// - Parameter isParallelSafe: Whether a tool name may run concurrently
    ///   with its siblings. The caller supplies the live surface's answer
    ///   (``AgentTool/parallelSafe``) rather than this planner reading a name
    ///   table that could drift from the declarations.
    static func planToolBatch(
        _ toolCalls: [ToolCall],
        isParallelSafe: (String) -> Bool
    ) -> [[ToolCall]] {
        var segments: [[ToolCall]] = []
        var run: [ToolCall] = []
        for call in toolCalls {
            if isParallelSafe(call.function.name) {
                run.append(call)
            } else {
                if !run.isEmpty {
                    segments.append(run)
                    run = []
                }
                segments.append([call])
            }
        }
        if !run.isEmpty {
            segments.append(run)
        }
        return segments
    }

    /// Execute a batch of tool calls with a simple planner.
    ///
    /// Maximal runs of parallel-safe calls run concurrently in a ``TaskGroup``
    /// (First Law — no hand-rolled threads); every other call runs alone so
    /// side effects stay ordered. Results are returned in emission order.
    ///
    /// Every call emits ``AgentTurnEvent/toolCallStarted(id:name:arguments:)``
    /// before it runs and ``AgentTurnEvent/toolCallFinished(id:name:result:)``
    /// with its laundered result afterwards. Non-streaming callers pass the
    /// default no-op emitter.
    private func executeToolCalls(
        _ toolCalls: [ToolCall],
        emit: @Sendable (AgentTurnEvent) -> Void = { _ in }
    ) async -> [(ToolCall, String)] {
        var outcomes: [(ToolCall, String)] = []
        toolCallsThisTurn += toolCalls.count
        for segment in Self.planToolBatch(toolCalls, isParallelSafe: { name in
            toolDependencies.toolSearchRegistry.get()?.lookup(name: name)?.parallelSafe ?? false
        }) {
            for call in segment {
                emit(.toolCallStarted(
                    id: call.id, name: call.function.name, arguments: call.function.arguments
                ))
            }
            if segment.count == 1 {
                let call = segment[0]
                let result = await Self.launderToolResult(call, await runToolCall(call))
                emit(.toolCallFinished(id: call.id, name: call.function.name, result: result))
                outcomes.append((call, result))
                continue
            }
            // reference concurrent-batch watchdog parity: capped concurrency
            // (max 8) + a 420 s batch deadline. On deadline the batch is
            // abandoned and still-running calls become explicit
            // "timed out after 420.0s" results — a wedged swift test can no
            // longer hang the turn for hours.
            let batch = await ToolBatchExecutor.run(
                segment,
                nameOf: { $0.function.name },
                body: { call in
                    let result = await self.runToolCall(call)
                    return await Self.launderToolResult(call, result)
                }
            )
            for (call, outcome) in zip(segment, batch) {
                emit(.toolCallFinished(id: call.id, name: call.function.name, result: outcome.result))
                outcomes.append((call, outcome.result))
            }
        }
        // Verification evidence (reference `verification_evidence`): collect the
        // changed paths terminal tools attached, for the verify-on-stop nudge.
        for (_, result) in outcomes {
            turnChangedPaths.append(contentsOf: Self.parseEvidencePaths(result))
        }
        await maybeRunBackgroundReview(recentCalls: toolCalls.map { $0.function.name })
        return outcomes
    }

    /// Parse `[evidence] changed paths (N): a, b, …` out of a tool result.
    private static func parseEvidencePaths(_ result: String) -> [String] {
        guard let marker = result.range(of: "[evidence] changed paths ("),
              let close = result.range(of: "): ", range: marker.upperBound..<result.endIndex) else {
            return []
        }
        let tail = result[close.upperBound...]
        let line = tail.prefix(while: { $0 != "\n" })
        return line.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// reference `background_review` cadence: every `afterToolCalls` tool calls,
    /// an auxiliary model reviews the recent calls for loops/wasted work and
    /// its guidance (when not "OK") is injected into the next user turn.
    private func maybeRunBackgroundReview(recentCalls: [String]) async {
        let settings = config.backgroundReview
        guard settings.afterToolCalls > 0 else { return }
        guard toolCallsThisTurn > 0, toolCallsThisTurn % settings.afterToolCalls == 0 else { return }
        guard let router = auxRouter, let hc = httpClient,
              // Review uses the verification aux lane; the canonical 16-task
              // auxiliary set stays reference-identical (parity test guard).
              let client = router.makeClient(task: .verification, httpClient: hc) else { return }
        let windowCalls = Array(recentCalls.suffix(settings.window))
        guard !windowCalls.isEmpty else { return }
        let prompt = BackgroundReview.reviewPrompt(toolCalls: windowCalls)
        do {
            let resp = try await client.complete(
                messages: [Message(role: .user, content: prompt)],
                tools: nil,
                reasoningEffort: nil
            )
            if let guidance = BackgroundReview.guidanceBlock(resp.content ?? "") {
                pendingBackgroundGuidance = guidance
            }
        } catch {
            // Fail-open: no guidance.
        }
    }

    /// Run one tool call end to end: terminal approval gate, dispatch, and
    /// metrics. Returns the string that becomes the tool result message.
    private func runToolCall(_ toolCall: ToolCall) async -> String {
        if Self.requiresApprovalForTool(named: toolCall.function.name, arguments: toolCall.function.arguments) {
            let args = toolCall.function.arguments
            // The gate judges the ACTION, not its arguments envelope. A
            // terminal call arrives as `{"command":"rm -rf /"}`, and the
            // detector's anchored hardline patterns (`^rm -rf /$`) cannot match
            // inside JSON — the command used to be caught only by whichever
            // presenter happened to unwrap it. Unwrapping here is what makes
            // "hardline is unconditional" true for the agent's own gate, and
            // what makes the allowlist (which stores bare commands) match.
            let subject = Self.approvalSubject(for: toolCall)
            if await approvalManager.needsApproval(command: subject, sessionKey: sessionID) {
                switch await approvalManager.requestApproval(
                    command: subject,
                    description: toolCall.function.name == "terminal"
                        ? "Execute shell command"
                        : "Execute Python code",
                    sessionKey: sessionID,
                    isCronSession: config.isCronSession
                ) {
                case .denied:
                    if config.isCronSession {
                        // Unattended refusal: the agent sees the structured
                        // text mid-turn and can adapt; the job still runs
                        // and delivers. Never a prompt, never a hang.
                        let snippet = args.trimmingCharacters(in: .whitespacesAndNewlines)
                        return "BLOCKED: \(snippet.prefix(160)) — cron jobs run without a user present to approve it. Find an alternative approach that avoids this command. To let the smart classifier arbitrate flagged commands in cron jobs, set security.cronMode: smart in ~/.arc/config.json."
                    }
                    if let hit = await approvalManager.hardlineDenial(command: subject) {
                        return "Error: Command blocked by security policy (hardline: \(hit)). This command is never executable — approval cannot be granted for it."
                    }
                    // Smart mode's fail-closed diagnostic: a denial caused by a
                    // missing/offline classifier must say so, not read as a
                    // generic policy block.
                    if let reason = await approvalManager.denialReason(sessionKey: sessionID) {
                        return "Error: Command blocked by approval policy — \(reason)."
                    }
                    return "Error: Command blocked by security policy."
                case .requiresReview:
                    if config.isCronSession {
                        return "BLOCKED: command requires review — cron jobs run without a user present to approve it. Find an alternative approach."
                    }
                    return "⚠️ Command requires manual approval. Run it yourself or disable the approval system."
                case .approved:
                    break
                }
            }
        }
        // Reference plugin hook `pre_tool_call`: a hook may veto the call
        // (guardrails, policy, rate limits). The message becomes the result.
        if let decision = await HookBus.shared.queryBlocking("pre_tool_call", [
            "tool_name": .string(toolCall.function.name),
            "tool_input": .string(toolCall.function.arguments),
            "session_id": .string(sessionID),
            "task_id": .string(sessionID),
        ]), case .block(let message) = decision {
            return "Error: \(message)"
        }
        let result: String
        let start = Date()
        do {
            result = try await dispatchToolCall(toolCall)
        } catch {
            result = "Error executing tool '\(toolCall.function.name)': \(error.localizedDescription)"
        }
        await Metrics.shared.recordToolCall()
        // Reference plugin hook `post_tool_call` (observer; fire-and-forget).
        let resultSummary = String(result).prefix(8000)
        await HookBus.shared.emit("post_tool_call", [
            "tool_name": .string(toolCall.function.name),
            "tool_input": .string(toolCall.function.arguments),
            "result": .string(String(resultSummary)),
            "duration_ms": .int(Int(Date().timeIntervalSince(start) * 1000)),
            "session_id": .string(sessionID),
            "task_id": .string(sessionID),
        ])
        // Batch trajectory stats: reference success/failure semantics applied
        // to the (redaction-agnostic) raw result.
        var stat = turnToolStats[toolCall.function.name] ?? ToolCallStat()
        stat.record(ToolCallStat.resultIsError(result))
        turnToolStats[toolCall.function.name] = stat
        return Self.redactSecrets(result)
    }

    // MARK: - Prompt Building

    /// Build the system prompt as three ordered cache tiers (arc parity):
    /// - **stable**: identity, rules, tool index, environment hints — never
    ///   changes within a session, so provider prefix caches stay warm;
    /// - **context**: workspace project context files (AGENTS.md etc.);
    /// - **volatile**: skills index first, then the frozen memory/user
    ///   snapshot, then the date-only session line — the only parts that
    ///   change when the prompt is rebuilt.
    /// Results are cached and only rebuilt when the cache version changes
    /// (compression events and profile injection).
    private func buildSystemPrompt() async throws -> String {
        if lastBuiltVersion == systemPromptVersion, let cached = cachedSystemPrompt {
            return cached
        }

        // ── Stable tier ──
        let enabled: (ContextSegment) -> Bool = { self.config.contextRecipe?.isEnabled($0) ?? true }

        // ── SOUL identity slot (mirrors Hermes `load_soul_md`) ──
        // A profile-scoped SOUL replaces the hardcoded ARC Agent identity at
        // the top of the prompt. When absent the default identity is used.
        var stable: String
        if let soul = config.soulMD?.trimmingCharacters(in: .whitespacesAndNewlines), !soul.isEmpty {
            stable = soul
        } else {
            stable = """
                You are ARC Agent, an intelligent and helpful AI assistant.
                You are helpful, knowledgeable, and direct. You assist users with a wide
                range of tasks including answering questions, writing and editing code,
                analyzing information, creative work, and executing actions via your tools.

                You communicate clearly, admit uncertainty when appropriate, and prioritize
                being genuinely useful over being verbose.
                """
        }

        // The "Available Tools" index is always included — tool availability is
        // governed by `disabledToolsets` (profile/global), which filters both
        // this index and the schemas; there is no prompt-only tools toggle.
        stable += """

            ## Available Tools

            You have access to the following tools. Use them when needed to accomplish
            the user's request.

            \(buildToolsIndex())
            """

        stable += """

            ## Rules

            - Use your tools to take action — do not describe what you would do without
              actually doing it.
            - When you say you will perform an action, do it immediately.
            - Keep working until the task is actually complete.
            """

        // ── High-weight custom context: promoted into the rules tier ──
        // Position + imperative framing give it the strongest compliance.
        // (Index the items once so the context-tier rendering below can reuse
        // the same partition.)
        let customItems = config.contextRecipe?.custom ?? []
        let highCustom = customItems.filter { $0.weight == .high }
        if !highCustom.isEmpty {
            stable += "\n\n## Custom Context (High)\n\nYou MUST follow these instructions in every response:\n\n" +
                highCustom.map { $0.text }.joined(separator: "\n")
        }

        // ── Active profile & platform hint (arc parity: hermes prompt_builder) ──
        let profileLabel = (config.profileName?.isEmpty == false) ? config.profileName! : "default"
        let platformLabel = config.platformHint.isEmpty ? "cli" : config.platformHint
        stable += """

            ## Active Profile

            Active ARC profile: \(profileLabel). Other profiles live under
            ~/.arc/profiles/. Unless the user explicitly directs you to, do not
            modify another profile's skills, plugins, cron jobs, or memories.

            ## Platform

            This conversation is being served on the \(platformLabel) surface.
            """

        // ── Universal guidance (arc parity: hermes prompt_builder guides) ──
        if enabled(.guidance) {
        if config.taskCompletionGuidance {
            stable += "\n\n" + PromptGuidance.taskCompletion
        }
        if config.parallelToolCallGuidance {
            stable += "\n\n" + PromptGuidance.parallelToolCalls
        }
        if config.toolAwareGuidance {
            let toolNames = Set(config.registry.allTools.map(\.name))
            let blocks = PromptGuidance.toolAware(
                hasMemory: toolNames.contains("memory"),
                hasSessionSearch: toolNames.contains("session_search"),
                hasSkillTools: toolNames.contains("skill_manage")
                    || toolNames.contains("skills_list")
                    || toolNames.contains("skill_view")
            )
            if !blocks.isEmpty {
                stable += "\n\n" + blocks.joined(separator: "\n\n")
            }
        }
        if config.toolUseEnforcement {
            stable += "\n\n" + PromptGuidance.toolUseEnforcement(for: config.model)
        }
        }

        // Environment hints (stable per machine).
        let osDescription: String
        #if os(macOS)
        osDescription = "macOS (\(ProcessInfo.processInfo.operatingSystemVersionString))"
        #else
        osDescription = "Linux (\(ProcessInfo.processInfo.operatingSystemVersionString))"
        #endif
        if enabled(.environment) {
        stable += """


            ## Environment

            - OS: \(osDescription)
            - Home directory: \(NSHomeDirectory())
            - Desktop: \(NSHomeDirectory())/Desktop
            - Working directory for tools (relative paths resolve here): \(config.workspaceRoot ?? FileManager.default.currentDirectoryPath)
            - Use ~/... paths (or absolute paths) for user-visible locations; the `terminal` tool's shell expands `~`, and `write_file` accepts paths relative to the working directory.
            """
        }

        // ── Personality overlay (reference `/personality`, `agent.system_prompt`) ──
        if enabled(.personality), !config.personalityPrompt.isEmpty {
            stable += "\n\n## Personality\n\n\(config.personalityPrompt)"
        }

        // ── Context tier ──
        var context = ""
        // Medium-weight custom context leads the context tier (higher primacy
        // than the advisory low tier, which trails the project context). The
        // `customItems` partition was computed in the stable tier above.
        let mediumCustom = customItems.filter { $0.weight == .medium }
        if !mediumCustom.isEmpty {
            context += "## Custom Context (Medium)\n\nFollow these instructions for this session:\n\n" +
                mediumCustom.map { $0.text }.joined(separator: "\n") + "\n\n"
        }
        if enabled(.projectContext), config.injectProjectContext {
            let files = await loadContextFiles()
            if !files.isEmpty {
                context += "## Workspace & Project Context\n\n"
                for (name, content) in files {
                    context += "### \(name)\n\(content)\n\n"
                }
            }
        }

        // Low-weight custom context trails the context tier as plain advisory
        // prose (today's behaviour). Not gated by any segment toggle — it is
        // directly authored per session.
        let lowCustom = customItems.filter { $0.weight == .low }
        if !lowCustom.isEmpty {
            context += "## Custom Context (Low)\n\n" + lowCustom.map { $0.text }.joined(separator: "\n\n") + "\n\n"
        }

        // ── Volatile tier ──
        var volatile = ""
        // The mandatory framing instructs the model to load skills with
        // `skill_view`; inject the section only when the registry actually
        // exposes the loader, so the prompt never advertises a tool the
        // surface lacks.
        if enabled(.skills), !config.skills.isEmpty, config.registry.lookup(name: "skill_view") != nil {
            volatile += "## Skills (mandatory)\n\n\(Self.skillsMandatoryFraming)\n\n<available_skills>\n\(buildSkillsIndex(config.skills))\n</available_skills>\n\n"
        }
        if let memory = config.memoryProvider {
            if enabled(.memory) {
                let memoryContent = MemoryManager.scrub(try await memory.readMemory())
                if !memoryContent.isEmpty {
                    volatile += "## Memory (Your Persistent Notes)\n\n\(MemoryManager.fence(memoryContent))\n\n"
                }
            }
            if enabled(.userProfile) {
                let userContent = try await memory.readUser()
                if !userContent.isEmpty {
                    volatile += "## User Profile\n\n\(MemoryManager.scrub(userContent))\n\n"
                }
            }
        }
        if enabled(.timestamp) {
            volatile += Self.timestampLine(
                sessionID: sessionID,
                model: config.model,
                provider: config.provider,
                platform: config.platformHint
            )
        }

        let prompt = stable + "\n\n" + context + "\n\n" + volatile
        cachedSystemPrompt = prompt
        lastBuiltVersion = systemPromptVersion
        return prompt
    }

    /// Discover and cache project context files (AGENTS.md, .arc.md,
    /// CLAUDE.md, .cursorrules) from the working directory, floor-capped by
    /// the context window so they never crowd out the conversation.
    private func loadContextFiles() async -> [(name: String, content: String)] {
        if let cached = contextFilesCache { return cached }
        var result: [(name: String, content: String)] = []
        let fm = FileManager.default
        let base = config.contextDirectory ?? URL(fileURLWithPath: fm.currentDirectoryPath)
        let names = ["AGENTS.md", ".arc.md", "CLAUDE.md", ".cursorrules"]
        var budget = min(Self.contextFileBudgetChars, max(4_000, effectiveContextLimit() / 4))
        for name in names {
            let url = base.appendingPathComponent(name)
            guard fm.fileExists(atPath: url.path),
                  let data = try? Data(contentsOf: url),
                  let content = String(data: data, encoding: .utf8) else { continue }
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let take = min(trimmed.count, budget)
            result.append((name, String(trimmed.prefix(take))))
            budget -= take
            if budget <= 0 { break }
        }
        contextFilesCache = result
        return result
    }

    /// Date-only session line. Minute precision is deliberately avoided so
    /// rebuilding the prompt (rare) does not bust the provider prefix cache.
    static func timestampLine(sessionID: String, model: String, provider: String, platform: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEEE, MMMM dd, yyyy"
        return "Conversation started: \(formatter.string(from: Date())) | Session: \(sessionID.prefix(8)) | Model: \(model) | Provider: \(provider) | Platform: \(platform)"
    }

    /// Force a system-prompt rebuild on the next turn (used by compression so
    /// memory/skills are reloaded — reference `invalidate_system_prompt`).
    private func invalidateSystemPrompt() {
        cachedSystemPrompt = nil
        systemPromptVersion += 1
    }

    private func buildToolsIndex() -> String {
        // Parity with the schema disclosure: disabled toolsets are not
        // advertised in the tool index either (ProgressiveToolDisclosure
        // filters the same set for schemas).
        let tools = config.registry.allTools.filter {
            ToolEnablement.isEnabled(tool: $0.name, toolset: $0.toolset, config: config.toolEnablement)
        }
        return tools.map { tool in
            let emoji = tool.emoji ?? "🔧"
            return "\(emoji) `\(tool.name)` [\(tool.toolsetName)] — \(tool.description)"
        }.joined(separator: "\n")
    }
}
