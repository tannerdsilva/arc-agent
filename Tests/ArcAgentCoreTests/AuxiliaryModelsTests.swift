import Foundation
import Testing
@testable import ArcAgentCore
import AsyncHTTPClient

extension ArcCoreTestRoot {
    @Suite("Auxiliary models", .serialized)
    struct AuxiliaryModelsTests {

        @Test("all reference auxiliary tasks exist with canonical keys, in reference order")
        func allTasks() {
            let expected = [
                "vision", "compression", "web_extract", "approval", "goal_judge",
                "verification", "clarify",
                "mcp", "title_generation", "memory_query_rewrite", "tts_audio_tags",
                "skills_hub", "triage_specifier", "kanban_decomposer",
                "profile_describer", "curator", "board_dispatcher",
            ]
            #expect(AuxiliaryTask.allCases.map(\.key) == expected)
            #expect(AuxiliaryTask.allCases.count == 17)
            for task in AuxiliaryTask.allCases {
                #expect(!task.displayName.isEmpty)
                #expect(!task.detail.isEmpty)
            }
        }

        @Test("legacy arc-agent keys map to their reference-canonical tasks")
        func legacyAliases() {
            #expect(AuxiliaryTask(configKey: "title_gen") == .titleGeneration)
            #expect(AuxiliaryTask(configKey: "triage") == .triageSpecifier)
            #expect(AuxiliaryTask(configKey: "title_generation") == .titleGeneration)
            #expect(AuxiliaryTask(configKey: "triage_specifier") == .triageSpecifier)
        }

        @Test("overrides encode with snake_case field names (base_url/api_key)")
        func fieldCoding() throws {
            let ov = AuxiliaryOverride(provider: "custom", model: "qwen-vl", baseURL: "http://x/v1", apiKey: "k")
            let data = try JSONEncoder().encode(ov)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: String]
            #expect(json?["model"] == "qwen-vl")
            #expect(json?["base_url"] == "http://x/v1")
            #expect(json?["api_key"] == "k")
            #expect(json?["baseURL"] == nil)
            // both spellings decode
            for text in [
                #"{"provider":"c","model":"m","base_url":"u","api_key":"k"}"#,
                #"{"provider":"c","model":"m","baseURL":"u","apiKey":"k"}"#,
            ] {
                let back = try JSONDecoder().decode(AuxiliaryOverride.self, from: Data(text.utf8))
                #expect(back.baseURL == "u")
                #expect(back.apiKey == "k")
            }
        }

        @Test("resolved() merges overrides over the main model, inheriting gaps")
        func resolution() {
            let main = ModelConfig(defaultModel: "gpt-4o", provider: "openai", baseURL: "https://api.openai.com/v1")
            var set = AuxiliaryModelSet()
            set.byTask[.vision] = AuxiliaryOverride(model: "qwen-vl", baseURL: "http://127.0.0.1:8000/v1")

            let routed = set.resolved(for: .vision, over: main, apiKey: "mainkey")
            #expect(routed.model == "qwen-vl")
            #expect(routed.provider == "openai")
            #expect(routed.baseURL == "http://127.0.0.1:8000/v1")
            #expect(routed.apiKey == "mainkey")                 // override has no key → main

            #expect(set.resolved(for: .titleGeneration, over: main).model == "gpt-4o")
            #expect(set.resolved(for: .titleGeneration, over: main).apiKey == "")

            // provider "auto" means "inherit the main provider" (reference behavior)
            set.byTask[.mcp] = AuxiliaryOverride(provider: "auto", model: "mcp-1")
            #expect(set.resolved(for: .mcp, over: main).provider == "openai")
        }

        @Test("router exposes hasOverride and resolves endpoints")
        func routerResolves() throws {
            let main = ModelConfig(defaultModel: "deepseek-v4-flash", provider: "custom", baseURL: "http://llm/v1")
            var set = AuxiliaryModelSet()
            set.byTask[.compression] = AuxiliaryOverride(model: "mini", baseURL: "http://aux/v1", apiKey: "auxkey")
            let router = AuxiliaryModelRouter(set: set, main: main, mainAPIKey: "mainkey")

            #expect(router.hasOverride(.compression))
            #expect(!router.hasOverride(.titleGeneration))

            let c = router.resolved(.compression)
            #expect(c.model == "mini")
            #expect(c.baseURL == "http://aux/v1")
            #expect(c.apiKey == "auxkey")

            let inherited = router.resolved(.titleGeneration)
            #expect(inherited.model == "deepseek-v4-flash")
            #expect(inherited.baseURL == "http://llm/v1")
            #expect(inherited.apiKey == "mainkey")

            // makeClient builds clients for both overridden and inherited tasks
            let hc = HTTPClient(eventLoopGroupProvider: .singleton)
            defer { _ = hc.shutdown() }
            #expect(router.makeClient(task: .compression, httpClient: hc) != nil)
            #expect(router.makeClient(task: .titleGeneration, httpClient: hc) != nil)
        }

        @Test("extra_body decodes nested JSON, rides resolved(), and merges top-level into the request body")
        func extraBodyPassthrough() throws {
            // nested object + bool decodes (the Nemotron thinking-mode shape)
            let json = #"{"compression":{"model":"nemo","extra_body":{"chat_template_kwargs":{"enable_thinking":false}}}}"#
            let set = try JSONDecoder().decode(AuxiliaryModelSet.self, from: Data(json.utf8))
            let ov = try #require(set.byTask[.compression])
            #expect(ov.isSet)   // extra_body alone routes the task
            #expect(ov.extraBody?["chat_template_kwargs"] == .object(["enable_thinking": .bool(false)]))

            let main = ModelConfig(defaultModel: "gpt-4o", provider: "openai", baseURL: "https://api.openai.com/v1")
            let r = set.resolved(for: .compression, over: main, apiKey: "k")
            let kwargs = try #require(r.extraBody["chat_template_kwargs"])
            #expect(kwargs == .object(["enable_thinking": .bool(false)]))
            #expect(kwargs.any as? [String: Bool] == ["enable_thinking": false])
            // no extra_body on an unconfigured task
            #expect(set.resolved(for: .titleGeneration, over: main).extraBody.isEmpty)

            // round-trips through encode
            let back = try JSONDecoder().decode(AuxiliaryModelSet.self, from: JSONEncoder().encode(set))
            #expect(back == set)
        }

        @Test("OpenAICompatibleClient merges extra_body keys at the top level of the request body")
        func extraBodyMergedIntoRequest() throws {
            let hc = HTTPClient(eventLoopGroupProvider: .singleton)
            defer { _ = hc.shutdown() }
            let client = OpenAICompatibleClient(
                baseURL: URL(string: "https://api.example.com/v1")!,
                apiKey: "test",
                model: "m",
                httpClient: hc,
                extraBody: ["chat_template_kwargs": .object(["enable_thinking": .bool(false)])]
            )
            let body = try client.requestBodyForTesting(messages: [Message(role: .user, content: "hi")], tools: nil, stream: false)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let kwargs = try #require(json["chat_template_kwargs"] as? [String: Any])
            #expect(kwargs["enable_thinking"] as? Bool == false)
            #expect(json["model"] as? String == "m")   // base fields intact
        }

        @Test("decodes a reference-shaped auxiliary block tolerantly and round-trips")
        func tolerantDecode() throws {
            let json = """
            {"vision":{"model":"qwen-vl","base_url":"http://x/v1"},
             "web_extract":{"provider":"custom"},
             "title_gen":{"model":"legacy"},
             "approval":{"model":"a1"},
             "unknown_task":{"model":"z"}}
            """
            let set = try JSONDecoder().decode(AuxiliaryModelSet.self, from: Data(json.utf8))
            #expect(set.byTask[.vision]?.model == "qwen-vl")
            #expect(set.byTask[.vision]?.baseURL == "http://x/v1")
            #expect(set.byTask[.webExtract]?.provider == "custom")
            // the legacy "title_gen" key maps onto the canonical task
            #expect(set.byTask[.titleGeneration]?.model == "legacy")
            #expect(set.byTask[.approval]?.model == "a1")
            #expect(!set.byTask.keys.contains { $0.key == "title_gen" })
            #expect(set.byTask.count == 4)               // legacy + 3 canonical; unknown ignored

            let encoded = try JSONEncoder().encode(set)
            let back = try JSONDecoder().decode(AuxiliaryModelSet.self, from: encoded)
            #expect(back == set)
        }

        @Test("ArcConfig carries an auxiliary block with tolerant decode")
        func arcConfigIntegration() throws {
            let json = #"{"model":{"defaultModel":"x"},"auxiliary":{"title_generation":{"model":"tiny"}}}"#
            let cfg = try JSONDecoder().decode(ArcConfig.self, from: Data(json.utf8))
            #expect(cfg.auxiliary.override(for: .titleGeneration)?.model == "tiny")
            #expect(cfg.auxiliary.override(for: .vision) == nil)
            #expect(cfg.auxiliary.resolved(for: .triageSpecifier, over: cfg.model).model == "x")
        }

        /// the reference oMLX deployment, expressed as a config VALUE.
        ///
        /// pinned here as a fixture rather than read from the maintainer's live
        /// `~/.arc/config.json`: the live read asserted one particular
        /// deployment, so it was red on every machine configured with a
        /// different provider, and it `return`ed silently when the file was
        /// absent — neither a test of arc nor a reliable live check. the
        /// routing it asserted is a property of a config value, so a fixture
        /// pins it on any machine.
        ///
        /// the load-bearing assertions are the per-task routing and that the
        /// main model is untouched: a mistyped or renamed aux key decodes to
        /// "no override" silently, which is exactly the regression this catches.
        @Test("a reference-shaped auxiliary block decodes and routes every task")
        func referenceLayoutDecodesAndRoutes() throws {
            let json = """
            {
              "model": {
                "defaultModel": "deepseek-v4-flash-vision-exp",
                "provider": "custom",
                "baseURL": "https://api.deepseek.com/v1"
              },
              "auxiliary": {
                "compression":       { "model": "Qwen3.6-35B-A3B-OptiQ-4bit", "base_url": "http://127.0.0.1:8000/v1" },
                "web_extract":       { "model": "LFM2.5-8B-A1B-MLX-bf16",     "base_url": "http://127.0.0.1:8000/v1" },
                "approval":          { "model": "LFM2.5-8B-A1B-MLX-bf16",     "base_url": "http://127.0.0.1:8000/v1" },
                "mcp":               { "model": "LFM2.5-8B-A1B-MLX-bf16",     "base_url": "http://127.0.0.1:8000/v1" },
                "title_generation":  { "model": "LFM2.5-8B-A1B-MLX-bf16",     "base_url": "http://127.0.0.1:8000/v1" },
                "tts_audio_tags":    { "model": "LFM2.5-8B-A1B-MLX-bf16",     "base_url": "http://127.0.0.1:8000/v1" },
                "triage_specifier":  { "model": "LFM2.5-8B-A1B-MLX-bf16",     "base_url": "http://127.0.0.1:8000/v1" },
                "kanban_decomposer": { "model": "LFM2.5-8B-A1B-MLX-bf16",     "base_url": "http://127.0.0.1:8000/v1" },
                "profile_describer": { "model": "LFM2.5-8B-A1B-MLX-bf16",     "base_url": "http://127.0.0.1:8000/v1" },
                "curator":           { "model": "LFM2.5-8B-A1B-MLX-bf16",     "base_url": "http://127.0.0.1:8000/v1" },
                "skills_hub":        { "model": "LFM2.5-8B-A1B-MLX-bf16",     "base_url": "http://127.0.0.1:8000/v1" }
              }
            }
            """
            let cfg = try JSONDecoder().decode(ArcConfig.self, from: Data(json.utf8))
            let main = cfg.model

            // compression -> the Qwen model
            let comp = cfg.auxiliary.resolved(for: .compression, over: main)
            #expect(comp.model == "Qwen3.6-35B-A3B-OptiQ-4bit")

            // everything else reference routes to LFM2
            for task in [AuxiliaryTask.webExtract, .approval, .mcp, .titleGeneration,
                         .ttsAudioTags, .triageSpecifier, .kanbanDecomposer,
                         .profileDescriber, .curator, .skillsHub] {
                let r = cfg.auxiliary.resolved(for: task, over: main)
                #expect(r.model == "LFM2.5-8B-A1B-MLX-bf16", "\(task.key) should route to LFM2")
                #expect(r.baseURL == "http://127.0.0.1:8000/v1", "\(task.key) should hit local oMLX")
            }

            // main model stays the remote deepseek box; vision is unset (nothing)
            #expect(main.defaultModel == "deepseek-v4-flash-vision-exp")
            #expect(cfg.auxiliary.override(for: .vision) == nil)
        }
    }
}

extension ArcCoreTestRoot {
    @Suite("Approval smart mode", .serialized)
    struct ApprovalSmartTests {

        // D2 (§2.5) strengthened this contract: smart mode NEVER prompts.
        // These assertions used to pin `.requiresReview` for a risky verdict —
        // the behavior the slice removes. A suspicious-or-worse verdict, and a
        // missing/unreachable classifier, now fail CLOSED with a diagnostic.
        @Test("smart mode decisions follow the LLM classifier without prompting")
        func classifierDrivesDecisions() async {
            let classifier: @Sendable (String) async -> DangerLevel? = { cmd in
                if cmd.contains("mkfs") { return .critical }
                return .safe
            }
            let m = ApprovalManager(mode: .smart, classifier: classifier)

            // flagged by the regex layer, and the classifier says critical →
            // denied (no presenter was ever wired, and none would be consulted).
            let rCritical = await m.requestApproval(command: "mkfs.ext4 /dev/disk9", description: "", sessionKey: "s1")
            #expect(rCritical == .denied)
            #expect(await m.needsApproval(command: "mkfs.ext4 /dev/disk9", sessionKey: "s1"))

            // flagged, safe verdict → approved
            let rSafe = await m.requestApproval(command: "rm -rf /tmp/x", description: "", sessionKey: "s2")
            #expect(rSafe == .approved)

            // unflagged: approved, and the classifier is not consulted at all
            let rClean = await m.requestApproval(command: "ls -la", description: "", sessionKey: "s3")
            #expect(rClean == .approved)
            #expect(!(await m.needsApproval(command: "ls -la", sessionKey: "s3")))
        }

        @Test("smart mode fails closed when the classifier is unavailable")
        func fallback() async {
            let unavailable = ApprovalManager(mode: .smart, classifier: { _ in nil })
            // "rm -rf /tmp/x" is a dangerous soft-layer pattern; with no verdict
            // there is nobody to ask and nothing to trust → denied, with a
            // surfaced reason. (Hardline targets like "rm -rf /etc" deny
            // outright — see HardlineLayerTests.)
            let rDanger = await unavailable.requestApproval(command: "rm -rf /tmp/x", description: "", sessionKey: "s")
            #expect(rDanger == .denied)
            #expect(await unavailable.denialReason(sessionKey: "s") != nil)
            // benign command → approved: unflagged commands never need a verdict
            let rSafe = await unavailable.requestApproval(command: "echo hi", description: "", sessionKey: "s2")
            #expect(rSafe == .approved)
        }

        @Test("manual and off modes are unchanged by the classifier")
        func otherModes() async {
            // Manual mode: unflagged commands never prompt (Phase 2 wiring);
            // flagged commands require review when no presenter is set. Manual
            // is the one mode where `.requiresReview` still exists — smart
            // fails closed instead.
            let manual = ApprovalManager(mode: .manual, classifier: { _ in .safe })
            #expect(await manual.requestApproval(command: "echo hi", description: "", sessionKey: "s") == .approved)
            #expect(await manual.requestApproval(command: "rm -rf /tmp/x", description: "", sessionKey: "s") == .requiresReview)
            let off = ApprovalManager(mode: .off, classifier: { _ in .critical })
            #expect(await off.requestApproval(command: "anything", description: "", sessionKey: "s") == .approved)
            // ...but hardline denies in every mode, classifier notwithstanding.
            #expect(await off.requestApproval(command: "rm -rf /", description: "", sessionKey: "s") == .denied)
        }
    }
}
