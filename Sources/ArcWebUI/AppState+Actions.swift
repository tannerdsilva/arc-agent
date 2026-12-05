import ArcAgentCore
import ArcToolKit
import Foundation
import WebUI

// MARK: - AppState: UI actions (controller-facing)

extension AppState {

    // MARK: Navigation + mode flags

    func switchView(_ v: ViewID) async {
        // Land on content, not on a "select something" canvas: a list/detail
        // page opens with its first item chosen when nothing is chosen yet. An
        // existing choice is kept, so leaving and returning finds the same
        // skill / profile / tool / document / job still open.
        switch v {
        case .skills:
            if selectedSkill == nil { selectedSkill = skills.first?.name }
        case .profiles:
            if selectedProfile == nil { selectedProfile = profiles.first?.name }
        case .tools:
            if selectedTool == nil { selectedTool = registry.allTools.first?.name }
        case .memory:
            if memoryDoc == nil { await openMemoryDoc("memory") }
            // The panel is per-chat: landing on it re-reads the open document
            // from the active chat's profile, so an editor never holds one
            // profile's text while a save resolves another's. A no-op when no
            // document is open.
            await reloadMemoryPanelDocument()
        case .tasks:
            // the panel renders from the store-backed cache; refresh on open.
            await refreshScheduledJobs()
            if tasksSelectedID == nil { tasksSelectedID = settings.scheduledJobs.first?.id }
        default:
            break
        }
        // The tab switch runs last: it owns the shared-reset inventory and the
        // task-chat materialization, now that the selection above is in place.
        await switchTab(v.rawValue)
    }

    func setLogFilter(_ f: String) {
        logFilter = f
    }

    func isLogsView() -> Bool {
        activeTabID == "logs"
    }

    /// Chat-region fragments (panel + main + toasts).
    /// Append a message to a session by index and persist it (used for
    /// local slash-command echoes).
    func appendToSession(idx: Int, message: Message) async {
        guard sessions.indices.contains(idx) else { return }
        sessions[idx].messages.append(message)
        sessions[idx].messageCount = sessions[idx].messages.count
        sessionVersion += 1
        if let store {
            await persistMessage(message, sessionID: sessions[idx].id, store: store)
        }
    }

    /// True when a chat is a pristine "New chat": no title, no messages.
    /// The `+` guard reads this — `messageCount` is a store mirror that lags
    /// live appends, so it checks the loaded body (always cached for the
    /// active chat; eviction never drops it) and falls back to the store
    /// itself, never trusting one stale field.
    func isPristineNewChat(_ id: String) async -> Bool {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return false }
        let s = sessions[idx]
        if !(s.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        if s.messageCount > 0 || !s.messages.isEmpty { return false }
        if let store, let full = try? await store.get(id: id) {
            return full.messages.isEmpty
        }
        return true
    }

    /// a structural change happened; the push edge decides what crosses the wire.
    ///
    /// the empty batch is the signal, not a payload: `PushEdge` asks the server to
    /// re-render every page this host served and never forwards a producer's
    /// html. an empty batch still asks the door to look (see its `structural`),
    /// which is why this is not a no-op.
    ///
    /// producers that can reach a dispatch spell this through
    /// `Controller.changed()`, which answers `.refresh`: the server re-renders
    /// the dispatch session's page against the baseline it served and ships the
    /// diff itself (no-webui 2.12.0). a producer with no dispatch session — the
    /// turn loop, a background task — has no page to name, so it hands this
    /// empty batch to the pusher it was given and the door refreshes the served
    /// pages by their recorded render tokens instead.
    func structuralChange() -> [FragmentUpdate] { [] }

    func setCreateSkill(_ on: Bool) {
        createSkill = on
        if on { selectedSkill = nil }
    }

    func setCreateProfile(_ on: Bool) {
        createProfile = on
        if on {
            selectedProfile = nil
            profileSkillsDraft = []
            profileSkillsPickerOpen = false
        }
    }

    /// Open the Workspaces create form. `forChat` records the intent behind
    /// the open: the composer's "Choose workspace path" promises to switch
    /// THIS conversation, while the panel's "+" creates a standalone preset.
    /// The view switch happens first, inside this method — `switchView` closes
    /// any open create form, so setting the flag before switching views (as
    /// `ws-choose-path` once did) left nothing open.
    func openWorkspaceCreate(forChat: Bool) async {
        if activeTabID != "workspaces" {
            await switchView(.workspaces)
        }
        createWorkspace = true
        workspaceCreateForChat = forChat
    }

    func closeWorkspaceCreate() {
        createWorkspace = false
        workspaceCreateForChat = false
    }

    /// Drop the create-form drafts after a successful create (a failed
    /// attempt keeps them so the user can fix and retry).
    func clearWorkspaceCreateFields() {
        formValues["ws-name-input"] = ""
        formValues["ws-path-input"] = ""
    }

    func setActiveSession(_ id: String) async {
        // Stash the composer attachments of the chat being left, then show
        // the stashed list of the chat being opened (empty on first visit).
        if let old = activeSessionID { pendingAttachmentsBySession[old] = attachments }
        activeSessionID = id
        pendingDelete = false
        // a session switch closes the transient composer surfaces with it
        closeComposerSelectors()
        closeRowMenu()
        // UX-10: leaving an untouched draft drops it — the client-side draft
        // created by `+` never reaches the store unless a message is sent.
        if let draft = draftSessionID, draft != id {
            draftSessionID = nil
            // the untouched draft was never persisted: drop its row so the
            // sidebar does not keep a ghost "New chat" the store never lists.
            sessions.removeAll { $0.id == draft }
            sessionVersion += 1
            // The draft is gone: nothing can ever reference its staged
            // uploads or its pending-attachment list again.
            pendingAttachmentsBySession.removeValue(forKey: draft)
            AppState.removeChatUploads(sessionID: draft)
        }
        attachments = pendingAttachmentsBySession[id] ?? []
        // Follow the chat's own workspace (right panel + composer selector).
        if let id = activeSessionID {
            selectedWorkspace = settings.sessionWorkspaces[id] ?? settings.activeWorkspace
            // Lazy design: fetch this chat's messages on open (and evict
            // least-recently-opened bodies beyond the cache cap).
            await ensureSessionMessages(id)
        }
        // A chat switch changes which profile the Memory panel addresses, so
        // the open document is re-read here: the editor must never keep one
        // profile's text while a save would resolve another's.
        if activeTabID == "memory" {
            await reloadMemoryPanelDocument()
        }
        evictOverloadedCache()
    }

    /// Promote a client-side draft (created by `+`) to the in-memory draft
    /// slot. The draft is not persisted to the store until the first send.
    func setDraftSession(_ session: Session) {
        draftSessionID = session.id
        // Mirror the new chat into the in-memory sessions cache so the
        // sidebar can render it (with 0 messages) before it is persisted.
        if !sessions.contains(where: { $0.id == session.id }) {
            sessions.insert(session, at: 0)
            sessionVersion += 1
        }
    }

    /// True when `sessionID` is the untouched client-side draft created by
    /// `+` — not yet persisted to the store.
    func isDraftSession(_ sessionID: String) -> Bool {
        draftSessionID == sessionID
    }

    /// Persist the client-side draft to the store (first send). After this
    /// the draft is a normal session and `draftSessionID` is cleared.
    func persistDraftSession(_ sessionID: String) async {
        guard draftSessionID == sessionID,
              let store = storeRef(),
              let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        do {
            try await store.create(sessions[idx])
        } catch {
            LogCollector.shared.append(level: .error, text: "[store] failed to persist draft session \(String(sessionID.prefix(8))): \(error)")
            return
        }
        draftSessionID = nil
        // Reload so the store-backed list picks up the persisted session and
        // the sidebar row keeps its place.
        await reloadSessions(selecting: sessionID)
    }

    func clearPendingDelete() {
        pendingDelete = false
    }

    /// Open a shared conversation link (`?s=<id>`): select the session (also
    /// revealing it in the panel when archived) and scroll the chat to bottom.
    func openDeepLink(_ id: String) async {
        await reloadSessions(selecting: id)
        guard activeSessionID == id else { return }
        await setActiveSession(id)
        if isArchived(id) {
            setShowArchived(true)
        }
    }

    // MARK: Toasts

    @discardableResult
    func hint(_ text: String, kind: String = "info") -> Toast {
        toast(text, kind: kind)
    }

    // MARK: Form values

    func storeFormValue(_ key: String, _ value: String) {
        formValues[FieldID(key)] = value
    }

    /// Per-chat composer draft (arc parity). Persisted with a 1.5 s
    /// debounce so keystrokes don't hammer the settings file.
    ///
    /// A submit consumes the draft: a trailing input frame that still carries
    /// the just-sent text (the engine's input debounce can land up to
    /// `debounceMaxWaitMs` after the keystroke) is dropped instead of
    /// resurrecting it — the ghost-draft defect put the sent text back in the
    /// composer after a reload. Any different text is a real edit and passes.
    func storeComposerDraft(_ text: String, sessionID: String) {
        if let submitted = submittedDrafts[sessionID],
           Date().timeIntervalSince(submitted.at) < Self.draftSubmitGuardWindow,
           // Compared trimmed: the field can hold more than the submit carried.
           // The slash palette completes `/help` to `/help ` and Enter sends that
           // — the guard recorded the trimmed spelling, the trailing input frame
           // carried the padded one, and the draft came back after the client had
           // already cleared the composer.
           submitted.text.trimmingCharacters(in: .whitespacesAndNewlines)
            == text.trimmingCharacters(in: .whitespacesAndNewlines) {
            return
        }
        settings.composerDrafts[sessionID] = text
        draftSaveTask?.cancel()
        draftSaveTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await self.saveSettings()
        }
    }

    /// Window after a submit in which input frames carrying the submitted text
    /// are ignored (see `storeComposerDraft`).
    static let draftSubmitGuardWindow: TimeInterval = 10

    /// Record what a submit consumed for `sessionID` (see
    /// `storeComposerDraft`); called from the send path just before the draft
    /// is cleared.
    func noteSubmittedDraft(_ text: String, sessionID: String) {
        submittedDrafts[sessionID] = (text, Date())
    }

    func readFormValue(_ key: String) -> String {
        formValues[FieldID(key)] ?? ""
    }

    // MARK: Chat composer

    /// Open the attach popover for the next render (the paperclip's `on` class
    /// and the popover's `data-open` both come from that one latch).
    ///
    /// The chip is an opener, not a toggle: the engine's dismiss stack closes
    /// the popover (Escape / outside click) with no round-trip, so the server
    /// has no copy of the open state to flip. Re-clicking the chip re-arms the
    /// same popover — a no-op while it is open, because the engine's own
    /// outside-click already closed it on that same click.
    func openFilePop() {
        armComposerPopover(.file)
    }

    // MARK: Composer dropdowns (arc parity)

    /// Arm one composer popover for the next render, closing every other
    /// transient composer surface. Mutually exclusive by construction: one
    /// latch, so opening a selector closes the attach popover and its siblings.
    ///
    /// The live-search filters reset on a switch, so the next open is fresh —
    /// an opener that re-arms ITS OWN popover (a keystroke in its search field)
    /// keeps its query.
    func armComposerPopover(_ which: ComposerPopover) {
        if composerPopover != which {
            if which != .workspace { wsSelectQuery = "" }
            if which != .model { modelSelectQuery = "" }
        }
        composerPopoverSerial += 1
        composerPopover = which
    }

    /// Close every composer dropdown and reset the live-search filters.
    ///
    /// "Close" here means "stop arming": the popover the engine already
    /// dismissed is closed in the DOM, and the next render states it closed.
    func closeComposerSelectors() {
        composerPopover = nil
        wsSelectQuery = ""
        modelSelectQuery = ""
    }

    /// Open a composer selector chip's popover.
    func openWSSelect() { armComposerPopover(.workspace) }

    func openProfileSelect() { armComposerPopover(.profile) }

    func openModelSelect() { armComposerPopover(.model) }

    func openThinkSelect() { armComposerPopover(.thinking) }

    func setWSSelectQuery(_ q: String) {
        wsSelectQuery = q
    }

    func setModelSelectQuery(_ q: String) {
        modelSelectQuery = q
    }

    // MARK: Session row menu (the same one-render latch)

    /// Arm the row menu for `sessionID`.
    ///
    /// The ⋮ is an OPENER, not a toggle: the engine's dismiss stack owns closing
    /// a `data-open` layer (it removes the attribute with no round-trip), so the
    /// server cannot know whether the menu on screen is open — a toggle would
    /// spend its first click after a dismissal closing something already closed.
    /// Re-clicking ⋮ therefore re-states the same menu, and the outside click on
    /// that same gesture has already closed it.
    func openRowMenu(_ sessionID: String) {
        if rowMenu != sessionID { rowMenuShowsCategories = false }
        armRowMenu(sessionID)
    }

    /// Re-arm the open menu without touching its panel mode: a keep-open
    /// handler (the category panel swap) that must not close it.
    func armRowMenu(_ sessionID: String) {
        rowMenuSerial += 1
        rowMenu = sessionID
    }

    /// Swap the open menu to its "Move to Category" panel (server state), and
    /// re-arm it: the swap renders through the same latch, so the menu would
    /// otherwise close on the render that shows the panel.
    func showRowMenuCategories(_ sessionID: String) {
        rowMenuShowsCategories = true
        armRowMenu(sessionID)
    }

    func hideRowMenuCategories(_ sessionID: String) {
        rowMenuShowsCategories = false
        armRowMenu(sessionID)
    }

    func closeRowMenu() {
        rowMenu = nil
        rowMenuShowsCategories = false
    }

    /// Arm the workspace ⋮ menu for the next workspace-panel render (A16d).
    /// Same contract as `openRowMenu`: the ⋮ is an OPENER, the engine's dismiss
    /// stack closes it client-side, so the server states one open render and
    /// every later render states it closed.
    func armWsMenu() {
        wsMenuSerial += 1
        wsMenuArmed = wsMenuSerial
    }

    /// Arm the composer's one-render `FocusInto` (the new-chat caret, A16d).
    func armComposerFocus() {
        composerFocusArmed = true
    }

    /// Mark the HTTP/WS server as bound (shown in the profile card).
    func markDaemonUp() {
        daemonRunning = true
    }

    func addAttachment(_ path: String) {
        guard !attachments.contains(path) else { return }
        attachments.append(path)
        if let id = activeSessionID { pendingAttachmentsBySession[id] = attachments }
        settings.recentFiles.removeAll { $0 == path }
        settings.recentFiles.insert(path, at: 0)
        if settings.recentFiles.count > 10 { settings.recentFiles = Array(settings.recentFiles.prefix(10)) }
        saveSettings()
        if composerPopover == .file { composerPopover = nil }
        formValues["file-path-input"] = ""
    }

    /// Remove an attachment by PATH — the chip's ✕ is keyed by the path so the
    /// button's id survives its siblings being removed (T26, A16c).
    func removeAttachment(_ path: String) {
        guard attachments.contains(path) else { return }
        attachments.removeAll { $0 == path }
        if let id = activeSessionID { pendingAttachmentsBySession[id] = attachments }
        // The X on an attachment chip means "discarded": when the path was a
        // staged composer upload (inside the uploads root), the file is now
        // unreferenced by anything — delete it, and drop the chat's staging
        // folder if that emptied it. Paths outside the staging root (files
        // the user attached from disk) are never touched.
        let root = AppState.chatUploadsRootURL().standardizedFileURL
        let target = URL(fileURLWithPath: path).standardizedFileURL
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard target.path != root.path, target.path.hasPrefix(prefix) else { return }
        let fm = FileManager.default
        try? fm.removeItem(at: target)
        let dir = target.deletingLastPathComponent()
        if dir.path.hasPrefix(prefix),
           dir.deletingLastPathComponent().path == root.path,
           (try? fm.contentsOfDirectory(atPath: dir.path))?.isEmpty == true {
            try? fm.removeItem(at: dir)
        }
    }

    func toggleBookmarkActive() {
        guard let id = activeSessionID else { return }
        toggleBookmark(id)
    }

    func toggleBookmark(_ id: String) {
        if settings.bookmarkedSessions.contains(id) {
            settings.bookmarkedSessions.removeAll { $0 == id }
        } else {
            // arc parity: cap the number of pinned conversations. Count
            // only non-archived pins; reaching the limit blocks the pin next.
            let limit = max(1, settings.pinnedSessionsLimit)
            let pinnedCount = settings.bookmarkedSessions.filter { !settings.archivedSessions.contains($0) }.count
            if pinnedCount >= limit {
                hint("Only \(limit) conversations can be pinned. Unpin one before pinning another.", kind: "error")
                return
            }
            settings.bookmarkedSessions.append(id)
        }
        saveSettings()
    }

    // MARK: Chat preferences (arc parity)

    /// Toggle input/output token usage below assistant replies (/usage command).
    func toggleShowTokenUsage() {
        settings.showTokenUsage.toggle()
        saveSettings()
    }

    func setShowTokenUsage(_ on: Bool) {
        guard settings.showTokenUsage != on else { return }
        settings.showTokenUsage = on
        saveSettings()
    }

    func setShowConversationOutline(_ on: Bool) {
        guard settings.showConversationOutline != on else { return }
        settings.showConversationOutline = on
        saveSettings()
    }

    /// Settings → Assistance → "Smart approval". The switch is a view of the
    /// one approval policy: on writes `security.approvalMode = "smart"`, off
    /// writes `"manual"`. The write goes through the configuration store (the
    /// only write path), and the manager is rebuilt so the change applies to
    /// the next turn.
    func setApprovalMode(_ mode: ApprovalMode) async {
        guard await resolvedApprovalMode() != mode else { return }
        guard await updateConfig({ $0.security.approvalMode = mode.rawValue }) else { return }
        // rebuild: `ensureRuntime` constructs the manager only when it is nil.
        approvalManager = nil
        await ensureRuntime()
    }

    /// Smart pick-a-path toggle. On: a clarify request that times out after
    /// the 120 s panel is resolved by the `clarify` auxiliary model.
    func setSmartPickAPath(_ on: Bool) {
        guard settings.smartPickAPath != on else { return }
        settings.smartPickAPath = on
        saveSettings()
    }

    func setShowTps(_ on: Bool) {
        guard settings.showTps != on else { return }
        settings.showTps = on
        saveSettings()
    }

    func setPinnedSessionsLimit(_ n: Int) {
        let clamped = min(max(n, 1), 99)
        guard settings.pinnedSessionsLimit != clamped else { return }
        settings.pinnedSessionsLimit = clamped
        saveSettings()
    }

    func setChatProfile(_ name: String) {
        guard let id = activeSessionID else { return }
        if name.isEmpty { settings.sessionProfile.removeValue(forKey: id) }
        else { settings.sessionProfile[id] = name }
        saveSettings()
    }

    func setChatConfig(_ name: String) {
        guard let id = activeSessionID else { return }
        if name.isEmpty { settings.sessionConfig.removeValue(forKey: id) }
        else { settings.sessionConfig[id] = name }
        saveSettings()
    }

    func setChatThinking(_ level: String) {
        guard let id = activeSessionID else { return }
        if level.isEmpty { settings.sessionThinking.removeValue(forKey: id) }
        else { settings.sessionThinking[id] = level }
        saveSettings()
    }

    // MARK: Session deletion (centered confirmation modal)

    func requestDeleteSession(_ id: String) {
        confirmDeleteID = id
    }

    // MARK: Generic confirmations (centered modal)

    /// Arm a destructive action that the centered modal confirms. Workspaces
    /// use this today; the dialog is rendered from whichever request is armed,
    /// so a new guarded action needs no new modal code.
    func requestConfirm(_ req: ConfirmRequest) { pendingConfirm = req }

    func cancelConfirm() { pendingConfirm = nil }

    func cancelDelete() {
        confirmDeleteID = nil
    }

    func confirmDeleteSession(_ id: String?) async {
        guard let store, let id else { return }
        confirmDeleteID = nil
        do {
            try await store.delete(id: id)
        } catch {
            LogCollector.shared.append(level: .error, text: "[store] failed to delete session \(String(id.prefix(8))): \(error)")
        }
        // The chat's staged uploads were only referenced by this session:
        // gone with it (best-effort — a leftover folder is not an error).
        AppState.removeChatUploads(sessionID: id)
        // Drop it from the cache too: a deliberate delete must not be
        // resurrected by the ghost-tolerance path in `reloadSessions`.
        sessions.removeAll { $0.id == id }
        if activeSessionID == id { activeSessionID = nil }
        settings.sessionWorkspaces.removeValue(forKey: id)
        settings.sessionCategories.removeValue(forKey: id)
        settings.sessionProfile.removeValue(forKey: id)
        settings.bookmarkedSessions.removeAll { $0 == id }
        settings.todos.removeValue(forKey: id)
        settings.composerDrafts.removeValue(forKey: id)
        // The agent-facing list is keyed by session too: drop it, or a later
        // session id that happens to match would inherit a dead chat's tasks.
        await toolDependencies.todoStores.get()?.removeSession(id)
        saveSettings()
        await reloadSessions()
        if activeSessionID == nil,
           let newest = sessions
               .filter({ !$0.id.hasPrefix("Cron-") })
               .max(by: { $0.updatedAt < $1.updatedAt }) {
            await setActiveSession(newest.id)
        }
        _ = surfaceToast("Conversation deleted.")
    }

    /// How many never-messaged drafts the cleanup would actually remove
    /// (UX-62): excludes the chat you are in (its composer is open — clearing
    /// must not close it under you) and the archived set (the toggle's view).
    func emptyDraftCount() -> Int {
        let keep = activeSessionID
        return sessions.filter {
            !$0.id.hasPrefix("Cron-") && !isArchived($0.id)
                && $0.messageCount == 0 && $0.id != keep
        }.count
    }

    /// Delete the never-messaged drafts that clutter the conversation list
    /// (UX-62). A stray `+` leaves identical "New chat · 0 msg" rows behind and
    /// there was no way to remove them. They are content-free by construction,
    /// so the dialog says plainly that it cannot be undone rather than
    /// pretending the single-slot Undo could restore N chats.
    ///
    /// Emptiness is judged on the store-backed `messageCount` and then
    /// CONFIRMED against the materialized transcript: `list()` hands back
    /// summaries whose `messages` are empty *by design*, so trusting the
    /// structural read alone would delete real conversations. The re-check
    /// after `ensureSessionMessages` is the safety catch.
    @discardableResult
    func clearEmptyDrafts() async -> Int {
        guard let store else { return 0 }
        let keep = activeSessionID
        var doomed: [String] = []
        for s in sessions
        where !s.id.hasPrefix("Cron-") && !isArchived(s.id) && s.messageCount == 0 && s.id != keep {
            await ensureSessionMessages(s.id)
            guard let i = sessions.firstIndex(where: { $0.id == s.id }) else { continue }
            if sessions[i].messages.isEmpty { doomed.append(s.id) }
        }
        guard !doomed.isEmpty else { return 0 }
        for id in doomed {
            do {
                try await store.delete(id: id)
            } catch {
                LogCollector.shared.append(level: .error, text: "[store] failed to delete empty session \(String(id.prefix(8))): \(error)")
            }
            AppState.removeChatUploads(sessionID: id)
            sessions.removeAll { $0.id == id }
            settings.sessionWorkspaces.removeValue(forKey: id)
            settings.sessionCategories.removeValue(forKey: id)
            settings.sessionProfile.removeValue(forKey: id)
            settings.bookmarkedSessions.removeAll { $0 == id }
            settings.todos.removeValue(forKey: id)
            settings.composerDrafts.removeValue(forKey: id)
            settings.sessionTitles.removeValue(forKey: id)
        }
        saveSettings()
        await reloadSessions()
        // Never strand the app with no chat at all.
        if activeSessionID == nil {
            if let newest = sessions
                .filter({ !$0.id.hasPrefix("Cron-") })
                .max(by: { $0.updatedAt < $1.updatedAt }) {
                await setActiveSession(newest.id)
            } else {
                await ensureRuntime()
                let fresh = Session()
                bindDefaultWorkspace(fresh.id)
                try? await store.create(fresh)
                await reloadSessions(selecting: fresh.id)
                await setActiveSession(fresh.id)
            }
        }
        _ = surfaceToast(doomed.count == 1 ? "Empty chat cleared." : "\(doomed.count) empty chats cleared.")
        return doomed.count
    }

    /// One right-hand auxiliary panel at a time: the outline floats at
    /// `right: 20px` and the workspace panel occupies that same strip, so
    /// both open at once drew the outline on top of the file tree. The outline
    /// could not be opened at all until `.flag(.hidden, when:)` was wired, so
    /// this collision only became reachable with that fix.
    func toggleOutline() {
        outlineOpen.toggle()
        // the panel is an engine layer: its `data-open` value must move on every
        // open, or a re-open after an engine dismissal is a byte-identical
        // render that never ships (see `outlineSerial`).
        if outlineOpen { outlineSerial += 1 }
        if outlineOpen { workspaceOpen = false }
    }

    func closeOutline() { outlineOpen = false }

    func isOutlineOpen() -> Bool { outlineOpen }

    // MARK: Rename / archive / duplicate

    func renameSession(_ id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            settings.sessionTitles.removeValue(forKey: id)
        } else {
            settings.sessionTitles[id] = trimmed
        }
        saveSettings()
    }

    /// Arm the rename dialog for `id`. The row menu closes on the same click
    /// (its items are server state), so the dialog is the only surface left.
    func openRenameDialog(_ id: String) {
        renameSessionID = id
    }

    /// Dismiss the rename dialog without touching the title.
    func cancelRenameDialog() {
        renameSessionID = nil
    }

    func setShowArchived(_ on: Bool) {
        showArchived = on
        confirmDeleteID = nil
    }

    func toggleArchive(_ id: String) {
        if settings.archivedSessions.contains(id) {
            settings.archivedSessions.removeAll { $0 == id }
            // Unarchiving while in the archived-only view: exit it so the
            // conversation reappears in the normal list immediately.
            if showArchived { showArchived = false }
            surfaceToast("Conversation restored to the main list.")
        } else {
            settings.archivedSessions.append(id)
            // The row leaves the list without a trace; surface where it went
            // and how to get it back — mis-taps happen (same routed path as
            // the delete toast: here the feedback IS the feature).
            surfaceToast("Conversation archived — find it under “Show archived conversations”.")
        }
        saveSettings()
    }

    func duplicateSession(_ id: String) async {
        guard let store else { return }
        await ensureSessionMessages(id)
        guard let src = sessions.first(where: { $0.id == id }) else { return }
        let copy = Session(
            id: UUID().uuidString,
            createdAt: Date(),
            updatedAt: Date(),
            model: src.model,
            provider: src.provider,
            messages: src.messages
        )
        try? await store.create(copy)
        if let ws = settings.sessionWorkspaces[id] {
            settings.sessionWorkspaces[copy.id] = ws
        }
        saveSettings()
        await reloadSessions(selecting: copy.id)
        await setActiveSession(copy.id)
        _ = hint("Duplicated '\(sessionTitle(src))'.")
    }

    // MARK: Chat filtering + categories

    func setChatFilter(_ text: String) {
        chatFilter = text
    }

    func setActiveCategory(_ id: String) {
        activeCategory = id
    }

    func setAddingCategory(_ on: Bool) {
        addingCategory = on
    }

    // MARK: Category context menu (right-click)

    func categoryExists(_ id: String) -> Bool {
        settings.chatCategories.contains { $0.id == id }
    }

    func openCategoryMenu(id: String, x: Int, y: Int) {
        categoryMenu = CategoryMenu(categoryID: id, x: x, y: y)
        categoryMenuRename = false
    }

    func closeCategoryMenu() {
        categoryMenu = nil
        categoryMenuRename = false
    }

    func setCategoryMenuRename(_ on: Bool) {
        categoryMenuRename = on
    }

    func menuCategoryID() -> String? {
        categoryMenu?.categoryID
    }

    func renameCategory(_ id: String, to raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            _ = hint("Category needs a name.", kind: "error")
            return
        }
        if let i = settings.chatCategories.firstIndex(where: { $0.id == id }) {
            settings.chatCategories[i].name = name
            saveSettings()
        }
    }

    func setCategoryColor(_ id: String, color: String) {
        guard !color.isEmpty else { return }
        if let i = settings.chatCategories.firstIndex(where: { $0.id == id }) {
            settings.chatCategories[i].color = color
            saveSettings()
        }
    }

    /// Add a category (name + hex color). Duplicate names are rejected.
    func addCategory(name raw: String, color: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            _ = hint("Category needs a name.", kind: "error")
            return
        }
        guard !settings.chatCategories.contains(where: { $0.name == name }) else {
            _ = hint("Category '\(name)' already exists.", kind: "error")
            return
        }
        guard !color.isEmpty else {
            _ = hint("Choose a color for the category.", kind: "error")
            return
        }
        settings.chatCategories.append(ChatCategory(id: UUID().uuidString, name: name, color: color))
        saveSettings()
    }

    /// Remove a category and unassign every chat in it.
    func deleteCategory(_ id: String) {
        settings.chatCategories.removeAll { $0.id == id }
        settings.sessionCategories = settings.sessionCategories.filter { $0.value != id }
        if activeCategory == id { activeCategory = "all" }
        if categoryMenu?.categoryID == id { closeCategoryMenu() }
        saveSettings()
    }

    /// Assign (or clear, when nil) the category for a conversation.
    func setChatCategory(_ sessionID: String, to categoryID: String?) {
        if let cid = categoryID {
            settings.sessionCategories[sessionID] = cid
        } else {
            settings.sessionCategories.removeValue(forKey: sessionID)
        }
        saveSettings()
    }

    // MARK: Kanban

    func setAddingColumn(_ on: Bool) { addingColumn = on }

    func setAddingLane(_ on: Bool) { addingLane = on }

    /// The id of the board the Kanban page is showing (nil selection reads
    /// as the default board, matching legacy data).
    func selectedBoardID() -> String {
        settings.kanbanSelectedBoard ?? kanbanDefaultBoardID
    }

    /// Columns of the selected board, in stored order.
    func selectedKanbanColumns() -> [KBColumn] {
        let sel = selectedBoardID()
        return settings.kanbanColumns.filter { AppState.boardID($0.board) == sel }
    }

    /// "N cards" label for a board's row: cards whose column belongs to it.
    func boardCardCount(_ id: String) -> String {
        let cols = Set(settings.kanbanColumns
            .filter { AppState.boardID($0.board) == id }
            .map { $0.id })
        let n = settings.kanbanCards.filter { cols.contains($0.columnID) }.count
        return "\(n) card\(n == 1 ? "" : "s")"
    }

    // MARK: Boards

    func setAddingBoard(_ on: Bool) {
        addingBoard = on
        if on { renamingBoardID = nil }
    }


    func setRenamingBoard(_ id: String?) {
        renamingBoardID = id
        if id != nil { addingBoard = false }
    }

    func selectKanbanBoard(_ id: String) {
        guard settings.kanbanBoards.contains(where: { $0.id == id }) else { return }
        settings.kanbanSelectedBoard = id
        // transient UI state does not survive a board switch
        addingBoard = false
        renamingBoardID = nil
        addingCardColumnID = nil
        saveSettings()
    }

    func addKanbanBoard(name raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            _ = hint("Board needs a name.", kind: "error")
            return
        }
        // names are display labels; two boards may share one only by
        // accident — refuse the exact duplicate so a double-submit
        // creates one board, not two.
        guard !settings.kanbanBoards.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            _ = hint("A board named '\(name)' already exists.", kind: "error")
            return
        }
        let board = KBBoard(id: UUID().uuidString, name: name)
        settings.kanbanBoards.append(board)
        settings.kanbanSelectedBoard = board.id
        addingBoard = false
        // a fresh board starts usable: the three standard columns, so the
        // user lands on a board they can drop cards into immediately.
        let palette = ["#5BB98C", "#2F9EB7", "#E1914B", "#9D5CD0"]
        let names = ["Backlog", "In progress", "Done"]
        for (i, n) in names.enumerated() {
            settings.kanbanColumns.append(
                KBColumn(id: UUID().uuidString, name: n, color: palette[i % palette.count], board: board.id))
        }
        settings.kanbanLanes.append(
            KBLane(id: primaryLaneID(forBoard: board.id), name: "General", board: board.id))
        saveSettings()
    }

    func renameKanbanBoard(_ id: String, to raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              let i = settings.kanbanBoards.firstIndex(where: { $0.id == id }),
              !settings.kanbanBoards.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame })
        else {
            if name.isEmpty { _ = hint("Board needs a name.", kind: "error") }
            return
        }
        settings.kanbanBoards[i].name = name
        renamingBoardID = nil
        saveSettings()
    }

    // MARK: Lanes

    /// Lanes of the selected board, in stored order.
    func selectedKanbanLanes() -> [KBLane] {
        let sel = selectedBoardID()
        return settings.kanbanLanes.filter { AppState.boardID($0.board) == sel }
    }

    /// Whether a card sits in the given lane. `nil` card lanes are the legacy
    /// / primary world and always read as the board's first lane.
    func cardBelongsToLane(_ card: KBCard, _ lane: KBLane, firstLaneID: String?) -> Bool {
        card.lane == lane.id || (card.lane == nil && lane.id == firstLaneID)
    }

    /// Deletes a lane; its cards fall back to the board's primary lane
    /// (a nil lane reads as primary). Deleting the last lane empties the
    /// board; the top bar stays so it can be rebuilt in place.
    func deleteKanbanLane(_ id: String) {
        let bid = AppState.boardID(settings.kanbanSelectedBoard)
        let lanes = settings.kanbanLanes.filter { AppState.boardID($0.board) == bid }
        guard let lane = lanes.first(where: { $0.id == id }) else { return }
        settings.kanbanLanes.removeAll { $0.id == id }
        for i in settings.kanbanCards.indices
        where settings.kanbanCards[i].lane == lane.id {
            settings.kanbanCards[i].lane = nil
        }
        if renamingLaneID == id { renamingLaneID = nil }
        saveSettings()
    }

    func setRenamingLane(_ id: String?) {
        renamingLaneID = id
        if id != nil { addingBoard = false }
    }

    /// "+ Row": a new lane sharing the board's columns. A blank name falls
    /// back to "Lane N" (N = 1-based position); the popover form may name it.
    func addKanbanLane(named raw: String = "") {
        let board = selectedBoardID()
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let n = settings.kanbanLanes.filter { AppState.boardID($0.board) == board }.count + 1
        settings.kanbanLanes.append(
            KBLane(id: UUID().uuidString, name: name.isEmpty ? "Lane \(n)" : name, board: board))
        renamingLaneID = nil
        saveSettings()
    }

    func renameKanbanLane(_ id: String, to raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              let i = settings.kanbanLanes.firstIndex(where: { $0.id == id })
        else {
            if name.isEmpty { _ = hint("Lane needs a name.", kind: "error") }
            return
        }
        settings.kanbanLanes[i].name = name
        renamingLaneID = nil
        saveSettings()
    }

    func deleteKanbanBoard(_ id: String) {
        // the last board is not deletable — the page has nothing to show
        // without one, and recreating the default from an empty list would
        // resurrect the "Default" name the user just removed.
        guard settings.kanbanBoards.count > 1 else {
            _ = hint("The last board cannot be deleted.", kind: "error")
            return
        }
        guard settings.kanbanBoards.contains(where: { $0.id == id }) else { return }
        let columnIDs = Set(settings.kanbanColumns
            .filter { AppState.boardID($0.board) == id }
            .map { $0.id })
        settings.kanbanColumns.removeAll { columnIDs.contains($0.id) }
        settings.kanbanCards.removeAll { columnIDs.contains($0.columnID) }
        settings.kanbanBoards.removeAll { $0.id == id }
        // a legacy nil-board column reads as the default board, so deleting
        // the default must also clear those — they would otherwise resurface
        // as orphans on the next Default board creation.
        if id == kanbanDefaultBoardID {
            settings.kanbanColumns.removeAll { $0.board == nil }
            settings.kanbanCards.removeAll { $0.board == nil }
        }
        settings.kanbanLanes.removeAll { AppState.boardID($0.board) == id }
        if settings.kanbanSelectedBoard == id {
            settings.kanbanSelectedBoard = settings.kanbanBoards.first?.id
        }
        addingCardColumnID = nil
        saveSettings()
    }

    func addKanbanColumn(name raw: String, color: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            _ = hint("Column needs a name.", kind: "error")
            return
        }
        guard !color.isEmpty else {
            _ = hint("Choose a color for the column.", kind: "error")
            return
        }
        settings.kanbanColumns.append(
            KBColumn(id: UUID().uuidString, name: name, color: color, board: selectedBoardID()))
        saveSettings()
    }



    func deleteKanbanColumn(_ id: String) {
        settings.kanbanColumns.removeAll { $0.id == id }
        settings.kanbanCards.removeAll { $0.columnID == id }
        if addingCardColumnID == id { addingCardColumnID = nil; addingCardLaneID = nil }
        saveSettings()
    }

    func renameKanbanColumn(_ id: String, to name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, let i = settings.kanbanColumns.firstIndex(where: { $0.id == id }) else { return }
        settings.kanbanColumns[i].name = n
        saveSettings()
    }

    func setAddingCard(_ columnID: String?, lane: String? = nil) {
        addingCardColumnID = columnID
        addingCardLaneID = lane
        kanbanAddError = nil
    }

    func addKanbanCard(_ title: String, in columnID: String, lane rawLane: String? = nil) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else {
            kanbanAddError = "Give the card a title."
            _ = hint("Card needs a title.", kind: "error")
            return
        }
        kanbanAddError = nil
        settings.kanbanCards.append(
            KBCard(id: UUID().uuidString, columnID: columnID, title: t,
                   board: selectedBoardID(), lane: rawLane))
        addingCardColumnID = nil
        saveSettings()
    }

    func renameKanbanCard(_ id: String, to title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let i = settings.kanbanCards.firstIndex(where: { $0.id == id }) else { return }
        settings.kanbanCards[i].title = t
        saveSettings()
    }

    func deleteKanbanCard(_ id: String) {
        settings.kanbanCards.removeAll { $0.id == id }
        saveSettings()
    }

    func moveKanbanCard(_ id: String, by delta: Int) {
        guard let i = settings.kanbanCards.firstIndex(where: { $0.id == id }),
              let fi = settings.kanbanColumns.firstIndex(where: { $0.id == settings.kanbanCards[i].columnID }) else { return }
        let ti = fi + delta
        guard ti >= 0, ti < settings.kanbanColumns.count else { return }
        settings.kanbanCards[i].columnID = settings.kanbanColumns[ti].id
        saveSettings()
    }

    // MARK: Memory panel

    /// The profile the Memory panel edits.
    ///
    /// The panel is a per-chat surface, so it edits the *chat's* profile — the
    /// one `turnMemoryProvider(for:)` hands a turn and the one `profile_edit`
    /// addresses. A chat bound to no profile (no binding, or a binding that is
    /// not a valid profile name) edits `default`, which is the profile
    /// `toolContext(for:)` constructs an unbound chat's agent under — so even
    /// then the human and the agent meet on one document.
    func memoryPanelProfile() -> ProfileName {
        profileName(for: activeSessionID).flatMap { ProfileName($0) } ?? .default
    }

    /// The active profile's `MEMORY.md` / `USER.md`, bound to one root.
    ///
    /// `ProfileDocuments` is the same write path `profile_edit` uses, so the
    /// panel cannot address a document the agent's tools cannot see.
    ///
    /// The grant is a **full** one on purpose. `AgentPowers.grant(profile:)` is
    /// the *agent's* authority: the lockdown in Settings → Agent powers exists
    /// to stop the agent from rewriting its own memory, not to stop the person
    /// who set it. Gating this surface with the agent's grant would leave an
    /// operator unable to fix their own memory without unlocking the agent
    /// first — the exact inversion the lock exists to prevent.
    func memoryPanelDocuments() -> ProfileDocuments? {
        let profile = memoryPanelProfile()
        guard let root = ProfileManager.memoryURL(for: profile.rawValue) else { return nil }
        return ProfileDocuments(root: root, grant: ToolGrant(profile: profile))
    }

    func openMemoryDoc(_ key: String) async {
        memoryEdit = false
        memoryError = nil
        memoryDoc = key
        if key == "memory" || key == "user" {
            // One-time: the panel used to write `~/.arc-agent-webui/{MEMORY,
            // USER}.md`, documents no agent reads. Carry that text into the
            // profile the first time a human opens the panel. Cheap afterwards
            // (the marker short-circuits it) and the legacy file is never
            // deleted. See `MemoryMigration.seedWebUIPanelDocuments(into:)`.
            let paths = memoryPanelLegacyPaths
            MemoryMigration.seedWebUIPanelDocuments(
                into: memoryPanelProfile(),
                legacy: paths?.legacy,
                marker: paths?.marker
            )
        }
        memoryContent = key == "context" ? "" : await loadMemoryText(key)
    }

    func startMemoryEdit() {
        memoryError = nil
        memoryEdit = true
    }

    /// Re-read the open document from the profile the panel now addresses.
    ///
    /// The panel's document belongs to the *chat's* profile, so both a chat
    /// switch and landing on the tab re-read it: an editor left holding profile
    /// A's text while `saveMemoryDoc` resolves profile B would write one
    /// profile's memory into another's.
    func reloadMemoryPanelDocument() async {
        guard let key = memoryDoc, key != "context" else { return }
        memoryEdit = false
        memoryError = nil
        memoryContent = await loadMemoryText(key)
    }

    /// Close the editor without saving, and re-read the document so the view
    /// shows what is on disk — a refused save leaves the draft in
    /// `memoryContent`, and cancelling must not present it as saved.
    func cancelMemoryEdit() async {
        memoryEdit = false
        memoryError = nil
        if let key = memoryDoc, key != "context" {
            memoryContent = await loadMemoryText(key)
        }
    }

    /// Write one document from the panel.
    ///
    /// `memory` and `user` go through ``ProfileDocuments`` — the profile's real
    /// document, not a file beside the settings JSON — and are refused by the
    /// same two rules the agent's `memory` tool meets: the char budget
    /// (2,200 / 1,375, from ``MemoryStore``) and ``MemoryContentScanner``. A
    /// refusal is reported in the panel and the document is left exactly as it
    /// was: saving a truncated memory would be memory loss with a success
    /// toast.
    ///
    /// `soul` is not a file at all: it is the profile record's `soulMD`, so it
    /// goes through the roster writer (`TesseraProfileStore.shared`, the store
    /// `ProfileManager` delegates to), which is what the prompt is built from.
    /// `context` is read-only (the workspace's `AGENTS.md`) and never reaches
    /// this function.
    func saveMemoryDoc(_ key: String, content: String) async {
        guard key != "context" else { return }
        memoryError = nil
        guard let document = ProfileFile(rawValue: key), document != .agents else {
            memoryError = "Unknown memory document '\(key)'."
            _ = hint(memoryError ?? "", kind: "error")
            return
        }
        if document == .soul {
            await saveSoulDocument(content)
            return
        }

        if let refusal = MemoryStore.documentWriteRefusal(key, content: content) {
            refuseMemoryPanelWrite(document, content: content, reason: refusal)
            return
        }
        guard let documents = memoryPanelDocuments() else {
            refuseMemoryPanelWrite(
                document, content: content,
                reason: "no profile document directory is available")
            return
        }
        do {
            try documents.write(document, content)
            memoryContent = content
            memoryEdit = false
            _ = hint("Saved \(document.fileName).")
        } catch {
            let reason = (error as? ProfileDocuments.Failure)?.description
                ?? error.localizedDescription
            refuseMemoryPanelWrite(document, content: content, reason: reason)
        }
    }

    func loadMemoryText(_ key: String) async -> String {
        guard let document = ProfileFile(rawValue: key), document != .agents else { return "" }
        if document == .soul {
            let profile = memoryPanelProfile()
            guard let record = try? await TesseraProfileStore.shared.get(profile) else { return "" }
            return record.soulMD ?? ""
        }
        guard let documents = memoryPanelDocuments() else { return "" }
        return (try? documents.read(document)) ?? ""
    }

    /// Keep a refused edit in the editor and say why. Nothing on disk changed,
    /// so the human's text is not thrown away and the editor stays open.
    private func refuseMemoryPanelWrite(
        _ document: ProfileFile, content: String, reason: String
    ) {
        memoryError = reason
        memoryContent = content
        memoryEdit = true
        _ = hint("Could not save \(document.fileName): \(reason)", kind: "error")
    }

    private func saveSoulDocument(_ content: String) async {
        let profile = memoryPanelProfile()
        let store = TesseraProfileStore.shared
        do {
            guard var record = try await store.get(profile) else {
                refuseMemoryPanelWrite(
                    .soul, content: content,
                    reason: "profile '\(profile.rawValue)' has no record, so it has no SOUL to edit")
                return
            }
            record.soulMD = content
            record.updatedAt = Date()
            try await store.put(record)
            memoryContent = content
            memoryEdit = false
            _ = hint("Saved SOUL.md.")
        } catch {
            refuseMemoryPanelWrite(.soul, content: content, reason: error.localizedDescription)
        }
    }

    // MARK: Workspace panel

    /// Open the panel. Not a toggle: the dock's tab is only visible while the
    /// panel is closed (the sheet hides it on `#ws-panel[data-open]`), and after
    /// an engine dismissal the server may still hold `workspaceOpen == true` —
    /// an "open" that re-armed the serial is the one action that always ships.
    func openWorkspace() {
        workspaceOpen = true
        wsPanelSerial += 1
        // Mutual exclusion with the outline (see `toggleOutline`): both float
        // over the same right-hand strip.
        outlineOpen = false
        wsNewMode = ""
        // A fresh open always reflects the current disk: drop the render cache
        // so the panel rescans (it was never scanned while hidden).
        clearWorkspaceTreeCache()
    }

    func closeWorkspace() {
        workspaceOpen = false
        wsNewMode = ""
    }

    func setWsNewMode(_ mode: String) { wsNewMode = mode }

    func toggleShowHiddenFiles() { showHiddenFiles.toggle() }

    func togglePath(_ rel: String) {
        if expandedPaths.contains(rel) { expandedPaths.remove(rel) } else { expandedPaths.insert(rel) }
    }

    func createWorkspaceEntry(name raw: String, kind: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/") else {
            _ = hint("Enter a plain name (no '/').", kind: "error")
            return
        }
        let url = workspaceRootURL().appendingPathComponent(name)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            _ = hint("'\(name)' already exists.", kind: "error")
            return
        }
        do {
            if kind == "folder" {
                try fm.createDirectory(at: url, withIntermediateDirectories: false)
            } else {
                try Data("".utf8).write(to: url)
            }
            wsNewMode = ""
            clearWorkspaceTreeCache()
            _ = hint("Created '\(name)'.")
        } catch {
            _ = hint("Could not create '\(name)': \(error.localizedDescription)", kind: "error")
        }
    }

    /// Open a workspace file in the panel's preview pane. Resolves `relPath`
    /// under `root` (default: the active chat's workspace path), guards path
    /// traversal, and reads best-effort UTF-8 text (binary / oversized files
    /// get a notice instead of content). Returns nothing; the caller re-renders.
    func openWorkspaceFile(_ relPath: String, root: String? = nil) {
        guard WorkspaceRules.isSafeRelativePath(relPath) else {
            previewPath = nil; previewContent = nil
            previewNote = "Cannot preview: invalid path."
            return
        }
        let rootPath = root ?? panelWorkspacePath()
        let url = URL(fileURLWithPath: rootPath).appendingPathComponent(relPath)
        let fm = FileManager.default
        let sizeLimit = 1_048_576            // 1 MiB
        let previewChars = 200_000           // render cap
        let size = ((try? fm.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.intValue ?? 0
        guard size <= sizeLimit else {
            previewPath = relPath; previewContent = nil
            previewNote = "\(size) bytes — too large to preview."
            return
        }
        guard let data = fm.contents(atPath: url.path) else {
            previewPath = relPath; previewContent = nil
            previewNote = "Could not read file."
            return
        }
        // A NUL byte in the first chunk marks an obviously-binary file.
        if data.prefix(4096).contains(0) {
            previewPath = relPath; previewContent = nil
            previewNote = "Binary file — no text preview."
            return
        }
        guard var text = String(data: data, encoding: .utf8) else {
            previewPath = relPath; previewContent = nil
            previewNote = "File is not UTF-8 text."
            return
        }
        if text.count > previewChars {
            text = String(text.prefix(previewChars)) + "\n… (preview trimmed)"
        }
        previewPath = relPath
        previewContent = text
        previewNote = nil
    }

    /// Return to the file tree, closing any open preview pane.
    func closeWorkspacePreview() {
        previewPath = nil
        previewContent = nil
        previewNote = nil
    }

    // MARK: Skills

    func setSkillFilter(_ text: String) {
        skillFilter = text
    }

    func setToolFilter(_ text: String) {
        toolFilter = text
    }

    func selectSkill(_ name: String) {
        selectedSkill = name
        createSkill = false
        skillEdit = false
    }

    /// Body of a SKILL.md (content minus the leading YAML frontmatter block).
    func skillBody(_ full: String) -> String {
        guard full.hasPrefix("---") else { return full }
        var rest = String(full.dropFirst(3))
        if rest.hasPrefix("\n") { rest.removeFirst() }
        if let end = rest.range(of: "\n---") {
            return String(rest[end.upperBound...]).trimmingCharacters(in: .newlines)
        }
        return full
    }

    /// Open the edit form for the selected skill, prefilling the form values
    /// from the skill's current state. `content` here is the FULL SKILL.md
    /// (frontmatter + body), so the textarea gets just the body.
    func startSkillEdit() {
        guard let s = skill(named: selectedSkill ?? "") else { return }
        for (k, v) in [("sk-edit-name-input", s.name),
                       ("sk-edit-cat-input", s.category ?? ""),
                       ("sk-edit-desc-input", s.description),
                       ("sk-edit-content-input", skillBody(s.content))] {
            storeFormValue(k, v)
        }
        skillEdit = true
    }

    func cancelSkillEdit() {
        skillEdit = false
        for k in ["sk-edit-name-input", "sk-edit-cat-input", "sk-edit-desc-input", "sk-edit-content-input"] {
            storeFormValue(k, "")
        }
    }

    func toggleSkill(_ name: String, enable: Bool? = nil) async {
        // Skill toggles edit the profile bound to the ACTIVE chat when there
        // is one (per-profile unique skill sets); otherwise they edit the
        // global policy list (`tools.disabledSkills`), which profiles inherit
        // until overridden.
        let context = activeSkillContext()
        if context.isEmpty {
            var disabled = arcConfig.tools.disabledSkills
            let shouldEnable = enable ?? !disabled.contains(name)
            if shouldEnable {
                disabled.removeAll { $0 == name }
            } else if !disabled.contains(name) {
                disabled.append(name)
            }
            let next = disabled
            await updateConfig { $0.tools.disabledSkills = next }
        } else {
            var disabled = settings.profileSkills[context] ?? arcConfig.tools.disabledSkills
            let shouldEnable = enable ?? !disabled.contains(name)
            if shouldEnable {
                disabled.removeAll { $0 == name }
            } else if !disabled.contains(name) {
                disabled.append(name)
            }
            settings.profileSkills[context] = disabled
            saveSettings()
        }
    }

    // MARK: Sidebar tabs

    func setSidebarTab(_ key: String, visible: Bool) {
        guard key != "chat", key != "settings",
              (ViewID(rawValue: key) != nil || pluginTabs[key] != nil) else { return }
        if visible {
            settings.hiddenSidebarTabs.removeAll { $0 == key }
            // Re-insert at its canonical slot if it ever left the list, so the
            // rail order never changes from toggling.
            if !settings.sidebarTabs.contains(key) {
                settings.sidebarTabs = AppSettings.normalizedSidebarOrder(settings.sidebarTabs + [key])
            }
        } else {
            if !settings.hiddenSidebarTabs.contains(key) {
                settings.hiddenSidebarTabs.append(key)
            }
            // Never strand the user on a view they just hid.
            if activeTabID == key { activeTabID = "chat" }
        }
        saveSettings()
    }

    func setSidebarTabOrder(_ keys: [String]) {
        let valid = keys.filter { k in
            guard let v = ViewID(rawValue: k) else { return false }
            return v != .chat && v != .settings
        }
        settings.sidebarTabs = valid
        // Drop any hidden keys that no longer exist in the canonical order.
        settings.hiddenSidebarTabs = settings.hiddenSidebarTabs.filter { settings.sidebarTabs.contains($0) }
        saveSettings()
    }

    /// Record the sidecar startup outcome per plugin, as returned by
    /// `SidecarPluginManager.startupOutcome`. Called after discovery so the
    /// Settings → Tool plugins row can render a failure badge (UX-25).
    func setPluginStartupOutcomes(_ outcomes: [String: SidecarPluginManager.PluginStartupOutcome]) {
        for (name, outcome) in outcomes {
            switch outcome {
            case .running: pluginStartupOutcome[name] = nil
            case .failed(let reason): pluginStartupOutcome[name] = reason
            }
        }
    }

    /// The profile bound to the active chat, if any. Empty = global context.
    func activeSkillContext() -> String {
        profileName(for: activeSessionID) ?? ""
    }

    /// Disabled skills in effect for a profile: the profile's own override, or
    /// the global policy list when the profile has none (inheritance).
    func disabledSkills(for profile: String) -> [String] {
        guard !profile.isEmpty else { return arcConfig.tools.disabledSkills }
        return settings.profileSkills[profile] ?? arcConfig.tools.disabledSkills
    }

    /// Disabled skills shown in the skill list for the current context.
    func skillContextDisabled() -> [String] {
        disabledSkills(for: activeSkillContext())
    }

    /// Enabled-skill count for a profile (used in dropdown rows + cards).
    func enabledSkillCount(for profile: String) -> Int {
        let dis = Set(disabledSkills(for: profile))
        return skills.filter { !dis.contains($0.name) }.count
    }

    func skill(named name: String) -> Skill? {
        skills.first { $0.name == name }
    }

    func reloadSkills() {
        skills = discoverSkills()
        skillVersion += 1
    }

    func skillsDir() -> URL? {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".arc/skills")
    }

    // MARK: Profiles

    func selectProfile(_ name: String) {
        selectedProfile = name
        createProfile = false
        editingProfile = nil
    }

    /// Enter profile edit mode (the create form, pre-filled).
    func setEditingProfile(_ name: String?) {
        editingProfile = name
        createProfile = false
        profileSkillsPickerOpen = false
        if let name,
           let p = profiles.first(where: { $0.name == name }) {
            profileSkillsDraft = p.contextSkills ?? []
        } else {
            profileSkillsDraft = []
        }
    }

    /// Add/remove a skill in the profile context-skills draft (picker rows).
    func profileSkillsDraftAdd(_ skillName: String) {
        guard !profileSkillsDraft.contains(skillName) else { return }
        profileSkillsDraft.append(skillName)
    }

    func profileSkillsDraftRemove(_ skillName: String) {
        profileSkillsDraft.removeAll { $0 == skillName }
    }

    func setProfileSkillsPickerOpen(_ open: Bool) {
        profileSkillsPickerOpen = open
    }

    func reloadProfiles() async {
        let pm = ProfileManager()
        profiles = (try? await pm.list()) ?? []
    }

    /// `reloadAll` for the storage-switch path: the session list is raced
    /// against a bound so a relay that never sends end-of-history markers
    /// (dead/federated/desynced) can't freeze the caller for the connection's
    /// internal full timeout (~60s). Returns false when the bound wins. Skills
    /// and profiles reload the same way as `reloadAll` either way.
    func reloadAllBounded(seconds: UInt64 = 10) async -> Bool {
        await ensureRuntime()
        guard let store else { return true }
        crumb("reloadAll(bounded): listing sessions (\(runtimeBackend))")
        let stream = AsyncStream<Result<[Session], any Error>>.makeStream()
        let continuation = stream.continuation
        Task {
            do {
                continuation.yield(.success(try await store.list(limit: 500)))
            } catch {
                continuation.yield(.failure(error))
            }
        }
        Task {
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            let bound = NSError(domain: "arc.agent.webui.storage", code: -1,
                                userInfo: [NSLocalizedDescriptionKey: "relay did not answer in time"])
            continuation.yield(.failure(bound))
        }
        guard case .success(let list) = await stream.stream.first(where: { _ in true }) else {
            crumb("reloadAll(bounded): relay did not answer")
            return false
        }
        sessions = list
        // Fresh summaries: the previous store's materialized bodies (and the
        // LRU that tracked them) no longer apply — see ensureSessionMessages
        // for why a stale LRU entry would blank a reopened chat.
        loadedSessionOrder.removeAll()
        sessionVersion += 1
        crumb("reloadAll(bounded): sessions listed (\(sessions.count))")
        return true
    }

    /// Effective auto-compress threshold for a chat: the bound model
    /// configuration's explicit budget, else the ARC_COMPRESSION_BUDGET env,
    /// else 32k.
    ///
    /// Model parameters live in the model configuration (per model), never in
    /// the profile — a profile points at a model, it does not carry
    /// parameters. The explicit per-model budget is a deliberate override —
    /// honor it as-is. Otherwise resolve the model's context length (same
    /// ladder as the context ring) and clamp the env/default budget to half
    /// the window, so compression can never be scheduled AFTER the model's
    /// hard limit (the old absolute 32k would never fire on small-window
    /// models and was needlessly aggressive on huge ones).
    func compressionBudget(for sessionID: String?) -> Int {
        if let b = settings.modelConfig(named: configName(for: sessionID))?.compressionBudget, b > 0 {
            return b
        }
        let envOrDefault = Int(ProcessInfo.processInfo.environment["ARC_COMPRESSION_BUDGET"] ?? "") ?? 32_000
        let ctx = settings.modelConfig(named: configName(for: sessionID))?.contextLength
            ?? arcConfig.model.contextLength
        guard let ctx, ctx > 0 else { return envOrDefault }
        return min(envOrDefault, ctx / 2)
    }

    /// Parse an optional Int from a form value (empty string → nil).
    static func optInt(_ s: String) -> Int? {
        let t = s.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : Int(t)
    }

    /// Parse an optional Double from a form value (empty string → nil).
    static func optDouble(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : Double(t)
    }

    func toggleProfileSkill(profile p: String, skill s: String, on: Bool) {
        // Per-profile DISABLED override (seeded from the global policy list on
        // the first edit so the profile starts inheriting and then diverges).
        var disabled = settings.profileSkills[p] ?? arcConfig.tools.disabledSkills
        if on {
            disabled.removeAll { $0 == s }
        } else if !disabled.contains(s) {
            disabled.append(s)
        }
        settings.profileSkills[p] = disabled
        saveSettings()
    }

    func requestProfileDelete(_ name: String) {
        confirmProfileDelete = name
    }

    func cancelProfileDelete() {
        confirmProfileDelete = nil
    }

    /// Drop every reference to a deleted profile (session bindings, skills
    /// override, detail selection).
    func removeProfileRefs(_ name: String) {
        for (k, v) in settings.sessionProfile where v == name {
            settings.sessionProfile.removeValue(forKey: k)
        }
        settings.profileSkills.removeValue(forKey: name)
        if selectedProfile == name { selectedProfile = nil }
        saveSettings()
    }

    // MARK: Tools

    func selectTool(_ name: String) {
        selectedTool = name
    }

    func setToolset(_ name: String, enabled: Bool) async {
        var disabled = arcConfig.tools.disabledToolsets
        if enabled {
            disabled.removeAll { $0 == name }
        } else if !disabled.contains(name) {
            disabled.append(name)
        }
        let next = disabled
        await updateConfig { $0.tools.disabledToolsets = next }
    }

    /// Switch one tool on top of the toolset switch — the exception, where
    /// ``setToolset(_:enabled:)`` is the norm.
    ///
    /// Writes `tools.disabledTools` (and drops the name from `enabledTools`:
    /// an explicit enable beats a disable, so a stale entry there would make
    /// the switch appear to do nothing when turned off). Both arrays are kept
    /// sorted and written as `nil` when empty, so a toggle off and back on
    /// leaves the file exactly as it was.
    func setTool(_ name: String, enabled: Bool) async {
        var disabled = arcConfig.tools.disabledTools ?? []
        var enabledList = arcConfig.tools.enabledTools ?? []
        // the default is enabled, and the later list wins: a name must never
        // be in both after an explicit switch.
        enabledList.removeAll { $0 == name }
        if enabled {
            disabled.removeAll { $0 == name }
        } else if !disabled.contains(name) {
            disabled.append(name)
        }
        let nextDisabled = disabled.sorted()
        let nextEnabled = enabledList.sorted()
        await updateConfig { config in
            config.tools.disabledTools = nextDisabled.isEmpty ? nil : nextDisabled
            config.tools.enabledTools = nextEnabled.isEmpty ? nil : nextEnabled
        }
    }

    // MARK: Tool policy

    /// Settings → Tool policy writes `toolPolicy` in `~/.arc/config.json`.
    ///
    /// Precedence, documented and NOT resolved here: three layers decide whether
    /// a tool runs — the global `tools` block (toolset + per-tool switches), a
    /// profile's own enable/disable lists, and these rules. **Disabled wins at
    /// every layer, and a policy deny wins over enablement** — the rules can
    /// refuse a tool the switches left on, never the other way round. This slice
    /// owns the rules' storage and surface only; the resolver that composes the
    /// three lives with the turn loop.
    ///
    /// The form's fields, named once: the ids the engine collects on submit are
    /// the same keys a refused save restores from.
    static let toolPolicyFieldKeys = ["tp-match-input", "tp-toolset-input", "tp-action-input", "tp-reason-input"]

    /// The three verdicts, in the order `ToolPolicyAction` declares them. The
    /// labels state what each one DOES — `denyWithHint` refuses and hands its
    /// reason to the agent, it does not prompt a human.
    static let toolPolicyActionOptions: [SelectOption] = [
        SelectOption(value: ToolPolicyAction.allow.rawValue, label: "Allow — let the call through"),
        SelectOption(value: ToolPolicyAction.deny.rawValue, label: "Deny — refuse the call"),
        SelectOption(value: ToolPolicyAction.denyWithHint.rawValue,
                     label: "Deny with hint — refuse and tell the agent why"),
    ]

    /// Open the rule editor on `editor`, or close it with `nil`.
    ///
    /// Opening always starts clean: a draft left by a cancelled edit would
    /// otherwise seed the next form with the wrong rule.
    func openToolPolicyEditor(_ editor: ToolPolicyEditor?) {
        toolPolicyEditor = editor
        for key in Self.toolPolicyFieldKeys {
            formValues[FieldID(key)] = nil
        }
    }

    /// Turn the whole policy on or off. The rules stay in the file untouched —
    /// off is "allow all", and turning it back on restores exactly what was
    /// there. `ToolPolicy.decide` short-circuits on the same flag.
    func setToolPolicyEnabled(_ enabled: Bool) async {
        await updateConfig { $0.security.toolPolicy.enabled = enabled }
    }

    /// Append a rule at the END of the list.
    ///
    /// `ToolPolicy.decide` is last-wins, so the end is the strongest position:
    /// a new rule has the final say over every rule above it. Refuses (and
    /// writes nothing) when the match is blank — a rule that matches no tool
    /// name is a control that does nothing.
    @discardableResult
    func appendToolPolicyRule(
        match: String, toolset: String, action: ToolPolicyAction, reason: String
    ) async -> Bool {
        // a list write invalidates any pending removal: the armed position may
        // no longer name the rule the operator was looking at.
        toolPolicyRemovalArm = nil
        guard let rule = Self.toolPolicyRule(match: match, toolset: toolset, action: action, reason: reason) else {
            _ = hint("A rule needs a tool name or glob to match — nothing was added.", kind: "error")
            return false
        }
        return await updateConfig { $0.security.toolPolicy.rules.append(rule) }
    }

    /// Replace the rule at `index` IN PLACE — the row keeps its position, and
    /// therefore its precedence. A rule that is no longer at that position (the
    /// row it was opened on has since been removed) refuses instead of writing
    /// somewhere else.
    @discardableResult
    func updateToolPolicyRule(
        at index: Int, match: String, toolset: String, action: ToolPolicyAction, reason: String
    ) async -> Bool {
        // a list write invalidates any pending removal: the armed position may
        // no longer name the rule the operator was looking at.
        toolPolicyRemovalArm = nil
        guard let rule = Self.toolPolicyRule(match: match, toolset: toolset, action: action, reason: reason) else {
            _ = hint("A rule needs a tool name or glob to match — nothing was changed.", kind: "error")
            return false
        }
        guard arcConfig.security.toolPolicy.rules.indices.contains(index) else {
            _ = hint("That rule is no longer at position \(index + 1) — nothing was changed.", kind: "error")
            return false
        }
        return await updateConfig { config in
            guard config.security.toolPolicy.rules.indices.contains(index) else { return }
            config.security.toolPolicy.rules[index] = rule
        }
    }

    /// Arm one row's removal: the first click asks, the second removes.
    ///
    /// The arm carries the rule itself, not only its position — an index alone
    /// can point at a different rule after a reorder or a reload, and a confirm
    /// would then delete a rule nobody named. An index the list does not hold
    /// leaves no arm rather than a dangling one.
    func armToolPolicyRuleRemoval(at index: Int) {
        guard arcConfig.security.toolPolicy.rules.indices.contains(index) else {
            toolPolicyRemovalArm = nil
            return
        }
        toolPolicyRemovalArm = ToolPolicyRemovalArm(
            index: index, rule: arcConfig.security.toolPolicy.rules[index])
    }

    /// Answer "Keep": the pending removal is cancelled.
    func disarmToolPolicyRuleRemoval() {
        toolPolicyRemovalArm = nil
    }

    /// Remove the rule the operator was shown when they clicked Remove — the
    /// ONLY way a rule leaves the list.
    ///
    /// Returns false without writing when no arm exists or the arm belongs to
    /// another position: a caller that did not answer the prompt has no removal
    /// to make. The arm is cleared before the write, so a refused or failed
    /// removal cannot leave a stale confirmation behind.
    ///
    /// The closure re-checks the rule against the freshly read config, since
    /// the list may have moved while the prompt stood. Success needs the store
    /// to accept the write and the list to shrink by exactly one: the closure
    /// only removes when the rule at `index` still equals the armed rule, so a
    /// shrink of one means the rule the operator was shown is the one that
    /// went. Absence alone would not do — a stale arm names a rule the list
    /// never held, and that rule is trivially absent.
    @discardableResult
    func removeToolPolicyRule(at index: Int) async -> Bool {
        guard let arm = toolPolicyRemovalArm, arm.index == index else { return false }
        toolPolicyRemovalArm = nil
        let countBefore = arcConfig.security.toolPolicy.rules.count
        let wrote = await updateConfig { config in
            guard config.security.toolPolicy.rules.indices.contains(index),
                  config.security.toolPolicy.rules[index] == arm.rule else { return }
            config.security.toolPolicy.rules.remove(at: index)
        }
        guard wrote, arcConfig.security.toolPolicy.rules.count == countBefore - 1 else {
            _ = hint("Rule \(index + 1) changed while you confirmed — nothing was removed.", kind: "error")
            return false
        }
        return true
    }

    /// Move the rule at `source` to `destination`, shifting the rows between
    /// them. This is the one operation that reorders the list, and it does so
    /// because the operator asked: `decide` is last-wins, so an order change IS
    /// a policy change. Nothing here sorts, and nothing may.
    func moveToolPolicyRule(from source: Int, to destination: Int) async {
        // a list write invalidates any pending removal: the armed position may
        // no longer name the rule the operator was looking at.
        toolPolicyRemovalArm = nil
        await updateConfig { config in
            var rules = config.security.toolPolicy.rules
            guard rules.indices.contains(source), rules.indices.contains(destination),
                  source != destination else { return }
            let rule = rules.remove(at: source)
            rules.insert(rule, at: destination)
            config.security.toolPolicy.rules = rules
        }
    }

    /// One step towards the top of the list — towards the WEAKER end, because
    /// the last matching rule is the one that decides.
    func moveToolPolicyRuleUp(_ index: Int) async {
        await moveToolPolicyRule(from: index, to: index - 1)
    }

    /// One step towards the bottom — towards the STRONGER end.
    func moveToolPolicyRuleDown(_ index: Int) async {
        await moveToolPolicyRule(from: index, to: index + 1)
    }

    /// Build a rule from the form's text, or nil when it cannot mean anything.
    ///
    /// Trimming is the whole normalization: an empty toolset must be ABSENT, not
    /// blank (a blank toolset would never equal a real toolset name, so the rule
    /// would silently match nothing), and the same for the reason. The match is
    /// required.
    nonisolated static func toolPolicyRule(
        match: String, toolset: String, action: ToolPolicyAction, reason: String
    ) -> ToolPolicyRule? {
        let trimmedMatch = match.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMatch.isEmpty else { return nil }
        let trimmedToolset = toolset.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        return ToolPolicyRule(
            match: trimmedMatch,
            toolset: trimmedToolset.isEmpty ? nil : trimmedToolset,
            action: action,
            reason: trimmedReason.isEmpty ? nil : trimmedReason)
    }

    // MARK: Workspaces

    func workspaceEntry(named name: String) -> WorkspaceEntry? {
        settings.workspaces.first { $0.name == name }
    }

    /// The workspace name for a chat: its own selection if set, else the
    /// global default (`activeWorkspace`). Nil session id → global default.
    func workspaceName(for sessionID: String?) -> String {
        if let id = sessionID, let w = settings.sessionWorkspaces[id], !w.isEmpty {
            return w
        }
        return settings.activeWorkspace
    }

    /// Absolute path of the folder a chat's workspace points at; falls back
    /// to the global default workspace's path.
    func workspacePath(for sessionID: String?) -> String {
        let name = workspaceName(for: sessionID)
        let path = workspaceEntry(named: name)?.path ?? WorkspaceEntry.defaultPath(for: name)
        // arc parity: the default workspace is created on first use
        // (`~/workspace` et al.) — best effort, like reference' resolve step.
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func activeWorkspaceName() -> String {
        settings.activeWorkspace
    }

    /// Append a workspace preset. `makeDefault` reflects the entry point: the
    /// panel's "+" makes the new preset the global default (long-standing
    /// behavior); the composer's "Choose workspace path" flow appends only and
    /// then binds the active chat, so unpinned chats keep their workspace.
    func addWorkspace(_ entry: WorkspaceEntry, makeDefault: Bool) {
        settings.workspaces.append(entry)
        if makeDefault { settings.activeWorkspace = entry.name }
        saveSettings()
    }

    func workspaceEntries() -> [WorkspaceEntry] {
        settings.workspaces
    }

    /// Set the global default workspace (applies to chats without their own).
    func setWorkspace(active name: String) {
        settings.activeWorkspace = name
        selectedWorkspace = name
        saveSettings()
    }

    /// Set (or clear, when empty) the workspace for the active chat only.
    func setChatWorkspace(_ name: String) {
        guard let id = activeSessionID else { return }
        if name.isEmpty || settings.workspaces.allSatisfy({ $0.name != name }) {
            settings.sessionWorkspaces.removeValue(forKey: id)
            selectedWorkspace = settings.activeWorkspace
        } else {
            settings.sessionWorkspaces[id] = name
            selectedWorkspace = name
        }
        saveSettings()
    }

    /// Bind a brand-new chat to the main workspace explicitly (user request:
    /// the workspace tab must never rebind chats, so the default is stamped
    /// at creation instead of falling through the mutable global default).
    /// The user can still pick a different one per chat afterwards.
    func bindDefaultWorkspace(_ sessionID: String) {
        if settings.sessionWorkspaces[sessionID] == nil {
            settings.sessionWorkspaces[sessionID] = "main"
            selectedWorkspace = "main"
            saveSettings()
        }
    }

    func removeWorkspace(_ name: String) {
        settings.workspaces.removeAll { $0.name == name }
        if settings.activeWorkspace == name { settings.activeWorkspace = "main" }
        settings.sessionWorkspaces = settings.sessionWorkspaces.filter { $0.value != name }
        saveSettings()
    }

    func rebuildAndReload() async {
        runtimeKey = nil
        store = nil
        memory = nil
        await reloadAll()
    }

    // MARK: Settings

    // MARK: Mid-stream sends (honest queue)

    /// True while a turn is streaming / running tool calls in THAT session.
    func isTurnActive(sessionID: String) -> Bool {
        activeTurns[sessionID] != nil
    }

    /// Whether the client's current chat view displays a live turn block right
    /// now. `WebUIHost`'s push layer uses this at broadcast time: a `#live-turn`
    /// / `#live-turn-text` / `#live-turn-thinking` op only has an element to
    /// land on while this is true, so their broadcasts are gated on it (the
    /// engine would otherwise log "Element not found: #live-turn…" when the
    /// user has moved off the owning chat).
    func liveTurnShown() -> Bool {
        activeTabID == "chat" && activeTurns[activeSessionID ?? ""] != nil
    }

    /// Queue a message typed while this session's turn is running (UX-04).
    /// It renders immediately as a "Queued · N" chip above the composer and
    /// runs as its own turn — in order — after the current reply finishes.
    func queueSend(_ text: String, sessionID: String) {
        queueSendSeq += 1
        queuedSends[sessionID, default: []].append(QueuedSend(id: queueSendSeq, text: text))
    }

    /// Remove a queued message before it runs; an empty slot is dropped so the
    /// chip row disappears and nothing stale renders.
    func removeQueuedSend(_ id: Int, sessionID: String) {
        guard var list = queuedSends[sessionID] else { return }
        list.removeAll { $0.id == id }
        queuedSends[sessionID] = list.isEmpty ? nil : list
    }

    /// Pop the oldest queued message for the next turn (single drainer: the
    /// turn-end path calls this once, then runTurn's own end drains the next).
    func popQueuedSend(_ sessionID: String) -> QueuedSend? {
        guard var list = queuedSends[sessionID], !list.isEmpty else { return nil }
        let first = list.removeFirst()
        queuedSends[sessionID] = list.isEmpty ? nil : list
        return first
    }

    func setTheme(_ theme: String) {
        settings.theme = theme
        saveSettings()
    }

    func setTextSize(_ size: String) {
        settings.textSize = size
        saveSettings()
    }

    func setColorScheme(_ name: String) {
        settings.colorScheme = name
        saveSettings()
    }

    func setActivityDisplay(_ mode: String) {
        settings.activityDisplay = mode
        saveSettings()
    }

    func setDefaultThinking(_ level: String) {
        settings.thinkingLevel = level
        saveSettings()
    }

    /// Display label for a storage medium. Accepts the picker's ids ("file",
    /// "config", a connection id), the policy's spellings ("tessera") and nil
    /// (no policy: the legacy inference).
    func storageMediumDisplay(_ medium: String?) -> String {
        guard let medium else { return "the previous medium" }
        if medium == StorageMedium.file.rawValue { return "Local file storage" }
        if medium == StorageMedium.tessera.rawValue || medium == "config" {
            return "Default (config.json)"
        }
        return settings.storageConnections.first(where: { $0.id == medium })?.name ?? "Unknown storage"
    }

    // MARK: Storage connections (Settings → Storage)

    /// Stage a storage-medium pick (picker only; nothing persists or connects
    /// until "Save and Connect").
    func setStagedStorage(_ value: String?) {
        stagedStorage = value
    }

    /// Persist the connection form as a new or updated entry. Does NOT switch
    /// the active medium — that is "Save and Connect" only.
    func saveStorageConnection(
        id: String?,
        name: String,
        serverIP: String,
        serverPort: Int,
        application: UInt16,
        serverPublicKey: String,
        myPrivateKey: String
    ) -> Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIP = serverIP.trimmingCharacters(in: .whitespaces)
        guard !trimmedName.isEmpty, !trimmedIP.isEmpty,
              serverPort > 0, serverPort <= 65535 else { return false }
        let conn = TesseraStorageConnection(
            id: id ?? UUID().uuidString,
            name: trimmedName,
            serverIP: trimmedIP,
            serverPort: serverPort,
            application: application,
            serverPublicKey: serverPublicKey,
            myPrivateKey: myPrivateKey
        )
        if let idx = settings.storageConnections.firstIndex(where: { $0.id == conn.id }) {
            settings.storageConnections[idx] = conn
        } else {
            settings.storageConnections.append(conn)
        }
        connectionsRevision += 1
        saveSettings()
        storageEdit = nil
        return true
    }

    /// Remove a configured connection. If the policy points at it, file
    /// storage becomes the medium — written through the store, so the daemon
    /// agrees on its next start — and the runtime rebuilds so the session list
    /// reflects the change immediately.
    func removeStorageConnection(id: String) async {
        let selection = await resolvedStorageSelection()
        let removed = settings.storageConnections.first(where: { $0.id == id })
        let wasActive: Bool = {
            guard selection.backend == .tessera, let tunnel = selection.tessera,
                  let expected = removed?.tesseraConfig else { return false }
            return tunnel.endpointIdentity == expected.endpointIdentity
        }()
        settings.storageConnections.removeAll { $0.id == id }
        if wasActive {
            await updateConfig { $0.storage.active = StorageMedium.file.rawValue }
            runtimeTesseraOff = false
            await ensureRuntime()
            await reloadAll()
        }
        if stagedStorage == id { stagedStorage = nil }
        connectionsRevision += 1
        saveSettings()
    }

    func beginStorageEdit(id: String) {
        storageEdit = settings.storageConnections.first(where: { $0.id == id })
    }

    func cancelStorageEdit() {
        storageEdit = nil
    }

    func setStoragePickOpen(_ open: Bool) {
        storagePickOpen = open
    }

    /// Drop the storage form's transient field values (after save/cancel).
    func clearStorageForm() {
        for k in ["sc-name", "sc-ip", "sc-port", "sc-app", "sc-pub", "sc-priv"] {
            formValues[FieldID(k)] = nil
        }
    }

    /// "Save and Connect": write the staged medium into `config.json` — the
    /// file the daemon and the CLI actually read — then rebuild the runtime
    /// against it. Returns true when the switch happened.
    ///
    /// Before this slice the handler only set `settings.activeStorage`, so the
    /// picker never reached the daemon: a user who chose file storage kept
    /// getting Tessera sessions from Telegram until they hand-edited
    /// `config.json`. The policy write is `StoragePolicy.write` — one
    /// `mutate`, the same single write path the rest of the settings backbone
    /// uses.
    func connectStagedStorage() async -> Bool {
        guard let staged = stagedStorage else { return false }

        // Held for the revert path: the policy the file says today, and the
        // daemon's pair when this UI was attached to one.
        let previousMedium = await declaredStorageMedium()
        let previousAttached = attachedStorage

        do {
            if let configurationStore {
                let snapshot = try await StoragePolicy.write(
                    medium: staged,
                    connections: settings.storageConnections,
                    to: configurationStore
                )
                arcConfig = snapshot.resolved
            } else {
                // a render fixture owns no file: the same rules, in memory.
                try StoragePolicy.apply(&arcConfig, medium: staged,
                                        connections: settings.storageConnections)
            }
        } catch {
            // The store refused or the pick cannot be expressed: nothing was
            // written, so the selection and the runtime stay where they were.
            hint(String(describing: error))
            stagedStorage = nil
            return false
        }

        // The policy now says everything the retired pair used to: drop it so a
        // later boot cannot lift a stale selection over the new policy.
        if settings.tesseraOff != nil || settings.activeStorage != nil {
            settings.tesseraOff = nil
            settings.activeStorage = nil
            saveSettings()
        }
        stagedStorage = nil
        // The picker is authoritative over any transient boot-time fallback.
        runtimeTesseraOff = false
        // In a hosted daemon the UI was handed the daemon's boot-time pair;
        // detach it so the rebuild below picks the newly written policy (the
        // hosted/bot agents keep their boot-time pair until the
        // daemon restarts - same as the pre-daemon architecture).
        let wasHosted = attachedStorage != nil
        attachedStorage = nil
        await ensureRuntime()
        crumb("storage: switching to \(staged) (backend=\(runtimeBackend))")
        // Bounded reload: a federated relay that never answers end-of-history
        // would otherwise freeze the wire (and the settings view) for a
        // minute. If the relay does not respond in time, revert the switch so
        // the UI state, the persisted policy and the file stay consistent and
        // the user gets immediate feedback instead of a hang.
        let ok = await reloadAllBounded(seconds: 10)
        if !ok {
            crumb("storage: \(staged) unresponsive; reverting to \(previousMedium ?? "legacy inference")")
            hint("That Tessera storage didn't answer within 10s — stayed on \(storageMediumDisplay(previousMedium)).")
            await restoreStorageMedium(previousMedium)
            if let previousAttached { attachRuntime(previousAttached) }
            await ensureRuntime()
            await reloadAll()
            return false
        }
        crumb("storage: connected to \(staged) (backend=\(runtimeBackend))")
        await reloadAll()
        if wasHosted {
            hint("Storage connected. Bot services keep their boot-time backend until the daemon restarts.", kind: "success")
        } else {
            hint("Storage connected.", kind: "success")
        }
        return true
    }

    /// Put `medium` back through the single write path (the timeout revert).
    /// `nil` restores "no policy", i.e. the legacy inference.
    private func restoreStorageMedium(_ medium: String?) async {
        guard let configurationStore else {
            arcConfig.storage.active = medium
            return
        }
        if let snapshot = try? await configurationStore.mutate({ $0.storage.active = medium }) {
            arcConfig = snapshot.resolved
        }
    }

    /// The declared medium policy (`storage.active` as the file says it) —
    /// what a revert must restore, not what the runtime happened to resolve.
    private func declaredStorageMedium() async -> String? {
        guard let configurationStore else { return arcConfig.storage.active }
        return await configurationStore.declared().storage.active
    }

    /// Settings → Storage → "Mixture of Agents". The switch is a view of the
    /// one MoA policy: on writes `moa.enabled = true`, off writes `false`,
    /// through the configuration store (the only write path) so the daemon
    /// and the CLI read the same switch on their next start. A config with no
    /// reference models still does nothing — the guard is in `turnMoAConfig`.
    func setMoaEnabled(_ on: Bool) async {
        guard await resolvedMoA().enabled != on else { return }
        await updateConfig { $0.moa.enabled = on }
    }

    /// Settings → Auxiliary models: open one task's picker at a time (tapping
    /// the open trigger closes it again).
    func setAuxEditing(_ key: String?) {
        if auxEditingTask != key {
            // Drop any staged selection carried over from the previous form.
            if let prev = auxEditingTask { auxStagedConfig.removeValue(forKey: prev) }
            if let next = key { auxStagedConfig.removeValue(forKey: next) }
        }
        auxEditingTask = key
        auxConfigPickerOpen = false
    }

    /// Preferences → Main model: open/close the dropdown.
    func setMainModelPickerOpen(_ open: Bool) {
        mainModelPickerOpen = open
    }

    /// Auxiliary-edit form: open/close the configuration dropdown.
    func setAuxConfigPickerOpen(_ open: Bool) {
        auxConfigPickerOpen = open
    }

    /// Stage the aux form selection ("" = Main model).
    func stageAuxConfig(task: String, name: String) {
        auxStagedConfig[task] = name
    }

    func clearAuxStage(task: String) {
        auxStagedConfig.removeValue(forKey: task)
    }

    func addModelConfig(_ preset: ModelConfigPreset) {
        if let i = settings.modelConfigs.firstIndex(where: { $0.name == preset.name }) {
            settings.modelConfigs[i] = preset
        } else {
            settings.modelConfigs.append(preset)
        }
        if settings.activeConfig.isEmpty { settings.activeConfig = preset.name }
        saveSettings()
    }

    func useModelConfig(_ name: String) {
        guard settings.modelConfigs.contains(where: { $0.name == name }) else { return }
        settings.activeConfig = name
        saveSettings()
    }

    func removeModelConfig(_ name: String) {
        settings.modelConfigs.removeAll { $0.name == name }
        // an editor pointing at the removed record would render the add form
        // with a stale draft behind it.
        if editingModelConfig == name { closeModelConfigEdit() }
        if settings.activeConfig == name {
            settings.activeConfig = settings.modelConfigs.first?.name ?? ""
        }
        saveSettings()
    }

    // MARK: Store accessor

    func storeRef() -> (any SessionStore)? {
        store
    }

    // MARK: Boot

    @discardableResult
    nonisolated func crumb(_ s: String) -> String {
        FileHandle.standardError.write(Data("CRUMB \(s)\n".utf8))
        return s
    }

    /// Construct the runtime and load data. Safe to call repeatedly.
    func boot() async {
        await ensureRuntime()
        crumb("boot: runtime built, backend=\(runtimeBackend)")
        await reloadAll()
        crumb("boot: reloadAll done")
        await refreshScheduledJobs()
        crumb("boot: scheduled jobs loaded (\(settings.scheduledJobs.count))")
    }

    /// Force file storage for THIS process only (never persisted), used by
    /// the `webui --tessera-off` flag and by the boot-time timeout. The flag
    /// is a per-process override of the resolved medium: it must not rewrite
    /// the stored `storage.active`, and a later boot without it reads the
    /// policy again.
    func overrideTesseraOff(_ off: Bool) {
        runtimeTesseraOff = off
    }

    /// Boot-time storage fallback: in-memory only, never persisted. The file's
    /// policy (`storage.active`) is the user's preference and must survive an
    /// outage unscathed — otherwise one dead relay permanently switches the
    /// install to files (observed live Sep 2026).
    func forceTesseraOff() {
        runtimeTesseraOff = true
    }

    func sessionCount() -> Int {
        sessions.count
    }

    func skillCount() -> Int {
        skills.count
    }

    func profileCount() -> Int {
        profiles.count
    }

    func toolCount() -> Int {
        registry.allTools.count
    }

    func activeSessionIDValue() -> String? {
        activeSessionID
    }

    func newestSessionID() -> String? {
        // Scheduled-task chats (Cron-*) live in the Tasks page, not the main
        // chat list — never auto-open one here.
        sessions
            .filter { !$0.id.hasPrefix("Cron-") }
            .sorted { $0.updatedAt > $1.updatedAt }
            .first?.id
    }

    // MARK: Live workspace panel

    /// True while the right-hand workspace panel is open (live-scan gate).
    func isWorkspaceOpen() -> Bool { workspaceOpen }

    /// Re-scan the visible workspace tree. Returns true only when the listing
    /// actually changed since the last scan (the fresh HTML is cached either
    /// way; the first scan only warms the cache to avoid a redundant push).
    func scanWorkspaceTree() async -> Bool {
        let fresh = freshWorkspaceTreeHTML()
        guard !cachedWSTreeHTML.isEmpty else {
            cachedWSTreeHTML = fresh
            return false
        }
        guard fresh != cachedWSTreeHTML else { return false }
        cachedWSTreeHTML = fresh
        return true
    }

    /// Fragment for the live-updated tree, mirroring the original render so
    /// the whole ws-tree element (with its data-root) is replaced wholesale.
    func liveWorkspaceFragments() async -> [FragmentUpdate] {
        let path = panelWorkspacePath()
        let body = Div {
            WsPath { Text(path) }
                .title(path)
            // the listing is the bytes the scan just rendered: walking the
            // directory again here would be a second synchronous scan of the
            // same tree, which is the cost the cache exists to avoid.
            TrustedMarkup(cachedWSTreeHTML, from: .other("workspace-tree"))
        }
        return [fragment("ws-tree", wsTreeShell(body))]
    }

    /// Apply a model configuration as an auxiliary task's override: copies
    /// provider/model/base URL (and the config's own API key, when present).
    func setAuxOverrideFromConfig(task: AuxiliaryTask, configName: String) async {
        guard let preset = settings.modelConfigs.first(where: { $0.name == configName }) else {
            _ = hint("Model configuration “\(configName)” was not found.", kind: "error")
            return
        }
        await setAuxOverride(
            task: task,
            provider: preset.provider,
            model: preset.model,
            baseURL: preset.baseURL,
            apiKey: preset.apiKey
        )
    }

    /// Persist one auxiliary task's override to `~/.arc/config.json`
    /// (reference `auxiliary.<task>` shape), through the configuration store.
    /// All-empty fields (or a bare "auto" provider) remove the override and
    /// route the task back to the main model.
    func setAuxOverride(
        task: AuxiliaryTask,
        provider: String,
        model: String,
        baseURL: String,
        apiKey: String
    ) async {
        let p = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let k = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let removes = m.isEmpty && b.isEmpty && k.isEmpty && (p.isEmpty || p == "auto")
        let override = AuxiliaryOverride(provider: p, model: m, baseURL: b, apiKey: k)
        // One write path: the edit is applied to the *declaration* inside the
        // store, which backs the file up, refuses one it cannot decode, and
        // publishes the snapshot `arcConfig` adopts. A refusal changes nothing
        // and is surfaced by `updateConfig`.
        let saved = await updateConfig { config in
            if removes {
                config.auxiliary.byTask[task] = nil
            } else {
                config.auxiliary.byTask[task] = override
            }
        }
        guard saved else { return }
        _ = hint("Auxiliary model “\(task.displayName)” saved to ~/.arc/config.json.")
    }

    /// Remove an auxiliary task's override (route back to the main model).
    func clearAuxOverride(task: AuxiliaryTask) async {
        let saved = await updateConfig { $0.auxiliary.byTask[task] = nil }
        guard saved else { return }
        _ = hint("Auxiliary model “\(task.displayName)” reset to the main model.")
    }

    /// Best-effort chat-title generation via the title_gen auxiliary model.
    /// Only fires when a title_gen assignment exists and the chat has no
    /// custom title yet; the default stays the first-message auto title.
    /// Stores the title and nudges the door: the re-render names the topbar and
    /// panel regions that moved, and leaves the streaming chat area untouched.
    func maybeGenerateTitle(
        sessionID: String,
        pusher: @escaping @Sendable ([FragmentUpdate]) async -> Void
    ) async {
        guard !isTitleGenRunning else { return }
        isTitleGenRunning = true
        defer { isTitleGenRunning = false }
        guard settings.sessionTitles[sessionID] == nil,
              let session = sessions.first(where: { $0.id == sessionID }) else { return }
        await ensureSessionMessages(sessionID)
        guard let content = session.messages.first(where: { $0.role == .user })?.content,
              !content.isEmpty,
              let client = makeAuxClient(for: .titleGeneration, sessionID: sessionID)
        else { return }
        let prompt = "Return ONLY a short chat title (max 8 words, plain text, no quotes, no period) for a conversation that opens with: \(trunc(content, 240))"
        do {
            let reply = try await client.complete(
                messages: [Message(role: .user, content: prompt, createdAt: Date())],
                tools: nil,
                reasoningEffort: nil
            )
            if let u = reply.usage {
                recordTokensBurned(u.totalTokens > 0 ? u.totalTokens : u.promptTokens + u.completionTokens)
            }
            guard let t = reply.content?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !t.isEmpty else { return }
            let title = String(t.prefix(90))
            guard title != sessionTitle(session) else { return }
            settings.sessionTitles[sessionID] = title
            saveSettings()
            await pusher(structuralChange())
        } catch {
            // Best-effort: a failed title call leaves the auto title in place.
        }
    }
}