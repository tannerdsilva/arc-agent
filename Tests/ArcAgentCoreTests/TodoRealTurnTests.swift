import AsyncHTTPClient
import Foundation
import Testing

@testable import ArcAgentCore

// MARK: - A scripted client that drives `todo`

/// What the scripted turn asks the tool to do.
enum TodoAction: Sendable {
    /// Write a list (replaces it).
    case write([[String: String]])
    /// Read the list back, with no `todos` argument.
    case read
}

/// Turn 1 dispatches `todo` with the configured action; turn 2 answers with
/// whatever the tool returned. The point is not the conversation — it is that
/// dispatch runs through the **real turn loop**, so the `SkillContext`s
/// binding under test is the one production binds.
private struct TodoScriptedLLM: LLMClient {

    let action: TodoAction

    private func assertSchemas(_ tools: [[String: Any]]?) throws {
        guard let tools, !tools.isEmpty else {
            throw LLMError.decodingError("TodoScriptedLLM: expected tool schemas")
        }
    }

    private func arguments() -> String {
        switch action {
        case .read:
            // an empty object: no `todos`, so the tool reads.
            return "{}"
        case .write(let items):
            let todos = items.map { item -> [String: Any] in
                [
                    "id": item["id"] ?? "",
                    "content": item["content"] ?? "",
                    "status": item["status"] ?? "pending",
                ]
            }
            let payload: [String: Any] = ["todos": todos, "merge": false]
            let data = try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            return String(data: data, encoding: .utf8)!
        }
    }

    func complete(messages: [Message], tools: [[String: Any]]?) async throws -> LLMResponse {
        try assertSchemas(tools)
        // Only a tool result that *ends this turn's* history counts. Searching
        // the whole history would find an earlier turn's result and echo it
        // back without calling the tool at all — which is how a leak hides.
        if let last = messages.last, last.role == .tool, let result = last.content {
            return LLMResponse(content: result, toolCalls: nil, finishReason: "stop", usage: nil)
        }
        return LLMResponse(
            content: nil,
            toolCalls: [
                ToolCall(
                    id: "call_todo",
                    function: ToolCallFunction(name: "todo", arguments: arguments())
                )
            ]
        )
    }

    func stream(messages: [Message], tools: [[String: Any]]?) -> AsyncThrowingStream<LLMDelta, Error> {
        // `runConversation` drives `complete`; the stream exists only to
        // satisfy the protocol.
        AsyncThrowingStream { $0.finish() }
    }
}

extension ArcCoreTestRoot {
    /// The defect as a user hits it: two chats, one running daemon.
    ///
    /// These drive the **real turn loop** (`runConversation`), so `todo` is
    /// dispatched through `withSkillContext` — the same TaskLocal binding
    /// production uses. A fix that only worked when a test set the TaskLocal
    /// by hand would pass the lower-level suite and fail here.
    @Suite("Todo across real turns", .serialized)
    struct TodoRealTurnTests {

        private func makeAgent(
            surface: CompileTimeToolRegistry,
            sessionID: String,
            action: TodoAction,
            httpClient: HTTPClient
        ) async -> ArcAgent {
            let config = ArcAgent.Configuration(
                model: "test-model",
                provider: "openai",
                baseURL: URL(string: "https://api.openai.com/v1")!,
                apiKey: "sk-test",
                registry: surface,
                sessionStore: VolatileSessionStore(),
                memoryProvider: nil,
                skills: [],
                maxIterations: 4,
                maxTurnDuration: 60,
                persistSessions: false,
                approvalMode: .off,
                query: nil,
                maxContextTokens: 64_000,
                sessionID: sessionID
            )
            let agent = ArcAgent(config: config)
            await agent.setupClient(httpClient: httpClient)
            await agent.setClient(TodoScriptedLLM(action: action))
            return agent
        }

        @Test("two chats over one surface keep separate lists through real turns")
        func twoChatsThroughRealTurns() async throws {
            let httpClient = HTTPClient(eventLoopGroupProvider: .singleton)
            defer { _ = httpClient.shutdown() }

            // one surface — the web UI's shape — shared by both chats.
            let surface = try ArcAgentCore.testRegistry()

            // Chat A writes its plan. A's item must land in A's list.
            let agentA = await makeAgent(
                surface: surface, sessionID: "real-a",
                action: .write([["id": "a1", "content": "A ONLY ITEM", "status": "pending"]]),
                httpClient: httpClient
            )
            let replyA = try await agentA.runConversation(message: "plan A")
            #expect(replyA.contains("A ONLY ITEM"), "chat A's own list is broken: \(replyA)")

            // Chat B runs while A's agent is still alive, over the same
            // surface — the exact shape that used to hand B A's list. B reads
            // *without* writing, so an empty answer is the correct one.
            let agentB = await makeAgent(
                surface: surface, sessionID: "real-b",
                action: .read,
                httpClient: httpClient
            )
            let replyB = try await agentB.runConversation(message: "what is my plan")
            #expect(!replyB.contains("A ONLY ITEM"), "chat B saw chat A's list: \(replyB)")
            #expect(replyB.contains("\"total\":0"), "chat B should start empty: \(replyB)")

            // And A's list is still A's, read through a fresh agent on the
            // same surface.
            let readBackA = await makeAgent(
                surface: surface, sessionID: "real-a",
                action: .read,
                httpClient: httpClient
            )
            let rereadA = try await readBackA.runConversation(message: "what is my plan")
            #expect(rereadA.contains("A ONLY ITEM"), "chat A lost its list after B ran: \(rereadA)")
        }

        @Test("a chat keeps its list across per-turn agents")
        func listSurvivesRealTurnRebuild() async throws {
            let httpClient = HTTPClient(eventLoopGroupProvider: .singleton)
            defer { _ = httpClient.shutdown() }

            let surface = try ArcAgentCore.testRegistry()

            let firstTurn = await makeAgent(
                surface: surface, sessionID: "real-c",
                action: .write([["id": "c1", "content": "C KEEPS THIS", "status": "pending"]]),
                httpClient: httpClient
            )
            let wrote = try await firstTurn.runConversation(message: "plan C")
            #expect(wrote.contains("C KEEPS THIS"), "chat C's own list is broken: \(wrote)")

            // the web UI mints a fresh agent for every turn.
            let secondTurn = await makeAgent(
                surface: surface, sessionID: "real-c",
                action: .read,
                httpClient: httpClient
            )
            let reread = try await secondTurn.runConversation(message: "what is my plan")
            #expect(reread.contains("C KEEPS THIS"), "the list died with the turn's agent: \(reread)")
        }
    }
}
