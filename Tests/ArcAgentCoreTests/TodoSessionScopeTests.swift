import Foundation
import Testing

@testable import ArcAgentCore

extension ArcCoreTestRoot {
    /// One tool surface serves every chat, so the `todo` list must be keyed by
    /// the **session that is calling**, not by whichever agent was minted last.
    ///
    /// The web UI builds one registry at boot and mints a fresh `ArcAgent` per
    /// turn; each turn's agent adopted the same registry — and therefore the
    /// same `ToolDependencies` bundle. Before this suite, that bundle carried a
    /// single `ToolDependency<TodoStore>` slot that every agent overwrote in
    /// its initializer, while the `todo` handler resolved the slot at *call*
    /// time. Two concurrent chats therefore fought over one list: the agent
    /// minted most recently owned it, and a call from any other still-open chat
    /// wrote straight into that agent's store. The same overwrite also erased a
    /// chat's list on its next turn, because the next turn minted another
    /// agent.
    ///
    /// These tests drive the handler the way the turn engine does — inside
    /// `SkillContext.$sessionID` — so the session identity under test is the
    /// identity production actually binds.
    @Suite("Todo session scoping", .serialized)
    struct TodoSessionScopeTests {

        private func tool(_ registry: CompileTimeToolRegistry) throws -> any AgentTool {
            try #require(registry.lookup(name: "todo")).tool
        }

        /// The web UI's turn shape: a per-turn agent over one shared surface.
        private func mintAgent(_ registry: CompileTimeToolRegistry) -> ArcAgent {
            ArcAgent(config: ArcAgent.Configuration(
                model: "test-model",
                provider: "openai",
                baseURL: URL(string: "https://api.openai.com/v1")!,
                apiKey: "sk-test",
                registry: registry,
                sessionStore: VolatileSessionStore(),
                memoryProvider: nil,
                persistSessions: false
            ))
        }

        private func write(
            _ tool: any AgentTool, _ id: String, _ content: String, merge: Bool
        ) async throws -> String {
            try await tool.handler([
                "todos": [["id": id, "content": content, "status": "pending"]],
                "merge": merge,
            ])
        }

        @Test("two concurrent sessions never observe each other's list")
        func concurrentSessionsAreIsolated() async throws {
            // one surface, one dependency bundle — the web UI's shape
            let surface = try ArcAgentCore.testRegistry()

            // session A's turn starts and claims a list
            _ = mintAgent(surface)
            _ = try await SkillContext.$sessionID.withValue("session-a") {
                try await write(tool(surface), "a1", "A only", merge: false)
            }

            // session B's turn starts while A is still open
            _ = mintAgent(surface)

            // A makes one more call after B started. Before the fix this wrote
            // into B's store, because the slot had been overwritten.
            _ = try await SkillContext.$sessionID.withValue("session-a") {
                try await write(tool(surface), "a2", "A second", merge: true)
            }

            let readB = try await SkillContext.$sessionID.withValue("session-b") {
                try await tool(surface).handler([:])
            }
            #expect(!readB.contains("A only") && !readB.contains("A second"),
                    "session B observed session A's todos: \(readB)")

            let readA = try await SkillContext.$sessionID.withValue("session-a") {
                try await tool(surface).handler([:])
            }
            #expect(readA.contains("A only") && readA.contains("A second"),
                    "session A lost its own list: \(readA)")
        }

        @Test("a session keeps its list across per-turn agent rebuilds")
        func listSurvivesTurnRebuild() async throws {
            let surface = try ArcAgentCore.testRegistry()

            _ = mintAgent(surface)
            _ = try await SkillContext.$sessionID.withValue("session-a") {
                try await write(tool(surface), "a1", "A only", merge: false)
            }

            // the next turn mints another agent over the same surface: the list
            // is the session's, not the agent's, so it must still be there.
            _ = mintAgent(surface)
            let reread = try await SkillContext.$sessionID.withValue("session-a") {
                try await tool(surface).handler([:])
            }
            #expect(reread.contains("A only"),
                    "the session's list died with the turn's agent: \(reread)")
        }
    }
}
