import Foundation
import Testing

@testable import ArcAgentCore

extension ArcCoreTestRoot {
    /// GROUNDZERO slice 6: a tool surface owns its dependencies.
    ///
    /// Before this suite, every late-bound tool dependency lived in a
    /// `nonisolated(unsafe) static var`: the agent created the resource after
    /// the registry existed and then pointed the tool at it by assigning the
    /// process global. Two `ArcAgent`s in one daemon process therefore shared
    /// one pointer, and the last surface to start won — agent A's `todo` tool
    /// answered out of agent B's list.
    ///
    /// These tests build two surfaces with *different* resources and assert
    /// that neither can observe the other's.
    @Suite("Tool dependencies")
    struct ToolDependencyTests {

        /// A board that keeps its tasks in memory, so two of them are
        /// distinguishable by what they contain.
        private actor MemoryBoard: KanbanBoard {
            private var tasks: [KanbanTask] = []

            func create(_ task: KanbanTask) async throws { tasks.append(task) }
            func get(id: String) async throws -> KanbanTask? { tasks.first { $0.id == id } }
            func update(_ task: KanbanTask) async throws {
                if let i = tasks.firstIndex(where: { $0.id == task.id }) { tasks[i] = task }
            }
            func delete(id: String) async throws { tasks.removeAll { $0.id == id } }
            func list(status: TaskStatus?, assignee: String?, limit: Int) async throws -> [KanbanTask] {
                let filtered = tasks.filter { status == nil || $0.status == status }
                return Array(filtered.prefix(limit))
            }
            func transition(id: String, to newStatus: TaskStatus) async throws {
                guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
                tasks[i].status = newStatus
            }
            func addDependency(parentID: String, childID: String) async throws {}
            func recomputeReady() async throws {}
        }

        private func tool(_ registry: CompileTimeToolRegistry, _ name: String) throws -> any AgentTool {
            try #require(registry.lookup(name: name)).tool
        }

        /// The defect, at the level a second agent in the same process sees it:
        /// surface A's `todo` tool must keep acting on A's list after surface B
        /// is wired with its own.
        @Test("two surfaces do not share tool state")
        func twoAgentsDoNotShareToolState() async throws {
            let storesA = TodoStoreRegistry()
            let storesB = TodoStoreRegistry()

            // Two surfaces, each wired with its own map — the shape an agent
            // uses: the registry exists first, the resource is bound after.
            let depsA = ToolDependencies()
            depsA.todoStores.set(storesA)
            let surfaceA = try ArcAgentCore.testRegistry(dependencies: depsA)
            let depsB = ToolDependencies()
            depsB.todoStores.set(storesB)
            let surfaceB = try ArcAgentCore.testRegistry(dependencies: depsB)

            // A writes through its own tool, in session "s".
            _ = try await SkillContext.$sessionID.withValue("s") {
                try await tool(surfaceA, "todo").handler([
                    "todos": [["id": "a1", "content": "A only", "status": "pending"]],
                    "merge": false,
                ])
            }

            // B's list is B's: it never sees A's item — even for the same
            // session id, because the maps themselves are separate.
            let readB = try await SkillContext.$sessionID.withValue("s") {
                try await tool(surfaceB, "todo").handler([:])
            }
            #expect(!readB.contains("A only"), "surface B observed surface A's todo list: \(readB)")

            // And A's tool still acts on A's store — this is the assertion the
            // process global breaks, because wiring B re-pointed A's tool too.
            let readA = try await SkillContext.$sessionID.withValue("s") {
                try await tool(surfaceA, "todo").handler([:])
            }
            #expect(readA.contains("A only"), "surface A lost its own todo list: \(readA)")
            #expect(await storesA.store(for: "s").read().count == 1)
            #expect(await storesB.store(for: "s").read().isEmpty)
        }

        /// The same shape for kanban, at the layer the unified `kanban` tool
        /// actually isolates on: board namespaces. Two agents (or two boards
        /// on one store) must never observe each other's tasks.
        @Test("two boards do not share tasks")
        func twoBoardsDoNotShareTasks() async throws {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("board-iso-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let store = FileCardStore(arcHome: tmp)

            _ = try await store.createTask(CardTask(title: "A task"), board: "a")
            let listB = try await store.listTasks(board: "b", filter: CardListFilter())
            #expect(listB.isEmpty, "board b observed board a's task")
            let listA = try await store.listTasks(board: "a", filter: CardListFilter())
            #expect(listA.count == 1 && listA.first?.title == "A task", "board a lost its own task")
        }

        /// The other half of the invariant: a *real* agent fills the slots its
        /// surface reads, with resources it owns. Two independent surfaces
        /// therefore end up with two different maps, and a call through A's
        /// tool mutates A's store — never B's.
        @Test("each agent fills the slots its own surface reads")
        func agentFillsItsOwnSlots() async throws {
            func makeAgent() throws -> (ToolDependencies, CompileTimeToolRegistry, ArcAgent) {
                let deps = ToolDependencies()
                let registry = try ArcAgentCore.testRegistry(dependencies: deps)
                let config = ArcAgent.Configuration(
                    model: "test-model",
                    provider: "openai",
                    baseURL: URL(string: "https://api.openai.com/v1")!,
                    apiKey: "sk-test",
                    registry: registry,
                    sessionStore: VolatileSessionStore(),
                    memoryProvider: nil,
                    persistSessions: false
                )
                return (deps, registry, ArcAgent(config: config))
            }

            let (depsA, surfaceA, _) = try makeAgent()
            let (depsB, surfaceB, _) = try makeAgent()

            let storesA = try #require(depsA.todoStores.get(), "agent A never filled its todo slot")
            let storesB = try #require(depsB.todoStores.get(), "agent B never filled its todo slot")
            #expect(storesA !== storesB, "two agents shared one todo map")
            #expect(depsA.delegationManager.get() != nil)
            #expect(depsB.delegationManager.get() != nil)
            #expect(depsA.delegationManager.get() !== depsB.delegationManager.get())

            _ = try await SkillContext.$sessionID.withValue("s") {
                try await tool(surfaceA, "todo").handler([
                    "todos": [["id": "a1", "content": "A only", "status": "pending"]],
                    "merge": false,
                ])
            }
            let aStore = await storesA.store(for: "s")
            let bStore = await storesB.store(for: "s")
            #expect(await aStore.read().count == 1, "A's tool wrote outside A's map")
            #expect(await bStore.read().isEmpty, "A's tool wrote into B's map")

            let readB = try await SkillContext.$sessionID.withValue("s") {
                try await tool(surfaceB, "todo").handler([:])
            }
            #expect(!readB.contains("A only"))
        }

        /// A surface that outlives the agent minted over it keeps its map: the
        /// per-turn agent must fill an *empty* slot, never replace a populated
        /// one. This is the web UI's shape — one registry, an agent per turn.
        @Test("a per-turn agent does not replace the surface's todo map")
        func surfaceMapSurvivesAgentRebuild() async throws {
            let deps = ToolDependencies()
            let surface = try ArcAgentCore.testRegistry(dependencies: deps)
            func mint() -> ArcAgent {
                ArcAgent(config: ArcAgent.Configuration(
                    model: "test-model",
                    provider: "openai",
                    baseURL: URL(string: "https://api.openai.com/v1")!,
                    apiKey: "sk-test",
                    registry: surface,
                    sessionStore: VolatileSessionStore(),
                    memoryProvider: nil,
                    persistSessions: false
                ))
            }

            _ = mint()
            let first = try #require(deps.todoStores.get())
            _ = try await SkillContext.$sessionID.withValue("s") {
                try await tool(surface, "todo").handler([
                    "todos": [["id": "a1", "content": "kept", "status": "pending"]],
                    "merge": false,
                ])
            }

            // the next turn's agent adopts the same surface.
            _ = mint()
            let second = try #require(deps.todoStores.get())
            #expect(first === second, "a per-turn agent replaced the surface's todo map")

            let reread = try await SkillContext.$sessionID.withValue("s") {
                try await tool(surface, "todo").handler([:])
            }
            #expect(reread.contains("kept"), "the chat's list died with the turn's agent: \(reread)")
        }
    }
}
