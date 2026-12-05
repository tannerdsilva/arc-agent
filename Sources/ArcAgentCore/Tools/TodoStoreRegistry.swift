import Foundation

// MARK: - Session-keyed todo storage
//
// The `todo` list belongs to a **session**, not to an agent instance.
//
// One tool surface serves many chats: the web UI builds a registry once and
// mints a fresh `ArcAgent` per turn, and every one of those agents adopted the
// same registry — and therefore the same dependency bundle. A single
// `ToolDependency<TodoStore>` slot could only ever hold one agent's store, so
// the agent minted most recently owned the list and every other chat wrote into
// it. The same overwrite erased a chat's list on its next turn, because the
// next turn minted another agent.
//
// The store is therefore keyed by the session that is *calling*, resolved when
// the tool runs from ``SkillContext/sessionID`` — the same TaskLocal the turn
// engine already binds around every tool dispatch (``SkillViewTool`` reads it
// for the same reason). A surface owns the registry, so two agents over one
// surface see one chat's list, and two chats over one surface never do.

/// The per-surface map of session id → todo list.
///
/// An actor (First Law): tool handlers run concurrently under the parallel
/// batch executor, so map mutation must be serialized.
///
/// The empty session id is a real key, not a miss: callers with no session
/// (CLI introspection, a batch run, a render fixture) all share one list rather
/// than silently landing in some live chat's list.
public actor TodoStoreRegistry {

    private var stores: [String: TodoStore] = [:]

    public init() {}

    /// The list for `sessionID`, created on first use.
    ///
    /// Creating on read (rather than on some "session start" event) is what
    /// makes this correct for surfaces that never see a session start: the
    /// first `todo` call for a chat claims its list, and nothing else can
    /// claim it afterwards.
    public func store(for sessionID: String) -> TodoStore {
        if let existing = stores[sessionID] { return existing }
        let made = TodoStore()
        stores[sessionID] = made
        return made
    }

    /// Ids that currently have a list. Observability for tests and for a caller
    /// that wants to prune a deleted chat.
    public func sessionIDs() -> [String] {
        Array(stores.keys).sorted()
    }

    /// Drop `sessionID`'s list. Called when a chat is deleted: a resurrected
    /// session id must not inherit a dead chat's tasks.
    public func removeSession(_ sessionID: String) {
        stores.removeValue(forKey: sessionID)
    }
}
