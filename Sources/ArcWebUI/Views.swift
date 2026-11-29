import ArcAgentCore
import ArcSidebarTabs
import ArcTheme
import Foundation
import Logging
import WebUI
import WebUICore
import WebUIDesignSystem

// MARK: - Views (actor methods on AppState)

/// Every builder lives on `AppState` so it can read actor state directly, and
/// every one of them **renders a typed `View`** — no builder returns html text.
/// A fragment builder renders the target ELEMENT (outerHTML semantics), so its
/// root carries the fragment id the push pipeline patches by.
///
/// the two trusted-markup seams are deliberate and enumerated by
/// `NoMarkupStringsTests`: the third-party panel ABI (`SidebarTab.panelHTML()`)
/// and sanitized markdown content. arc's own chrome is typed, and that test
/// fails if a `<div>` literal comes back.
extension AppState {

    // MARK: - Code fencing

    /// Render markdown with fenced code blocks (` ``` `) handled: code runs are
    /// escaped and wrapped in `<pre><code>`, the rest goes through
    /// `markdownToHTML`. Splitting on the fence string makes the parts
    /// alternate text / code / text / code…
    ///
    /// `tableEnhance` is the serialized pipe-table behavior (see
    /// `chatTableEnhance`); empty leaves the renderer's bytes untouched for
    /// every surface that does not want sortable tables.
    func renderMarkdown(_ markdown: String, tableEnhance: String = "") -> String {
        let parts = markdown.components(separatedBy: "```")
        var out = ""
        for (index, part) in parts.enumerated() {
            if index % 2 == 1 {
                // Code block — optional language tag on the first line becomes
                // `class="language-…"` on the code element (reference smd sets the
                // same class from the fence label).
                var code = part
                var lang = ""
                if let nl = code.firstIndex(of: "\n") {
                    let firstLine = code[..<nl].trimmingCharacters(in: .whitespaces)
                    if !firstLine.isEmpty {
                        lang = firstLine
                        code = String(code[code.index(after: nl)...])
                    }
                } else {
                    lang = code.trimmingCharacters(in: .whitespaces)
                    code = ""
                }
                let clean = code.trimmingCharacters(in: .newlines)
                let langAttr = lang.isEmpty ? "" : " class=\"language-\(esc(lang))\""
                out += "<div class=\"code-wrap\"><button type=\"button\" class=\"copy-code\" data-copy=\"\(esc(clean))\" title=\"Copy code\">Copy</button><pre><code\(langAttr)>\(esc(clean))</code></pre></div>"
            } else {
                // arc-parity renderer (ArcAgentCore/WebUI): headings,
                // tables, blockquotes, nested lists, task checkboxes, math
                // elements, sanitized images/autolinks — identical to the
                // tested parity output, engine-independent.
                out += MarkdownRenderer.render(part, tableEnhance: tableEnhance)
            }
        }
        return out
    }

    /// The pipe-table behavior, serialized from the framework's typed value.
    ///
    /// The overlay's enhancer this replaces was scoped to `.msg-body table`,
    /// so only chat bodies opt in: a table in the memory panel or a skill doc
    /// stays the inert wrapper it was.
    var chatTableEnhance: String {
        TableEnhance(mode: .sortAndFilter).attributeText
    }

    /// Wrap markdown fragment HTML in the `.md` container class.
    func mdBox(_ markdown: String, tableEnhance: String = "") -> String {
        "<div class=\"md\">\(renderMarkdown(markdown, tableEnhance: tableEnhance))</div>"
    }

    // MARK: - Shell

    /// The complete application shell (topbar + iconbar + panel + main). Toasts
    /// are rendered separately so each region is a single-rooted fragment.
    ///
    /// Returns the typed page body. Every region of the chrome is a typed `View`
    /// tree, so nothing here mints trust: from here the compiler carries that
    /// type to `HTMLDocument(body:)`, and no unlabelled string can become a
    /// page. a fragment patch that needs the bytes reads `.html`.
    func appShell() async -> some WebUI.View {
        let panel = await panelHTML()
        // the builder closure is synchronous, so anything async is resolved
        // before it: the main region crosses in as an already-built view.
        let main = await mainContentHTML()

        return Div {
            // 2.6.0 skip target: the anchor still carries `href="#composer-input"`
            // for a no-JS browser; `data-skip-to` is what the engine's handler
            // reads to move real focus (a hash jump only scrolls).
            Link("Skip to composer", href: "#composer-input", class: .skipLink)
                .behavior(SkipTarget(id: "composer-input"))
            topbarHTML()
            Div {
                iconbarHTML()
                panel                    // panelHTML() is now a View (phase 2.2); bridge retired
                main
                workspaceDockHTML()          // phase 7.4: typed, bridge retired
                workspacePanelHTML()         // phase 7.4: typed, bridge retired
                // the drawer's outside surface (no-webui 2.15.0): the engine's
                // `data-drawer-toggle` flips `data-open` on #app with no
                // round-trip, moves focus into `.drawer__panel`, and returns it to
                // the toggle on close. `onDocClick` ignores a click that lands on
                // a toggle, so the scrim's own click is the close.
                Div(id: "drawer-scrim", class: .drawerScrim) {}
                    .aria(.hidden(.yes))
                    .data("drawer-toggle", "app")
            }.id("app-body")
            modalRootHTML()
            toastsShell()
        }
        .id("app")
        .data("size", settings.textSize)
    }

    /// Thin full-width bar across the top of the screen (arc-style): a
    /// colorless lightning mark centred with the current chat's name beside it.
    func topbarHTML() -> some WebUI.View {
        Header {
            // UX-19/T12: below 860px the left panel becomes an overlay drawer
            // opened from this toggle. The open state is the ENGINE's (no-webui
            // 2.15.0): `data-drawer-toggle` flips `data-open` on #app — the stable
            // root, because `#panel` is a patched fragment whose attributes a
            // patch replaces — with no round-trip, and the sheet splits at the
            // same 860px the engine does. No component id: the click has no
            // server consequence, and `data-drawer-toggle` is a behavior, so the
            // engine's "unwired control" warning stays quiet.
            ArcButton("\u{2630}",          // ☰ — the &#9776; entity in the golden; Text escapes, so emit the char
                      id: "drawer-toggle",
                      component: nil,
                      class: .drawerToggleBtn,
                      extraAttributes: " data-drawer-toggle=\"app\"")
                .aria(.label("Toggle sidebar"))
                .aria(.expanded(.no))
            Div(class: .topbarCenter) {
                Span(class: .topbarBolt) { WebUIIcon(.zap, size: .medium) }
                Span(class: .topbarName) { Text(topbarLabel()) }
            }
        }
        .id("topbar")
    }

    /// The chat name the top bar shows: the active conversation's title when
    /// one is open, otherwise a short app label.
    func topbarLabel() -> String {
        // UX-11: the topbar is app-level chrome on chat views — the session
        // title lives in the chat header, not in the topbar. Rendering it
        // twice (38px topbar + 68px chat header) wastes ~18% of a 577px
        // window on a duplicate of the same truncated sentence.
        return "ARC Agent"
    }

    func toastsShell() -> some WebUI.View {
        Div(id: "toasts") {
            toastsHTML()
        }
        // the container registers its own handler in this render pass: the toast
        // id travels as `targetId`, so one stable id covers every row.
        .control(id: "toast-dismiss", perform: { event in
            guard let tid = event.string("targetId") else { return .fragments([]) }
            guard tid.hasPrefix("t-"),
                  let id = Int(tid.dropFirst("t-".count)) else { return .fragments([]) }
            await self.dismissToast(id: id)
            return .refresh
        })
    }

    func iconbarHTML() -> some WebUI.View {
        // Registry-driven: Chat is always first, Settings is pinned in the
        // bottom slot, the rest follow the user's settings order minus the
        // tabs they hid. Built-ins and plugin tabs render alike.
        Aside {
            Div(class: .iconbarTop) {
                for id in railTabIDs() where id != "settings" {
                    if let tab = sidebarTab(id) { ErasedViews([railButton(tab, active: id == activeTabID)]) }
                }
            }
            Div(class: .iconbarBottom) {
                if let settings = sidebarTab("settings") { railButton(settings, active: activeTabID == "settings") }
            }
        }
        .id("iconbar")
        // 2.6.0 roving: one tab stop for the whole rail; ArrowUp/Down (and
        // Left/Right) move focus and tabindex together inside this container.
        .behavior(Roving())
    }

    /// One rail tab as a button.
    ///
    /// UX-07 roving rail: the ACTIVE nav item is the single tab stop; every other
    /// tab is `tabindex="-1"` and reached with ArrowUp/ArrowDown (#iconbar carries
    /// `data-roving`; the engine moves tabindex with focus). UX-08: an icon-only button still needs an accessible
    /// name — the `data-tip` pill is hover-only, so assistive tech and touch never
    /// see it.
    ///
    /// The only thing that changes between the active and inactive states is
    /// `aria-current="page"` plus `class="icon-btn active"` / `tabindex="0"` —
    /// `Group` keeps it as exactly one `<button>` (no wrapper element), so the
    /// rail renders one button per tab.
    private func railButton(_ tab: any SidebarTab, active: Bool) -> some WebUI.View {
        // the id and the handler travel with the control: registration happens
        // in this render pass, so no central nav loop has to enumerate the rail.
        // the handler answers `HandlerOutcome.refresh`: the server re-renders
        // this session's page and ships the regions whose bytes moved.
        let tabID = tab.id
        let navigation = controlAttributes(id: "nav-\(tabID)", event: .click, outcome: { _ in
            await self.switchTab(tabID)
            await self.notifyTabActivated(tabID)
            return .refresh
        })
        let base = ArcButton(
            id: "nav-\(tabID)",
            class: ClassName(active ? "icon-btn active" : "icon-btn"),
            tabIndex: active ? 0 : -1,
            extraAttributes: navigation
        ) {
            SidebarTabIconRenderer.view(tab.icon)
        }
        .data("tip", tab.title)
        .aria(.label(tab.title))

        // only the active tab announces itself as the current page; the others
        // stay reachable but out of the tab order.
        return Group {
            if active {
                base.aria(.current(.page))
            } else {
                base
            }
        }
    }

    func toastsHTML() -> some WebUI.View {
        // UX-27: cap the visible stack so it can never cover the chat header.
        // The newest toasts win (the most recent action is the one the user is
        // still reacting to); anything older collapses into a "+N more" marker
        // that is informational only (the toasts themselves still expire on
        // their TTL tick).
        let visible = toasts.suffix(3)
        let overflow = toasts.count - visible.count
        return Group {
            for t in visible {
                Div(class: ClassName("toast \(t.kind)")) {
                    Span(class: .toastDot) { }
                    Span { Text(t.text) }
                    if let a = t.action {
                        ArcButton(a.label, id: "ta-\(a.id)-\(t.id)", component: nil, class: .toastAction)
                    }
                    ArcButton(id: "t-\(t.id)", component: nil, class: .toastX) {
                        WebUIIcon(.x, size: .medium)
                    }
                }
            }
            if overflow > 0 {
                Div(class: ClassName(.toast, .toastMore)) { Text("+\(overflow) more") }
            }
        }
    }

    /// The one confirmation dialog. Chat and profile deletes arm their original
    /// state fields; newer guards (workspaces) arm `pendingConfirm` — so every
    /// destructive action gets the same dialog, the same Cancel/Delete pair, a
    /// real dialog role, and (via no-webui 2.14.0) the same focus + Escape
    /// handling.
    ///
    /// Focus is the ENGINE's now — arc emits two attributes and keeps no code:
    ///  - `data-focus-return` on Cancel names the control focus goes back to when
    ///    the dialog's removal patch lands (the engine's opener memo is keyed by
    ///    element id, so the target must be a visible, focusable control — see
    ///    `confirmOpenerID`);
    ///  - `autofocus` on Cancel is the entry path: the dialog is inserted by a
    ///    patch, and the HTML autofocus flush puts focus on its first control.
    ///    no-webui has no "focus this dialog" behavior of its own (F3).
    /// `data-dismiss` is still the engine's Escape contract: `escape` fires the
    /// layer's first `[data-dismiss]` control, so Cancel is that control and
    /// Delete never is. All three ride `extraAttributes` (the stored-property
    /// seam) rather than view modifiers: `modalHTML()` sits on a render-stack
    /// cliff, and ONE more view modifier anywhere in this function overflows it
    /// (see the row 1.4 defect).
    func modalHTML() -> some WebUI.View {
        Group {
            if let req = activeConfirm {
                Div(id: "modal-overlay", class: .modalOverlay) {
                    Div(class: .modalCard) {
                        Heading(req.title, level: .h3)
                            .id("modal-title")
                        Paragraph(req.body)
                        Div(class: .modalActions) {
                            ArcButton("Cancel", id: "modal-cancel", component: nil, class: .ghostBtn,
                                      extraAttributes: DismissStack().attribute().attributeText
                                          + confirmFocusReturn(req))
                            ArcButton("Delete", id: "modal-confirm", component: nil, class: .dangerBtn)
                        }
                        .wire("modal")
                    }
                    .attribute("role", "dialog")
                    .aria(.modal(.yes))
                    .aria(.labelledby("modal-title"))
                }
                // the ENTRY path is 3.1.0's `FocusInto`: the dialog is inserted
                // by a patch, and the binder focuses its Cancel when live focus
                // is vacant or outside this region. Unlike `autofocus` (once per
                // document), it fires on the first AND every later open. It sits
                // on the overlay root — a fresh element whose chain carries no
                // other modifier, so the `modalHTML()` render-stack cliff the
                // Cancel button's `extraAttributes` works around is untouched.
                .attribute(FocusInto(id: "modal-cancel").attribute())
            }
        }
    }

    /// ` data-focus-return="<opener id>"` for the dialog's Cancel control, or
    /// `""` when the armed request has no focus-return opener.
    private func confirmFocusReturn(_ req: ConfirmRequest) -> String {
        let opener = confirmOpenerID(req)
        return opener.isEmpty ? "" : FocusReturn(id: opener).attribute().attributeText
    }

    /// The rename dialog (A16a): one form, one round trip, no client code.
    ///
    /// A native `<dialog open>` was the plan's first shape (F4), and it is not a
    /// modal without JS: the `open` attribute renders the element in normal flow
    /// — no top layer, no backdrop, no inert background — and `showModal()` is a
    /// script call. So the card is the SAME `.modal-overlay` the confirm dialog
    /// uses, and every behaviour is the engine's (2.14.0):
    ///  - `autofocus` on the field is the entry path (the HTML autofocus flush;
    ///    F3's once-per-document limit applies and A16d owns the fix);
    ///  - `data-dismiss` on Cancel is Escape's target;
    ///  - `data-focus-return` on Cancel names the row's ⋮ — the "Rename" entry
    ///    that armed the dialog is gone with the menu the same click closed, so
    ///    the return target is the row's own control (the A12 resolution).
    ///
    /// The form posts the same `rename-id` / `rename-name` pair the retired
    /// hidden `#rename-form` carried, so `handleChatMenu`'s submit branch is
    /// unchanged. `sessionTitle` seeds the field from the FULL stored title —
    /// never the 40-char row clamp, which would commit truncation (UX-21).
    func renameDialogHTML() -> some WebUI.View {
        Group {
            if let rid = renameSessionID,
               let session = sessions.first(where: { $0.id == rid }) {
                Div(id: "rename-overlay", class: .modalOverlay) {
                    Form(method: nil, id: "rename-form", class: .modalCard) {
                        Heading("Rename conversation", level: .h3)
                            .id("rename-title")
                        Input(field: "rename-name", type: .text, value: sessionTitle(session),
                              attributes: [("autofocus", ""), ("aria-label", "Conversation title")])
                        Input(field: "rename-id", type: .hidden, value: rid)
                        Div(class: .modalActions) {
                            ArcButton("Cancel", id: "rename-cancel", component: nil, class: .ghostBtn,
                                      extraAttributes: DismissStack().attribute().attributeText
                                          + FocusReturn(id: "s-menu-\(enc(rid))").attribute().attributeText)
                            ArcButton("Rename", id: "rename-save", component: nil, class: .primaryBtn, type: .submit)
                        }
                    }
                    .data("component-id", "chat-menu")
                    .attribute("role", "dialog")
                    .aria(.modal(.yes))
                    .aria(.labelledby("rename-title"))
                }
            }
        }
    }

    /// The id of the control focus returns to when the dialog closes, per
    /// confirmation kind: the control the user activated — except for a chat,
    /// where the activated item is the row menu's Delete entry and the whole
    /// menu closes on that same click, leaving the item with no layout and no
    /// focus. The chat's target is therefore the row's ⋮ button (`s-menu-`,
    /// which owns the menu and stays visible), and `sm-del-` names the dialog
    /// itself so the pairing is stated on both ends.
    /// A kind with no known opener returns `""` — no attribute, no guessing.
    private func confirmOpenerID(_ req: ConfirmRequest) -> String {
        switch req.kind {
        case "chat": return "s-menu-\(enc(req.id))"
        case "profile": return "pr-del-\(enc(req.id))"
        case "skill": return "sk-delete"
        case "workspace": return "ws-del-\(enc(req.id))"
        case "mcp": return "mcp-del-\(enc(req.id))"
        case "empty-drafts": return "chat-clear-empty"
        default: return ""
        }
    }

    /// The armed destructive action, from whichever source carries it. Deriving
    /// one shape here keeps the dialog identical everywhere while leaving the
    /// chat/profile delete paths (the riskiest in the app) exactly as they were.
    var activeConfirm: ConfirmRequest? {
        if let pid = confirmProfileDelete,
           let p = profiles.first(where: { $0.name == pid }) {
            let title = trunc(p.title.isEmpty ? p.name : p.title, 48)
            return ConfirmRequest(
                kind: "profile", id: pid, title: "Delete profile?",
                body: "The profile “\(title)” will be permanently deleted. This cannot be undone.")
        }
        if let mid = confirmDeleteID,
           let s = sessions.first(where: { $0.id == mid }) {
            let title = trunc(sessionTitle(s), 48)
            return ConfirmRequest(
                kind: "chat", id: mid, title: "Delete conversation?",
                body: "The chat “\(title)” will be permanently deleted.")
        }
        return pendingConfirm
    }

    /// Right-click menu for a category chip: rename, color palette, divider,
    /// and a red delete action. Rendered over a transparent click-to-close
    /// backdrop at the mouse's viewport position.
    func categoryMenuHTML() -> some WebUI.View {
        Group {
            if let menu = categoryMenu,
               let cat = settings.chatCategories.first(where: { $0.id == menu.categoryID }) {
                let left = max(8, min(menu.x, 1080))
                let top = max(8, min(menu.y, 760))
                let cid = enc(cat.id)
                let catColor = cat.color
                let catName = cat.name

                Div(id: "cat-menu-close", class: .ctxBackdrop) {}
                    .data("component-id", "cat-menu-close")

                Div(id: "cat-menu", class: .ctxMenu) {
                    if categoryMenuRename {
                        Form(method: nil, id: "cm-rename-form-\(cid)", class: .ctxRename) {
                            Input(field: "cat-rename-input", type: nil, value: catName, attributes: [("autofocus", "")])
                            ArcButton("Save", id: nil, component: nil, class: .primaryBtn, type: .submit)
                        }
                        .data("prevent-enter", "false")
                    } else {
                        ArcButton("\u{270E} Rename", id: "cm-rename-\(cid)", component: nil, class: .ctxItem)
                    }

                    Div(class: "ctx-swatches") {
                        Div(class: .ctxLabel) { Text("Color") }
                        Div(class: .ctxSwatchRow) {
                            ForEach(AppState.palette) { c in
                                let sel = c == catColor ? " sel" : ""
                                let hex = c.hasPrefix("#") ? String(c.dropFirst()) : c
                                ArcButton("", id: "cm-color-\(hex)", component: nil, class: ClassName("menu-swatch\(sel)"))
                                    .data("color", c)
                                    .aria(.label(c))
                                    .attribute("style", "background:\(c)")
                            }
                        }
                    }

                    Div(class: .ctxDivider) {}

                    ArcButton("Delete", id: "cm-del-\(cid)", component: nil, class: ClassName(.ctxItem, .ctxDanger))
                }
                .data("component-id", "cat-menu")
                .attribute("style", "left:\(left)px;top:\(top)px")
            }
        }
    }
    /// Everything rendered in #modal-root (delete confirmation + rename + category menu).
    /// Owns the `#modal-root` wrapper so the fragment id rides beside the builder
    /// that emits it.
    func modalRootHTML() -> some WebUI.View {
        Div(id: "modal-root") {
            modalHTML()
            renameDialogHTML()
            contextPaneHTML()
            categoryMenuHTML()
        }
    }

    // MARK: Context breakdown pane

    /// One labeled row: label | proportional bar | tokens, with an optional
    /// preview line under it. `showTotal` appends a `Total` row summing the
    /// section — used by the Fixed content and Message history sections.
    private func ctxPaneRows(_ rows: [ContextPaneRow], total: Int, showTotal: Bool = false) -> some WebUI.View {
        Group {
            for r in rows {
                let pct = total > 0 ? max(2, min(100, r.tokens * 100 / total)) : 0
                Div(class: .ctxPaneRow) {
                    Span(class: .ctxPaneLabel) { Text(r.label) }
                    Div(class: .ctxPaneBar) {
                        Div(class: .ctxPaneFill) {}.attribute("style", "width:\(pct)%")
                    }
                    Span(class: .ctxPaneTokens) { Text(fmtTokens(r.tokens)) }
                }
                if let d = r.detail, !d.isEmpty {
                    Div(class: .ctxPaneDetail) { Text(d) }
                }
            }
            if showTotal, !rows.isEmpty {
                let sum = rows.reduce(0) { $0 + $1.tokens }
                let pct = total > 0 ? max(2, min(100, sum * 100 / total)) : 0
                Div(class: ClassName(.ctxPaneRow, .ctxPaneTotal)) {
                    Span(class: .ctxPaneLabel) { Text("Total") }
                    Div(class: .ctxPaneBar) {
                        Div(class: .ctxPaneFill) {}.attribute("style", "width:\(pct)%")
                    }
                    Span(class: .ctxPaneTokens) { Text(fmtTokens(sum)) }
                }
            }
        }
    }

    /// The context-pane boundary, installed by the ring and the card in their
    /// own render passes. The engine only sends `targetId` for a nested
    /// id-bearing element (never for the wired component itself), so: no
    /// targetId = ring click (pane closed) or backdrop click (pane open); the
    /// card id itself is inert.
    private func contextPaneBoundary(_ event: EventData) async -> HandlerOutcome {
        switch event.string("targetId") {
        case "ctx-pane-close":
            closeContextPane()
            return .refresh
        case "ctx-pane-card":
            return .fragments([]) // clicks inside the card content are inert
        default:
            // No nested id: the ring (open) or the backdrop (close).
            if contextPane != nil {
                closeContextPane()
            } else {
                await openContextPane()
            }
            return .refresh
        }
    }

    /// The context-breakdown pane: one centered card describing exactly what
    /// the next request would contain and how many tokens each part carries.
    /// Opened by clicking the context ring; dismissed by the close button, the
    /// backdrop, or Escape (the engine fires the card's `data-dismiss` control,
    /// `#ctx-pane-close`).
    func contextPaneHTML() -> some WebUI.View {
        Group {
            if let pane = contextPane {
                Div(id: "ctx-pane-overlay", class: .modalOverlay) {
                    Div(id: "ctx-pane-card", class: .ctxPaneCard) {
                        ArcButton(id: "ctx-pane-close", component: nil, class: ClassName(.ghostBtn, .ctxPaneClose),
                                  extraAttributes: DismissStack().attribute().attributeText
                                      + FocusReturn(id: "ctx-chip-summary").attribute().attributeText) {
                            WebUIIcon(.x, size: .small)
                        }
                        Heading("Context breakdown", level: .h3)
                            .id("ctx-pane-title")
                        Div(class: .ctxPaneSub) {
                            Text("\(pane.sessionTitle) · ~\(fmtTokens(pane.totalTokens)) of \(fmtTokens(pane.contextLength))")
                        }
                        Div(class: .ctxPaneSection) { Text("Fixed — no compression can reclaim") }
                        ctxPaneRows(pane.scaffold, total: pane.totalTokens, showTotal: true)
                        Div(class: .ctxPaneSection) { Text("Message history") }
                        ctxPaneRows(pane.history, total: pane.totalTokens, showTotal: true)
                        if !pane.largestMessages.isEmpty {
                            Div(class: .ctxPaneSection) { Text("Largest messages") }
                            ctxPaneRows(pane.largestMessages, total: pane.totalTokens)
                        }
                        Div(class: .ctxPaneFooter) {
                            if let measured = pane.measuredTokens {
                                Text("Last measured by the provider: \(fmtTokens(measured)) prompt tokens. ")
                            }
                            Text("Auto-compress at \(fmtTokens(pane.threshold)). Estimate: ~chars/4 + 60 per message; provider usage replaces it once a turn runs.")
                        }
                    }
                    .attribute("role", "dialog")
                    .aria(.modal(.yes))
                    .aria(.labelledby("ctx-pane-title"))
                    .control(id: "ctxpane", perform: contextPaneBoundary)
                }
                // entry (A16d): `FocusInto` on the inserted region root — first
                // and every later open, not `autofocus`'s once. Same placement
                // as the confirm dialog: the overlay root, whose chain carries
                // no other modifier.
                .attribute(FocusInto(id: "ctx-pane-close").attribute())
            }
        }
    }

    // MARK: - Panel

    func panelHTML() async -> some WebUI.View {
        // resolve the plugin seam before the synchronous view builder runs
        let plugin: String?
        if let tab = sidebarTab(activeTabID) {
            plugin = await tab.panelHTML()
        } else {
            plugin = nil
        }
        // `drawer__panel` is the engine's focus target inside a
        // `data-drawer-toggle` root (`root.querySelector('.drawer__panel')`), and
        // `data-dismiss` makes it the drawer's layer: armed only while #app
        // carries `data-open` (2.15.0's `dismissGate`), so a closed drawer never
        // takes Escape. The sheet clears the framework's own box decoration for
        // that class so arc's `#panel` frame is unchanged.
        return Div(class: ClassName("drawer__panel")) {
            if let plugin {
                // plugin seam: the third-party ABI is a plain html fragment
                // (`SidebarTab.panelHTML()`), sanitized by the kit. this Raw
                // is permanent — the seam crosses a module boundary whose
                // conformers are third-party, so no arc-side type can carry it.
                TrustedMarkup(plugin, from: .plugin("sidebar-tab"))
            } else {
                chatPanel()
            }
        }
        .id("panel")
        .data("dismiss", "")
    }

    /// Panel content for a built-in view id (dispatched through the tab
    /// protocol adapter).
    func renderPanel(for kind: ViewID) -> some WebUI.View {
        Group {
            switch kind {
            case .chat:
                chatPanel()
            case .skills:
                skillsPanel()
            case .profiles:
                profilesPanel()
            case .tools:
                toolsPanel()
            case .workspaces:
                workspacesPanel()
            case .kanban:
                kanbanPanel()
            case .cards:
                cardsPanel()
            case .memory:
                memoryPanel()
            case .insights:
                insightsPanel()
            case .settings:
                settingsPanel()
            case .logs:
                logsPanel()
            case .tasks:
                tasksPanel()
            case .todos:
                chatPanel(todos: true)
            }
        }
    }

    // MARK: Chat panel

    /// the chat list panel: header + new-chat action, filter bar, category
    /// cloud, the archived toggle, the empty-draft cleanup link and the
    /// bucketed session rows. typed as of phase 2.3 — every branch is a
    /// `Div`/`Group`, and the rows come from the already-typed `groupHTML`.
    func chatPanel(todos: Bool = false) -> some WebUI.View {
        // UX-18: one archive affordance. The text link below the filter bar
        // owns "Show/Hide archived conversations" (explicit label, chevron
        // state, and it is back in the tab order — it is the only control
        // now). The header's bare archive glyph is gone: two controls doing
        // the same thing read as noise.
        // UX-62: empty drafts pile up from a stray `+` — three identical
        // "New chat · 0 msg" rows is exactly the clutter this clears — and
        // there was no way to remove them. Offer the cleanup only where it
        // applies (the Chats list, not the archived view) and only when there
        // is something to clear. The chat you are currently in is never
        // counted: clearing must not close the composer out from under you.
        let activeEmpty = sessions.first(where: { $0.id == activeSessionID })
            .map { $0.messageCount == 0 } ?? false
        let emptyDrafts = sessions.filter {
            !$0.id.hasPrefix("Cron-") && !isArchived($0.id) && $0.messageCount == 0
        }.count
        let clearableDrafts = max(0, emptyDrafts - (activeEmpty ? 1 : 0))
        let bookmarks = settings.bookmarkedSessions
        // On the Todos page archived chats are never shown (no toggle exists).
        var visible = todos
            ? sessions.filter { !$0.id.hasPrefix("Cron-") && !isArchived($0.id) }
            : sessions.filter { !$0.id.hasPrefix("Cron-") && (showArchived ? isArchived($0.id) : !isArchived($0.id)) }
        if activeCategory != "all" {
            visible = visible.filter { activeCategory == "unassigned" ? categoryID(for: $0.id) == nil : categoryID(for: $0.id) == activeCategory }
        }
        if !chatFilter.isEmpty {
            visible = visible.filter { sessionTitle($0).localizedCaseInsensitiveContains(chatFilter) }
        }
        let ordered = visible.sorted { $0.updatedAt > $1.updatedAt }
        // Round-3 UX-27: a pin is a promise that the chat floats to the top.
        // Sorting bookmarked-first and THEN bucketing by date threw that order
        // away (the pinned row stayed in its day bucket with just a badge), so
        // pinned chats now get their own group above the date buckets.
        let pinned = ordered.filter { bookmarks.contains($0.id) }
        let unpinned = ordered.filter { !bookmarks.contains($0.id) }
        // the row menu's open latch is CONSUMED here (the same one-render rule
        // as the composer popovers): this render states the armed row's menu
        // open, every later render states it closed, and the engine's dismissal
        // (Escape / an outside click, which removes `data-open` client-side) is
        // never re-asserted by a patch.
        let openMenu = rowMenu
        let openMenuSerial = rowMenuSerial
        rowMenu = nil
        // arc parity: chats are bucketed into Today / Yesterday / Earlier this
        // week / Older (youngest first within each bucket); each bucket is
        // collapsible. Yesterday splits out of the 1-6 day band so a chat from
        // last night is not mislabelled "a week old" every morning.
        let buckets: [(String, String)] = [("today", "Today"), ("yesterday", "Yesterday"), ("week", "Earlier this week"), ("older", "Older")]
        var grouped: [String: [Session]] = [:]
        for s in unpinned { grouped[bucketKey(s.updatedAt), default: []].append(s) }
        let bucketRows: [(key: String, title: String, sessions: [Session])] = buckets.compactMap { key, title in
            guard let list = grouped[key], !list.isEmpty else { return nil }
            return (key, title, list)
        }
        // Tell the truth about WHY the list is empty: an unmatched filter
        // must not claim the workspace has no chats at all.
        let emptyMsg: String
        if !chatFilter.isEmpty {
            emptyMsg = "No chats match “\(chatFilter)”."
        } else if todos {
            emptyMsg = "No chats yet."
        } else if showArchived {
            emptyMsg = "No archived chats."
        } else if activeCategory != "all" && activeCategory != "unassigned" {
            emptyMsg = "No chats in this category yet."
        } else {
            emptyMsg = "No chats yet — press + to start one."
        }
        return Group {
            PanelHead {
                PanelTitle { Text(todos ? "Todos" : "Chats") }
                PanelActions {
                    if !todos {
                        ArcButton(id: "chat-new", component: "chat-new", class: .plusBtn) {
                            WebUIIcon(.plus, size: .medium)
                        }
                        .title("New chat")
                    }
                }
            }
            FilterBar {
                Span(class: .filterIco) { WebUIIcon(.search, size: .small) }
                // the filter value rides the attribute list because
                // `Input(value:)` omits an empty value while the pre-conversion
                // markup always spelled `value=""`.
                Input(
                    id: "chat-search-input",
                    placeholder: "Filter conversations…",
                    type: .search,
                    attributes: [
                        ("value", chatFilter),
                        ("data-component-id", "chat-search-input"),
                    ]
                )
                .aria(.label("Filter conversations"))
            }
            categoryCloudHTML()
            if !todos {
                ArcButton(id: "chat-showarch-link", component: "chat-showarch", class: .archLink) {
                    Span(class: "arch-ico") {
                        WebUIIcon(showArchived ? .chevronDown : .chevronRight, size: .small)
                    }
                    Span { Text(showArchived ? " Hide archived conversations" : " Show archived conversations") }
                }
                .title("Toggle archived")
                if showArchived {
                    Div(class: .archModeNote) { Text("Showing archived conversations only.") }
                }
            }
            if !todos && !showArchived && clearableDrafts > 0 {
                ArcButton(id: "chat-clear-empty", component: "chat-clear-empty", class: .archLink,
                          extraAttributes: FocusReturn(id: "modal-overlay").attribute().attributeText) {
                    Span(class: "arch-ico") { WebUIIcon(.trash, size: .small) }
                    Span { Text(" Clear \(clearableDrafts) empty chat\(clearableDrafts == 1 ? "" : "s")") }
                }
                .data("tip", "Delete conversations with no messages")
            }
            PanelBody {
                if !pinned.isEmpty {
                    groupHTML(key: "pinned", title: "Pinned", sessions: pinned, todos: todos,
                              openMenu: openMenu, menuSerial: openMenuSerial)
                }
                for bucket in bucketRows {
                    ErasedViews([groupHTML(key: bucket.key, title: bucket.title, sessions: bucket.sessions, todos: todos,
                                           openMenu: openMenu, menuSerial: openMenuSerial)])
                }
                if pinned.isEmpty && bucketRows.isEmpty {
                    EmptyHint { Text(emptyMsg) }
                }
            }
            .id("sess-list-body")
            // UX-07 roving, one group for the whole list: the rows carry the
            // tabindex contract (active row `0`, every other row `-1`), and this
            // container is the owner the engine binds ArrowUp/Down to. A
            // `data-roving` per date bucket made each non-empty bucket its own
            // roving group, so the list cost 4–5 Tab stops (measured: 17 stops
            // to the composer at 1440). One owner, one stop, arrows across the
            // whole list. The binder's kids are the rows a reader can reach, so
            // collapsing a bucket re-marks the list rather than stranding its
            // only tab stop in a hidden subtree; the bucket head stays a quiet
            // utility by design.
            .behavior(Roving())
            .data("scroll-key", "sessions")
            .data("component-id", "sess-list")
            .data("event", "click")
        }
    }

    /// The category chips row: All / Unassigned / one chip per category, plus
    /// the add (or, in manage mode, cancel) button. Chips carry `aria-pressed`
    /// because they are filters, not navigation.
    func categoryCloudHTML() -> some WebUI.View {
        let allActive = activeCategory == "all" ? " active" : ""
        let unActive = activeCategory == "unassigned" ? " active" : ""
        let plusIcon = addingCategory ? WebUIIcon(.x, size: .small) : WebUIIcon(.plus, size: .small)
        return Group {
            Div(class: .catBar) {
                ArcButton(id: "cat-all", component: nil, class: ClassName("cat-chip\(allActive)"), tabIndex: -1) {
                    Text("All")
                }
                .aria(.pressed(activeCategory == "all" ? .yes : .no))
                ArcButton(id: "cat-unassigned", component: nil, class: ClassName("cat-chip\(unActive)"), tabIndex: -1) {
                    Text("Unassigned")
                }
                .aria(.pressed(activeCategory == "unassigned" ? .yes : .no))
                for cat in settings.chatCategories {
                    let cid = enc(cat.id)
                    let active = activeCategory == cat.id ? " active" : ""
                    if addingCategory {
                        // Manage mode: container chip with a filter button + delete ✕ as
                        // SIBLINGS (nested <button> elements would be split by the HTML
                        // parser and break the layout).
                        Div(class: ClassName("cat-chip\(active)")) {
                            ArcButton(id: "cat-\(cid)", component: nil, class: .catChipBtn) {
                                CatDot {}
                                    .attribute("style", "background:\(cat.color)")
                                Span { Text(cat.name) }
                            }
                            ArcButton(id: "cat-del-\(cid)", component: nil, class: .chipX) {
                                WebUIIcon(.x, size: .small)
                            }
                            .title("Delete category")
                        }
                    } else {
                        ArcButton(id: "cat-\(cid)", component: nil, class: ClassName("cat-chip\(active)")) {
                            CatDot {}
                                .attribute("style", "background:\(cat.color)")
                            Span { Text(cat.name) }
                        }
                        .aria(.pressed(activeCategory == cat.id ? .yes : .no))
                    }
                }
                ArcButton(id: "cat-add", component: nil, class: ClassName(.catChip, .catAdd), tabIndex: -1) {
                    plusIcon
                }
                .title(addingCategory ? "Cancel" : "Add category")
            }
            .wire("cat-pick")

            if addingCategory {
                Form(action: "", method: nil, id: "cat-add-form", class: .catAddForm) {
                    Input(field: "cat-name-input",
                          placeholder: "Category name", type: .text)
                        .data("component-id", "cat-name-input")
                        .attribute("autofocus", "")
                    paletteRadios("cat-color-input")
                    CatAddActions {
                        ArcButton("Add", class: .primaryBtn, type: .submit)
                        ArcButton("Cancel", id: "cat-add-cancel", component: nil, class: .ghostBtn)
                    }
                }
                .data("component-id", "cat-add-form")
            }
        }
    }

    /// The colour palette as ONE native radio group (A17).
    ///
    /// The selection is the browser's: a `<input type="radio">` in a named group
    /// carries `:checked` itself and the form posts the checked colour under
    /// `field` — the SAME wire key the server already reads (`cat-color-input`,
    /// `kb-addcol-color`). That retires the client mirror and its hidden
    /// `.color-value` input: nothing has to copy a button's class into a field
    /// before submit, and the sheet paints the swatch from `:checked` instead of
    /// a server-rendered `.sel`.
    func paletteRadios(_ field: String) -> some WebUI.View {
        CatSwatches {
            for (i, c) in AppState.palette.enumerated() {
                ErasedViews([Input(name: field, type: .radio, value: c)
                    .class(ClassName(.catSwatch).value)
                    .flag(.checked, when: i == 0)
                    .attribute("style", "background:\(c)")
                    .aria(.label(c))])
            }
        }
    }

    /// The running turn's state as a one-line label (`Responding…`, `Running
    /// <tool>…`, `Awaiting approval…`), shared by the sidebar's status pill.
    func liveStatusLabel(_ live: LiveTurn) -> String {
        switch live.status {
        case "tool": return live.toolName.map { "Running \(trunc($0, 18))…" } ?? "Running a tool…"
        case "approval": return "Awaiting approval…"
        case "error": return "Turn failed"
        case "done": return ""
        default: return "Responding…"
        }
    }

    /// Sidebar live-status pill: the running turn shown on its own session row
    /// (replaces the floating "Responding…" hint that read as list noise).
    func liveStatusPill(_ sessionID: String) -> some WebUI.View {
        let label = activeTurns[sessionID].map { liveStatusLabel($0) } ?? ""
        // the label is its own node so a tight row ellipsises it
        // (`.sess-status-label`) instead of overflowing the count/time — or, as
        // it did, wrapping the meta line and growing the row 56 -> 92px.
        return Group {
            if !label.isEmpty {
                Span(class: .sessStatus) {
                    Span(class: .sessStatusDot) {}
                    Span(class: .sessStatusLabel) { Text(label) }
                }
            }
        }
    }

    /// arc-parity relative time: 1m / 12m / 3h / 4d / Aug 28 (+year if older
    /// than this year). The server renders the label once; the engine's
    /// `data-reltime` binder repaints it on a tick, so the ladder exists twice
    /// (here and in the engine) and must agree.
    ///
    /// `now` is injectable only so `RelativeTimeParityTests` can pin this ladder
    /// against the golden table at a fixed instant: the production call site
    /// passes nothing and reads the wall clock, and no bucket boundary or
    /// format string here depends on the parameter.
    func relTimeLabel(_ d: Date, now: Date = Date()) -> String {
        let diff = max(0, now.timeIntervalSince(d))
        if diff < 60 { return "1m" }
        if diff < 3600 { return "\(Int(diff / 60))m" }
        if diff < 86400 { return "\(Int(diff / 3600))h" }
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: now)).day ?? 0
        if days < 7 { return "\(max(days, 1))d" }
        let comps = cal.dateComponents([.month, .day, .year], from: d)
        guard let m = comps.month, let day = comps.day else { return "" }
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        if let y = comps.year, y != cal.component(.year, from: now) {
            return "\(months[m - 1]) \(day), \(String(y).suffix(2))"
        }
        return "\(months[m - 1]) \(day)"
    }

    /// Bucket key: today (same calendar day), yesterday (1 day ago), week
    /// (2-6 days ago), older (7+). Yesterday splits out of the old 1-6 day
    /// band so a chat from last night is not mislabelled "a week old".
    func bucketKey(_ d: Date) -> String {
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: Date())).day ?? 0
        if days <= 0 { return "today" }
        if days == 1 { return "yesterday" }
        if days < 7 { return "week" }
        return "older"
    }

    /// One collapsible bucket: caret + title + count + the session rows.
    ///
    /// A native `<details>`: the engine keeps `open` across a patch by id
    /// (`data-preserve-open`), so collapsing a bucket is the platform's job and
    /// the overlay owns no click handler for it. The head stays a quiet utility
    /// (`tabindex="-1"`): the bucket is a grouping, not a control.
    ///
    /// The bucket is NOT its own roving group: one `data-roving` per bucket made
    /// the tab budget a function of the data (each non-empty bucket cost one Tab
    /// stop — measured 4–5 at 1440 depending on how many date buckets held rows).
    /// The roving owner is `#sess-list-body`, so the whole list is one tab stop.
    func groupHTML(key: String, title: String, sessions: [Session], todos: Bool = false,
                   openMenu: String? = nil, menuSerial: Int = 0) -> some WebUI.View {
        ArcDisclosure(open: true,
                      summaryClass: .sessGroupHead,
                      summaryTabIndex: -1,
                      summaryTitle: title) {
            Span(class: .sessCaret) { WebUIIcon(.chevronDown, size: .small) }
            Span(class: .sessGroupTitle) { Text(title) }
        } content: {
            // no aria-label: the head's own `.sess-group-title` span already names
            // it, so a label would be a redundant second name — and the phase's
            // contract is that a conversion changes NO bytes.
            Div(class: .sessGroupRows) {
                for s in sessions {
                    ErasedViews([sessionRow(s, todos: todos, openMenu: openMenu, menuSerial: menuSerial)])
                }
            }
        }
        .addClass(.sessGroup)
        .id("sess-grp-\(key)")
        .behavior(Disclosure())
        .data("grp", key)
    }

func sessionRow(_ s: Session, todos: Bool = false, openMenu: String? = nil,
                    menuSerial: Int = 0) -> some WebUI.View {
        let encID = enc(s.id)
        let isActiveRow = s.id == activeSessionID
        let active = isActiveRow ? " active" : ""
        let archived = isArchived(s.id) ? " archived" : ""
        // UX-06: the VISIBLE title stays clamped to 40 chars, but the full
        // stored title rides the row's `title` (hover), its accessible name
        // (aria-label) and a `data-full-title` the rename flow seeds from
        // (wave 4) — identical truncated rows are otherwise indistinguishable.
        let full = sessionTitle(s)
        let title = trunc(full, 40)
        // UX-07 roving: the ROW is the tab stop (active row tabindex 0,
        // everyone else -1). The roving OWNER is the whole list
        // (`#sess-list-body`), so ArrowUp/Down crosses bucket boundaries; the
        // engine walks the owner's focusable descendants, which is why one
        // arrow press can land on the row's own open/⋮ button between two
        // rows. The open button and the ⋮ menu are quiet utilities: out of the
        // tab order, but still reachable by keyboard through the row (Enter
        // opens, Menu/Shift+F10 opens the ⋮ menu).
        let rowTab = isActiveRow ? 0 : -1
        let rowClass = "sess-row\(active)\(archived)"
    return Group {
        if todos {
            // Minimal variant for the Todos page: chat title only — no meta,
            // no ⋮ menu, no category dot, no pin badge.
            let row = Div(class: ClassName(rowClass)) {
                ArcButton(id: "s-open-\(encID)", component: nil, class: .sessOpen, tabIndex: -1) {
                    SessTitle { Text(title) }
                }
            }
            .attribute("tabindex", "\(rowTab)")
            .attribute("role", "group")
            .title(full)
            .aria(.label(full))
            .data("full-title", full)
            .data("sid", s.id)
            // aria-current is presence-only and `.attribute` takes a value, so
            // the active shape is a second branch rather than `aria-current=""`.
            Group {
                if isActiveRow {
                    row.aria(.current(.yes))
                } else {
                    row
                }
            }
        } else {
            let booked = isBookmarked(s.id)
            // Summaries carry the metadata count; loaded sessions use the live array.
            let count = s.messages.isEmpty ? s.messageCount : s.messages.count
            let epochMs = Int(s.updatedAt.timeIntervalSince1970 * 1000)
            let pinLabel = booked ? "Unpin conversation" : "Pin conversation"
            let arcLabel = archived.isEmpty ? "Archive conversation" : "Unarchive conversation"
            let catID = categoryID(for: s.id)
            let catColor = categoryColor(for: catID)
            let catName = categoryName(for: catID)
            // the row menu is SERVER state now (one-render latch, like the
            // composer popovers): the ⋮ dispatches `s-menu-<sid>`, the category
            // panel is a server swap inside the open menu, and the engine's
            // dismiss stack owns Escape / the outside click.
            let menuOpen = openMenu == s.id
            let showCategories = menuOpen && rowMenuShowsCategories
            let row = Div(class: ClassName(rowClass)) {
                ArcButton(id: "s-open-\(encID)", component: nil, class: .sessOpen, tabIndex: -1) {
                    SessTitle {
                        if booked {
                            Span(class: .pinBadge) { WebUIIcon(.bookmark, size: .small) }
                                .title("Pinned")
                        }
                        Text(title)
                    }
                    Span(class: .sessMeta) {
                        Text("\(count) msg • ")
                        Span(class: .relTime) { Text(relTimeLabel(s.updatedAt)) }
                            .data("reltime", "\(epochMs)")
                        if !archived.isEmpty { Text(" • Archived") }
                        liveStatusPill(s.id)
                    }
                }
                RowActions {
                    // the boundary is the WRAPPER, not the menu: the ⋮ button and
                    // the menu's rows must reach the same handler (the button is
                    // the toggle, the rows are the actions), and a boundary on
                    // the menu alone left the toggle unwired.
                    Div(class: .menuWrap) {
                        Div(class: .menuLeft) {
                            if !catColor.isEmpty {
                                Span(class: ClassName(.catDot, .catRowdot)) {}
                                    .attribute("style", "background:\(catColor)")
                                    .title(catName)
                            }
                        }
                        ArcButton(id: "s-menu-\(encID)", component: nil, class: .menuDots, tabIndex: -1) {
                            if activeTurns[s.id] != nil {
                                Span(class: .rowSpin) {}
                                Span(class: .rowDots) { Text("⋮") }
                            } else {
                                Text("⋮")
                            }
                        }
                        .title("Chat actions")
                        Div(class: .chatMenu) {
                            Div(class: "chat-menu-items") {
                                ArcButton("Copy conversation link", id: "sm-copy-\(encID)", class: "",
                                          extraAttributes: Clipboard(text: shareURL(s.id)).attribute().attributeText)
                                    .data("sid", s.id)
                                ArcButton("Rename conversation", id: "sm-rename-\(encID)", class: "")
                                    .data("sid", s.id)
                                ArcButton(pinLabel, id: "sm-pin-\(encID)", class: "")
                                    .data("sid", s.id)
                                ArcButton(arcLabel, id: "sm-arc-\(encID)", class: "")
                                    .data("sid", s.id)
                                // Category picker inside the "⋮" menu: a hover flyout
                                // submenu to the right of "Set category" (arc parity),
                                // keeping category option button ids so the existing
                                // chat-menu wire handles them unchanged.
                                ArcButton(id: "sm-catmenu-\(encID)", component: nil, class: ClassName(.menuItemHead, .catmenuHead)) {
                                    Span { Text("Move to Category") }
                                    Span(class: .menuArrow) { WebUIIcon(.chevronRight, size: .small) }
                                }
                                ArcButton("Duplicate conversation", id: "sm-dup-\(encID)", class: "")
                                    .data("sid", s.id)
                                ArcButton("Delete conversation", id: "sm-del-\(encID)", class: .danger,
                                          extraAttributes: FocusReturn(id: "modal-overlay").attribute().attributeText)
                                    .data("sid", s.id)
                            }
                            .flag(.hidden, when: showCategories)
                            // "Move to Category" swaps this menu's items for a
                            // category panel (server state: `rowMenuShowsCategories`);
                            // the category buttons keep their wire ids.
                            // The panel must be a SIBLING of .chat-menu-items: the
                            // server hides the items container while the panel owns
                            // the menu, and a nested panel would be hidden with it.
                            Div(class: .chatMenuPanel) {
                                Div(class: .catPanelHead) {
                                    ArcButton(id: "sm-catback-\(encID)", component: nil, class: .catPanelBack) {
                                        WebUIIcon(.chevronLeft, size: .small)
                                    }
                                    .title("Back")
                                    Span(class: .catPanelTitle) { Text("Move to Category") }
                                }
                                Div(class: .catPanelList) {
                                    ArcButton(id: "sm-uncat-\(encID)", component: nil, class: ClassName(catID == nil ? "menu-sel" : "")) {
                                        Text("No Project")
                                        if catID == nil { WebUIIcon(.check, size: .small) }
                                    }
                                    for c in settings.chatCategories {
                                        ErasedViews([ArcButton(id: "sm-cat-\(enc(c.id)).\(encID)", component: nil, class: ClassName(c.id == catID ? "menu-sel" : "")) {
                                            CatDot {}
                                                .attribute("style", "background:\(c.color)")
                                            Span {
                                                Text(c.name)
                                                if c.id == catID { WebUIIcon(.check, size: .small) }
                                            }
                                        }
                                        .data("sid", s.id)])
                                    }
                                }
                            }
                            .id("catpanel-\(encID)")
                            .flag(.hidden, when: !showCategories)
                        }
                        .id("menu-\(encID)")
                        .dismissibleOpen(menuOpen ? menuSerial : nil)
                    }
                    .wire("chat-menu")
                }
            }
            .attribute("tabindex", "\(rowTab)")
            .attribute("role", "group")
            .title(full)
            .aria(.label(full))
            .data("full-title", full)
            .data("sid", s.id)
            Group {
                if isActiveRow {
                    row.aria(.current(.yes))
                } else {
                    row
                }
            }
        }
    }
    }

    // MARK: Skills panel

    func skillsPanel() -> some WebUI.View {
        let filtered = skills.filter {
            skillFilter.isEmpty || $0.name.localizedCaseInsensitiveContains(skillFilter)
        }
        var groups: [String: [Skill]] = [:]
        for skill in filtered {
            let cat = (skill.category?.isEmpty == false ? skill.category! : "General")
            groups[cat, default: []].append(skill)
        }
        let cats = groups.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        // Zero skills is not the same as "nothing matched a filter".
        let emptyMessage: String? = cats.isEmpty
            ? (skills.isEmpty ? "No skills yet." : "No skills match “\(skillFilter)”.")
            : nil

        return Group {
            PanelHead {
                PanelTitle { Text("Skills") }
                PanelActions {
                    ArcButton(id: "skill-new", component: "skill-new", class: .plusBtn, type: .button) {
                        WebUIIcon(.plus, size: .medium)
                    }
                    .title("Add skill")
                }
            }
            FilterBar {
                Input(id: "skill-search-input", placeholder: "Filter skills…",
                      type: .search, value: skillFilter,
                      attributes: [("data-component-id", "skill-search-input"),
                                   ("aria-label", "Filter skills")])
            }
            PanelBody {
                for cat in cats {
                    let list = groups[cat] ?? []
                    ErasedViews([ArcDisclosure(open: true,
                                               summaryClass: .skillCatHead,
                                               summaryTitle: "Toggle section") {
                        Span(class: .skillCatCaret) { WebUIIcon(.chevronDown, size: .small) }
                        Span(class: "skill-cat-title") { Text(cat) }
                        Span(class: .skillCatCount) { Text("(\(list.count))") }
                    } content: {
                        Div(class: .skillCatRows) {
                            for skill in list {
                                ErasedViews([skillRowHTML(skill)])
                            }
                        }
                        .data("component-id", "skill-list")
                    }
                    .addClass(.skillGroup)
                    .id("skcat-\(enc(cat))")
                    .behavior(Disclosure())
                    .data("grp-skill", cat)])
                }
                if let emptyMessage {
                    EmptyHint { Text(emptyMessage) }
                }
            }
        }
    }
    /// One skill row for the sidebar: toggle pill on the left, then bold name
    /// and a truncated one-line description (arc-style skill list).
    func skillRowHTML(_ skill: Skill) -> some WebUI.View {
        let encName = enc(skill.name)
        let active = skill.name == selectedSkill
        let enabled = !skillContextDisabled().contains(skill.name)
        let name = enabled ? "Included in this chat" : "Excluded from this chat"
        return Div(class: ClassName("skill-row\(active ? " active" : "")\(enabled ? "" : " disabled")")) {
            ArcButton(id: "sk-open-\(encName)", class: ClassName(.sessOpen, .skillOpen), type: .button) {
                Span(class: .skName) { Text(skill.name) }
                Span(class: .skDesc) { Text(trunc(skill.description, 64)) }
            }
            ArcSwitch(id: "sk-toggle-\(encName)", on: enabled, event: "change",
                      value: "sk-toggle-\(encName)", ariaLabel: name)
                .title(name)
        }
    }
    // MARK: Profiles panel

    func profilesPanel() -> some WebUI.View {
        Group {
            PanelHead {
                PanelTitle { Text("Profiles") }
                PanelActions {
                    ArcButton(id: "profile-new", component: "profile-new", class: .plusBtn, type: .button) {
                        WebUIIcon(.plus, size: .medium)
                    }
                    .title("Add profile")
                }
            }
            PanelBody {
                if profiles.isEmpty {
                    EmptyHint { Text("No profiles — press + to create one.") }
                } else {
                    for p in profiles {
                        let encName = enc(p.name)
                        ErasedViews([Div(class: ClassName("list-row\(p.name == selectedProfile ? " active" : "")")) {
                            ArcButton(id: "pr-open-\(encName)", class: ClassName(.sessOpen, .sessOpenFlush), type: .button) {
                                LrName { Text(p.title.isEmpty ? p.name : p.title) }
                                LrSub { Text(p.model ?? "") }
                            }
                        }
                        .data("component-id", "profile-list")])
                    }
                }
            }
        }
    }

    // MARK: Tools panel

    func toolsPanel() -> some WebUI.View {
        // round-3 UX-28: a filter with no matches used to render every toolset
        // header reading "0 tools" and keep a detail pane for a tool that was
        // not in the list. say it once, and hide empty groups.
        let matchCount = toolsets.reduce(0) { acc, entry in
            acc + entry.tools.filter { toolFilter.isEmpty || $0.name.localizedCaseInsensitiveContains(toolFilter) }.count
        }
        let noMatch = !toolFilter.isEmpty && matchCount == 0
        // the `mcp` group is ONE bridge tool however many servers are
        // configured, so a bare "1 tool" misleads — the count is meaningless
        // without knowing whether anything is behind it.
        let mcpServers = arcConfig.mcpServers.count
        // one environment read per render, not one per row: availability is
        // evaluated for every tool in the list below.
        let env = ProcessInfo.processInfo.environment

        // the per-tool deny list this panel both reads and writes
        // (`tools.disabledTools`); the toolset switch above it is the norm.
        let disabledTools = arcConfig.tools.disabledToolSet

        // F18: a name in `tools.disabledTools`/`enabledTools` that no tool
        // matches disables nothing — before this it also said nothing, so the
        // operator's edit looked applied and did not exist. Validate on read,
        // against the same catalog this panel lists.
        let unknownTools = ToolEnablement.unknownNames(
            in: arcConfig.tools.toolEnablement,
            knownToolNames: Set(toolsets.flatMap { $0.tools.map(\.name) })
        )

        return Group {
            PanelHead {
                PanelTitle { Text("Tools") }
            }
            FilterBar {
                Input(id: "tool-search-input", placeholder: "Filter tools…",
                      type: .search, value: toolFilter,
                      attributes: [("data-component-id", "tool-search-input"),
                                   ("aria-label", "Filter tools")])
            }
            // UX-41 panel scroll memory: the id + scroll-key preserve the
            // list's scroll position when a tool click refreshes fragments.
            PanelBody {
                // a warning row, not an empty state: the list under it is the
                // real surface; this names the config entries that do nothing.
                if !unknownTools.isEmpty {
                    Div(class: ClassName(.listRow, .setHint)) {
                        Span(class: .setWarn) {
                            Text("Ignored: \(unknownTools.joined(separator: ", ")) — no tool by that name. Check tools.disabledTools / tools.enabledTools in config.json.")
                        }
                    }
                }
                if noMatch {
                    EmptyHint { Text("No tools match “\(toolFilter)”.") }
                } else {
                    for entry in toolsets {
                        let toolset = entry.name
                        let tools = entry.tools
                        let encTS = enc(toolset)
                        // enablement is policy: the same `tools` block the CLI
                        // and the daemon read (`tools.disabledToolsets`).
                        let disabled = arcConfig.tools.disabledToolsets.contains(toolset)
                        // UX-15: filter tools by name so the catalog is searchable.
                        let filtered = toolFilter.isEmpty
                            ? tools
                            : tools.filter { $0.name.localizedCaseInsensitiveContains(toolFilter) }
                        if toolFilter.isEmpty || !filtered.isEmpty {
                            Div(class: .toolGroup) { Text(toolset) }
                            Div(class: ClassName(.listRow, .tsRow)) {
                                Span(class: ClassName(.lrSub, .lrSubGrow)) {
                                    if toolset == "mcp" {
                                        Text("\(filtered.count) tool · \(mcpServers) server\(mcpServers == 1 ? "" : "s") configured")
                                    } else {
                                        Text("\(filtered.count) tool\(filtered.count == 1 ? "" : "s")")
                                    }
                                }
                                // each row registers the tools boundary in this
                                // render pass; the row button keeps only its id,
                                // so the click still reports `tl-open-<enc>` as
                                // `targetId`.
                                ArcSwitch(id: "ts-\(encTS)", on: !disabled,
                                          value: "ts-\(encTS)",
                                          ariaLabel: "Enable \(toolset) tools",
                                          extraAttributes: controlAttributes(id: "tools-toggle", event: .change, outcome: { event in
                                              let tid = event.string("targetId") ?? event.string("value") ?? ""
                                              guard tid.hasPrefix("ts-") else { return .fragments([]) }
                                              let ts = dec(String(tid.dropFirst("ts-".count))) ?? ""
                                              await self.setToolset(ts, enabled: event.checked == true)
                                              return .refresh
                                          }))
                                    .title(disabled ? "Toolset disabled" : "Toolset enabled")
                            }
                            if toolset == "mcp" && mcpServers == 0 {
                                EmptyHint {
                                    Text("No MCP servers configured — add one in Settings → MCP servers. Until then this bridge has nothing to call.")
                                }
                            }
                            for t in filtered {
                                let encT = enc(t.name)
                                let active = t.name == selectedTool
                                let avail = t.availability.unavailableReason(env: env) == nil
                                // per-tool override — the exception; the
                                // toolset switch above is the norm. when the
                                // toolset is what removed the tool the row's
                                // switch is inert and says so, so the control
                                // never claims an effect it cannot have.
                                let toolOff = disabledTools.contains(t.name)
                                let rowOff = disabled || toolOff
                                let switchHint = disabled
                                    ? "Off with toolset \(toolset) — enable the toolset first"
                                    : (toolOff ? "Tool disabled" : "Tool enabled")
                                ErasedViews([Div(class: ClassName("list-row\(active ? " active" : "")\(rowOff ? " tool-off" : "")")) {
                                    ArcButton(id: "tl-open-\(encT)", class: ClassName(.sessOpen, .sessOpenFlush), type: .button) {
                                        LrName {
                                            toolIcon(t.emoji)
                                            Text(t.name)
                                            if disabled {
                                                LrSub { Text(" (toolset off)") }
                                            } else if toolOff {
                                                LrSub { Text(" (disabled)") }
                                            } else if !avail {
                                                LrSub { Text(" (needs env)") }
                                            }
                                            // provenance without opening the pane:
                                            // the operator's main trust signal, and
                                            // the reader `origin` was kept for. the
                                            // loop holds `any AgentTool`; provenance
                                            // lives on the admitted `RegisteredTool`,
                                            // so it is resolved through the registry.
                                            if let origin = registry.lookup(name: t.name)?.origin,
                                               !origin.isCompiledIn {
                                                LrSub { Text(" \(origin.displayName)") }
                                            }
                                        }
                                    }
                                    // a switched-off tool stays listed: removing
                                    // it would strand the operator with no way
                                    // back on.
                                    ArcSwitch(id: "tl-toggle-\(encT)", on: !rowOff,
                                              value: "tl-toggle-\(encT)",
                                              ariaLabel: disabled
                                                  ? "\(t.name) is off with its toolset"
                                                  : "Enable \(t.name)",
                                              extraAttributes: disabled
                                                  ? " disabled=\"\" aria-disabled=\"true\""
                                                  : controlAttributes(id: "tool-toggle", event: .change, outcome: { event in
                                                      let tid = event.string("targetId") ?? event.string("value") ?? ""
                                                      guard tid.hasPrefix("tl-toggle-") else { return .fragments([]) }
                                                      let name = dec(String(tid.dropFirst("tl-toggle-".count))) ?? ""
                                                      await self.setTool(name, enabled: event.checked == true)
                                                      return .refresh
                                                  }))
                                        .title(switchHint)
                                }
                                // the row boundary registers in this render pass;
                                // the button inside carries only its id so the
                                // click reports `tl-open-<enc>` as `targetId`.
                                .control(id: "tool-list", on: .click, perform: { event in
                                    guard let tid = event.string("targetId"), tid.hasPrefix("tl-open-") else { return .fragments([]) }
                                    let name = dec(String(tid.dropFirst("tl-open-".count))) ?? ""
                                    await self.selectTool(name)
                                    return .refresh
                                })
                                .aria([.disabled(true)], when: rowOff)
                                .aria([.current(.yes)], when: active)])
                            }
                        }
                    }
                }
            }
            .id("tool-list-body")
            .data("scroll-key", "tools")
        }

    }

    // MARK: Workspaces panel

    func workspacesPanel() -> some WebUI.View {
        Group {
            PanelHead {
                PanelTitle { Text("Workspaces") }
                PanelActions {
                    ArcButton(id: "ws-new", component: "ws-new", class: .plusBtn, type: .button) {
                        WebUIIcon(.plus, size: .medium)
                    }
                    .title("New workspace")
                }
            }
            PanelBody {
                for entry in settings.workspaces {
                    let encWS = enc(entry.name)
                    let isMain = entry.name == "main"
                    // Workspace rows are informational: the workspace tab
                    // exists to create/delete workspaces (user request) —
                    // a chat's workspace is chosen in the chat itself, and
                    // the file tree mirrors the active chat's workspace.
                    ErasedViews([Div(class: ClassName(.sessOpen, .sessOpenFlush)) {
                        LrName { Text(entry.name) }
                        Span(class: ClassName(.lrSub, .lrSubPath)) {
                            Text(entry.path == WorkspaceEntry.defaultPath(for: "main")
                                 ? "home folder (default)"
                                 : trunc(entry.path, 58))
                        }
                        .title(entry.path)
                        RowActions {
                            // `main` has no delete control: the default workspace
                            // cannot be removed, and the absence is the contract.
                            if !isMain {
                                ArcButton(id: "ws-del-\(encWS)", class: ClassName(.iconMini, .danger), type: .button,
                                          extraAttributes: FocusReturn(id: "modal-overlay").attribute().attributeText) {
                                    WebUIIcon(.x, size: .small)
                                }
                                .title("Delete")
                            }
                        }
                    }
                    .data("component-id", "workspace-list")])
                }
            }
        }
    }

    // MARK: Settings panel

    func settingsPanel() -> some WebUI.View {
        let rows: [(String, String)] = [
            ("Appearance", "appearance"),
            ("Preferences", "preferences"),
            ("Storage", "storage"),
            ("Tool plugins", "tool-plugins"),
            ("MCP servers", "mcp-servers"),
            ("Sidebar plugins", "sidebar-plugins"),
            ("About", "about"),
        ]
        return Group {
            PanelHead {
                PanelTitle { Text("Settings") }
            }
            PanelBody {
                // every row anchors to its <section id> in the main pane
                for r in rows {
                    PanelNavRow(r.0, href: "#" + r.1)
                }
            }
        }
    }

    // MARK: - Main

    func mainContentHTML() async -> some WebUI.View {
        // the sidebar tab is a third-party plugin: `mainHTML()` is a String by
        // the SidebarTab contract, so its markup crosses the boundary as
        // trusted raw. everything arc itself emits stays typed.
        let inner: String
        if let tab = sidebarTab(activeTabID) {
            inner = await tab.mainHTML()
        } else {
            inner = render(chatMain())
        }
        return Div(id: "main", class: activeTabID == "chat" ? ClassName("chat-main") : nil) {
            TrustedMarkup(inner, from: .plugin("tab-main"))
        }
    }

    /// Main content for a built-in view id (dispatched through the tab
    /// protocol adapter).
    func renderMain(for kind: ViewID) -> String {
        switch kind {
        case .chat:
            return render(chatMain())
        case .skills:
            return render(skillsMain())
        case .profiles:
            return render(profilesMain())
        case .tools:
            return render(toolsMain())
        case .workspaces:
            return render(workspacesMain())
        case .kanban:
            return render(kanbanMain())
        case .cards:
            return render(cardsMain())
        case .memory:
            return render(memoryMain())
        case .insights:
            return render(insightsMain())
        case .settings:
            return render(settingsMain())
        case .logs:
            return render(logsMain())
        case .tasks:
            return render(tasksMain())
        case .todos:
            return render(todosPanelHTML())
        }
    }

    // MARK: Chat main

    /// The chat header (title + meta + regenerate/delete) as its own node, so a turn
    /// boundary can refresh it without replacing the whole chat region.
    func chatHeaderHTML() -> some WebUI.View {
        let session = activeSession()
        let configName = configName(for: activeSessionID)
        let title = session.map { trunc(sessionTitle($0), 60) } ?? "Chat"
        let count = session.map { $0.messages.isEmpty ? $0.messageCount : $0.messages.count } ?? 0
        let model = settings.modelConfig(named: configName)?.model ?? configName
        let delClass = pendingDelete ? "sess-confirm" : "icon-mini danger"
        return Header(class: .chatHeader) {
            Div {
                Div(class: .chatTitle) { Text(title) }
                // UX-59: a fresh chat rendered "· 0 messages" — noise before there
                // is anything to count. The count appears only once there are
                // messages; the model name always does.
                Div(class: .chatMeta) {
                    Text(model)
                    if count > 0 {
                        Text(" • \(count) \(count == 1 ? "message" : "messages")")
                    }
                }
            }
            RowActionsMain {
                // The outline is a per-conversation action, so it sits with the
                // other two. It used to float as a circle in the transcript's
                // right gutter, which forced a 56px reserve and left the reading
                // column 36px off centre with no shared edge with the composer.
                if settings.showConversationOutline {
                    ArcButton(id: "outline-toggle", component: "outline-toggle",
                              class: .outlineToggleBtn) {
                        Text("☰")
                    }
                    .data("event", "click")
                    .data("tip", "Conversation outline")
                    .aria(.label("Toggle conversation outline"))
                }
                ArcButton(id: "regen-btn", component: nil, class: .iconMini) {
                    WebUIIcon(.refreshCw, size: .small)
                }
                .data("tip", "Regenerate last reply")
                .aria(.label("Regenerate last reply"))
                .title("Regenerate last reply")
                // The wire rides the button, not the row. On the row it claimed
                // every click in the cluster, and `handleRegen` drops the ones
                // whose id lacks the `regen-` prefix — which is exactly how the
                // outline toggle beside it silently died.
                .wire("regen")
                ArcButton(id: "chat-del", component: "chat-del", class: ClassName(delClass)) {
                    if pendingDelete {
                        Text("Confirm?")
                    } else {
                        WebUIIcon(.trash, size: .small)
                    }
                }
                .data("tip", "Delete chat")
                .aria(.label("Delete chat"))
            }
            .margin(0)
        }
        .id("chat-header")
    }

    func chatMain() -> some WebUI.View {
        let hasSession = activeSessionID != nil
        let session = activeSession()
        // a11: the engine owns follow, the reading keys and the per-session
        // position. `ChatScroller` writes all three attributes (and the
        // focusability `ReadingKeys` needs) into its own open tag — four more
        // modifiers here segfault the shell render (D-5(a′)). The engine
        // answers with `data-follow-state="away"` while the reader is off the
        // tail, and the sheet keys the jump control on that attribute — never
        // on `[hidden]`.
        let scroller = ChatScroller(session: activeSessionID ?? "") {
            ChatInner {
                messagesHTML(session?.messages ?? [], sessionID: session?.id)
            }
            .id("chat-inner")
            // the jump control's target: zero-height, after the message
            // column's own padding, so `scrollIntoView` lands at the true
            // scroll bottom (a 32px-gap landing would leave `away` set).
            Span {}
                .id("chat-end")
        }
        let scroll = Div(class: .chatScrollWrap) {
            scroller
            // The jump button anchors to its own wrapping container so it sits
            // just above the composer (never overlapping it), at the bottom-right
            // of the scroll viewport. Visibility is the sheet's, keyed on the
            // engine's `data-follow-state="away"`; the click is the engine's
            // `ScrollTo` contract. No component id: no handler ever existed.
            ArcButton(id: "scroll-to-bottom", component: nil,
                      class: .scrollToBottomBtn) {
                Text("↓")
            }
            .title("Jump to latest")
            .aria(.label("Jump to latest"))
            .behavior(ScrollTo(id: "chat-end"))
            outlinePanelHTML
        }
        return Group {
            if hasSession {
                chatHeaderHTML()
                scroll
                composerHTML()
            } else {
                MainView {
                    Blank {
                        BlankIco { WebUIIcon(.messageSquare, size: .extraLarge) }
                        BlankTitle { Text("Welcome to ARC Agent") }
                        BlankSub { Text("Pick a conversation on the left, or start a new one.") }
                        ArcButton(id: "blank-chat-new", component: "blank-chat-new",
                                  class: ClassName(.primaryBtn, .blankCta)) {
                            WebUIIcon(.plus, size: .small)
                            Span { Text("New chat") }
                        }
                    }
                }
                .attribute("style", "justify-content:center")
            }
        }
    }

    /// The outline panel: one entry per user message, emitted server-side.
    ///
    /// Each entry is keyed to the transcript row's own anchor id
    /// (`msg-user-<rawIdx>` — the id `messageHTML` renders) and carries the
    /// engine's `data-scroll-to` consequence, which scrolls, flashes the row
    /// for 1.4 s and prevents the default. Nothing here is built on the
    /// client. Open state is server-owned — see `AppState.outlineOpen` — and
    /// stated as the engine's `data-open` (A17): the dismiss stack owns Escape
    /// and the click-away, and the sheet keys visibility on the attribute.
    var outlinePanelHTML: some WebUI.View {
        Group {
            if settings.showConversationOutline {
                Div {
                    Div(class: .outlineHeader) {
                        Span { Text("Outline") }
                        ArcButton(id: "outline-close", component: "outline-close",
                                  class: .outlineCloseBtn) {
                            Text("×")
                        }
                        .data("event", "click")
                        .title("Close outline")
                        .aria(.label("Close outline"))
                    }
                    Div(class: .outlineEntries) {
                        outlineEntriesHTML()
                    }
                    .id("outline-entries")
                }
                .id("outline-panel")
                .attribute("role", "navigation")
                .aria(.label("Conversation outline"))
                // one layer, one contract: `data-open` (serial-valued, so an
                // engine dismissal can be re-opened by a byte-different render)
                // plus `data-dismiss`, which is what puts the panel on the
                // engine's stack. A server-owned boolean alone could not: the
                // engine clears the attribute on Escape and never tells the
                // server, so the closed state must be readable from the DOM.
                .dismissibleOpen(outlineOpen ? outlineSerial : nil)
            }
        }
    }

    /// The outline's rows: `#n` plus the first 90 characters of what the reader
    /// typed. The anchor index is the message's index in the transcript, which
    /// is exactly what `messagesHTML` passes to `messageHTML` as `rawIdx`.
    func outlineEntriesHTML() -> some WebUI.View {
        let messages = activeSession()?.messages ?? []
        var rows: [any WebUI.View] = []
        var number = 0
        for (index, message) in messages.enumerated() where message.role == .user {
            number += 1
            let raw = (message.displayText ?? message.content ?? "")
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            rows.append(outlineEntryHTML(number, raw: raw, anchor: "msg-user-\(index)"))
        }
        if rows.isEmpty {
            rows.append(Div(class: .outlineEmpty) { Text("No user messages yet.") })
        }
        return ErasedViews(rows)
    }

    func outlineEntryHTML(_ number: Int, raw: String, anchor: String) -> some WebUI.View {
        ArcButton(id: nil, component: nil, class: .outlineEntry) {
            Span(class: .outlineEntryNum) { Text("#\(number)") }
            Span(class: .outlineEntryText) { Text(trunc(raw, 90)) }
        }
        .title(trunc(raw, 240))
        .behavior(ScrollTo(id: anchor))
    }

    /// The transcript rows.
    ///
    /// `sessionID` is the conversation the rows belong to; it is what the
    /// fork-here action encodes. nil renders a read-only copy of a transcript
    /// (a task thread): copy stays available, fork does not — see
    /// `userMessageActions(for:rawIdx:sessionID:)`.
    func messagesHTML(_ messages: [Message], sessionID: String? = nil) -> some WebUI.View {
        var blocks: [any WebUI.View] = []
        var i = 0
        let mode = settings.activityDisplay
        while i < messages.count {
            if messages[i].role == .user {
                blocks.append(messageHTML(messages[i], rawIdx: i, sessionID: sessionID))
                i += 1
                continue
            }
            // This assistant segment runs until the next user message. Once a
            // turn has completed, all of its thinking + tool rounds collapse
            // behind one turn-level dropdown with a "Processed Xm Ys" label
            // and a chevron (arc agent webui parity). `transparent_stream` keeps
            // the same block but pre-opened; `hide_all_activity` keeps the
            // legacy final-answer-only rendering.
            var j = i
            while j < messages.count, messages[j].role != .user { j += 1 }
            let seg = Array(messages[i..<j])
            if let block = turnBlockHTML(seg, mode: mode, turnIndex: i, sessionID: sessionID) {
                blocks.append(block)
            } else {
                blocks.append(contentsOf: legacySegmentHTML(seg, mode: mode, baseIndex: i, sessionID: sessionID))
            }
            i = j
        }
        // Live turn belongs to its owning session only.
        if let live = activeTurns[activeSessionID ?? ""] {
            blocks.append(liveMessageHTML(live))
        }
        return Group {
            blocks
            if blocks.isEmpty {
                Blank {
                    BlankIco { WebUIIcon(.messageSquare, size: .extraLarge) }
                    BlankTitle { Text("This chat is empty") }
                    BlankSub { Text("Say hello below — or type / for the command list.") }
                    ArcButton(id: nil, component: nil, class: ClassName(.ghostBtn, .blankCta)) {
                        WebUIIcon(.edit, size: .small)
                        Span { Text("Start typing") }
                    }
                    // the engine's skip target moves real focus to the composer
                    // (and scrolls it into view) — the same consequence the skip
                    // link uses, so the blank canvas keeps no client handler
                    // (A16c). `href` is not needed: this is a button, and the
                    // behavior does the focusing.
                    .behavior(SkipTarget(id: "composer-input"))
                }
            }
        }
    }

    /// The role header for an assistant reply: sparkle icon + "ARC Agent" on
    /// the left; the grouped meta row carries the tokens-per-second chip, the
    /// token usage and the produced-at time on the right (arc parity).
    func assistantRoleHeaderHTML(_ m: Message) -> some WebUI.View {
        let tp = m.tps ?? 0
        let ts = fmtMessageTime(m.createdAt)
        // the right group exists only when it would have content: an empty
        // `.mm-right` would still claim layout space beside the spacer.
        let hasUsage = settings.showTokenUsage && m.usage != nil
        let hasTime = !ts.isEmpty
        return MsgMeta {
            MmLeft {
                Span(class: ClassName(.roleIcon, .assistant)) { WebUIIcon(.star, size: .small) }
                Text(" ARC Agent")
                if settings.showTps && tp > 0 {
                    MsgTpsInline { Text(fmtTps(tp)) }
                        .title("Tokens per second")
                }
            }
            MmSpacer {}
            if hasUsage || hasTime {
                MmRight {
                    if hasUsage { usageInlineHTML(m) }
                    if hasTime {
                        Span(class: .msgTime) { Text(ts) }
                    }
                }
            }
        }
    }

    /// The body (markdown + tool cards) of an assistant reply.
    func assistantBodyHTML(_ m: Message) -> some WebUI.View {
        let content = m.content ?? ""
        // markdown becomes HTML inside the renderer; it enters the tree as
        // trusted raw at this one seam rather than as an untyped string.
        return Group {
            if !content.isEmpty {
                MsgBody { TrustedMarkup(mdBox(content, tableEnhance: chatTableEnhance), from: .markdown) }
            }
            toolChipsHTML(m.toolCalls)
        }
    }

    /// arc parity: input/output token usage, rendered inside the meta row.
    func usageInlineHTML(_ m: Message) -> some WebUI.View {
        Group {
            if settings.showTokenUsage, let u = m.usage {
                Span(class: .msgUsageInline) {
                    Text("\(fmtTokens(u.promptTokens)) in · \(fmtTokens(u.completionTokens)) out")
                }
            }
        }
    }

    /// reference `_formatTurnDuration`: <60s → "Ns"; else "Xh Ym" / "Xm Ys".
    func formatTurnDuration(_ seconds: Double) -> String {
        let n = Int(max(0, seconds.rounded()))
        if n < 60 { return "\(n)s" }
        let h = n / 3600
        let m = (n % 3600) / 60
        let s = n % 60
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m \(s)s"
    }

    /// `0:42` style clock for the running turn. The live node re-renders on every
    /// push, so the engine repaints this label from `data-started` on a 1 s tick
    /// (`TickingLabel`) instead of the server recomputing it per push.
    func fmtElapsed(_ since: Date) -> String {
        let n = Int(max(0, Date().timeIntervalSince(since)))
        return "\(n / 60):" + String(format: "%02d", n % 60)
    }

    /// One-line, escaped summary of a tool call's arguments: the first scalar
    /// entries as `key: value · key: value` (keys sorted, so re-renders diff
    /// clean); falls back to the raw text when the JSON does not parse.
    func toolArgSummary(_ raw: String, limit: Int = 68) -> String {
        esc(toolArgText(raw, limit: limit))
    }

    /// The same summary UNESCAPED — the `data-copy` value a copy control carries
    /// (the attribute emitter escapes on the way out; escaping here too would
    /// put `&amp;` on the clipboard).
    func toolArgText(_ raw: String, limit: Int = 68) -> String {
        let oneLine = raw.replacingOccurrences(of: "\n", with: " ")
        let parsed = (try? JSONSerialization.jsonObject(with: Data(oneLine.utf8))) as? [String: Any]
        guard let parsed, !parsed.isEmpty else { return trunc(oneLine, limit) }
        let pairs = parsed.sorted { $0.key < $1.key }.prefix(3).map { key, value -> String in
            let val: String
            if let s = value as? String {
                val = s.replacingOccurrences(of: "\n", with: " ")
            } else if let n = value as? NSNumber {
                // JSON numbers and booleans both bridge to NSNumber; the
                // `objCType` "c" marks the boolean case.
                val = String(cString: n.objCType) == "c" ? (n.boolValue ? "true" : "false") : n.stringValue
            } else if value is NSNull {
                val = "null"
            } else {
                val = "…"
            }
            return key + ": " + trunc(val, 24)
        }
        let joined = pairs.joined(separator: " · ")
        return trunc(joined.isEmpty ? oneLine : joined, limit)
    }

    /// Plain-text digest of one work-log round — the value its "copy this
    /// activity" control carries (A16b).
    ///
    /// It is what the old client copy actually produced: the round's interim
    /// text, then one line per tool call (name + its one-line argument summary).
    /// The old handler read `.wl-detail`'s `innerText`, which for a CLOSED
    /// disclosure is empty — so the collapsed copy button copied nothing at all.
    /// Rendering the digest server-side makes the control work in both states.
    func worklogCopyText(_ m: Message) -> String {
        var parts: [String] = []
        if let interim = m.content, !interim.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(interim)
        }
        for c in m.toolCalls ?? [] {
            let args = toolArgText(c.function.arguments)
            parts.append(args.isEmpty ? c.function.name : "\(c.function.name) \(args)")
        }
        return parts.joined(separator: "\n\n")
    }

    /// `data-webui-key` attribute for a stable engine identity. Empty key in,
    /// empty attribute out — the engine then falls back to its id/index keying,
    /// exactly as before.
    func webuiKeyAttr(_ key: String) -> String {
        key.isEmpty ? "" : " data-webui-key=\"\(key)\""
    }

    /// Stable identity for a message-derived row: creation time in ms. Legacy
    /// messages carry no timestamp and keep the engine's index keying.
    func msgWebuiKey(_ m: Message) -> String {
        guard let d = m.createdAt else { return "" }
        return String(Int(d.timeIntervalSince1970 * 1000))
    }

    func thinkingRowHTML(_ text: String, key: String, innerID: String? = nil, hidden: Bool = false) -> some WebUI.View {
        let row = Details(summary: {
            WebUIIcon(.edit, size: .small)
            TwLabel { Text("Thinking") }
            TwSpacer {}
            TwCaret { WebUIIcon(.chevronRight, size: .small) }
        }, content: {
            TcDetail {
                if let innerID {
                    Span { Text(text) }.id(innerID)
                } else {
                    Text(text)
                }
            }
        })
        .addClass(.thinkingRow)
        // the webui key and the hidden flag are both presence-only
        let keyed = Group {
            if key.isEmpty {
                row
            } else {
                row.webuiKey(key)
            }
        }
        return Group {
            if hidden {
                keyed.flag(.hidden)
            } else {
                keyed
            }
        }
    }

    func turnBlockHTML(_ seg: [Message], mode: String, turnIndex: Int, sessionID: String? = nil) -> (any WebUI.View)? {
        guard mode == "compact_worklog" || mode == "transparent_stream" else { return nil }
        guard let finalIdx = seg.lastIndex(where: { $0.role == .assistant && ($0.toolCalls ?? []).isEmpty }) else { return nil }
        var rounds: [(Message, [String: String])] = []
        var i = 0
        while i < seg.count {
            let m = seg[i]
            if m.role == .assistant, let tc = m.toolCalls, !tc.isEmpty {
                var results: [String: String] = [:]
                var j = i + 1
                while j < seg.count, seg[j].role == .tool {
                    if let cid = seg[j].toolCallID { results[cid] = seg[j].content ?? "" }
                    j += 1
                }
                rounds.append((m, results))
                i = j
                continue
            }
            i += 1
        }
        let finalMsg = seg[finalIdx]
        let reasons = rounds.compactMap { $0.0.reasoning } + [finalMsg.reasoning].compactMap { $0 }
        let hasActivity = !rounds.isEmpty || reasons.contains { !$0.isEmpty }
        guard hasActivity else { return nil }

        var rows: [any WebUI.View] = []
        if mode == "compact_worklog" {
            // One aggregated "Thinking" row + one "Ran N commands/tools" row
            // per tool round with a copy button (reference worklog look).
            let allReasoning = reasons.filter { !$0.isEmpty }.joined(separator: "\n\n")
            if !allReasoning.isEmpty {
                rows.append(thinkingRowHTML(allReasoning, key: "think-\(turnIndex)"))
            }
            for (idx, pair) in rounds.enumerated() {
                let target = "twc-\(turnIndex)-\(idx)"
                let m = pair.0
                let calls = m.toolCalls ?? []
                let names = calls.map { $0.function.name }
                let summary: String
                if names.allSatisfy({ $0 == "terminal" }) {
                    summary = calls.count == 1 ? "Ran a command" : "Ran \(calls.count) commands"
                } else {
                    summary = calls.count == 1 ? "Ran a tool" : "Ran \(calls.count) tools"
                }
                let row = Details(summary: {
                    WebUIIcon(.tool, size: .small)
                    Span { Text(summary) }
                    TwSpacer {}
                    ArcButton(id: nil, component: nil, class: .twCopy, tabIndex: -1,
                              extraAttributes: Clipboard(text: worklogCopyText(m)).attribute().attributeText) {
                        WebUIIcon(.copy, size: .small)
                    }
                    .title("Copy this activity")
                    TwCaret { WebUIIcon(.chevronRight, size: .small) }
                }, content: {
                    WlDetail {
                        if let interim = m.content, !interim.isEmpty {
                            Div(class: ClassName(.msgBody, .interim)) { TrustedMarkup(mdBox(interim, tableEnhance: chatTableEnhance), from: .markdown) }
                        }
                        toolChipsHTML(calls, results: pair.1)
                    }
                })
                .addClass(.worklogSummary)
                .id(target)
                .webuiKey(target)
                rows.append(row)
            }
        } else {
            // transparent_stream: full cards, block pre-opened.
            for pair in rounds {
                rows.append(activityGroupHTML(pair.0, calls: pair.0.toolCalls ?? [], results: pair.1, mode: "transparent_stream"))
            }
            // Direct replies (no tool rounds) still stream reasoning: surface
            // it as a thinking row so the dropdown body is never empty.
            if let r = finalMsg.reasoning, !r.isEmpty {
                rows.append(thinkingRowHTML(r, key: "think-\(turnIndex)-final"))
            }
        }

        let label = finalMsg.turnDuration.map { "Processed " + formatTurnDuration($0) } ?? "Turn activity"
        // UX-55: a tool-using turn collapsed to a bare "Processed Xs",
        // indistinguishable from a plain reply. Count tools across the turn's
        // rounds and annotate the summary (cards stay behind the disclosure).
        let totalTools = rounds.reduce(0) { $0 + (($1.0.toolCalls ?? []).count) }
        let worklogKey = "tw-\(turnIndex)-\(String(format: "%.3f", finalMsg.createdAt?.timeIntervalSince1970 ?? 0))"
        return Div(class: .assistantTurn) {
            assistantRoleHeaderHTML(finalMsg)
            Details(summary: {
                Span(class: .twDot) {}
                TwLabel { Text(label) }
                if totalTools > 0 {
                    Span(class: .twTools) { Text("· \(totalTools) tool\(totalTools == 1 ? "" : "s")") }
                }
                TwSpacer {}
                TwCaret { WebUIIcon(.chevronRight, size: .small) }
            }, content: {
                Div(class: ClassName(.wlDetail, .twBody)) {
                    rows
                }
            })
            .addClass(.turnWorklog)
            .data("tw-session", activeSessionID ?? "")
            .webuiKey(worklogKey)
            Div(class: ClassName(.msg, .assistant)) {
                Div {
                    assistantBodyHTML(finalMsg)
                    if let reason = finalMsg.terminalReason {
                        terminalCardHTML(for: reason)
                    }
                    msgFootHTML(finalMsg, rawIdx: turnIndex + finalIdx, sessionID: sessionID)
                }
                .attribute("style", "max-width:100%;width:100%")
            }
        }
        .id("turn-\(turnIndex)")
        .data("turn-duration", String(format: "%.0f", finalMsg.turnDuration ?? 0))
    }

    /// Legacy per-piece rendering for a completed assistant segment (used when
    /// `turnBlockHTML` declines — e.g. stop/error trunks, hide mode).
    func legacySegmentHTML(_ seg: [Message], mode: String, baseIndex: Int, sessionID: String? = nil) -> [any WebUI.View] {
        var out: [any WebUI.View] = []
        var i = 0
        while i < seg.count {
            let m = seg[i]
            if m.role == .assistant, let tc = m.toolCalls, !tc.isEmpty {
                var results: [String: String] = [:]
                var j = i + 1
                while j < seg.count, seg[j].role == .tool {
                    if let cid = seg[j].toolCallID { results[cid] = seg[j].content ?? "" }
                    j += 1
                }
                out.append(activityGroupHTML(m, calls: tc, results: results, mode: mode))
                i = j
                continue
            }
            out.append(messageHTML(m, rawIdx: baseIndex + i, sessionID: sessionID))
            i += 1
        }
        return out
    }

    func activityGroupHTML(_ m: Message, calls: [ToolCall], results: [String: String], mode: String) -> some WebUI.View {
        let mk = msgWebuiKey(m)
        return Group {
            switch mode {
            case "hide_all_activity":
                // Final answer only: drop the whole execution trace.
                Group {}
            case "transparent_stream":
                if let r = m.reasoning, !r.isEmpty {
                    thinkingRowHTML(r, key: mk.isEmpty ? "" : "think-r\(mk)")
                }
                if let interim = m.content, !interim.isEmpty {
                    Div(class: ClassName(.msgBody, .interim)) { TrustedMarkup(mdBox(interim, tableEnhance: chatTableEnhance), from: .markdown) }
                }
                for c in calls {
                    ErasedViews([toolCardHTML(c, result: results[c.id])])
                }
            default:
                // compact_worklog: one quiet, collapsible summary per turn.
                let names = calls.map { $0.function.name }
                let summary = "Ran " + String(calls.count) + " tool call" + (calls.count == 1 ? "" : "s") + " · " + names.joined(separator: ", ")
                let row = Details(summary: {
                    WebUIIcon(.tool, size: .small)
                    Span { Text(summary) }
                    TwSpacer {}
                    TwCaret { WebUIIcon(.chevronRight, size: .small) }
                }, content: {
                    WlDetail {
                        if let r = m.reasoning, !r.isEmpty {
                            Div(class: "tc-detail thinking-detail") { Text(r) }
                        }
                        if let interim = m.content, !interim.isEmpty {
                            Div(class: ClassName(.msgBody, .interim)) { TrustedMarkup(mdBox(interim, tableEnhance: chatTableEnhance), from: .markdown) }
                        }
                        toolChipsHTML(calls, results: results)
                    }
                })
                .addClass(.worklogSummary)
                if !mk.isEmpty {
                    row.webuiKey("ws-" + mk)
                } else {
                    row
                }
            }
        }
    }

    func toolCardHTML(_ c: ToolCall, result: String?) -> some WebUI.View {
        let args = c.function.arguments
        let card = Details(summary: {
            WebUIIcon(.tool, size: .small)
            TcName { Text(c.function.name) }
            TcArg { TrustedMarkup(toolArgSummary(args), from: .other("tool-args")) }
            TwSpacer {}
            ArcButton(id: nil, component: nil, class: .tcCopy, tabIndex: -1) {
                WebUIIcon(.copy, size: .small)
            }
            .data("copy", args)
            .title("Copy arguments")
            TwCaret { WebUIIcon(.chevronRight, size: .small) }
        }, content: {
            TcDetail {
                TcLabel { Text("Arguments") }
                Preformatted(args).addClass(.tcBlock)
                if let result, !result.isEmpty {
                    TcLabel { Text("Result") }
                    Preformatted(result).addClass(.tcBlock)
                }
            }
        })
        .addClass(.toolCard)
        return Group {
            if c.id.isEmpty {
                card
            } else {
                card.data("webui-key", "tc-\(c.id)")
            }
        }
    }

    /// Extract `[attachment: path]` marker lines (and a directly following
    /// `[Image description: …]` companion) from a stored user message's
    /// content. Returns the attachment paths for pill rendering and the
    /// text the reader should see with those markers stripped — historical
    /// messages may have no `displayText`, so the renderer cannot rely on
    /// it to hide the plumbing.
    func userAttachmentPills(_ content: String) -> (paths: [String], visible: String) {
        var paths: [String] = []
        var visible: [String] = []
        var suppressDescription = false
        for line in content.components(separatedBy: "\n") {
            if line.hasPrefix("[attachment: ") && line.hasSuffix("]") {
                let path = String(line.dropFirst("[attachment: ".count).dropLast())
                if !path.isEmpty { paths.append(path) }
                suppressDescription = true
                continue
            }
            if suppressDescription, line.hasPrefix("[Image description: "),
               !paths.isEmpty {
                // only the line directly after an image marker belongs to it
                suppressDescription = false
                continue
            }
            suppressDescription = false
            visible.append(line)
        }
        return (paths, visible.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The attachment pill row shown on a sent user message (reference
    /// webui parity): paperclip + file name per attachment, right-aligned
    /// above the bubble text.
    func userAttachmentPillsHTML(_ paths: [String]) -> some WebUI.View {
        MsgAttachments {
            for p in paths {
                Span(class: .chip) {
                    Span(class: .chipLabel) {
                        WebUIIcon(.paperclip, size: .small)
                        Text(" \(trunc((p as NSString).lastPathComponent, 50))")
                    }
                }
                .attribute("title", p)
            }
        }
    }

    func messageHTML(_ m: Message, rawIdx: Int = -1, sessionID: String? = nil) -> some WebUI.View {
        return Group {
            switch m.role {
            case .user:
                // Slash-command rewrites (skill invocation scaffolding) keep the
                // typed line as the display text; the model sees `content`.
                let content = m.displayText ?? m.content ?? ""
                // Attachment markers ride the stored content: render them as
                // pills above the text, and never leak the raw marker lines.
                let pills = userAttachmentPills(m.content ?? "")
                let visible = pills.paths.isEmpty
                    ? content
                    : (m.displayText ?? pills.visible)
                let actions = userMessageActions(for: m, rawIdx: rawIdx, sessionID: sessionID)
                let bubble = Div(class: ClassName(.msg, .user)) {
                    if !pills.paths.isEmpty {
                        userAttachmentPillsHTML(pills.paths)
                    }
                    Div(class: ClassName(.msgBody, .userBubble)) { TrustedMarkup(mdBox(visible, tableEnhance: chatTableEnhance), from: .markdown) }
                    messageActionsHTML(actions)
                }
                if rawIdx >= 0 {
                    bubble.id("msg-user-\(rawIdx)")
                } else {
                    bubble
                }
            case .assistant:
                // Terminal-state status card (e.g. tool iteration limit reached,
                // turn stopped, model connection lost) under the reply that ended
                // the turn.
                let block = Div(class: ClassName(.msg, .assistant)) {
                    Div {
                        assistantRoleHeaderHTML(m)
                        assistantBodyHTML(m)
                        if let reason = m.terminalReason {
                            terminalCardHTML(for: reason)
                        }
                        msgFootHTML(m, rawIdx: rawIdx, sessionID: sessionID)
                    }
                    .attribute("style", "max-width:100%;width:100%")
                }
                if rawIdx >= 0 {
                    block.id("msg-\(rawIdx)")
                } else {
                    block
                }
            case .tool:
                // Tool results render as the same expandable card family as calls:
                // icon + name + a one-line preview, expanding to the full output.
                let content = m.content ?? ""
                let preview = trunc(content.replacingOccurrences(of: "\n", with: " "), 96)
                let resultKey = m.toolCallID.map { "tr-\($0)" }
                    ?? m.createdAt.map { "tr-\(Int($0.timeIntervalSince1970 * 1000))" } ?? ""
                let card = Details(summary: {
                    WebUIIcon(.tool, size: .small)
                    TcName { Text(m.name ?? "tool") }
                    TcArg { Text(preview) }
                    TwSpacer {}
                    TwCaret { WebUIIcon(.chevronRight, size: .small) }
                }, content: {
                    TcDetail {
                        TcLabel { Text("Result") }
                        Preformatted(content).addClass(.tcBlock)
                    }
                })
                .addClass(.toolCard)
                let keyed = Group {
                    if resultKey.isEmpty {
                        card
                    } else {
                        card.webuiKey(resultKey)
                    }
                }
                let block = Div(class: ClassName(.msg, .assistant)) {
                    Div { keyed }.attribute("style", "width:100%")
                }
                if rawIdx >= 0 {
                    block.id("msg-\(rawIdx)")
                } else {
                    block
                }
            case .system:
                // system prompts are the model's, never the reader's
                Group {}
            }
        }
    }

    /// Arc-parity terminal-state card: rendered under the reply that ended a
    /// turn abnormally. Covers the tool-iteration limit (the classic case)
    /// and interrupted turns — user stop or model connection loss — so the
    /// UI always explains WHY the turn ended the way it did.
    func terminalCardHTML(for reason: String) -> some WebUI.View {
        Group {
            switch reason {
            case "user_stopped":
                interruptionCardHTML(
                    icon: .square, title: "Turn stopped",
                    sub: "Stopped by the user before the reply finished.",
                    state: "Stopped by user", next: "Start a new turn to continue.")
            case "disconnected":
                interruptionCardHTML(
                    icon: .alertTriangle, title: "Model connection lost",
                    sub: "The connection to the model was lost, so the turn was interrupted.",
                    state: "Disconnected", next: "Start a new turn to continue.")
            default:
                limitCardHTML()
            }
        }
    }

    /// The tool-iteration-limit status card (shown under the final reply when
    /// the tool-iteration budget was exhausted). Same shell as every other
    /// terminal card — it only pre-dates the shared builder.
    func limitCardHTML() -> some WebUI.View {
        interruptionCardHTML(
            icon: .zap, title: "Tool iteration limit reached",
            sub: "Stopped because the tool iteration limit was reached.",
            state: "Limit reached", next: "Start a new turn to continue.")
    }

    /// Shared shell for interruption status cards (same look as the limit
    /// card, distinct icon/colors per terminal reason).
    func interruptionCardHTML(icon: IconName, title: String, sub: String, state: String, next: String) -> some WebUI.View {
        Div(class: .limitCard) {
            Div(class: .limitHead) {
                Span(class: .limitIco) { WebUIIcon(icon, size: .small) }
                Span(class: .limitTitle) { Text(title) }
            }
            Div(class: .limitSub) { Text(sub) }
            Div(class: .limitRows) {
                LimitRow {
                    LimitK { Text("State") }
                    LimitV { Text(state) }
                }
                LimitRow {
                    LimitK { Text("Next step") }
                    LimitV { Text(next) }
                }
            }
        }
    }

    /// Tool calls as compact cards (icon + name + argument summary, expanding
    /// to the full JSON and — when paired — the result). `results` pairs a
    /// call with the tool message carrying its output.
    func toolChipsHTML(_ calls: [ToolCall]?, results: [String: String] = [:]) -> some WebUI.View {
        Group {
            if let calls, !calls.isEmpty {
                ToolPills {
                    for c in calls { ErasedViews([toolCardHTML(c, result: results[c.id])]) }
                }
            }
        }
    }

    func liveMessageHTML(_ live: LiveTurn) -> some WebUI.View {
        let mode = settings.activityDisplay
        // The thinking row's `#live-turn-thinking` span must exist in the served
        // markup from the turn's first render: the streaming push writes its
        // reasoning into that span with `FragmentUpdate.text` ops, and a span
        // that only materializes alongside the first reasoning chunk lets a
        // coalesced early op hit "[WebUIEngine] Element not found:
        // #live-turn-thinking". The row is hidden at rest (no reasoning yet,
        // or the activity-display mode suppresses it) and the structural
        // re-render unhides it the moment reasoning begins — the span is
        // always present, invisible or not.
        let thinkingRow = thinkingRowHTML(live.thinking, key: "live-think", innerID: "live-turn-thinking",
            hidden: mode == "hide_all_activity" || live.thinking.isEmpty)
        // arc parity: live tokens-per-second chip in the streaming header.
        let liveTps = live.tps ?? 0
        return Div(class: ClassName(.msg, .assistant, .streaming)) {
            Div {
                MsgMeta {
                    MmLeft {
                        Span(class: ClassName(.roleIcon, .assistant)) { WebUIIcon(.star, size: .small) }
                        Text(" ARC Agent")
                        if settings.showTps && liveTps > 0 {
                            MsgTpsInline { Text(fmtTps(liveTps)) }
                                .title("Tokens per second")
                        }
                    }
                    MmSpacer {}
                    MmRight {
                        MsgElapsed { Text(fmtElapsed(live.startedAt)) }
                            .data("elapsed", "")
                            .data("started", "\(Int(live.startedAt.timeIntervalSince1970 * 1000))")
                    }
                }
                // the status line sits first: everything that grows below it
                // (reasoning, streamed text, tool pills) then reflows behind it,
                // so nothing above the growth ever moves (CLS: the status line
                // was being pushed down per token).
                switch live.status {
                case "tool":
                    if mode != "hide_all_activity" {
                        LiveStatus {
                            Span {
                                WebUIIcon(.tool, size: .small)
                                Text(" Running")
                                if let name = live.toolName {
                                    Text(" " + name)
                                }
                                Text("…")
                            }
                            if let started = live.toolStartedAt {
                                MsgElapsed { Text(fmtElapsed(started)) }
                                    .data("elapsed", "")
                                    .data("started", "\(Int(started.timeIntervalSince1970 * 1000))")
                            }
                        }
                    }
                case "error":
                    LiveStatus {
                        Span {
                            WebUIIcon(.alertTriangle, size: .small)
                            Text(" " + (live.error ?? "Turn failed"))
                        }
                    }
                    .attribute("style", "color:var(--danger)")
                case "approval":
                    LiveStatus {
                        Span {
                            WebUIIcon(.alertTriangle, size: .small)
                            Text(" Waiting for your approval…")
                        }
                    }
                case "compressing":
                    if mode != "hide_all_activity" {
                        LiveStatus {
                            Span {
                                WebUIIcon(.refreshCw, size: .small)
                                Text(" Compressing context…")
                            }
                        }
                    }
                case "done":
                    // nothing: the committed message replaces this node
                    Group {}
                default:
                    if mode != "hide_all_activity" {
                        LiveStatus {
                            Span {
                                WebUIIcon(.edit, size: .small)
                                Text(" Responding…")
                            }
                        }
                    }
                }
                // Live tool-activity log: every call this turn made, in order —
                // running rows show name + clock, finished rows keep a muted
                // one-line result preview (full text in the title). This is the
                // streamed counterpart of the final render's worklog: without
                // it a tool sequence was invisible until the turn ended.
                if mode != "hide_all_activity" && !live.toolActivity.isEmpty {
                    liveToolActivityHTML(live.toolActivity)
                }
                thinkingRow
                MsgBody {
                    Span { Text(live.assistantText) }
                        .id("live-turn-text")
                    if live.status == "running" {
                        Span(class: .streamCursor) {}
                    }
                }
                .id("live-turn-body")
                .attribute("style", "white-space:pre-wrap")
                if mode == "transparent_stream" && !live.toolChips.isEmpty {
                    ToolPills { TrustedMarkup(live.toolChips.joined(), from: .other("tool-chips")) }
                }
            }
            .attribute("style", "width:100%")
        }
        .id("live-turn")
        .data("streaming", "true")
        .data("session", live.sessionID)
    }

    /// The live tool-activity rows: one per `LiveToolActivity`, in call order.
    private func liveToolActivityHTML(_ activity: [LiveToolActivity]) -> some WebUI.View {
        var rows: [any WebUI.View] = []
        for act in activity {
            rows.append(Div(class: ClassName(.liveToolRow)) {
                WebUIIcon(.tool, size: .small)
                Span(class: .ltName) {
                    Text(act.name + (act.result == nil ? " …" : ""))
                }
                if let result = act.result {
                    let firstLine = result
                        .split(separator: "\n", omittingEmptySubsequences: true)
                        .first.map(String.init) ?? result
                    let preview = firstLine.count > 160
                        ? String(firstLine.prefix(160)) + "…"
                        : firstLine
                    Span(class: .ltResult) { Text(preview) }
                        .title(result)
                } else {
                    MsgElapsed { Text(fmtElapsed(act.startedAt)) }
                        .data("elapsed", "")
                        .data("started", "\(Int(act.startedAt.timeIntervalSince1970 * 1000))")
                }
            })
        }
        return Div { rows }
    }

    // MARK: Composer flyout (arc parity: approval + clarification cards)

    func composerFlyoutHTML() -> some WebUI.View {
        let sid = activeSessionID ?? ""
        return Group {
            if let pa = pendingApproval, pa.sessionID == sid {
                approvalCardHTML(command: pa.command, description: pa.description)
            } else if let pc = pendingClarify, pc.sessionID == sid {
                clarifyCardHTML(pc)
            } else if isYolo(sid) {
                yoloPillHTML()
            }
        }
    }

    /// arc-style approval card: attached to the composer, orange header,
    /// command code block, Allow once / session / always / deny + skip-all.
    func approvalCardHTML(command: String, description: String) -> some WebUI.View {
        Div(class: "approval-card visible") {
            Div(class: .approvalInner) {
                Div(class: .approvalHead) {
                    Span(class: .approvalIco) { WebUIIcon(.alertTriangle, size: .small) }
                    Span(class: "approval-title") { Text("Approval required") }
                    ArcButton(id: "approval-collapse", component: nil, class: .approvalCollapse) {
                        WebUIIcon(.chevronDown, size: .small)
                    }
                    .title("Collapse")
                    ArcButton(id: "approval-dismiss", component: "approval-dismiss", class: .approvalDismiss) {
                        WebUIIcon(.x, size: .small)
                    }
                    .data("event", "click")
                    .title("Dismiss")
                }
                if !description.isEmpty {
                    Div(class: .approvalDesc) { Text(description) }
                }
                Div(class: .approvalCmd) {
                    InlineCode(command)
                }
                Div(class: .approvalBtns) {
                    ArcButton(id: "approval-once", component: "approval-once", class: ClassName(.approvalBtn, .once)) {
                        WebUIIcon(.check, size: .small)
                        ApprovalBtnLabel { Text("Allow once") }
                    }
                    .data("event", "click")
                    ArcButton(id: "approval-session", component: "approval-session", class: ClassName(.approvalBtn, .session)) {
                        WebUIIcon(.lock, size: .small)
                        ApprovalBtnLabel { Text("Allow session") }
                    }
                    .data("event", "click")
                    ArcButton(id: "approval-always", component: "approval-always", class: ClassName(.approvalBtn, .always)) {
                        WebUIIcon(.star, size: .small)
                        ApprovalBtnLabel { Text("Always allow") }
                    }
                    .data("event", "click")
                    ArcButton(id: "approval-deny", component: "approval-deny", class: ClassName(.approvalBtn, .deny)) {
                        WebUIIcon(.x, size: .small)
                        ApprovalBtnLabel { Text("Deny") }
                    }
                    .data("event", "click")
                }
                Div(class: .approvalYoloRow) {
                    ArcButton(id: "approval-yolo", component: "approval-yolo", class: ClassName(.approvalBtn, .yolo)) {
                        WebUIIcon(.zap, size: .small)
                        ApprovalBtnLabel { Text("Skip all this session") }
                    }
                    .data("event", "click")
                }
            }
        }
    }

    /// arc-style clarification card: question, numbered choices (up to 4),
    /// free-form response row and a 120 s countdown, attached to the composer.
    func clarifyCardHTML(_ pc: PendingClarify) -> some WebUI.View {
        let expiryMs = Int(pc.expiresAt.timeIntervalSince1970 * 1000)
        let remaining = max(1, Int(pc.expiresAt.timeIntervalSinceNow.rounded(.up)))
        return Div(class: "clarify-card visible") {
            Div(class: .clarifyInner) {
                Div(class: .clarifyHead) {
                    Span(class: .clarifyIco) { WebUIIcon(.badgeQuestionMark, size: .small) }
                    Span(class: "clarify-title") { Text("Clarification needed") }
                    Span(class: .clarifyCountdown) { Text("\(remaining)s") }
                        .id("clarify-countdown")
                        .data("expires", "\(expiryMs)")
                    ArcButton(id: "clarify-collapse", component: nil, class: .clarifyCollapse) {
                        WebUIIcon(.chevronDown, size: .small)
                    }
                    .title("Collapse")
                }
                Div(class: .clarifyQuestion) { Text(pc.question) }
                if !pc.choices.isEmpty {
                    Div(class: .clarifyChoices) {
                        for (i, c) in pc.choices.enumerated() {
                            ArcButton(id: "clarify-choice-\(i)", component: nil, class: .clarifyChoice) {
                                Span(class: .clarifyChoiceBadge) { Text("\(i + 1)") }
                                Span(class: .clarifyChoiceText) { Text(c) }
                            }
                        }
                    }
                    .wire("clarify-choice")
                }
                Div(class: .clarifyResponse) {
                    ArcButton(id: "clarify-other", component: nil, class: "clarify-pill pill-other") {
                        Text("Other")
                    }
                    .title("Type your own answer")
                    Form(action: "", method: nil, id: "clarify-form", class: .clarifyFree) {
                        Input(field: "clarify-input",
                              placeholder: "Type your response...", type: .text)
                            .data("component-id", "clarify-input")
                            .attribute("autocomplete", "off")
                        ArcButton(id: "clarify-submit", component: nil, class: .clarifySubmit, type: .submit) {
                            Text("Send")
                        }
                    }
                    .wire("clarify-form", on: .submit)
                }
                Div(class: .clarifyHint) { Text("Pick a choice, or type your own answer below.") }
            }
        }
    }

    /// Session-level "approvals skipped" pill (reference yolo indicator) with a
    /// restore control.
    func yoloPillHTML() -> some WebUI.View {
        Div(class: .yoloPill) {
            Span(class: .yoloIco) { WebUIIcon(.zap, size: .small) }
            Span(class: "yolo-text") { Text("Approvals skipped for this session") }
            ArcButton(id: "yolo-off", component: "yolo-off", class: .yoloOff) {
                Text("Restore")
            }
            .data("event", "click")
        }
    }
        // MARK: Composer

    // MARK: - Message hover footer (arc parity)

    /// "8:31 AM" for today; "Sep 7, 6:20 PM" for earlier days.
    func fmtMessageTime(_ d: Date?) -> String {
        guard let d else { return "" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = Calendar.current.isDate(d, inSameDayAs: Date()) ? "h:mm a" : "MMM d, h:mm a"
        return f.string(from: d)
    }

    /// The hover footer under an assistant reply: copy, regenerate, fork here.
    /// `rawIdx` is the reply's index in the session transcript; without a
    /// session/index (a render fixture, a task thread) only copy is offered.
    func msgFootHTML(_ m: Message, rawIdx: Int = -1, sessionID: String? = nil) -> some WebUI.View {
        messageActionsHTML(assistantMessageActions(for: m, rawIdx: rawIdx, sessionID: sessionID))
    }

    // MARK: - Context window indicator (arc parity)

    struct CtxSnapshot {
        var usedTokens: Int
        var contextLength: Int
        var threshold: Int
        var cacheRead: Int?
        var cacheWrite: Int?
        var cacheHitPercent: Int?
    }

    /// Token estimate mirroring the compression estimator (chars/4 + 60/msg).
    func estimateTokenCount(_ msgs: [Message]) -> Int {
        var n = 0
        for m in msgs {
            n += (m.content?.count ?? 0) / 4
            n += (m.reasoning?.count ?? 0) / 4
            n += 60
        }
        return n
    }

    /// Snapshot for the context-window ring/tooltip: the prompt tokens the
    /// model last saw (or an estimate), the model's context length, the
    /// auto-compress threshold, and per-session lifetime cache stats.
    func ctxSnapshot(for s: Session) -> CtxSnapshot {
        let presetForChat = settings.modelConfig(named: configName(for: s.id))
        let limit = presetForChat?.contextLength
            ?? 1_048_576
        // A running turn's latest API-call usage wins: it is fresher than any
        // stored message (tool-loop iterations persist without usage) and is
        // what makes the meter advance per iteration. Falls back to the last
        // stored usage-bearing message, then the estimate.
        let last = liveTurnUsage[s.id]
            ?? s.messages.reversed().compactMap { $0.usage }.first
        if last == nil {
            // No provider usage recorded yet: warm the scaffold estimate off
            // the render path (system prompt + tool schemas), converging the
            // fallback estimate within a render or two.
            if let preset = settings.modelConfig(named: configName(for: s.id)) {
                warmScaffoldTokens(
                    preset: preset,
                    sessionID: s.id)
            }
        }
        let used = (last?.promptTokens ?? estimateTokenCount(s.messages))
            + (last == nil ? cachedScaffoldTokens(for: s.id) : 0)
        let budget = compressionBudget(for: s.id)
        var read = 0
        var total = 0
        var haveCache = false
        for m in s.messages {
            guard let u = m.usage, let c = u.cachedPromptTokens else { continue }
            read += c
            total += u.promptTokens
            haveCache = true
        }
        return CtxSnapshot(
            usedTokens: used,
            contextLength: limit,
            threshold: budget,
            cacheRead: haveCache ? read : nil,
            cacheWrite: haveCache ? max(0, total - read) : nil,
            cacheHitPercent: haveCache && total > 0 ? Int((Double(read) / Double(total) * 100).rounded()) : nil
        )
    }

    /// arc-style token formatter: 254.7k / 1.0M.
    func fmtTokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
        return String(n)
    }

    func ctxIndicatorHTML(_ s: Session) -> some WebUI.View {
        let snap = ctxSnapshot(for: s)
        let pct = snap.contextLength > 0 ? min(100, Int((Double(snap.usedTokens) / Double(snap.contextLength) * 100).rounded())) : 0
        let level = pct > 75 ? " ctx-high" : (pct > 50 ? " ctx-mid" : "")
        let thrPct = snap.contextLength > 0 ? Int((Double(snap.threshold) / Double(snap.contextLength) * 100).rounded()) : 0
        return Group {
            if !s.messages.isEmpty {
                Div(class: .ctxIndicatorWrap) {
                    // The chip IS the disclosure: a `<details>` whose summary is
                    // the ring. A click on the summary therefore both opens the
                    // pane (the `ctxpane` boundary rides the details) and pins
                    // the breakdown open, which is the activation path touch
                    // needs. The button inside could not do this: a click on an
                    // interactive descendant does NOT run a summary's activation
                    // behaviour, so the chip stayed shut.
                    //
                    // The tooltip is the details' SIBLING rather than its body:
                    // a closed `<details>` renders no content, and the breakdown
                    // must still appear on hover.
                    ArcDisclosure(summaryID: "ctx-chip-summary",
                                  summaryTitle: "Context window usage — click for the breakdown",
                                  summaryLabel: "Context window usage — click for the breakdown") {
                        Span(class: ClassName("ctx-indicator\(level)")) {
                            Span(class: .ctxRing) {
                                // the ring geometry lives in ArcRing: one typed view
                                // instead of an inline <svg> string.
                                ArcRing(percentage: pct)
                                Span(class: .ctxRingCenter) {
                                    Text(pct >= 100 ? "99+" : "\(pct)%")
                                }
                            }
                        }
                    } content: {
                        EmptyView()
                    }
                    .id("ctx-chip")
                    .behavior(Disclosure())
                    // the summary registers the pane boundary in this render pass;
                    // the click opens or closes through the one shared body.
                    .control(id: "ctxpane", perform: contextPaneBoundary)
                    Div(class: .ctxTooltip) {
                        Div(class: .ctxTooltipTitle) { Text("Context window") }
                        CtxTooltipLine { Text("\(pct)% used · \(100 - pct)% left") }
                        CtxTooltipLine {
                            Text("\(fmtTokens(snap.usedTokens)) of \(fmtTokens(snap.contextLength)) tokens used")
                        }
                        CtxTooltipLine {
                            Text("Auto-compress at \(fmtTokens(snap.threshold)) (\(thrPct)%)")
                        }
                        if let hit = snap.cacheHitPercent, let read = snap.cacheRead, let write = snap.cacheWrite {
                            CtxTooltipLine {
                                Text("Cache: \(hit)% hit (\(fmtTokens(read)) read / \(fmtTokens(write)) write)")
                            }
                        }
                    }
                    .attribute("role", "tooltip")
                }
            }
        }
    }

    // MARK: Slash autocomplete + selection context (arc parity)

    /// Slash commands available from the composer (arc agent webui COMMANDS
    /// subset that arc implements). Shared by the autocomplete payload and
    /// `submitChat` dispatch.
    static let slashBuiltins: [(name: String, desc: String, arg: String?)] = [
        ("help", "Show available slash commands", nil),
        ("new", "Start a new chat", nil),
        ("usage", "Toggle token usage display", nil),
        ("theme", "Set or list the color scheme", "[name]"),
        ("skills", "List installed skills", "[query]"),
        ("use", "Force a skill for the next turn", "<skill-name>"),
        ("stop", "Stop the current turn", nil),
        ("title", "Rename this chat", "[title]"),
        ("workspace", "Switch workspace", "<name>"),
        ("model", "Switch model configuration", "<name>"),
    ]

    /// The slash palette (A16d): server-rendered `[role=option]` rows for the
    /// composer's `FilterList(source:token:)` region (no-webui 3.1.0+).
    ///
    /// The whole client-side menu — payload parse, token regex, filter, row
    /// construction, highlight, insertion, keyboard — is the framework's now:
    /// the region states `data-filter-list="/|#composer-input"` (prefix, then
    /// source), `data-filter-insert` names the field the value is written back
    /// to, and `data-filter-template="/{value} "` puts the slash and the
    /// trailing space around the row's text. A row's `textContent` is therefore
    /// the BARE command name — the engine inserts exactly that — while the
    /// description rides `data-desc` and the sheet paints it with
    /// `.combo__option::after`.
    ///
    /// 3.1.1 moves the highlight to the FIELD: the lit row carries
    /// `data-highlight`, ArrowUp/Down move it, and Enter inside the textarea
    /// inserts that row and prevents the submit. The engine would also name the
    /// lit row from the field (`aria-activedescendant`), but it can only do that
    /// for a row with an `id`, and these rows carry none: `.id()` on either row
    /// builder overflows this function's render-stack cliff (measured: the panel
    /// collapses from 10 rows with `data-desc` to 1 bare row, 13,006 → 11,989
    /// bytes of composer markup), which is the same arity cliff `modalHTML()`
    /// documents. Splitting the panel into smaller view functions is what makes
    /// the id — and with it the `aria-activedescendant` half — expressible.
    func slashPanel() -> some WebUI.View {
        Div(class: .combo) {
            ComposerText(field: FieldID("composer-input"),
                         component: "composer-input",
                         placeholder: composerPlaceholder(),
                         value: composerDraftValue(),
                         session: activeSessionID ?? "",
                         rows: 1)
            Div(class: .comboPanel) {
                for b in Self.slashBuiltins {
                    Div(class: .comboOption) { Text(b.name) }
                        .attribute("role", "option")
                        .attribute("tabindex", "-1")
                        .attribute(RowDescription(b.arg.map { "\($0) · \(b.desc)" } ?? b.desc))
                }
                for skill in skills {
                    Div(class: .comboOption) { Text(skill.name) }
                        .attribute("role", "option")
                        .attribute("tabindex", "-1")
                        .attribute(RowDescription(skill.description.isEmpty ? "Skill" : skill.description))
                }
            }
            .id("cmd-dropdown")
            .attribute("role", "menu")
            .aria(.label("Slash commands"))
        }
        .attribute(FilterList(source: "#composer-input", token: "/").attribute())
        .attribute(FilterInsert(target: "composer-input").attribute())
        .attribute(FilterTemplate(text: "/{value} ").attribute())
    }

    /// `data-desc` for a slash row: the description is CONTENT the sheet paints
    /// with `.combo__option::after`, so it can never join the row's
    /// `textContent` (which `FilterInsert` writes verbatim). A typed value, not
    /// `.attribute("data-desc", …)`: the attribute census requires the
    /// vocabulary's escaping and spelling to own it.
    struct RowDescription: AttributeRepresentable {
        static let name = "data-desc"
        let value: String
        init(_ value: String) { self.value = value }
    }

    /// the composer's placeholder and server seed, named once so the slash
    /// region and the form cannot disagree about them.
    private func composerPlaceholder() -> String {
        activeTurns[activeSessionID ?? ""] != nil
            ? "Send another message — queued after this reply."
            : "Message ARC…"
    }

    private func composerDraftValue() -> String {
        settings.composerDrafts[activeSessionID ?? ""] ?? ""
    }

    /// "Context N" chips above the composer (reference `_renderSelectionChips`).
    func selectionChipsHTML() -> some WebUI.View {
        Group {
            if !pendingContexts.isEmpty {
                Div(class: .selectionChipsWrap) {
                    for block in pendingContexts {
                        let preview = AppState.contextPreview(block.text)
                        ErasedViews([Article {
                            Div(class: .selectionContextAccent) {}
                                .aria(.hidden(.yes))
                            Div(class: .selectionContextBody) {
                                Div(class: .selectionContextHeader) {
                                    Span(class: .selectionContextName) { Text(block.name) }
                                    ArcButton(id: block.id, component: nil, class: .selectionContextRemove) {
                                        Text("✕")
                                    }
                                    .title("Remove context block")
                                }
                                Blockquote(preview)
                                    .addClass(.selectionContextQuote)
                            }
                        }
                        .addClass(.selectionContextCard)
                        .data("selection-id", block.id)])
                    }
                }
                .id("composer-selection-chips")
                .wire("selection-context-del")
            }
        }
    }

    func composerHTML() -> some WebUI.View {
        let running = activeTurns[activeSessionID ?? ""] != nil
        let isBooked = activeSessionID.map { isBookmarked($0) } ?? false
        // the open latch is CONSUMED here (see `AppState.composerPopover`): this
        // render is the one that states a popover open, and every later render
        // states it closed — the engine's dismissal removes `data-open`
        // client-side, so a durable server copy would re-open it on the next
        // patch of this region.
        // the new-chat focus latch is consumed by this render too: `+` arms it,
        // this render states `data-focus-into`, and no later render can.
        let focusComposer = composerFocusArmed
        composerFocusArmed = false
        let openPopover = composerPopover
        composerPopover = nil
        let openSerial = composerPopoverSerial
        let selOpen = openPopover != nil && openPopover != .file
        // the toolbar is the composer's widest typed pack: two buttons, four
        // dropdowns, the spacer, the context meter and the send control. a
        // typed pack stores each child's whole type in the parent value, so
        // release construction cost is quadratic in the subtree depth; box
        // the children here and the parent stores pointers. the emitted bytes
        // are unchanged.
        var toolbar: [any WebUI.View] = [
            ArcButton(id: "cb-file", component: "cb-file",
                      class: ClassName("tool-btn" + (openPopover == .file ? " on" : ""))) {
                WebUIIcon(.paperclip, size: .medium)
            }
            .data("tip", "Attach a file")
            .aria(.label("Attach a file")),
            // the star is the same glyph whether or not the chat is
            // bookmarked — `.on` is what shows state (legacy parity).
            ArcButton(id: "cb-bookmark", component: "cb-bookmark",
                      class: ClassName("tool-btn" + (isBooked ? " on" : ""))) {
                WebUIIcon(.star, size: .small)
            }
            .data("tip", "Bookmark this chat")
            .aria(.label("Bookmark this chat")),
            composerSelectorsHTML(open: openPopover, serial: openSerial),
            Span(class: .spacer) {},
        ]
        if let s = activeSession() {
            // stable id: the pusher re-renders just this node on each
            // per-iteration usage report (see liveFragments()).
            toolbar.append(Div { ctxIndicatorHTML(s) }.id("ctx-meter"))
        }
        if running {
            // While a turn runs, the send control becomes a red stop button.
            toolbar.append(
                ArcButton(id: "cb-send", component: "stop-turn", class: ClassName(.sendBtn, .stop)) {
                    WebUIIcon(.square, size: .medium)
                }
                .title("Stop")
                .aria(.label("Stop"))
            )
        } else {
            toolbar.append(
                ArcButton(id: "cb-send", component: "cb-send", class: .sendBtn, type: .submit) {
                    WebUIIcon(.arrowUp, size: .medium)
                }
                .title("Send")
                .aria(.label("Send"))
            )
        }
        return Div(class: .composerWrap) {
            Div { composerFlyoutHTML() }
                .id("composer-flyout")
            queuedSendsHTML()
            selectionChipsHTML()
            Form(action: "", method: nil, id: "composer-form",
                 class: ClassName("composer-bar" + (selOpen ? " sel-open" : ""))) {
                Div(class: .attachChips) {
                    for path in attachments {
                        Span(class: .chip) {
                            Span(class: .chipLabel) {
                                // Visually just the file name — the full
                                // path lives in the tooltip, where it can
                                // be long without crowding the composer.
                                Text("@\(trunc((path as NSString).lastPathComponent, 50))")
                            }
                            // keyed by the PATH, not its index: the engine's
                            // input-state memo restores focus by id, and an
                            // index-shifted `att-del-<i>` lands on a different
                            // chip the moment an earlier one is removed (T26,
                            // A16c). `addAttachment` refuses duplicates, so the
                            // path is unique inside this list.
                            //
                            // `data-focus-return` (empty = this element) is the
                            // DECLARED focus contract, not the memo's implicit
                            // one: a button carries no input state, so a patch
                            // that replaces the composer region (every selector
                            // toggle does) would otherwise drop focus to <body>.
                            // The declaration names this control, and the id
                            // above is what makes the name survive the patch.
                            // When the ✕ is pressed the chip is gone and the
                            // declaration has no target left; the composer's
                            // `data-focus-on-appear` (the bind pass, which runs
                            // before the restore) takes the caret there instead.
                            ArcButton(id: "att-del-\(enc(path))", component: nil, class: .chipX,
                                      extraAttributes: FocusReturn().attribute().attributeText) {
                                WebUIIcon(.x, size: .small)
                            }
                        }
                        .attribute("title", path)
                    }
                }
                .id("attach-chips")
                .wire("att-chips")
                // the slash menu is ONE `FilterList(token: "/")` region around
                // the textarea and its `.combo__panel` (A16d): 3.1.0 owns the
                // open latch, the token query, the row filter and the insert.
                slashPanel()
                Div(class: .composerToolbar) {
                    ErasedViews(toolbar)
                }
            }
            .data("component-id", "composer-form")
            // 2.11.0's upload zone: the engine owns the transport — drag & drop
            // (folders recurse), image paste, the XHR, progress and the tray —
            // and composes `X-Upload-Path` from the destination plus the
            // templated name. `attachments` is the directory the deleted client
            // uploader used. The template applies to EVERY file through this
            // zone, not only pastes: the route renames onto the destination, so
            // two drops of `photo.png` would silently overwrite without it.
            .attribute(UploadDestination.attachments)
            .attribute(UploadNameTemplate(template: "{name}-{ts}-{seq}.{ext}"))
            .data("upload-to", "/api/upload")
            Div(class: ClassName("file-pop")) {
                Div(class: .fpRow) {
                    Input(id: "file-path-input", placeholder: "/absolute/path/to/file", type: .text)
                        .data("component-id", "file-path-input")
                        .value(formValues["file-path-input"] ?? "")
                    ArcButton(id: "file-attach", component: "file-attach", class: .primaryBtn) {
                        Text("Attach")
                    }
                }
                Div(class: .fpRecents) { Text("Recent") }
                for r in settings.recentFiles.prefix(6) {
                    ArcButton(id: "fr-\(enc(r))", component: nil, class: .fpRecent) {
                        Text("@\(trunc(r, 60))")
                    }
                }
            }
            .id("file-pop")
            .wire("file-recents")
            // the engine's layer (no-webui 2.15.0): `data-open` makes it the
            // topmost layer while it is open and `data-dismiss` arms Escape and
            // the outside click — the pair is one contract, one contribution.
            .dismissibleOpen(openPopover == .file ? openSerial : nil)
        }
        .id("composer-wrap")
        .focusInto(focusComposer ? "composer-input" : nil)
    }

    // MARK: Mid-stream queue chips (UX-04)

    /// The "Queued · N" row above the composer: mid-stream sends that will run
    /// as their own turns after the current reply, oldest first. Each chip
    /// carries a ✕ that removes it before it runs. Only rendered for the
    /// active chat, so a queue never leaks across sessions.
    func queuedSendsHTML() -> some WebUI.View {
        let sid = activeSessionID ?? ""
        let list = queuedSends[sid] ?? []
        // UX-29: the instruction lives ONCE — in the running composer
        // placeholder. A chip carries count + excerpt + remove control, and
        // the remove control's title/aria-label explains what removing does.
        let removeTip = "Remove queued message — it runs after the current reply finishes."
        return Group {
            if !list.isEmpty {
                Div(class: .queuedSends) {
                    Span(class: .queuedCount) { Text("Queued · \(list.count)") }
                    for q in list {
                        ArcButton(id: "qs-del-\(q.id)", component: nil, class: .queuedChip) {
                            Span(class: .queuedChipText) { Text(trunc(q.text, 90)) }
                            Span(class: .queuedChipX) { Text("✕") }
                                .aria(.label(removeTip))
                        }
                        .title(removeTip)
                    }
                }
                .id("queued-sends")
                .wire("queued-sends")
            }
        }
    }

    // MARK: Composer dropdown selectors (arc parity)

    /// Renders the four composer dropdown widgets (workspace, profile,
    /// model, thinking) as trigger buttons with server-rendered popovers,
    /// matching the arc agent webui look.
    func composerSelectorsHTML(open: ComposerPopover?, serial: Int) -> some WebUI.View {
        let ws = workspaceName(for: activeSessionID)
        let profile = (profileName(for: activeSessionID) ?? "")
        let config = configName(for: activeSessionID)
        let model = settings.modelConfig(named: config)?.model ?? config
        let think = thinkingLevel(for: activeSessionID)
        // the four dropdowns are the composer's deepest typed subtree. a
        // typed pack nests every child's whole type into the parent's value,
        // and release-specialized construction then costs stack quadratic in
        // the depth (measured: ~347 KB at 40 levels, over the 512 KB a
        // cooperative task gets at 50). `ErasedViews` boxes each dropdown at
        // this boundary, so the parent stores pointers instead of the whole
        // subtree; the emitted bytes are unchanged.
        return Group {
            ErasedViews([
                wsDropdown(ddTrigger(id: "cb-ws-toggle", icon: .folder,
                                     label: ws.isEmpty ? "Workspace" : ws, title: "Workspace"),
                           open: open == .workspace ? serial : nil) as any WebUI.View,
                ppDropdown(ddTrigger(id: "cb-profile-toggle", icon: .user,
                                     label: profile.isEmpty ? "Default" : profile, title: "Profile"),
                           open: open == .profile ? serial : nil) as any WebUI.View,
                mdDropdown(ddTrigger(id: "cb-model-toggle", icon: .box,
                                     label: model.isEmpty ? "Model" : model, title: "Model"),
                           open: open == .model ? serial : nil) as any WebUI.View,
                thDropdown(ddTrigger(id: "cb-think-toggle", icon: .circleGauge,
                                     label: think.isEmpty ? "Off" : think.capitalized, title: "Thinking"),
                           open: open == .thinking ? serial : nil) as any WebUI.View,
            ])
        }
    }

    private func ddTrigger(id: String, icon: IconName, iconSize: IconSize = .small,
                           label: String, title: String, wiring: String = "") -> some WebUI.View {
        // the full label rides the DOM — the chip's CSS ellipsis handles
        // overflow and `title` carries the whole name, so a clipped chip stays
        // hover-readable (the old server-side truncation lost the tail of the
        // name permanently, mid-word).
        let tip = label.isEmpty ? title : "\(title) — \(label)"
        return ArcButton(id: id, component: wiring.isEmpty ? id : nil, class: .ddTrigger,
                         extraAttributes: wiring) {
            WebUIIcon(icon, size: iconSize)
            DdTriggerLabel { Text(label) }
            WebUIIcon(.chevronDown, size: .small)
        }
        .title(tip)
        .aria(.label(tip))
    }

    /// one dropdown row. the row carries only its id: the wire dispatches on
    /// `targetId`, and the engine reports the nearest id *inside* the boundary —
    /// so the boundary lives on the popover (`dd-pop`), never on the row.
    private func ddRow<Content: WebUI.View>(id: String, extraClass: String = "",
                       @ElementBuilder body: () -> Content) -> some WebUI.View {
        let cls = extraClass.isEmpty ? "dd-row" : "dd-row \(extraClass)"
        return ArcButton(id: id, component: nil, class: ClassName(cls)) { body() }
    }

    /// The model configuration whose values match an auxiliary override
    /// (name for the row summary), or nil when the override is custom/empty.
    func auxOverrideConfigName(_ ov: AuxiliaryOverride?) -> String? {
        guard let ov, ov.isSet else { return nil }
        return settings.modelConfigs.first { c in
            !c.model.isEmpty
                && c.model == ov.model
                && (ov.provider.isEmpty || c.provider == ov.provider)
                && (ov.baseURL.isEmpty || c.baseURL == ov.baseURL)
        }?.name
    }

    /// Preferences → Main model: styled dropdown over the model configs. The
    /// trigger shows the active configuration; choosing a row switches it
    /// (same state the old per-row "Use" buttons set).
    func mainModelDropdown() -> some WebUI.View {
        let active = settings.modelConfigs.first(where: { $0.name == settings.activeConfig })
        let label = active.map { "\($0.name) · \($0.model)" } ?? "No configuration selected"
        var rows: [any WebUI.View] = []
        for c in settings.modelConfigs {
            let sel = c.name == settings.activeConfig
            rows.append(ddRow(id: "mainmc-pick-\(enc(c.name))") {
                DdModelMain {
                    DdRowTitle {
                        Text(c.name)
                        if sel {
                            Span(class: ClassName(.ddBadge, .sel)) { Text("SELECTED") }
                        }
                    }
                    DdRowSub {
                        Text(c.provider.isEmpty ? c.model : c.model + " @ " + c.provider)
                    }
                }
            })
        }
        return Dd {
            WebUIDropdown(isOpen: mainModelPickerOpen) {
                ddTrigger(id: "mainmc-toggle", icon: .zap, label: label, title: "Main model",
                          wiring: controlAttributes(id: "mainmc-toggle", event: .click, outcome: { _ in
                              await self.setMainModelPickerOpen(!(await self.mainModelPickerOpen))
                              return .refresh
                          }))
            } panel: {
                // only `isOpen` goes to the component: the trigger above is the
                // boundary and `id:`/`onSelect:` here are register-only, so
                // passing them would register a second handler for the same id.
                //
                // the panel is the component's and carries no routing
                // attributes of its own, so the popover wire rides one plain
                // wrapper inside it and the rows keep dispatching on `targetId`.
                Div {
                    DdList {
                        rows
                        if rows.isEmpty {
                            DdEmpty { Text("No model configurations yet — add one above.") }
                        }
                    }
                }
                // the popover boundary registers in this render pass; the rows
                // keep dispatching on `targetId`.
                .control(id: "mainmc", perform: { event in
                    guard let tid = event.string("targetId"), tid.hasPrefix("mainmc-pick-") else { return .fragments([]) }
                    if let name = dec(String(tid.dropFirst("mainmc-pick-".count))) {
                        await self.useModelConfig(name)
                        _ = await self.hint("Active configuration: \(name)")
                    }
                    await self.setMainModelPickerOpen(false)
                    return .refresh
                })
            }
        }
    }

    /// Workspace dropdown: search + list + (Choose path | Manage spaces).
    func wsDropdown(_ trigger: some WebUI.View, open: Int?) -> some WebUI.View {
        let q = wsSelectQuery.lowercased()
        var rows: [any WebUI.View] = []
        for ws in settings.workspaces {
            if !q.isEmpty && !ws.name.lowercased().contains(q) && !ws.path.lowercased().contains(q) { continue }
            rows.append(ddRow(id: "ws-pick-\(enc(ws.name))") {
                DdRowTitle { Text(ws.name) }
                DdRowSub { Text(trunc(ws.path, 58)) }
            })
        }
        return Dd {
            trigger
            Div(class: ClassName("dd-pop dd-pop-ws")) {
                DdSearch {
                    Input(id: "ws-search-input", placeholder: "Search workspaces…", type: .text)
                        .wire("ws-search-input", on: .input)
                        .data("no-restore", "")
                        .aria(.label("Search workspaces"))
                        .attribute("spellcheck", "false")
                        .attribute("autocomplete", "off")
                        .value(wsSelectQuery)
                    if !wsSelectQuery.isEmpty {
                        ArcButton(id: "ws-search-clear", component: "ws-search-clear", class: .ddClear) {
                            WebUIIcon(.x, size: .small)
                        }
                    }
                }
                DdList {
                    rows
                    if rows.isEmpty {
                        DdEmpty { Text("No workspaces match “\(wsSelectQuery)”") }
                    }
                }
                DdFoot {
                    ArcButton(id: "ws-choose-path", component: "ws-choose-path", class: .ddFootRow) {
                        DdFootIco { WebUIIcon(.folderPlus, size: .small) }
                        DdFootTxt {
                            DdRowTitle { Text("Choose workspace path") }
                            DdRowSub { Text("Add a validated path and switch this conversation") }
                        }
                    }
                    ArcButton(id: "ws-manage", component: "ws-manage", class: .ddFootRow) {
                        DdFootIco { WebUIIcon(.settings, size: .small) }
                        DdFootTxt {
                            DdRowTitle { Text("Manage workspaces") }
                            DdRowSub { Text("Open the Spaces panel") }
                        }
                    }
                }
            }
            .wire("ws-pick")
            // the engine's layer: `data-open` + `data-dismiss` (one render
            // latch — see `AppState.composerPopover`)
            .dismissibleOpen(open)
        }
    }

    func ppDropdown(_ trigger: some WebUI.View, open: Int?) -> some WebUI.View {
        let activeProfileName = profileName(for: activeSessionID) ?? ""
        let total = skills.count
        var rows: [any WebUI.View] = []
        for p in profiles {
            let on = !activeProfileName.isEmpty && p.name == activeProfileName
            let model = p.model ?? settings.modelConfig(named: settings.activeConfig)?.model ?? "inherit"
            // Skills are active by default; the runtime gates on the `tools`
            // policy (`tools.disabledSkills`) or a profile's own override —
            // see `disabledSkills(for:)`.
            let onCount = enabledSkillCount(for: p.name)
            let titleSuffix = p.title.isEmpty || p.title == p.name ? "" : " (\(p.title))"
            rows.append(ddRow(id: "pp-\(enc(p.name))", extraClass: "dd-profile-row") {
                Span(class: ClassName("dd-dot" + (on ? " on" : ""))) {}
                Span(class: .ddProfileMain) {
                    DdRowTitle {
                        Text(p.name + titleSuffix)
                        if on { Text(" "); WebUIIcon(.check, size: .small) }
                    }
                    DdRowSub { Text("\(model) · \(onCount) / \(total)") }
                    DdRowSub { Text("skills") }
                }
            })
        }
        return Dd {
            trigger
            Div(class: ClassName("dd-pop")) {
                Div(class: "dd-list dd-list-profile") {
                    rows
                }
                DdFoot {
                    ArcButton(id: "pp-manage", component: "pp-manage", class: .ddFootRow) {
                        DdFootIco { WebUIIcon(.settings, size: .small) }
                        DdFootTxt {
                            DdRowTitle { Text("Manage profiles") }
                        }
                    }
                }
            }
            .wire("profile-pick")
            .dismissibleOpen(open)
        }
    }

    func mdDropdown(_ trigger: some WebUI.View, open: Int?) -> some WebUI.View {
        let active = configName(for: activeSessionID)
        let q = modelSelectQuery.lowercased()
        var rows: [any WebUI.View] = []
        for c in settings.modelConfigs {
            if !q.isEmpty && !c.name.lowercased().contains(q) && !c.model.lowercased().contains(q) { continue }
            let sel = c.name == active
            // UX-35: the secondary line carries provider + endpoint only — the
            // model id is already the row's title, so repeating it here wraps
            // the row and reads as noise. Quant/context would also belong here.
            var meta: [String] = []
            if !c.provider.isEmpty { meta.append(c.provider) }
            if !c.baseURL.isEmpty { meta.append(shortURL(c.baseURL)) }
            let sub = meta.joined(separator: " · ")
            rows.append(ddRow(id: "mc-\(enc(c.name))", extraClass: "dd-model-row") {
                Span(class: ClassName("dd-dot" + (sel ? " on" : ""))) {}
                DdModelMain {
                    DdRowTitle {
                        Text(c.name)
                        if sel { Text(" "); WebUIIcon(.check, size: .small) }
                    }
                    DdRowSub { Text(sub) }
                }
            })
        }
        return Dd {
            trigger
            Div(class: ClassName("dd-pop dd-pop-model")) {
                DdNote { Text("Applies to this conversation from your next message.") }
                DdSearch {
                    Input(id: "model-search-input", placeholder: "Search models…", type: .text)
                        .wire("model-search-input", on: .input)
                        .data("no-restore", "")
                        .aria(.label("Search models"))
                        .attribute("spellcheck", "false")
                        .attribute("autocomplete", "off")
                        .value(modelSelectQuery)
                    if !modelSelectQuery.isEmpty {
                        ArcButton(id: "model-search-clear", component: "model-search-clear", class: .ddClear) {
                            WebUIIcon(.x, size: .small)
                        }
                    }
                }
                DdList {
                    rows
                    if rows.isEmpty {
                        DdEmpty { Text("No models match “\(modelSelectQuery)”") }
                    }
                }
            }
            .wire("model-pick")
            .dismissibleOpen(open)
        }
    }

    /// Thinking-level dropdown (arc-style pill trigger + level list).
    func thDropdown(_ trigger: some WebUI.View, open: Int?) -> some WebUI.View {
        let current = thinkingLevel(for: activeSessionID)
        var rows: [any WebUI.View] = []
        for lv in ["off", "low", "medium", "high", "max"] {
            let on = lv == current
            rows.append(ddRow(id: "tp-\(lv)") {
                DdRowTitle {
                    Text(lv.capitalized)
                    if on { Text(" "); WebUIIcon(.check, size: .small) }
                }
            })
        }
        return Dd {
            trigger
            Div(class: ClassName("dd-pop")) {
                DdList {
                    rows
                }
            }
            .wire("think-pick")
            .dismissibleOpen(open)
        }
    }

    // MARK: Skills main

    /// The markdown body of a skill file with its YAML frontmatter stripped
    /// (the metadata is for the editor, not the reader — arc parity).
    func skillBodyOnly(_ content: String) -> String {
        guard let fm = skillFrontmatterRange(content) else { return content }
        let lines = content.components(separatedBy: .newlines)
        return lines[fm.upperBound...].joined(separator: "\n")
    }

    /// The raw YAML frontmatter block between the `---` fences, if present.
    func skillFrontmatterRange(_ content: String) -> Range<Int>? {
        let lines = content.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return nil }
        for i in 1..<lines.count where lines[i].trimmingCharacters(in: .whitespaces) == "---" {
            return 1..<i
        }
        return nil
    }

    func skillsMain() -> some WebUI.View {
        Group {
            if createSkill {
                skillCreateForm()
            } else if let name = selectedSkill, let skill = skills.first(where: { $0.name == name }) {
                if skillEdit {
                    skillEditForm(skill)
                } else {
                    let raw = skillBodyOnly(skill.content).isEmpty ? skill.description : skillBodyOnly(skill.content)
                    mainScroll {
                        DetailCard {
                            MemHead {
                                Div {
                                    DetailTitle(skill.name, class: .memHeadTitle)
                                    DetailSub {
                                        Text(skill.category ?? "")
                                        if !skill.tags.isEmpty {
                                            Text(" • " + skill.tags.joined(separator: ", "))
                                        }
                                    }
                                }
                                ArcButton(id: "sk-edit", component: "skill-edit", class: .iconMini, type: .button) {
                                    WebUIIcon(.edit, size: .small)
                                }
                                .title("Edit skill")
                                ArcButton(id: "sk-delete", component: "skill-delete", class: ClassName(.iconMini, .danger), type: .button,
                                          extraAttributes: FocusReturn(id: "modal-overlay").attribute().attributeText) {
                                    WebUIIcon(.trash, size: .small)
                                }
                                .title("Delete skill")
                            }
                            Paragraph(skill.description).addClass(.skillDesc)
                            // markdown crosses here — the one parser seam in this pane
                            Div(class: ClassName(.detailBody, .detailBodyLead)) {
                                TrustedMarkup(mdBox(raw), from: .markdown)
                            }
                        }
                    }
                }
            } else {
                // UX-16: one empty state, one CTA. A real "Create skill" button
                // in the canvas (the sidebar + is the other path).
                MainView {
                    Blank {
                        Big { WebUIIcon(.star, size: .extraLarge) }
                        Div { Text(skills.isEmpty ? "No skills yet." : "Select a skill to see its description.") }
                        Div(class: .blankCta) {
                            ArcButton(id: "skill-new-main", component: "skill-new", class: .primaryBtn, type: .button) {
                                WebUIIcon(.plus, size: .medium)
                                Text(" Create skill")
                            }
                            .title("Create skill")
                        }
                    }
                }
                .attribute("style", "justify-content:center")
            }
        }
    }

    /// Inline edit form for the selected skill (mirrors the memory/doc editor).
    /// inline edit form for the selected skill (mirrors the memory/doc editor).
    func skillEditForm(_ skill: Skill) -> some WebUI.View {
        let nameV = formValues["sk-edit-name-input"] ?? skill.name
        let catV = formValues["sk-edit-cat-input"] ?? skill.category ?? ""
        let descV = formValues["sk-edit-desc-input"] ?? skill.description
        let contentV = formValues["sk-edit-content-input"] ?? skill.content
        return mainScroll {
            Form(method: nil, id: "sk-edit-form", class: ClassName(.detailCard, .skillForm)) {
                Heading("Edit skill", level: .h1, class: .detailTitle)
                DetailSub {
                    Text("Editing ")
                    Text(skill.name)
                    Text(" — saves back to ")
                    Text(skill.path.path)
                }
                skillMetadataHTML(skill)
                Input(name: "sk-orig", type: .hidden, value: skill.name)
                FormGrid {
                    WebUIField(label: "Name", controlID: "sk-edit-name-input") {
                        Input(field: "sk-edit-name-input", type: nil, value: nameV,
                              attributes: [("data-component-id", "sk-edit-name-input"), ("data-event", "input")])
                    }
                    WebUIField(label: "Category", controlID: "sk-edit-cat-input") {
                        Input(field: "sk-edit-cat-input", placeholder: "e.g. devops", type: nil, value: catV,
                              attributes: [("data-component-id", "sk-edit-cat-input"), ("data-event", "input")])
                    }
                    WebUIField(label: "Description", controlID: "sk-edit-desc-input") {
                        Input(field: "sk-edit-desc-input", type: nil, value: descV,
                              attributes: [("data-component-id", "sk-edit-desc-input"), ("data-event", "input")])
                    }
                    WebUIField(label: "Content (Markdown)", controlID: "sk-edit-content-input") {
                        TextArea(field: "sk-edit-content-input", value: contentV, rows: 0)
                            .wire("sk-edit-content-input", on: .input)
                    }
                }
                RowActionsMain {
                    ArcButton("Save changes", class: .primaryBtn, type: .submit)
                    ArcButton("Delete", id: "sk-edit-delete", component: "sk-edit-delete", class: ClassName(.ghostBtn, .danger), type: .button)
                    ArcButton("Cancel", id: "sk-edit-cancel", class: .ghostBtn, type: .button)
                }
            }
            .data("component-id", "sk-edit-form")
        }
    }

    /// reference metadata box: a rounded monospace panel with the raw YAML
    /// frontmatter. Shown only in the skill EDITOR (never in the reader).
    /// reference metadata box: a rounded monospace panel with the raw YAML
    /// frontmatter. shown only in the skill EDITOR (never in the reader).
    func skillMetadataHTML(_ skill: Skill) -> some WebUI.View {
        let lines = skill.content.components(separatedBy: .newlines)
        return Group {
            if let r = skillFrontmatterRange(skill.content) {
                Div(class: .skillMetaBox) {
                    Div(class: .skillMetaHead) { Text("Metadata") }
                    Preformatted(lines[r].joined(separator: "\n"))
                        .addClass(.skillMetaPre)
                }
            }
        }
    }

    func skillCreateForm() -> some WebUI.View {
        let nameErr = self.skillCreateErrors["skill-name-input"]
        let descErr = self.skillCreateErrors["skill-desc-input"]
        // round-3 UX-35: mark the invalid field, and ask the post-patch seam to
        // put the caret in the first one that failed.
        let nameFocus = nameErr != nil
        let descFocus = descErr != nil && nameErr == nil

        func errSpan(id: String, message: String?) -> some WebUI.View {
            Group {
                if let message {
                    InlineErr { Text(message) }.id(id)
                } else {
                    InlineErr { Text("") }
                        .id(id)
                        .flag(.hidden)
                }
            }
        }

        return mainScroll {
            Form(method: nil, id: "skill-create-form", class: ClassName(.detailCard, .skillForm)) {
                Heading("New skill", level: .h1, class: .detailTitle)
                DetailSub {
                    Text("A skill is a SKILL.md file with YAML frontmatter (name, description) found under the skills directory.")
                }
                FormGrid {
                    Div {
                        FormLabel(for: "skill-name-input") {
                            Text("Name")
                            ReqTag { Text("Required") }
                        }
                        invalidField(
                            Input(field: "skill-name-input", placeholder: "my-skill", type: nil,
                                  attributes: [("data-component-id", "skill-name-input"),
                                               ("data-event", "input"),
                                               ("class", "text-input")]),
                            message: nameErr, describedBy: "skill-name-err", focus: nameFocus)
                        errSpan(id: "skill-name-err", message: nameErr)
                    }
                    WebUIField(label: "Category", controlID: "skill-cat-input") {
                        Input(field: "skill-cat-input", placeholder: "e.g. devops", type: nil,
                              attributes: [("data-component-id", "skill-cat-input"), ("data-event", "input")])
                    }
                    Div {
                        FormLabel(for: "skill-desc-input") {
                            Text("Description")
                            ReqTag { Text("Required") }
                        }
                        invalidField(
                            Input(field: "skill-desc-input", placeholder: "Short description", type: nil,
                                  attributes: [("data-component-id", "skill-desc-input"),
                                               ("data-event", "input"),
                                               ("class", "text-input")]),
                            message: descErr, describedBy: "skill-desc-err", focus: descFocus)
                        errSpan(id: "skill-desc-err", message: descErr)
                    }
                    WebUIField(label: "Content (Markdown)", controlID: "skill-content-input") {
                        TextArea(field: "skill-content-input",
                                 placeholder: "How to use this skill…", rows: 0)
                            .wire("skill-content-input", on: .input)
                    }
                }
                RowActionsMain {
                    ArcButton("Create skill", class: .primaryBtn, type: .submit)
                    ArcButton("Cancel", id: "skill-cancel", component: "skill-cancel", class: .ghostBtn, type: .button)
                }
            }
            .data("component-id", "skill-create-form")
        }.addClass(.mainView)
    }

    // MARK: Profiles main

    /// The one-line toolset-override summary the profile detail shows.
    /// Both fields empty = the profile carries no policy at all.
    static func profilesToolsetsNote(enabled: Set<String>, disabled: Set<String>) -> String {
        if enabled.isEmpty && disabled.isEmpty { return "all (not overridden)" }
        var parts: [String] = []
        if !disabled.isEmpty {
            parts.append("disabled: \(disabled.sorted().joined(separator: ", "))")
        }
        if !enabled.isEmpty {
            parts.append("enabled-only: \(enabled.sorted().joined(separator: ", "))")
        }
        return parts.joined(separator: " · ")
    }

    func profilesMain() -> some WebUI.View {
        // UX-13: with exactly one profile there is nothing to "select" —
        // auto-select it so the canvas is never a dead end. Only when two
        // or more profiles exist does the empty "Select a profile" state
        // stay on screen.
        if selectedProfile == nil && profiles.count == 1 {
            selectedProfile = profiles[0].name
        }
        return Group {
            if createProfile || editingProfile != nil {
                profileFormView()
            } else if let name = selectedProfile, let p = profiles.first(where: { $0.name == name }) {
                let toolsetsNote = Self.profilesToolsetsNote(
                    enabled: p.enabledToolsets ?? [], disabled: p.disabledToolsets ?? [])
                let encName = enc(p.name)
                let isDefault = p.name == "default"
                mainScroll {
                    DetailCard {
                        MemHead {
                            Div {
                                DetailTitle(p.title.isEmpty ? p.name : p.title, class: .memHeadTitle)
                                DetailSub {
                                    Text(p.description.isEmpty ? "No description." : p.description)
                                }
                            }
                            RowActions {
                                ArcButton(id: "pr-edit-\(encName)", class: .iconMini, type: .button) {
                                    WebUIIcon(.edit, size: .medium)
                                }
                                .title("Edit profile")
                                ArcButton(id: "pr-sel-\(encName)", class: .iconMini, type: .button) {
                                    WebUIIcon(.check, size: .medium)
                                }
                                .title("Select profile for this chat")
                                if !isDefault {
                                    ArcButton(id: "pr-del-\(encName)", class: ClassName(.iconMini, .danger), type: .button,
                                              extraAttributes: FocusReturn(id: "modal-overlay").attribute().attributeText) {
                                        WebUIIcon(.trash, size: .medium)
                                    }
                                    .title("Delete profile")
                                }
                            }
                            .wire("profile-list")
                        }
                        profileCardHTML(p)
                        Heading("Tool sets", level: .h3, class: .detailH3)
                        DetailSub {
                            Text("Overrides configured on the profile: \(toolsetsNote)")
                        }
                        Heading("Pinned skills", level: .h3, class: .detailH3)
                        profileContextHTML(p)
                        Heading("Agent powers", level: .h3, class: .detailH3)
                        DetailSub {
                            Text("Lockdowns for this profile's skills and profile files (MEMORY / USER / SOUL).")
                        }
                        agentPowersSection()
                    }
                }
            } else {
                MainView {
                    Blank {
                        Big { WebUIIcon(.user, size: .extraLarge) }
                        Div { Text("Select a profile to see its details.") }
                    }
                }
                .attribute("style", "justify-content:center")
            }
        }
    }

    /// the create/edit profile form. one shape for both: `editingProfile`
    /// decides the title, the submit verb, and whether the name is locked.
    private func profileFormView() -> some WebUI.View {
        let editing = editingProfile.flatMap { n in profiles.first { $0.name == n } }
        let isEdit = editing != nil
        return mainScroll {
            Form(method: nil, id: "profile-create-form", class: ClassName(.detailCard, .profileForm)) {
                Heading(isEdit ? "Edit profile" : "New profile", level: .h1, class: .detailTitle)
                DetailSub {
                    Text(isEdit
                         ? "Edit the profile identity and pinned skills."
                         : "A named, isolated agent configuration.")
                }
                FormGrid {
                    WebUIField(label: "Name", controlID: "profile-name-input") {
                        if isEdit {
                            Input(field: "profile-name-input",
                                  placeholder: "researcher", type: nil, value: editing?.name ?? "")
                                .data("component-id", "profile-name-input")
                                .flag(.readonly)
                        } else {
                            Input(field: "profile-name-input",
                                  placeholder: "researcher", type: nil, value: "")
                                .data("component-id", "profile-name-input")
                        }
                    }
                    WebUIField(label: "Title", controlID: "profile-title-input") {
                        Input(field: "profile-title-input",
                              placeholder: "Research Analyst", type: nil, value: editing?.title ?? "")
                            .data("component-id", "profile-title-input")
                    }
                    WebUIField(label: "Description", controlID: "profile-desc-input") {
                        Input(field: "profile-desc-input",
                              placeholder: "One-line mission", type: nil, value: editing?.description ?? "")
                            .data("component-id", "profile-desc-input")
                    }
                }
                Heading("Pinned skills", level: .h3, class: .detailH3)
                DetailSub {
                    Text("Skills pinned to this profile: their full content is loaded into every prompt for chats bound to this profile (as if the user had asked for them).")
                }
                profileContextSkillsHTML()
                RowActionsMain {
                    ArcButton(isEdit ? "Save changes" : "Create profile", class: .primaryBtn, type: .submit)
                    ArcButton("Cancel", id: "profile-cancel", component: "profile-cancel", class: .ghostBtn, type: .button)
                }
            }
            .data("component-id", "profile-create-form")
        }
    }

    /// Pinned context skills summary (kv rows). The key carries the trailing
    /// ": " the settings copy uses between label and value.
    func profileContextHTML(_ p: Profile) -> some WebUI.View {
        Group {
            if let pinned = p.contextSkills, !pinned.isEmpty {
                AkvRow(key: "Pinned skills", value: pinned.joined(separator: ", "))
            } else {
                AkvRow(key: "Pinned skills", value: "None")
            }
        }
    }

    /// The profile edit form's "Context skills" section: pinned-skill rows
    /// with remove buttons, an "Add skill" dropdown over the discovered
    /// skills, and a hidden CSV field the submit wire reads.
    ///
    /// the rows only — the popover frame and the click boundary belong to the
    /// `WebUIDropdown` that hosts them (see `profileContextSkillsHTML`).
    func profileSkillsPickerList(_ available: [Skill]) -> some WebUI.View {
        DdList {
            for s in available {
                ErasedViews([ddRow(id: "pcs-pick-\(enc(s.name))") {
                    DdRowTitle { Text(s.name) }
                    DdRowSub { Text(s.description) }
                }])
            }
            if available.isEmpty {
                DdEmpty { Text("All discovered skills are already pinned.") }
            }
        }
    }

    func profileContextSkillsHTML() -> some WebUI.View {
        let draft = profileSkillsDraft
        let chosen = Set(draft)
        let available = skills.filter { !chosen.contains($0.name) }
        return Group {
            Div(class: .pnDraft) {
                for name in draft {
                    let known = skills.first(where: { $0.name == name })
                    Div(class: .pnDraftRow) {
                        Span(class: .pnDraftName) { Text(known?.name ?? name) }
                        Span(class: .pnDraftDesc) { Text(known?.description ?? "missing") }
                        ArcButton(id: "pcs-rm-\(enc(name))", class: ClassName(.iconMini, .danger), type: .button) {
                            WebUIIcon(.x, size: .small)
                        }
                        .title("Remove skill")
                    }
                }
                if draft.isEmpty {
                    Div(class: .pnDraftEmpty) {
                        Text("No pinned skills — every prompt uses the regular skill index.")
                    }
                }
            }
            .wire("pcs-rm")
            Div(class: ClassName(.dd, .pnPicker)) {
                WebUIDropdown(isOpen: profileSkillsPickerOpen) {
                    ddTrigger(id: "pcs-toggle", icon: .plus, iconSize: .medium,
                              label: "Add skill", title: "Pin a skill into this profile's context")
                } panel: {
                    // only `isOpen` goes to the component (the trigger is the
                    // boundary); the panel emits no routing attributes, so the
                    // picker's wire rides one plain wrapper inside it — the
                    // engine wires by component id, and dropping that attribute
                    // leaves a popover that renders and never responds.
                    Div { profileSkillsPickerList(available) }
                        .wire("pcs")
                }
            }
        }
    }

    /// <option> tags for the reasoning-effort picker ("" = inherit).
    /// the reasoning-effort options ("" = inherit). compile-time constant: the
    /// ladder is a product decision, not a runtime lookup.
    static let effortOptions: [SelectOption] = ["", "minimal", "low", "medium", "high", "max"]
        .map { SelectOption(value: $0, label: $0.isEmpty ? "Inherit" : $0) }

    /// arc-parity profile card: PROFILE eyebrow + key/value rows with
    /// badges (ACTIVE / (default) / Daemon running / code-block model).
    func profileCardHTML(_ p: Profile) -> some WebUI.View {
        let activeProfile = profileName(for: activeSessionID) ?? ""
        let isActive = !activeProfile.isEmpty && activeProfile == p.name
        let isDefault = p.name == "default"
        let skillCount = enabledSkillCount(for: p.name)
        let modelName = p.model ?? settings.modelConfig(named: settings.activeConfig)?.model ?? "inherit"
        let providerName = p.provider ?? "custom"
        let keyCount = settings.modelConfigs.filter { !$0.apiKey.isEmpty }.count
        let keyLabel = keyCount > 0 ? "\(keyCount) \(keyCount == 1 ? "key" : "keys") configured" : "None"
        return Div(class: .plCard) {
            Div(class: .plEyebrow) { Text("PROFILE") }
            PlRow {
                PlK { Text("Status") }
                PlV {
                    if isActive {
                        Span(class: ClassName(.plBadge, .badgeActive)) { Text("ACTIVE") }
                    } else {
                        Span(class: ClassName(.plBadge, .badgeInactive)) { Text("IDLE") }
                    }
                    if isDefault {
                        Text(" ")
                        Span(class: ClassName(.plBadge, .badgeDefault)) { Text("DEFAULT") }
                    }
                }
            }
            PlRow {
                PlK { Text("Daemon") }
                PlV {
                    if daemonRunning {
                        Span(class: ClassName(.plBadge, .badgeGreen)) {
                            Span(class: .plDot) { Text("") }
                            Text("Daemon running")
                        }
                    } else {
                        Span(class: ClassName(.plBadge, .badgeRed)) { Text("Daemon stopped") }
                    }
                }
            }
            PlRow {
                PlK { Text("Model") }
                PlV {
                    InlineCode(modelName).addClass(.plCode)
                }
            }
            PlRow {
                PlK { Text("Provider") }
                PlV { Text(providerName) }
            }
            PlRow {
                PlK { Text("API key") }
                PlV { Text(keyLabel) }
            }
            PlRow {
                PlK { Text("Skills") }
                PlV { Text("\(skillCount) of \(skills.count) active") }
            }
        }
    }

    // MARK: Tools main

    /// What the operator's switches currently say about one tool.
    ///
    /// `ToolEnablement.isEnabled` is the same verdict the schema array and
    /// dispatch act on, so this row cannot drift from the list's switch. The
    /// toolset case is checked first because toolset-off wins over everything —
    /// including a per-tool enable — and saying "this tool's switch" there would
    /// point the operator at a control that cannot fix it.
    func toolStateLabel(_ tool: RegisteredTool) -> String {
        let enablement = arcConfig.tools.toolEnablement
        if enablement.disabledToolsets.contains(tool.toolsetName) {
            return "off — its toolset is switched off"
        }
        if !ToolEnablement.isEnabled(tool: tool.name, toolset: tool.toolset, config: enablement) {
            return "off — this tool's switch is off"
        }
        return "on"
    }

    func toolsMain() -> some WebUI.View {
        Group {
            if let name = selectedTool, let tool = registry.lookup(name: name) {
                // round-3 UX-28: the panel filter must also govern the detail pane
                // — otherwise it describes a tool the list no longer shows.
                if !toolFilter.isEmpty && !name.localizedCaseInsensitiveContains(toolFilter) {
                    blankMain("No tools match “\(toolFilter)”.")
                } else {
                    mainScroll {
                        DetailCard {
                            DetailTitle(tool.name, icon: toolIconName(tool.emoji))
                            DetailSub { Text(tool.toolsetName) }
                            AkvRow(key: "Description", value: tool.description)
                            AkvRow(key: "Toolset", value: tool.toolsetName)
                            // the switch's answer, from the resolver the schema
                            // filter and dispatch both run: a pane that said
                            // "available" about a tool the list has switched off
                            // would be two surfaces disagreeing about one tool.
                            AkvRow(key: "State", value: toolStateLabel(tool))
                            // provenance and reach were computed and stored but
                            // never shown (F6/F16). `origin` finally has a
                            // production reader: the operator's trust signal.
                            AkvRow(key: "Origin", value: tool.origin.displayName)
                            AkvRow(key: "Reach", value: tool.toolset.reach.displayName)
                            AkvRow(key: "Disclosure", value: tool.toolset.disclosure.displayName)
                            AkvRow(key: "Availability",
                                   value: tool.availability.unavailableReason(
                                       env: ProcessInfo.processInfo.environment) ?? "always")
                            AkvRow(key: "Requires env",
                                   value: tool.availability.requiredEnvNames.isEmpty
                                       ? "none"
                                       : tool.availability.requiredEnvNames.joined(separator: ", "))
                            Heading("Parameters", level: .h3, class: .detailH3)
                            schemaHTML(tool.schema)
                        }
                    }
                }
            } else {
                blankMain("Select a tool to see its definition and parameters.")
            }
        }
    }

    /// a form field that carries its error state. the aria pair and the
    /// post-patch caret hint are PRESENCE-only: an empty `aria-invalid=""` is
    /// worse than none, so each case emits a different shape rather than a
    /// blank value.
    func invalidField(_ field: some WebUI.View, message: String?,
                      describedBy: String, focus: Bool) -> some WebUI.View {
        Group {
            if message != nil {
                if focus {
                    field
                        .aria(.invalid(true))
                        .aria(.describedby(describedBy))
                        .attribute(FocusOnAppear().attribute())
                } else {
                    field
                        .aria(.invalid(true))
                        .aria(.describedby(describedBy))
                }
            } else {
                field
            }
        }
    }

    /// the "nothing selected" pane every main uses. centres its card, so the
    /// two callers cannot drift apart.
    func blankMain(_ message: String) -> some WebUI.View {
        MainView {
            Blank {
                Big { WebUIIcon(.tool, size: .extraLarge) }
                Div { Text(message) }
            }
        }
        .attribute("style", "justify-content:center")
    }

    /// the scroll container every detail main wraps its card in.
    func mainScroll<Content: WebUI.View>(@ElementBuilder _ content: () -> Content) -> some WebUI.View {
        MainView {
            MainScroll(id: "main-scroll") {
                content()
            }
            .data("scroll-key", "main-scroll")
        }
    }

    /// Settings → Sidebar plugins: one card per registered plugin bundle,
    /// listing its tabs with a show/hide switch. Mirrors the tool-plugin
    /// cards (name/version/description + enable toggle).
    func sidebarPluginsSettingsHTML() -> some WebUI.View {
        Group {
            if sidebarPlugins.isEmpty {
                Div(class: ClassName(.setRow, .setRowStack)) {
                    Div(class: .setLabel) { Text("No third-party sidebar tabs registered.") }
                    SetHint {
                        Text("Add a sidebar-tab package to the arc-agent build and pass its tabs to the application at startup — see ")
                        InlineCode("docs/sidebar-tab-plugins.md")
                        Text(".")
                    }
                }
            } else {
                for plugin in sidebarPlugins {
                    let tabs = plugin.tabs()
                    Div(class: ClassName(.setRow, .setRowStack)) {
                        Div(class: .setLabel) {
                            Text("\(plugin.name) ")
                            Small("v\(plugin.version)")
                        }
                        SetHint { Text(plugin.description) }
                        for tab in tabs {
                            let on = !settings.hiddenSidebarTabs.contains(tab.id)
                            RowSplit {
                                Div(class: .rowIcon) {
                                    // a plugin renders its own icon markup; this is
                                    // the same trusted-renderer seam as markdown.
                                    TrustedMarkup(SidebarTabIconRenderer.render(tab.icon, size: .medium), from: .icon)
                                    Span(class: .setLabel) {
                                        Text("\(tab.title) ")
                                        Small(tab.id)
                                    }
                                }
                                ArcSwitch(id: "sbpl-\(enc(tab.id))", on: on,
                                          component: "sidebar-plugin-toggle", event: "change",
                                          value: "sbpl-\(enc(tab.id))")
                            }
                        }
                    }
                }
            }
        }
    }

    func pluginSettingsHTML() -> some WebUI.View {
        let names = pluginManifests.keys.sorted()
        return Group {
            if names.isEmpty {
                Div(class: ClassName(.setRow, .setRowStack)) {
                Div(class: .setLabel) { Text("No tool plugins found.") }
                SetHint {
                    Text("Drop a directory with a ")
                    InlineCode("manifest.json")
                    Text(" into ")
                    InlineCode("~/.arc/plugins/<name>/")
                    Text(" and press Rescan. Each tool is an executable (or interpreter + script pair, e.g. ")
                    InlineCode("python3")
                    Text(" + ")
                    InlineCode("tool.py")
                    Text(") that reads ")
                    InlineCode("{\"tool\": name, \"args\": {...}}")
                    Text(" on stdin and writes ")
                    InlineCode("{\"result\": \"...\"}")
                    Text(" on stdout. See ")
                    InlineCode("docs/plugin-tools.md")
                    Text(" in the arc-agent repository for the full contract and examples.")
                    }
                }
            } else {
                let allow = arcConfig.plugins.enabled
                for name in names {
                let m = pluginManifests[name]
                let on = allow?.contains(name) ?? true
                let tools = (m?.tools ?? []).map { $0.name }
                Div(class: ClassName(.setRow, .setRowStackTight)) {
                    RowSplit {
                        Div(class: .setLabel) {
                            Text("\(name) ")
                            Small("v\(m?.version ?? "0.0.0")")
                        }
                        ArcSwitch(id: "plgl-\(enc(name))", on: on,
                                  component: "plugin-toggle", event: "change",
                                  value: "plgl-\(enc(name))")
                    }
                    SetHint { Text(m?.description ?? "") }
                    SetHint {
                        if tools.isEmpty {
                            Text("No tools")
                        } else {
                            // UX-22: the chips live in a wrapping flex row so a long
                            // package token breaks inside the badge instead of being
                            // cut at the card edge.
                            Text("Tools: ")
                            PlugChips {
                                for t in tools {
                                    McBadge { Text(t) }
                                }
                            }
                        }
                    }
                    if let reason = pluginStartupOutcome[name] {
                        Div(class: ClassName(.setHint, .pluginFailed)) {
                            Text("Sidecar failed to start: \(reason)")
                        }
                    } else if on {
                        Div(class: ClassName(.setHint, .pluginRunning)) { Text("Sidecar running") }
                    }
                }
            }
            SetRow {
                Div(class: .setLabel) {
                    Text("Rescan")
                    Small {
                        Text("Re-read ")
                        InlineCode("~/.arc/plugins")
                        Text(" after adding or editing a plugin.")
                    }
                }
                ArcButton("Rescan plugins", id: "plugin-rescan",
                          component: "plugin-rescan", class: "btn")
                    .data("event", "click")
                }
            }
        }
    }

    // MARK: Tool policy (Settings)

    /// Settings → Tool policy: the ordered allow / deny rules of `toolPolicy`
    /// in `~/.arc/config.json`, with the scope summary `ToolPolicy.describe`
    /// renders.
    ///
    /// Order is the semantics: `ToolPolicy.decide` walks the list and lets the
    /// **last** matching rule win, so up/down here are policy controls, not
    /// layout preferences. Nothing on this surface sorts the list. `describe`
    /// is rendered exactly as it comes back — re-wording the summary here would
    /// let the panel and the agent disagree about what the policy says — and a
    /// new rule is appended at the END (the strongest position), which the Add
    /// row says where the button is.
    ///
    /// Controls register during the render pass (`controlAttributes`) and answer
    /// `.refresh`, the shape the per-tool switches above already use: one write
    /// through the configuration store, one structural re-render.
    func toolPolicySettingsHTML() -> some WebUI.View {
        let policy = arcConfig.security.toolPolicy
        return Group {
            toolPolicyEnableRow(policy)
            toolPolicyRuleList(policy)
            toolPolicySummary(policy)
            toolPolicyAddRow()
        }
    }

    /// The enable switch: `toolPolicy.enabled`, the flag `decide` short-circuits
    /// on. Rules are never cleared by turning it off.
    private func toolPolicyEnableRow(_ policy: ToolPolicyConfig) -> some WebUI.View {
        Div(class: ClassName(.setRow, .setRowStackTight)) {
            RowSplit {
                Div(class: .setLabel) {
                    Text("Enforce this policy")
                    Small("Off allows every tool. The rules below stay in the file, unconsulted, so turning it back on restores exactly this policy.")
                }
                Div(class: ClassName(.rowActions, .rowActionsInline)) {
                    ArcSwitch(id: "tool-policy-enabled", on: policy.enabled, value: "tool-policy-enabled",
                              ariaLabel: "Enforce the tool policy",
                              extraAttributes: controlAttributes(id: "tool-policy-enabled", event: .change, outcome: { event in
                                  await self.setToolPolicyEnabled(event.checked == true)
                                  return .refresh
                              }))
                }
            }
        }
    }

    /// The ordered rule rows — rendered in the array's own order, always.
    private func toolPolicyRuleList(_ policy: ToolPolicyConfig) -> some WebUI.View {
        Group {
            if policy.rules.isEmpty {
                EmptyHint { Text("No rules — with the policy on, every tool is still allowed.") }
            }
            for (index, rule) in policy.rules.enumerated() {
                ErasedViews([toolPolicyRuleRow(rule, at: index, of: policy.rules.count)])
            }
        }
    }

    /// The scope summary, `ToolPolicy.describe` VERBATIM.
    ///
    /// `<pre>` because the summary is line-oriented and its leading double space
    /// per rule is part of what it says; collapsing the whitespace would print a
    /// different document from the one the agent's scope is described by.
    private func toolPolicySummary(_ policy: ToolPolicyConfig) -> some WebUI.View {
        Div(class: ClassName(.setRow, .setRowStackTight)) {
            Div(class: .setLabel) {
                Text("Effective policy")
                Small {
                    Text("Rendered by ")
                    InlineCode("ToolPolicy.describe")
                    Text(" — never re-worded here, so the panel and the agent read one policy.")
                }
            }
            Preformatted(ToolPolicy.describe(config: policy))
        }
    }

    /// The Add affordance, replaced by the form while the form is open.
    private func toolPolicyAddRow() -> some WebUI.View {
        Group {
            if toolPolicyEditor != nil {
                toolPolicyRuleFormHTML()
            } else {
                SetRow {
                    Div(class: .setLabel) {
                        Text("Add a rule")
                        Small("New rules are appended at the END of the list: the last matching rule decides, so the end is the strongest position.")
                    }
                    ArcButton("Add rule", id: "tp-add", class: "btn", type: .button,
                              extraAttributes: controlAttributes(id: "tp-add", event: .click, outcome: { _ in
                                  await self.openToolPolicyEditor(.adding)
                                  return .refresh
                              }))
                }
            }
        }
    }

    /// One rule: its position (which IS its precedence), its verdict, its match
    /// and toolset, and the four controls that move, edit and remove it.
    ///
    /// The first row's up arrow and the last row's down arrow are inert rather
    /// than absent: a control that vanishes at the edge makes the edge look like
    /// a different kind of row.
    private func toolPolicyRuleRow(_ rule: ToolPolicyRule, at index: Int, of count: Int) -> some WebUI.View {
        Div(class: ClassName(.setRow, .setRowStackTight)) {
            RowSplit {
                Div(class: .setLabel) {
                    Text("\(index + 1). \(rule.action.displayName)  \(rule.match)")
                    Small(rule.toolset.map { "toolset: \($0)" } ?? "any toolset")
                }
                if toolPolicyRemovalArm == ToolPolicyRemovalArm(index: index, rule: rule) {
                    Div(class: ClassName(.rowActions, .rowActionsInline)) {
                        Text("Remove rule \(index + 1)?")
                        ArcButton("Keep", id: "tp-keep-\(index)", class: .ghostBtn, type: .button,
                                  extraAttributes: controlAttributes(id: "tp-keep-\(index)", event: .click, outcome: { _ in
                                      await self.disarmToolPolicyRuleRemoval()
                                      return .refresh
                                  }))
                        ArcButton("Remove", id: "tp-del-confirm-\(index)", class: ClassName(.dangerBtn, .btnSm), type: .button,
                                  extraAttributes: controlAttributes(id: "tp-del-confirm-\(index)", event: .click, outcome: { _ in
                                      if await self.removeToolPolicyRule(at: index) {
                                          _ = await self.hint("Rule \(index + 1) removed.")
                                      }
                                      return .refresh
                                  }))
                    }
                } else {
                    Div(class: ClassName(.rowActions, .rowActionsInline)) {
                        ArcButton(id: "tp-up-\(index)", class: .iconMini, type: .button,
                                  disabled: index == 0,
                                  extraAttributes: " aria-label=\"Move rule \(index + 1) up\"" + (index == 0 ? "" : controlAttributes(id: "tp-up-\(index)", event: .click, outcome: { _ in
                                      await self.moveToolPolicyRuleUp(index)
                                      return .refresh
                                  }))) {
                            WebUIIcon(.arrowUp, size: .small)
                        }
                        .title(index == 0
                               ? "Already first — every later rule overrides it"
                               : "Move up: earlier means weaker, because the last match wins")
                        ArcButton(id: "tp-down-\(index)", class: .iconMini, type: .button,
                                  disabled: index == count - 1,
                                  extraAttributes: " aria-label=\"Move rule \(index + 1) down\"" + (index == count - 1 ? "" : controlAttributes(id: "tp-down-\(index)", event: .click, outcome: { _ in
                                      await self.moveToolPolicyRuleDown(index)
                                      return .refresh
                                  }))) {
                            WebUIIcon(.arrowDown, size: .small)
                        }
                        .title(index == count - 1
                               ? "Already last — it has the final say"
                               : "Move down: later means stronger, because the last match wins")
                        ArcButton("Edit", id: "tp-edit-\(index)", class: "btn", type: .button,
                                  extraAttributes: controlAttributes(id: "tp-edit-\(index)", event: .click, outcome: { _ in
                                      await self.openToolPolicyEditor(.editing(index))
                                      return .refresh
                                  }))
                        ArcButton(id: "tp-del-\(index)", class: ClassName(.iconMini, .danger), type: .button,
                                  extraAttributes: " aria-label=\"Remove rule \(index + 1)\"" + controlAttributes(id: "tp-del-\(index)", event: .click, outcome: { _ in
                                      await self.armToolPolicyRuleRemoval(at: index)
                                      return .refresh
                                  })) {
                            WebUIIcon(.x, size: .small)
                        }
                        .title("Remove rule")
                    }
                }
            }
            if let reason = rule.reason {
                SetHint { Text(reason) }
            }
        }
    }

    /// The add / edit form. Field values come from `formValues` first (a refused
    /// save restores exactly what was typed), then from the rule being edited.
    ///
    /// The submit is one registered control on the `<form>` itself: the engine
    /// collects every `name`-keyed field into the event, which is why the field
    /// ids and the keys the handler reads are the same strings
    /// (`AppState.toolPolicyFieldKeys`).
    func toolPolicyRuleFormHTML() -> some WebUI.View {
        var editing: (index: Int, rule: ToolPolicyRule)?
        if case .editing(let index) = toolPolicyEditor, arcConfig.security.toolPolicy.rules.indices.contains(index) {
            editing = (index, arcConfig.security.toolPolicy.rules[index])
        }
        let title = editing.map { "Edit rule \($0.index + 1)" } ?? "New rule"
        // the form's own id IS its routing key: a divergence would make the
        // element a patch address distinct from the component the submit routes
        // to, and nothing needs that split here.
        return Form(action: "", method: nil, id: "tp-rule-form", class: ClassName(.detailCard, .mcpForm)) {
            Heading(title, level: .h1, class: .detailTitle)
            DetailSub {
                Text("A rule matches a tool-name glob and, when you name one, exactly that toolset. The list is applied top to bottom and the last matching rule decides — so the rule's position is part of the policy, and Save keeps the position it was opened at.")
            }
            FormGrid {
                // the fields carry an id and a name and nothing else: the submit
                // event collects every `name`-keyed value, so no field needs its
                // own routing key.
                WebUIField(label: "Match", controlID: "tp-match-input") {
                    Input(field: "tp-match-input",
                          placeholder: "run_command or mcp_*", type: .text,
                          value: formValues["tp-match-input"] ?? editing?.rule.match ?? "",
                          attributes: [("autocomplete", "off")])
                    Small("Glob on the tool name; * matches any run of characters. Required.")
                }
                WebUIField(label: "Toolset (optional)", controlID: "tp-toolset-input") {
                    Input(field: "tp-toolset-input",
                          placeholder: "terminal", type: .text,
                          value: formValues["tp-toolset-input"] ?? editing?.rule.toolset ?? "",
                          attributes: [("autocomplete", "off")])
                    Small("Leave empty to match the name in every toolset.")
                }
                WebUIField(label: "Action", controlID: "tp-action-input") {
                    Select(field: "tp-action-input",
                           options: Self.toolPolicyActionOptions,
                           selected: formValues["tp-action-input"] ?? editing?.rule.action.rawValue
                               ?? ToolPolicyAction.deny.rawValue)
                    Small("Deny with hint refuses and hands the reason to the agent — nothing prompts a human.")
                }
                WebUIField(label: "Reason (optional)", controlID: "tp-reason-input") {
                    Input(field: "tp-reason-input",
                          placeholder: "why the agent must not call it", type: .text,
                          value: formValues["tp-reason-input"] ?? editing?.rule.reason ?? "",
                          attributes: [("autocomplete", "off")])
                    Small("Shown with the refusal.")
                }
            }
            RowActionsMain {
                ArcButton("Save rule", class: .primaryBtn, type: .submit)
                ArcButton("Cancel", id: "tp-cancel", class: .ghostBtn, type: .button,
                          extraAttributes: controlAttributes(id: "tp-cancel", event: .click, outcome: { _ in
                              await self.openToolPolicyEditor(nil)
                              return .refresh
                          }))
            }
        }
        .control(id: "tp-rule-form", on: .submit, perform: { event in
            let match = event.string("tp-match-input") ?? ""
            let toolset = event.string("tp-toolset-input") ?? ""
            let reason = event.string("tp-reason-input") ?? ""
            // an unknown spelling cannot be written anew (the enum's rawValue is
            // the honest one), so a garbled field falls back to the refusing
            // verdict rather than to an allow nobody asked for.
            let action = ToolPolicyAction(rawValue: event.string("tp-action-input") ?? "") ?? .deny
            let editor = await self.toolPolicyEditor
            let saved: Bool
            switch editor {
            case .editing(let index):
                saved = await self.updateToolPolicyRule(
                    at: index, match: match, toolset: toolset, action: action, reason: reason)
            default:
                saved = await self.appendToolPolicyRule(
                    match: match, toolset: toolset, action: action, reason: reason)
            }
            if saved {
                await self.openToolPolicyEditor(nil)
            } else {
                // the form stays open holding what was submitted: `formValues`
                // is what the fields render from.
                await self.storeFormValue("tp-match-input", match)
                await self.storeFormValue("tp-toolset-input", toolset)
                await self.storeFormValue("tp-action-input", action.rawValue)
                await self.storeFormValue("tp-reason-input", reason)
            }
            return .refresh
        })
    }

    // MARK: MCP servers (Settings)

    /// Settings → MCP servers: the `mcp_servers` block of `~/.arc/config.json`,
    /// editable in place.
    ///
    /// The agent never sees one tool per server — it sees the single `mcp_tool`
    /// bridge (Tools panel). What this panel owns is the launch spec of each
    /// server process, which is why the useful action on a row is Test: it
    /// starts the server and lists the tools it actually exposes, the only way
    /// to learn a server's tool names before the agent tries to call one.
    func mcpSettingsHTML() -> some WebUI.View {
        Group {
            if addingMCPServer {
                mcpFormHTML()
            } else {
                let names = arcConfig.mcpServers.keys.sorted()
                if names.isEmpty {
                    Div(class: ClassName(.setRow, .setRowStack)) {
                        Div(class: .setLabel) { Text("No MCP servers configured.") }
                        SetHint {
                            Text("A server is a child process that speaks the Model Context Protocol over stdio — a local executable, usually built with swift-mcp. Once added it is started on first use, and the agent reaches its tools through the single ")
                            InlineCode("mcp_tool")
                            Text(" bridge (Tools panel): ask the agent to call ")
                            InlineCode("mcp_tool")
                            Text(" with ")
                            InlineCode("action: \"list\"")
                            Text(" to see every server and tool. The server list on this page is the source of truth, and this panel edits exactly that list. Arguments reach the process verbatim; nothing is run through a shell.")
                        }
                        ArcButton("Add server", id: "mcp-add", component: "mcp-add", class: "btn")
                    }
                } else {
                    for name in names {
                        ErasedViews([mcpRowHTML(name)])
                    }
                    SetRow {
                        Div(class: .setLabel) {
                            Text("Add a server")
                            Small("Saved as policy; the running agent is re-pointed immediately.")
                        }
                        ArcButton("Add server", id: "mcp-add", component: "mcp-add", class: "btn")
                    }
                }
            }
        }
    }

    /// one configured server: name, its three actions, the argv hint and the
    /// probe status. the row owns the `mcp-list` boundary; the action buttons
    /// carry ids only, so the wire dispatches on `targetId`.
    private func mcpRowHTML(_ name: String) -> some WebUI.View {
        let cfg = arcConfig.mcpServers[name]
        let argv = ([cfg?.command ?? ""] + (cfg?.args ?? [])).joined(separator: " ")
        return Div(class: ClassName(.setRow, .setRowStackTight)) {
            RowSplit {
                Div(class: .setLabel) { Text(name) }
                Div(class: ClassName(.rowActions, .rowActionsInline)) {
                    ArcButton("Test", id: "mcp-test-\(enc(name))", class: "btn")
                    ArcButton("Edit", id: "mcp-edit-\(enc(name))", class: "btn")
                    ArcButton(id: "mcp-del-\(enc(name))", class: ClassName(.iconMini, .danger),
                              extraAttributes: FocusReturn(id: "modal-overlay").attribute().attributeText) {
                        WebUIIcon(.x, size: .small)
                    }
                    .title("Delete")
                }
            }
            SetHint {
                InlineCode(trunc(argv, 140))
            }
            if let error = mcpTestError[name] {
                Div(class: ClassName(.setHint, .probeError)) {
                    Text("Probe failed: \(trunc(error, 220))")
                }
            } else if let tools = mcpToolCatalog[name] {
                SetHint {
                    Text("Tools: ")
                    PlugChips {
                        if tools.isEmpty {
                            InlineCode("no tools")
                        } else {
                            for t in tools {
                                McBadge { Text(t) }
                            }
                        }
                    }
                }
            } else {
                SetHint {
                    Text("Not probed yet — press Test to start it and list its tools.")
                }
            }
        }
        .data("component-id", "mcp-list")
    }

    func mcpFormHTML() -> some WebUI.View {
        let title = editingMCPServer == nil ? "New MCP server" : "Edit MCP server"
        // input `name` attributes are the submit payload keys the engine builds
        // (`extractFormData` keys by `name`): renaming one silently kills Save.
        return Form(action: "", method: nil, id: "mcp-form", class: ClassName(.detailCard, .mcpForm)) {
            Heading(title, level: .h1, class: .detailTitle)
            DetailSub {
                Text("The server is a local executable that speaks MCP over stdio — built with swift-mcp, or any other MCP SDK, and already on this machine. It is launched directly, as ")
                InlineCode("<command> <args…>")
                Text(" — never through a shell and never through a package manager — with arc's own credentials stripped from its environment. Save, then press Test on the row to start it and list the tools it exposes.")
            }
            FormGrid {
                WebUIField(label: "Name", controlID: "mcp-name-input") {
                    Input(field: "mcp-name-input",
                          placeholder: "filesystem", type: .text,
                          value: formValues["mcp-name-input"] ?? "",
                          attributes: [("data-component-id", "mcp-name-input"),
                                       ("autofocus", "")])
                    Small("How the agent selects this server. Lowercase letters, digits, '-' and '_'.")
                        .attribute("style", "color:var(--muted);font-size:0.75em")
                }
                WebUIField(label: "Command", controlID: "mcp-command-input") {
                    Input(field: "mcp-command-input",
                          placeholder: "arc", type: .text,
                          value: formValues["mcp-command-input"] ?? "",
                          attributes: [("data-component-id", "mcp-command-input")])
                    Small("One executable, resolved through PATH. arc ships its own MCP server: Command `arc`, Arguments `tools`, `mcp`, `serve`.")
                        .attribute("style", "color:var(--muted);font-size:0.75em")
                }
                WebUIField(label: "Arguments (one per line)", controlID: "mcp-args-input") {
                    TextArea(field: "mcp-args-input",
                             placeholder: "tools\nmcp\nserve",
                             value: formValues["mcp-args-input"] ?? "", rows: 4)
                        .data("component-id", "mcp-args-input")
                    Small("Passed verbatim as argv — quotes are not interpreted, so an argument containing spaces works as typed.")
                        .attribute("style", "color:var(--muted);font-size:0.75em")
                }
                WebUIField(label: "Environment (KEY=VALUE, one per line)", controlID: "mcp-env-input") {
                    TextArea(field: "mcp-env-input",
                             placeholder: "GITHUB_PERSONAL_ACCESS_TOKEN=ghp_…",
                             value: formValues["mcp-env-input"] ?? "", rows: 3)
                        .data("component-id", "mcp-env-input")
                    Small("arc strips its own ARC_/OPENAI_/ANTHROPIC_ variables from every MCP server — this is how a server gets its own credentials.")
                        .attribute("style", "color:var(--muted);font-size:0.75em")
                }
            }
            RowActionsMain {
                ArcButton("Save", class: .primaryBtn, type: .submit)
                ArcButton("Cancel", id: "mcp-cancel", component: "mcp-cancel", class: .ghostBtn)
            }
        }
        .data("component-id", "mcp-form")
    }

    func schemaHTML(_ schema: JSONSchema) -> some WebUI.View {
        Group {
            switch schema {
            case .object(let desc, let properties, let required):
                if let d = desc {
                    AkvRow(key: "Object", value: d)
                }
                let req = Set(required ?? [])
                // sorted: a dictionary's iteration order must never reach the page
                for (key, prop) in properties.sorted(by: { $0.key < $1.key }) {
                    AkvRow {
                        Text(key)
                        Small(" (\(schemaTypeLabel(prop)))")
                            .attribute("style", "color:var(--muted)")
                    } value: {
                        Text(schemaOneLine(prop))
                        if req.contains(key) {
                            McBadge { Text("required") }
                                .attribute("style", "margin-left:6px")
                        }
                    }
                }
            case .array(let desc, let items):
                AkvRow(key: "Array of", value: "\(schemaTypeLabel(items)) — \(desc ?? "")")
            default:
                AkvRow(key: "Type", value: schemaTypeLabel(schema))
                if let d = schemaDescription(schema) {
                    AkvRow(key: "Description", value: d)
                }
            }
        }
    }

    func schemaTypeLabel(_ s: JSONSchema) -> String {
        switch s {
        case .string: return "string"
        case .integer: return "integer"
        case .number: return "number"
        case .boolean: return "boolean"
        case .object: return "object"
        case .array: return "array"
        case .enum: return "enum"
        }
    }

    func schemaDescription(_ s: JSONSchema) -> String? {
        switch s {
        case .string(let d, _): return d
        case .integer(let d, _): return d
        case .number(let d, _): return d
        case .boolean(let d, _): return d
        case .object(let d, _, _): return d ?? ""
        case .array(let d, _): return d ?? ""
        case .enum(let d, _): return d
        }
    }

    func schemaOneLine(_ s: JSONSchema) -> String {
        switch s {
        case .enum(let d, let values):
            return d + " — " + values.joined(separator: " | ")
        default:
            return schemaDescription(s) ?? ""
        }
    }

    // MARK: Workspaces main

    func workspacesMain() -> some WebUI.View {
        if createWorkspace {
            // the two branches render different `mainScroll` content types, and
            // this function has one opaque return type — so the one-value
            // erasure is what lets both returns agree.
            return ErasedViews([mainScroll {
                Form(method: nil, id: "ws-create-form", class: ClassName(.detailCard, .wsForm)) {
                    Heading("New workspace", level: .h1, class: .detailTitle)
                    DetailSub {
                        Text("A workspace points at any folder on this computer. The folder path is required and follows Unix path rules; the name is an optional label — leave it blank and it is derived from the folder. Sessions keep their own workspace per chat; you pick it in the chat composer.")
                    }
                    FormGrid {
                        WebUIField(label: "Folder path", controlID: "ws-path-input") {
                            Input(field: "ws-path-input", placeholder: "/Users/you/research or ~/research",
                                  type: .text, value: formValues["ws-path-input"] ?? "",
                                  attributes: [("data-component-id", "ws-path-input"),
                                               ("autofocus", "")])
                            Small("Required. An absolute path; ~ means your home folder.")
                                .addClass(.formHint)
                        }
                        WebUIField(label: "Name (optional)", controlID: "ws-name-input") {
                            Input(field: "ws-name-input", placeholder: "derived from the folder name",
                                  type: .text, value: formValues["ws-name-input"] ?? "",
                                  attributes: [("data-component-id", "ws-name-input")])
                            Small("A label for the switcher — any text except '/'.")
                                .addClass(.formHint)
                        }
                    }
                    RowActionsMain {
                        ArcButton("Create", class: .primaryBtn, type: .submit)
                        ArcButton("Cancel", id: "ws-cancel", component: "ws-cancel", class: .ghostBtn)
                    }
                }
                .data("component-id", "ws-create-form")
            }])
        }
        let ws = settings.activeWorkspace
        let path = workspacePath(for: nil)
        return ErasedViews([mainScroll {
            DetailCard {
                DetailTitle("Workspaces", icon: .grid)
                DetailSub {
                    Text("Workspaces are folders on this computer. Each chat keeps its own workspace, chosen in the chat composer.")
                }
                AkvRow(key: "Default", value: ws)
                AkvRow(key: "Folder", value: path)
                AkvRow(key: "Sessions", value: "\(sessions.count)")
                AkvRow(key: "Note", value: "All chats share one session list; switching a chat's workspace changes its working folder, not the conversation list.")
            }
        }])
    }

    // MARK: Settings main

    /// Settings → Agent powers: lockdown toggles for skill and profile
    /// (MEMORY/USER/SOUL/AGENTS) mutation. These write `agentPowers` in
    /// ~/.arc/config.json; the running agent picks them up on next start and
    /// the dedicated tools (skill_creation / skill_edit / profile_edit) refuse
    /// locked surfaces.

    /// Settings: the three turn budgets, read from the canonical `limits`
    /// section. Each control shows a `Limit`: the bound when set, otherwise the
    /// last number the user typed (so a disabled field never shows a made-up
    /// value). Unlimited is a state of the limit, not a sentinel integer.
    func agentLimitsSection() -> some WebUI.View {
        let turnLimit = arcConfig.turnLimit()
        let maxUnlimited = turnLimit.isUnlimited
        let maxValue = turnLimit.bound ?? settings.lastTurnLimit
        let callLimit = arcConfig.toolCallLimit()
        let loopUnlimited = callLimit.isUnlimited
        let loopValue = callLimit.bound ?? settings.lastToolCallLimit
        let durationLimit = arcConfig.turnDurationLimit()
        let turnUnlimited = durationLimit.isUnlimited
        let turnValue = durationLimit.bound ?? settings.lastTurnDurationSeconds

        // `disabled` is presence-only and `.attribute` takes a non-optional
        // String, so the two shapes are built rather than passed a nil.
        // The clamp rides the typed `NumberClamp` behavior. It has no one-sided
        // initializer at 2.9.0 (both bounds are non-optional `Int`), so a
        // min-only field states `Int.max` as its ceiling — a value no reader can
        // type, which makes the clamp one-sided in fact. Recorded as D-14.
        func numField(_ id: String, _ value: Int, disabled: Bool) -> some WebUI.View {
            Group {
                if disabled {
                    Input(id: id, type: .number, value: "\(value)")
                        .attribute("min", "1")
                        .attribute("step", "1")
                        .behavior(NumberClamp(min: 1, max: Int.max))
                        .flag(.disabled)
                        .addClass(.numInput)
                } else {
                    Input(id: id, type: .number, value: "\(value)")
                        .attribute("min", "1")
                        .attribute("step", "1")
                        .behavior(NumberClamp(min: 1, max: Int.max))
                        .addClass(.numInput)
                }
            }
        }

        return SetSection(id: "agent-limits") {
            Heading("Agent limits", level: .h2)
            DetailCard {
                SettingRow {
                    Text("Tool iteration limit")
                    Small("Tool-calling iterations allowed per turn before the agent is asked to wrap up (default 25).")
                } control: {
                    Div {
                        numField("al-max-turns", maxValue, disabled: maxUnlimited)
                    }
                    .id("al-max-turns-wrap")
                    .wire("al-max-turns", on: .change)
                }
                SettingRow {
                    Text("Unlimited tool iterations")
                    Small("No iteration cap: the turn keeps running until the agent finishes the prompt on its own.")
                } control: {
                    Div {
                        ArcSwitch(id: "al-max-turns-unlimited", on: maxUnlimited)
                    }
                    .id("al-max-turns-unl-wrap")
                    .wire("al-max-turns-unlimited", on: .change)
                }
                SettingRow {
                    Text("Per-tool call cap")
                    Small("How many times one tool may run per turn before a synthetic \"N calls (cap N)\" reply (default 25).")
                } control: {
                    Div {
                        numField("al-tool-cap", loopValue, disabled: loopUnlimited)
                    }
                    .id("al-tool-cap-wrap")
                    .wire("al-tool-cap", on: .change)
                }
                .attribute("style", "margin-top:14px")
                SettingRow {
                    Text("Unlimited per-tool calls")
                    Small("No synthetic call cap for any tool in a turn.")
                } control: {
                    Div {
                        ArcSwitch(id: "al-tool-cap-unlimited", on: loopUnlimited)
                    }
                    .id("al-tool-cap-unl-wrap")
                    .wire("al-tool-cap-unlimited", on: .change)
                }
                .attribute("style", "margin-top:14px")
                SettingRow {
                    Text("Max turn duration (seconds)")
                    Small("Wall-clock cap on each turn; the turn is interrupted when the budget runs out. Leave Unlimited on for long tasks.")
                } control: {
                    Div {
                        numField("al-turn-duration", turnValue, disabled: turnUnlimited)
                    }
                    .id("al-turn-duration-wrap")
                    .wire("al-turn-duration", on: .change)
                }
                .attribute("style", "margin-top:14px")
                SettingRow {
                    Text("Unlimited turn duration")
                    Small("No time cap: a turn runs until the agent finishes (the default).")
                } control: {
                    Div {
                        ArcSwitch(id: "al-turn-duration-unlimited", on: turnUnlimited)
                    }
                    .id("al-turn-duration-unl-wrap")
                    .wire("al-turn-duration-unlimited", on: .change)
                }
            }
        }

    }

    func agentPowersSection() -> some WebUI.View {
        let powers = arcConfig.agentPowers
        let lockedNames = Set(powers.lockedSkills)

        // two switch shapes, deliberately:
        // - the recurring switches carry their own data-component-id so the
        //   runtime can address the input directly;
        // - per-item rows carry NONE, so the runtime resolves the component to
        //   the container below (whose wire dispatches on `targetId`). an id on
        //   the input would make the client address the checkbox and the
        //   container wire would never fire.
        let profileFiles: [(key: String, label: String, detail: String)] = [
            ("memory", "MEMORY.md", "the agent's persistent notes (memory tool, profile_edit)"),
            ("user", "USER.md", "the user profile"),
            ("soul", "SOUL.md", "the profile persona/prompt"),
        ]

        return Div {
            DetailCard {
                Heading("Skills", level: .h3)
                    .attribute("style", "margin:0 0 6px")
                SettingRow {
                    Text("Agent can create/edit skills")
                    Small("When off, skill_creation and skill_edit refuse, and write_file/terminal refuse writes under the skills directory. Skills become readable-only.")
                } control: {
                    ArcSwitch(id: "ap-skills-global", on: powers.skillsManage,
                              component: "ap-skills-global", event: "change")
                }
                DetailSub {
                    Text("Locked skills")
                    Small("Individually locked skills cannot be edited (skill_edit refuses them).")
                }
                .attribute("style", "margin:10px 0 4px")
                Div(class: .apSkillsScroll) {
                    if skills.isEmpty {
                        EmptyHint { Text("No skills discovered yet.") }
                    } else {
                        for sk in skills {
                            SettingRow {
                                Text(sk.name)
                                Small("Locked: skill_edit refuses this skill.")
                            } control: {
                                ArcSwitch(id: "ap-skill-lock-\(sk.name)",
                                          on: lockedNames.contains(sk.name),
                                          value: "ap-skill-lock-\(sk.name)")
                            }
                        }
                    }
                }
                .id("ap-skill-locks")
                .wire("ap-skill-locks", on: .change)
            }
            DetailCard {
                Heading("Profile (MEMORY / USER / SOUL)", level: .h3)
                    .attribute("style", "margin:0 0 6px")
                SettingRow {
                    Text("Agent can edit the profile")
                    Small("When off, profile_edit and the memory tool refuse writes to MEMORY/USER/SOUL, and write_file/terminal refuse those files.")
                } control: {
                    ArcSwitch(id: "ap-profile-global", on: powers.profileEdit,
                              component: "ap-profile-global", event: "change")
                }
                DetailSub {
                    Text("Locked profile files")
                    Small("These cannot be edited by the agent while locked. AGENTS.md is workspace-scoped and stays outside the profile.")
                }
                .attribute("style", "margin:10px 0 4px")
                Div {
                    for f in profileFiles {
                        SettingRow {
                            Text(f.label)
                            Small("\(f.detail).")
                        } control: {
                            ArcSwitch(id: "ap-profilefile-lock-\(f.key)",
                                      on: powers.lockedProfileFiles.contains(f.key),
                                      value: "ap-profilefile-lock-\(f.key)")
                        }
                    }
                }
                .id("ap-profilefile-locks")
                .wire("ap-profilefile-locks", on: .change)
            }
            .margin(.top, .three)
        }
        .id("agent-powers")
    }


    func storageSettingsHTML() -> some WebUI.View {
        func mediumLabel(_ medium: String) -> String {
            if medium == "file" { return "Local file storage" }
            if medium == "config" { return "Default (config.json)" }
            return settings.storageConnections.first(where: { $0.id == medium })?.name ?? "Unknown storage"
        }
        // The effective medium = what the RUNTIME resolved. `ensureRuntime`
        // builds it from `storage.active` (the policy every surface reads), so
        // this is the store's resolved medium — not the staged pick, and not a
        // retired settings key. A relay that failed its probe still shows as
        // files, which is what the user is really on.
        let effectiveMedium = effectiveStorageMedium
        let effectiveFile = effectiveMedium == StorageMedium.file.rawValue
        let canConnect = stagedStorage != nil && stagedStorage != effectiveMedium

        func badges(active: Bool, staged: Bool) -> [any WebUI.View] {
            var out: [any WebUI.View] = []
            if active { out.append(Span(class: ClassName(.ddBadge, .sel)) { Text("ACTIVE") }) }
            if staged { out.append(Span(class: .ddBadge) { Text("SELECTED") }) }
            return out
        }
        func incomplete(_ conn: TesseraStorageConnection) -> [any WebUI.View] {
            guard let note = conn.completenessNote else { return [] }
            return [Text(" — "), Span(class: .setWarn) { Text(note) }]
        }

        let connections = settings.storageConnections
        return SetSection(id: "storage") {
            Heading("Storage", level: .h2)
            DetailCard {
                Heading("Storage medium", level: .h3)
                    .attribute("style", "margin:0 0 6px")
                DetailSub {
                    Text("Where sessions, memory and profiles are saved. Picking a medium only stages it — press ")
                    Strong("Save and Connect")
                    Text(" to actually switch.")
                }
                .attribute("style", "margin-bottom:10px")
                Div(class: ClassName(.setRow, .setRowStackLg)) {
                    Div(class: .setLabel) {
                        Text("Connected storage")
                        Small("\(storageDescription()).")
                    }
                    Div(class: .storagePickerRow) {
                        Div(class: ClassName(.dd, .ddSettings)) {
                            WebUIDropdown(isOpen: storagePickOpen) {
                                ddTrigger(id: "storage-pick-toggle", icon: .database,
                                          label: mediumLabel(effectiveMedium),
                                          title: "Storage medium in use",
                                          wiring: controlAttributes(id: "storage-pick-toggle", event: .click, outcome: { _ in
                                              let next = !(await self.storagePickOpen)
                                              await self.setStoragePickOpen(next)
                                              return .refresh
                                          }))
                            } panel: {
                                // only `isOpen` goes to the component: this trigger is
                                // the boundary, and `id:`/`onSelect:` here are register-
                                // only, which would be a second handler for the same id.
                                //
                                // the panel carries no routing attributes of its own, so
                                // the popover wire rides one plain wrapper inside it and the
                                // rows keep dispatching on `targetId`.
                                Div {
                                    DdNote {
                                        Text("Pick a medium, then press ")
                                        Strong("Save and Connect")
                                        Text(" to switch.")
                                    }
                                    DdList {
                                        ddRow(id: "storage-pick-file") {
                                            DdRowTitle {
                                                Text("Local file storage ")
                                                DdBadges {
                                                    badges(active: effectiveFile,
                                                           staged: stagedStorage == "file")
                                                }
                                            }
                                            DdRowSub {
                                                Text("~/.arc/sessions + memories — always available, needs no relay")
                                            }
                                        }
                                        ddRow(id: "storage-pick-config") {
                                            DdRowTitle {
                                                Text("Default (config.json) ")
                                                DdBadges {
                                                    badges(active: !effectiveFile && effectiveMedium == "config",
                                                           staged: stagedStorage == "config")
                                                }
                                            }
                                            DdRowSub {
                                                Text("Tessera using your saved connection")
                                            }
                                        }
                                        for conn in connections {
                                            ErasedViews([ddRow(id: "storage-pick-conn-\(enc(conn.id))") {
                                                DdRowTitle {
                                                    Text("\(conn.name) ")
                                                    DdBadges {
                                                        badges(active: !effectiveFile && effectiveMedium == conn.id,
                                                               staged: stagedStorage == conn.id)
                                                    }
                                                }
                                                DdRowSub {
                                                    Text("\(conn.endpointLabel) — app \(conn.application)")
                                                    incomplete(conn)
                                                }
                                            }])
                                        }
                                    }
                                }
                                // the medium rows register their boundary in
                                // this render pass; the rows keep dispatching
                                // on `targetId`.
                                .control(id: "storage-pick", perform: { event in
                                    guard let tid = event.string("targetId") else { return .fragments([]) }
                                    if tid == "storage-pick-file" {
                                        await self.setStagedStorage("file")
                                    } else if tid == "storage-pick-config" {
                                        await self.setStagedStorage("config")
                                    } else if tid.hasPrefix("storage-pick-conn-"),
                                              let cid = dec(String(tid.dropFirst("storage-pick-conn-".count))) {
                                        await self.setStagedStorage(cid)
                                    } else {
                                        return .fragments([])
                                    }
                                    return .refresh
                                })
                            }
                        }
                        // the connect button registers in this render pass.
                        ArcButton("Save and Connect", id: "storage-connect",
                                  class: .primaryBtn,
                                  disabled: !canConnect,
                                  extraAttributes: controlAttributes(id: "storage-connect", event: .click, outcome: { _ in
                                      let ok = await self.connectStagedStorage()
                                      if !ok {
                                          _ = await self.hint("Pick a different storage medium first — Save and Connect needs a change.")
                                          return .refresh
                                      }
                                      return .refresh
                                  }))
                    }
                    if let st = stagedStorage {
                        SetHint {
                            Text("Selected: ")
                            Strong(mediumLabel(st))
                            Text(" — not connected yet. Press ")
                            Strong("Save and Connect")
                            Text(".")
                        }
                        .attribute("style", "margin:2px 0 0 0")
                    }
                }
            }
            DetailCard {
                Heading("Tessera storages", level: .h3)
                    .attribute("style", "margin:0 0 6px")
                DetailSub {
                    Text("Connections to different Tessera relays (signed NOSTR event stores). A connection must be complete (IP, port, public key, client private key) before it can be picked and connected to.")
                }
                .attribute("style", "margin-bottom:10px")
                if connections.isEmpty {
                    EmptyHint { Text("No tessera storages configured.") }
                } else {
                    for conn in connections {
                        // the two button wrappers carry different modifier
                        // types, and this function's builder is already wide;
                        // one erased value is the documented shape here.
                        ErasedViews([McRow {
                            McName {
                                Text("\(conn.name) ")
                                if !effectiveFile && effectiveMedium == conn.id {
                                    McBadge { Text("connected") }
                                }
                                if stagedStorage == conn.id {
                                    McBadge { Text("selected") }
                                }
                            }
                            McModel {
                                Text("\(conn.endpointLabel) · app \(conn.application)")
                                incomplete(conn)
                            }
                            Div(class: .storageRowActions) {
                                Div {
                                    ArcButton("Edit", id: "storage-edit-\(enc(conn.id))",
                                              class: ClassName(.ghostBtn, .btnSm))
                                }
                                .wire("storage-edit")
                                Div {
                                    ArcButton("Remove", id: "storage-del-\(enc(conn.id))",
                                              class: ClassName(.dangerBtn, .btnSm))
                                }
                                .wire("storage-del")
                            }
                        }])
                    }
                }
                storageConnForm(connections: connections)
            }
            .margin(.top, .three)
            DetailCard {
                SettingRow {
                    Text("Mixture of Agents")
                    Small {
                        Text("Fan out reference-model advice before the main call. Reference models come from the model routing table; without them this does nothing.")
                    }
                } control: {
                    ArcSwitch(id: "set-moa", on: arcConfig.moa.enabled,
                              extraAttributes: controlAttributes(id: "set-moa", event: .change, outcome: { event in
                                  let on = event.checked == true
                                  await self.setMoaEnabled(on)
                                  _ = await self.hint(on
                                      ? "Mixture of Agents enabled — reference models must be configured in the model routing table."
                                      : "Mixture of Agents disabled.")
                                  return .refresh
                              }))
                }
            }
            .margin(.top, .three)
        }
    }

    /// the saved-connection form: the `sc-*` field names are the submit payload
    /// keys the engine's form extractor builds, so they must not drift.
    private func storageConnForm(connections: [TesseraStorageConnection]) -> some WebUI.View {
        let se = storageEdit
        return Form(method: nil, id: "storage-conn-form", class: ClassName(.formGrid, .formSep)) {
            Input(field: "storage-edit-id", type: .hidden,
                  value: se?.id ?? "",
                  attributes: [("data-component-id", "storage-edit-id")])
            FormGrid3 {
                WebUIField(label: "Name", controlID: "sc-name") {
                    Input(field: "sc-name", placeholder: "Home relay",
                          type: nil, value: se?.name ?? "",
                          attributes: [("data-component-id", "sc-name"), ("autocomplete", "off")])
                }
                WebUIField(label: "Server IP / host", controlID: "sc-ip") {
                    Input(field: "sc-ip", placeholder: "10.0.0.1",
                          type: nil, value: se?.serverIP ?? "",
                          attributes: [("data-component-id", "sc-ip"), ("autocomplete", "off")])
                }
                WebUIField(label: "Port", controlID: "sc-port") {
                    Input(field: "sc-port", placeholder: "51820",
                          type: .number, value: se.map { String($0.serverPort) } ?? "",
                          attributes: [("data-component-id", "sc-port"),
                                       ("autocomplete", "off"),
                                       ("min", "1"), ("max", "65535")])
                        .behavior(NumberClamp(min: 1, max: 65535))
                }
            }
            WebUIField(label: "Application id", controlID: "sc-app") {
                Input(field: "sc-app", placeholder: "1",
                      type: .number, value: se.map { String($0.application) } ?? "",
                      attributes: [("data-component-id", "sc-app"),
                                   ("min", "0"), ("max", "65535")])
                    .behavior(NumberClamp(min: 0, max: 65535))
            }
            FormGrid2 {
                WebUIField(label: "Server public key", controlID: "sc-pub") {
                    Input(field: "sc-pub", placeholder: "base64 (32 bytes)",
                          type: nil, value: se?.serverPublicKey ?? "",
                          attributes: [("data-component-id", "sc-pub"), ("autocomplete", "off")])
                }
                WebUIField(label: "Client private key", controlID: "sc-priv") {
                    // a private key is never a password-manager login: this input
                    // opts out of autofill (pinned).
                    Input(field: "sc-priv", placeholder: "base64 (32 bytes)",
                          type: .password, value: se?.myPrivateKey ?? "",
                          attributes: [("data-component-id", "sc-priv"),
                                       ("autocomplete", "new-password")])
                }
            }
            Div(class: ClassName(.rowActionsMain, .rowActionsFlush)) {
                ArcButton(se == nil ? "Add storage" : "Update storage",
                          class: .primaryBtn, type: .submit)
                if se != nil {
                    ArcButton("Cancel", id: "storage-cancel-edit",
                              component: "storage-cancel-edit", class: ClassName(.ghostBtn, .btnSm))
                }
            }
        }
        // the form registers its submit boundary in this render pass; the
        // `sc-*` field names still key the submit payload.
        .control(id: "storage-conn-form", on: .submit, perform: { event in
            let editID = (event.string("storage-edit-id") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (event.string("sc-name") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let ip = (event.string("sc-ip") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let port = Int((event.string("sc-port") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            let appid = UInt16(event.string("sc-app")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 1
            let pub = (event.string("sc-pub") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let priv = (event.string("sc-priv") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let ok = await self.saveStorageConnection(
                id: editID.isEmpty ? nil : editID,
                name: name, serverIP: ip, serverPort: port,
                application: appid, serverPublicKey: pub, myPrivateKey: priv)
            if ok {
                await self.clearStorageForm()
                _ = await self.hint("Tessera storage saved — pick it above and press Save and Connect to use it.", kind: "success")
            } else {
                _ = await self.hint("Check the storage name, IP and port (1–65535).")
            }
            return .refresh
        })
    }

    /// One line at the top of Settings naming the policy values the environment
    /// supplied, so a control that edits the configuration file does not look
    /// broken when the environment keeps winning.
    ///
    /// A conditional **inside** the settings view. It must never become a
    /// conditional child of `appShell()`'s top-level `Div`: that shape crashes
    /// the daemon at first render inside `AttributeContribution.decorate`
    /// (no-webui 2.0.0, plan §8.0) while the same tree renders fine in tests.
    /// The list is stored state, refreshed at boot and by `refreshConfig()`, so
    /// this builder stays synchronous like the rest of the settings sections.
    private func environmentOverrideNote() -> some WebUI.View {
        Group {
            if !environmentOverrides.isEmpty {
                Div(class: ClassName(.setHint, .setWarn)) {
                    Text("Set by the environment — change the environment to change these: \(Self.listedNames(environmentOverrides)).")
                }
                .margin(.bottom, .three)
            }
        }
    }

    func settingsMain() -> some WebUI.View {
        MainView {
            Div(id: "main-scroll", class: ClassName(.mainScroll, .settingsWrap)) {
                environmentOverrideNote()
                settingsAppearanceSection()
                settingsPreferencesSection()
                settingsAssistanceSection()
                agentLimitsSection()
                storageSettingsHTML()
                settingsToolPolicySection()
                settingsToolPluginsSection()
                settingsMCPSection()
                settingsSidebarPluginsSection()
                settingsAboutSection()
            }
            .data("scroll-key", "main-scroll")
            // 2.6.0 scrollspy: the sections this container holds are the
            // watched ones; the engine marks the matching `a[href="#id"]` with
            // `aria-current` on scroll and after every patch.
            .behavior(Scrollspy())
        }
    }

    // MARK: - settings · appearance

    private func settingsAppearanceSection() -> some WebUI.View {
        let themeDefs: [(key: String, label: String, icon: IconName, preview: String)] = [
            ("light", "Light", .sun,
             "background:#FFFFFF;border:1px solid rgba(0,0,0,0.14)"),
            ("dark", "Dark", .moon,
             "background:#0D1117;border:1px solid rgba(255,255,255,0.10)"),
            ("system", "System", .monitor,
             "background:linear-gradient(100deg,#FFFFFF 0%,#8B8B93 52%,#15151A 100%);border:1px solid rgba(0,0,0,0.12)"),
        ]
        let actOpts: [(String, String)] = [
            ("compact_worklog", "Compact Worklog"),
            ("transparent_stream", "Transparent Stream"),
            ("hide_all_activity", "Final answer only"),
        ]
        var tabDefs: [(key: String, label: String)] = [
            ("skills", "Skills"), ("profiles", "Profiles"), ("tools", "Tools"),
            ("workspaces", "Workspace"), ("kanban", "Kanban"), ("memory", "Memory"),
            ("insights", "Insights"), ("logs", "Logs"), ("tasks", "Tasks"), ("todos", "Todos"),
        ]
        for id in pluginTabs.keys.sorted() {
            if let tab = pluginTabs[id] {
                tabDefs.append((id, tab.title))
            }
        }
        // Chips follow the canonical sidebar order; state = hidden set.
        let chipKeys = settings.sidebarTabs.filter { key in tabDefs.contains { $0.key == key } }
            + tabDefs.map(\.key).filter { key in !settings.sidebarTabs.contains(key) }

        return SetSection(id: "appearance") {
            Heading("Appearance", level: .h2)
            DetailCard {
                Div(class: ClassName(.setRow, .setRowStack)) {
                    Div(class: .setLabel) {
                        Text("Theme")
                        Small("Light, dark, or follow the system.")
                    }
                    Div(class: .thmGrid) {
                        for t in themeDefs {
                            let active = settings.theme == t.key
                            // UX-08: `aria-pressed` IS the selected contract (no-webui
                            // 2.17.0) — the server renders it, the engine reconciles it
                            // on boot and on every press, and the sheet paints
                            // `.theme-pick-btn[aria-pressed="true"]`. There is no
                            // server-only class left to mirror.
                            ErasedViews([ArcButton(id: "thm-\(t.key)",
                                      class: ClassName(.themePickBtn)) {
                                Span(class: .thmPreview) {
                                    Span(class: .thmIc) { WebUIIcon(t.icon, size: .medium) }
                                }
                                .attribute("style", t.preview)
                                Span(class: .thmLabel) { Text(t.label) }
                            }
                            .data("theme-choice", t.key)
                            .title(t.label)
                            .aria(.pressed(active ? .yes : .no))])
                        }
                    }
                    // the theme grid registers its boundary in this render pass;
                    // the cards keep dispatching on `targetId`.
                    .control(id: "theme-pick", perform: { event in
                        guard let tid = event.string("targetId"), tid.hasPrefix("thm-") else { return .fragments([]) }
                        let theme = String(tid.dropFirst("thm-".count))
                        await self.setTheme(theme)
                        _ = await self.hint("Theme set to \(theme).")
                        return .refresh
                    })
                }
                Div(class: ClassName(.setRow, .setRowStack)) {
                    Div(class: .setLabel) {
                        Text("Text size")
                        Small("Chat content, session names, workspace files, and memory text.")
                    }
                    Div(class: .fszGrid) {
                        for s in ThemeSize.allCases {
                            let active = settings.textSize == s.rawValue
                            ArcButton(id: "fsz-\(s.rawValue)",
                                      class: ClassName("font-size-pick-btn\(active ? " active" : "")")) {
                                Span(class: .fszPreview) { Text("Aa") }
                                    .attribute("style", "font-size:\(s.previewPx)")
                                Span(class: .fszLabel) { Text(s.label) }
                            }
                            .title(s.label)
                            .aria(.pressed(active ? .yes : .no))
                        }
                    }
                    // the size grid registers its boundary in this render pass.
                    .control(id: "font-size-pick", perform: { event in
                        guard let tid = event.string("targetId"), tid.hasPrefix("fsz-") else { return .fragments([]) }
                        let size = String(tid.dropFirst("fsz-".count))
                        await self.setTextSize(size)
                        // UX-22: apply text-size to the live page without a reload. The door's
                        // render is the whole `#app` shell, which carries `data-size`
                        // (Views.swift:75) — the live page changes in the same tick as the hint.
                        _ = await self.hint("Text size updated.")
                        return .refresh
                    })
                }
                Div(class: ClassName(.setRow, .setRowStack)) {
                    Div(class: .setLabel) {
                        Text("Color scheme")
                        Small("Full palette for the interface.")
                    }
                    // the scheme grid renders from the catalog: identity — id, label,
                    // swatch — comes from the providers themselves, so the picker cannot
                    // list a scheme the sheet does not carry, and adding one is a single
                    // declaration. `swatch[0]` is the accent (the tile's border), the
                    // rest are the preview dots.
                    Div(class: .schemeGrid) {
                        for entry in ArcThemeCatalog.entries {
                            let active = settings.colorScheme == entry.id
                            let accent = entry.swatch.first ?? ""
                            ErasedViews([ArcButton(id: "scheme-\(enc(entry.id))",
                                      class: ClassName("scheme-tile\(active ? " active" : "")")) {
                                Span(class: .schemeDots) {
                                    for d in entry.swatch.dropFirst() {
                                        Span(class: .schemeDot) {}
                                            .attribute("style", "background:\(d)")
                                    }
                                }
                                Span(class: .schemeName) { Text(entry.label) }
                            }
                            .data("scheme-choice", entry.id)
                            .title(entry.label)
                            .aria(.pressed(active ? .yes : .no))
                            .attribute("style", "--sw-accent:\(accent)")])
                        }
                    }
                    // the scheme grid registers its boundary in this render pass.
                    .control(id: "scheme-pick", perform: { event in
                        guard let tid = event.string("targetId"), tid.hasPrefix("scheme-") else { return .fragments([]) }
                        if let name = dec(String(tid.dropFirst("scheme-".count))) {
                            await self.setColorScheme(name)
                        }
                        return .refresh
                    })
                }
                SettingRow {
                    Text("Show conversation outline")
                    Small("Adds a floating button to the chat view that lists your sent messages; clicking one jumps to it.")
                } control: {
                    ArcSwitch(id: "set-showoutline", on: settings.showConversationOutline,
                              extraAttributes: controlAttributes(id: "set-showoutline", event: .change, outcome: { event in
                                  await self.setShowConversationOutline(event.checked == true)
                                  return .refresh
                              }))
                }
                SettingRow {
                    Text("Activity display")
                    Small("How thinking and tool activity appear in chats.")
                } control: {
                    Div(class: .bubbleOpts) {
                        for (mode, label) in actOpts {
                            let active = settings.activityDisplay == mode
                            ArcButton(label, id: "actdisp-\(mode)",
                                      class: ClassName("bubble-opt\(active ? " active" : "")"))
                                .aria(.pressed(active ? .yes : .no))
                        }
                    }
                    // the mode chips register their boundary in this render pass.
                    .control(id: "activity-display", perform: { event in
                        guard let tid = event.string("targetId"), tid.hasPrefix("actdisp-") else { return .fragments([]) }
                        let mode = String(tid.dropFirst("actdisp-".count))
                        await self.setActivityDisplay(mode)
                        _ = await self.hint("Activity display set to \(mode.replacingOccurrences(of: "_", with: " "))")
                        return .refresh
                    })
                }
                Div(class: ClassName(.setRow, .setRowStackLg)) {
                    Div(class: .setLabel) { Text("Sidebar tabs") }
                    Div(class: .sideTabChips) {
                        for key in chipKeys {
                            let label = tabDefs.first { $0.key == key }?.label ?? key
                            let on = !settings.hiddenSidebarTabs.contains(key)
                            // UX-13: real buttons (keyboard-operable) with a visible
                            // pressed state; the off chip is dimmed and labels itself "Hidden".
                            ErasedViews([ArcButton(id: "st-\(enc(key))",
                                      class: ClassName("side-tab-chip\(on ? " on" : " off")")) {
                                Span { Text(label) }
                                if !on {
                                    Emphasis("Hidden").addClass(.chipHint)
                                }
                            }
                            .value("st-\(enc(key))")
                            .aria(.pressed(on ? .yes : .no))
                            .data("no-restore", "")
                            .attribute("draggable", "true")])
                        }
                    }
                    .wire("side-tab-chips")
                    // 2.6.0 reorder: the engine moves the chip node and writes
                    // the new child-id order into #sidebar-tab-order, then
                    // dispatches `change` on it (the existing wire).
                    .behavior(Reorder(inputID: "sidebar-tab-order"))
                    Input(id: "sidebar-tab-order", type: .hidden,
                          value: settings.sidebarTabs.joined(separator: ","),
                          attributes: [("data-component-id", "sidebar-tab-order"),
                                       ("data-event", "change")])
                    SetHint {
                        Text("Choose which tabs appear in the sidebar and rail. Drag chips to reorder them. Chat and Settings are always visible.")
                    }
                }
            }
        }
    }

    // MARK: - settings · preferences

    private func settingsPreferencesSection() -> some WebUI.View {
        let levels = ["off", "low", "medium", "high", "max"]
        return SetSection(id: "preferences") {
            Heading("Preferences", level: .h2)
            DetailCard(class: .cardLead) {
                SettingRow {
                    Text("Default thinking level")
                    Small("Applied to new chats; per-chat override in the composer.")
                } control: {
                    Select(id: "set-think",
                           options: levels.map { SelectOption(value: $0, label: $0.capitalized) },
                           selected: settings.thinkingLevel)
                        // the select registers in this render pass.
                        .control(id: "set-think", on: .change, perform: { event in
                            await self.setDefaultThinking(event.string("value") ?? "medium")
                            _ = await self.hint("Default thinking level updated.")
                            return .refresh
                        })
                }
            }
            DetailCard(class: .cardStack) {
                Heading("Chat", level: .h3, class: .cardH3)
                SettingRow {
                    Text("Show token usage")
                    Small {
                        Text("Displays input/output token count below each assistant reply. Also toggled with ")
                        InlineCode("/usage")
                        Text(".")
                    }
                } control: {
                    ArcSwitch(id: "set-showtokens", on: settings.showTokenUsage,
                              extraAttributes: controlAttributes(id: "set-showtokens", event: .change, outcome: { event in
                                  await self.setShowTokenUsage(event.checked == true)
                                  return .refresh
                              }))
                }
                SettingRow {
                    Text("Show token speed (TPS)")
                    Small("Displays tokens per second in assistant message headers while streaming and after a response completes. Off by default.")
                } control: {
                    ArcSwitch(id: "set-showtps", on: settings.showTps,
                              extraAttributes: controlAttributes(id: "set-showtps", event: .change, outcome: { event in
                                  await self.setShowTps(event.checked == true)
                                  return .refresh
                              }))
                }
                SettingRow {
                    Text("Pinned conversations limit")
                    Small("Maximum number of active conversations that can be pinned in the sidebar. Default is 3.")
                } control: {
                    Input(id: "set-pinlimit", type: .number,
                          value: "\(settings.pinnedSessionsLimit)",
                          attributes: [("data-component-id", "set-pinlimit"),
                                       ("data-event", "change"),
                                       ("min", "1"), ("max", "99"), ("step", "1"),
                                       ("class", "num-input")])
                        // the input already carries the routing pair; the render
                        // pass supplies the registration those attributes name.
                        .control(id: "set-pinlimit", on: .change, perform: { event in
                            let n = Int(event.string("value") ?? "") ?? 3
                            await self.setPinnedSessionsLimit(n)
                            return .refresh
                        })
                        .behavior(NumberClamp(min: 1, max: 99))
                }
            }
            DetailCard {
                Heading("Model configurations", level: .h3, class: .cardH3)
                Div(class: ClassName(.detailSub, .cardSub)) {
                    Text("Add, edit, or remove the model configurations available in every chat's config selector.")
                }
                Div {
                    if settings.modelConfigs.isEmpty {
                        EmptyHint { Text("No model configurations.") }
                    } else {
                        for c in settings.modelConfigs {
                            let encName = enc(c.name)
                            McRow {
                                McName {
                                    Text("\(c.name) ")
                                    if c.name == settings.activeConfig {
                                        McBadge { Text("active") }
                                    }
                                }
                                McModel { Text("\(c.model) · \(c.endpointAuthority)") }
                                Div(class: ClassName(.rowActionsMain, .rowActionsFlush)) {
                                    ArcButton("Edit", id: "mc-edit-\(encName)",
                                              class: ClassName(.ghostBtn, .btnSm))
                                    ArcButton("Share encoded", id: "mc-share-\(encName)",
                                              class: ClassName(.ghostBtn, .btnSm))
                                    ArcButton("Remove", id: "mc-del-\(encName)",
                                              class: ClassName(.dangerBtn, .btnSm))
                                }
                            }
                        }
                    }
                }
                .wire("modelcfg-list")
                ArcButton("Import encoded", id: "mc-share-import",
                          component: "modelcfg-list",
                          class: ClassName(.ghostBtn, .btnSm))
                configShareReveal()
                configShareImportPanel()
                modelConfigForm()
            }
            DetailCard(class: .cardStack) {
                Heading("Main model", level: .h3, class: .cardH3)
                Div(class: ClassName(.detailSub, .cardSub)) {
                    Text("The model used for new chats by default. Picked from the Model configurations above.")
                }
                Div(class: ClassName(.setRow, .setRowStackLg)) {
                    mainModelDropdown()
                }
            }
            DetailCard(class: .cardStack) {
                Heading("Auxiliary models", level: .h3, class: .cardH3)
                Div(class: ClassName(.detailSub, .cardSub)) {
                    Text("Auxiliary tasks (vision, compression, approval, titles, …) use a dedicated model chosen below. Empty overrides fall back to the chat's main model.")
                }
                Div(class: .auxList) {
                    for task in AuxiliaryTask.allCases {
                        ErasedViews([auxiliaryRow(task)])
                    }
                }
            }
        }
    }

    /// The revealed share: passphrase and blob, each with a copy control.
    ///
    /// Rendered only while ``AppState/configShare`` is set, which is transient —
    /// clearing it removes the panel and the secret with it. The out-of-band
    /// warning is not decoration: the encryption is only meaningful if the
    /// passphrase travels separately from the blob, and a user who pastes both
    /// into one message has protected nothing.
    @ElementBuilder
    func configShareReveal() -> some WebUI.View {
        Group {
            if let share = configShare {
            DetailCard(class: .cardStack) {
                Heading("Share \(share.presetName)", level: .h3, class: .cardH3)
                Div(class: ClassName(.detailSub, .cardSub)) {
                    Text("Send the encoded configuration to another arc instance, then give the passphrase out of band.")
                }
                Div(class: .shareBlock) {
                    Div(class: .shareRow) {
                        Span(class: .shareLabel) { Text("Passphrase") }
                        Div(class: .shareValue) {
                            InlineCode(share.passphrase)
                        }
                        ArcButton(id: "mc-share-copy-pass", component: nil,
                                  class: ClassName(.ghostBtn, .btnSm),
                                  extraAttributes: Clipboard(text: share.passphrase).attribute().attributeText) {
                            Text("Copy")
                        }
                    }
                    Div(class: .shareRow) {
                        Span(class: .shareLabel) { Text("Encoded") }
                        Div(class: .shareValue) {
                            Input(field: "mc-share-blob", placeholder: "",
                                  type: .text,
                                  value: share.blob,
                                  attributes: [("readonly", ""),
                                               ("autocomplete", "off"),
                                               ("spellcheck", "false")])
                        }
                        ArcButton(id: "mc-share-copy-blob", component: nil,
                                  class: ClassName(.ghostBtn, .btnSm),
                                  extraAttributes: Clipboard(text: share.blob).attribute().attributeText) {
                            Text("Copy")
                        }
                    }
                }
                Div(class: .shareWarn) {
                    Text("This blob contains the API key for this configuration. The passphrase must be shared separately — sending both in the same message leaves it readable to anyone in that channel.")
                }
                Div(class: ClassName(.rowActionsMain, .rowActionsFlush)) {
                    ArcButton("Done", id: "mc-share-done",
                              component: "modelcfg-list",
                              class: ClassName(.ghostBtn, .btnSm))
                }
            }
        }
        }
    }

    /// The import panel: paste a blob, type the passphrase, unlock, review, commit.
    ///
    /// Three states share one card so the user never loses the pasted values:
    /// the form, the error line, and — once the passphrase verified — a preview
    /// of exactly what would be added.
    @ElementBuilder
    func configShareImportPanel() -> some WebUI.View {
        Group {
            if let pending = pendingConfigShare {
            DetailCard(class: .cardStack) {
                Heading("Import an encoded configuration", level: .h3, class: .cardH3)
                Div(class: ClassName(.detailSub, .cardSub)) {
                    Text("Paste an arc1e. blob and the passphrase that came with it.")
                }
                Form(method: nil, id: "modelcfg-import-form", class: ClassName(.formGrid, .formSep)) {
                    WebUIField(label: "Encoded configuration", controlID: "mci-blob") {
                        Input(field: "mci-blob",
                              placeholder: "arc1e.…",
                              type: .text,
                              value: pending.blob,
                              attributes: [("autocomplete", "off"), ("spellcheck", "false")])
                    }
                    WebUIField(label: "Passphrase", controlID: "mci-pass") {
                        Input(field: "mci-pass",
                              placeholder: "the passphrase that came with the blob",
                              type: .text,
                              value: pending.passphrase,
                              attributes: [("autocomplete", "off"), ("spellcheck", "false")])
                    }
                    if let error = pending.error {
                        Small(error)
                    }
                    Div(class: ClassName(.rowActionsMain, .rowActionsFlush)) {
                        ArcButton("Unlock", class: .primaryBtn, type: .submit)
                        ArcButton("Cancel", id: "mci-cancel", component: "modelcfg-list",
                                  class: ClassName(.ghostBtn, .btnSm))
                    }
                }
                .data("component-id", "modelcfg-import-form")

                if let opened = pending.opened {
                    configSharePreview(opened)
                }
            }
            }
        }
    }

    /// What the unlocked blob would add, and the button that commits it.
    @ElementBuilder
    func configSharePreview(_ opened: ConfigSharePayload) -> some WebUI.View {
        let p = opened.preset
        Group {
        Div(class: .shareBlock) {
            Div(class: .shareRow) {
                Span(class: .shareLabel) { Text("Name") }
                Div(class: .shareValue) { InlineCode(p.name) }
            }
            Div(class: .shareRow) {
                Span(class: .shareLabel) { Text("Model") }
                Div(class: .shareValue) { Text("\(p.model) · \(p.provider)") }
            }
            Div(class: .shareRow) {
                Span(class: .shareLabel) { Text("Endpoint") }
                Div(class: .shareValue) { InlineCode(p.baseURL) }
            }
            Div(class: .shareRow) {
                Span(class: .shareLabel) { Text("API key") }
                Div(class: .shareValue) {
                    // never re-render the key itself: the presence of one is all
                    // the user needs to know, and a rendered secret travels in a
                    // patch frame.
                    Text(p.apiKey.isEmpty ? "none included" : "included")
                }
            }
            if let contextLength = p.contextLength {
                Div(class: .shareRow) {
                    Span(class: .shareLabel) { Text("Context") }
                    Div(class: .shareValue) { Text(String(contextLength)) }
                }
            }
        }
        Div(class: .shareWarn) {
            Text("Importing adds this as a new configuration. An existing configuration with the same name is kept; the import gets a numbered name instead.")
        }
        Div(class: ClassName(.rowActionsMain, .rowActionsFlush)) {
            ArcButton("Add configuration", id: "mci-commit", component: "modelcfg-list",
                      class: .primaryBtn)
        }
        }
    }

    private func modelConfigAddForm() -> some WebUI.View {
        Form(method: nil, id: "modelcfg-add-form", class: ClassName(.formGrid, .formSep)) {
            FormGrid3 {
                WebUIField(label: "Name", controlID: "mc-name") {
                    Input(field: "mc-name", placeholder: "deepseek-v4-flash",
                          type: nil,
                          attributes: [("data-component-id", "mc-name"),
                                       ("autocomplete", "off"), ("spellcheck", "false")])
                }
                WebUIField(label: "Model", controlID: "mc-model") {
                    Input(field: "mc-model", placeholder: "deepseek-v4-flash",
                          type: nil,
                          attributes: [("data-component-id", "mc-model"),
                                       ("autocomplete", "off"), ("spellcheck", "false")])
                }
                WebUIField(label: "Provider", controlID: "mc-provider") {
                    Input(field: "mc-provider", placeholder: "custom",
                          type: nil,
                          attributes: [("data-component-id", "mc-provider"),
                                       ("autocomplete", "off"), ("spellcheck", "false")])
                }
            }
            WebUIField(label: "Base URL", controlID: "mc-baseurl") {
                Input(field: "mc-baseurl",
                      placeholder: "https://api.openai.com/v1", type: nil,
                      attributes: [("data-component-id", "mc-baseurl"),
                                   ("autocomplete", "off"), ("spellcheck", "false")])
            }
            FormGrid2 {
                WebUIField(label: "API key (optional)", controlID: "mc-apikey") {
                    Input(field: "mc-apikey", placeholder: "sk-…",
                          type: .password,
                          attributes: [("data-component-id", "mc-apikey"),
                                       ("autocomplete", "new-password"),
                                       ("spellcheck", "false")])
                }
                WebUIField(label: "Context length (optional)", controlID: "mc-ctx") {
                    Input(field: "mc-ctx", placeholder: "128000",
                          type: .text,
                          attributes: [("data-component-id", "mc-ctx"),
                                       ("autocomplete", "off")])
                }
                WebUIField(label: "Max output tokens (optional)", controlID: "mc-maxtok") {
                    Input(field: "mc-maxtok", placeholder: "32768",
                          type: .text,
                          attributes: [("data-component-id", "mc-maxtok"),
                                       ("autocomplete", "off")])
                }
                WebUIField(label: "Compress at (optional)", controlID: "mc-budget") {
                    Input(field: "mc-budget", placeholder: "e.g. 32000",
                          type: .text,
                          attributes: [("data-component-id", "mc-budget"),
                                       ("autocomplete", "off")])
                }
                Div {
                    Label("Reasoning effort", for: "mc-effort")
                    Select(field: "mc-effort",
                           options: AppState.effortOptions, selected: "")
                        .data("component-id", "mc-effort")
                }
            }
            Div(class: ClassName(.rowActionsMain, .rowActionsFlush)) {
                ArcButton("Add configuration", class: .primaryBtn, type: .submit)
            }
        }
        .data("component-id", "modelcfg-add-form")
    }

    /// the auxiliary editor's boundary, shared by the editor footer and each
    /// summary row (both carry `aux-edit`). It used to be one boot registration;
    /// registration is id-keyed, so each render site installs this one body.
    private func auxEditBoundary(_ event: EventData) async -> HandlerOutcome {
        guard let tid = event.string("targetId") else { return .fragments([]) }
        if tid.hasPrefix("aux-edit-") {
            await setAuxEditing(String(tid.dropFirst("aux-edit-".count)))
            return .refresh
        }
        if tid.hasPrefix("aux-cancel-") {
            await setAuxEditing(nil)
            return .refresh
        }
        if tid.hasPrefix("aux-reset-") {
            let key = String(tid.dropFirst("aux-reset-".count))
            if let task = AuxiliaryTask(configKey: key) {
                await clearAuxOverride(task: task)
            }
            await setAuxEditing(nil)
            return .refresh
        }
        return .fragments([])
    }

    /// The section's form slot: the edit form while one configuration is being
    /// edited, the add form otherwise. Only one of them is ever on the page.
    private func modelConfigForm() -> some WebUI.View {
        Group {
            if let name = editingModelConfig,
               let preset = settings.modelConfigs.first(where: { $0.name == name }) {
                modelConfigEditForm(preset)
            } else {
                modelConfigAddForm()
            }
        }
    }

    /// The in-place editor for one configuration.
    ///
    /// A managed configuration's name is read-only: the main configuration owns
    /// that record and the boot reconciler keeps its name equal to the model, so
    /// accepting a different label here would be undone at the next start. The
    /// key field starts empty — the stored secret is never rendered, only
    /// described by its placeholder — and a blank field means "keep it".
    private func modelConfigEditForm(_ preset: ModelConfigPreset) -> some WebUI.View {
        let managed = ConfigModelReconciler.manages(preset)
        let keyPlaceholder: String
        if stagedModelConfigAPIKey != nil {
            keyPlaceholder = "a new key is staged — leave blank to keep it"
        } else if !preset.apiKey.isEmpty {
            keyPlaceholder = "stored — leave blank to keep it"
        } else {
            keyPlaceholder = "sk-…"
        }
        let nameAttributes: [(String, String)] = managed
            ? [("readonly", ""), ("autocomplete", "off"), ("spellcheck", "false")]
            : [("autocomplete", "off"), ("spellcheck", "false")]
        return Form(method: nil, id: "modelcfg-edit-form", class: ClassName(.formGrid, .formSep)) {
            DetailSub {
                Text("Editing ")
                InlineCode(preset.name)
                if managed {
                    Text(" — the main configuration. Its name follows the model, and saving also updates arc's default model.")
                } else {
                    Text(" — saving applies the change to every chat that uses it.")
                }
            }
            FormGrid3 {
                WebUIField(label: "Name", controlID: "mce-name") {
                    Input(field: "mce-name", placeholder: preset.name,
                          type: nil,
                          value: formValues["mce-name", default: preset.name],
                          attributes: nameAttributes)
                    Small(managed
                          ? "The name follows the model."
                          : "How the configuration appears in every picker.")
                }
                WebUIField(label: "Model", controlID: "mce-model") {
                    Input(field: "mce-model", placeholder: "deepseek-v4-flash",
                          type: nil,
                          value: formValues["mce-model", default: preset.model],
                          attributes: [("autocomplete", "off"), ("spellcheck", "false")])
                }
                WebUIField(label: "Provider", controlID: "mce-provider") {
                    Input(field: "mce-provider", placeholder: "custom",
                          type: nil,
                          value: formValues["mce-provider", default: preset.provider],
                          attributes: [("autocomplete", "off"), ("spellcheck", "false")])
                }
            }
            WebUIField(label: "Base URL", controlID: "mce-baseurl") {
                Input(field: "mce-baseurl",
                      placeholder: "https://api.openai.com/v1", type: nil,
                      value: formValues["mce-baseurl", default: preset.baseURL],
                      attributes: [("autocomplete", "off"), ("spellcheck", "false")])
            }
            FormGrid2 {
                WebUIField(label: "API key (optional)", controlID: "mce-apikey") {
                    Input(field: "mce-apikey", placeholder: keyPlaceholder,
                          type: .password,
                          value: "",
                          attributes: [("autocomplete", "new-password"),
                                       ("spellcheck", "false")])
                    if !preset.apiKey.isEmpty {
                        FieldLabel(class: .auxField) {
                            Input(field: "mce-clear-key", type: .checkbox, value: "1",
                                  attributes: formValues["mce-clear-key"] != nil
                                    ? [("checked", "")] : [])
                            Text(" Remove the stored key")
                        }
                    }
                }
                WebUIField(label: "Context length (optional)", controlID: "mce-ctx") {
                    Input(field: "mce-ctx", placeholder: "128000",
                          type: .text,
                          value: formValues["mce-ctx", default: preset.contextLength.map(String.init) ?? ""],
                          attributes: [("autocomplete", "off")])
                }
                WebUIField(label: "Max output tokens (optional)", controlID: "mce-maxtok") {
                    Input(field: "mce-maxtok", placeholder: "32768",
                          type: .text,
                          value: formValues["mce-maxtok", default: preset.maxOutputTokens.map(String.init) ?? ""],
                          attributes: [("autocomplete", "off")])
                }
                WebUIField(label: "Compress at (optional)", controlID: "mce-budget") {
                    Input(field: "mce-budget", placeholder: "e.g. 32000",
                          type: .text,
                          value: formValues["mce-budget", default: preset.compressionBudget.map(String.init) ?? ""],
                          attributes: [("autocomplete", "off")])
                    Small("Auto-compress once the chat exceeds this many tokens.")
                }
            }
            Div(class: ClassName(.rowActionsMain, .rowActionsFlush)) {
                ArcButton("Save changes", class: .primaryBtn, type: .submit)
                ArcButton("Cancel", id: "mc-edit-cancel", component: "mc-edit-cancel",
                          class: .ghostBtn)
            }
        }
        .data("component-id", "modelcfg-edit-form")
    }

    /// one auxiliary task: either the inline editor (when it is the task being
    /// edited) or its summary row. the summary text is the five-way fallback the
    /// overrides allow, and `Main model` when nothing is set.
    private func auxiliaryRow(_ task: AuxiliaryTask) -> some WebUI.View {
        Group {
            if auxEditingTask == task.key {
                auxiliaryEditingHTML(task)
            } else {
                auxiliarySummaryHTML(task)
            }
        }
    }

    /// the inline editor for one auxiliary task. a plain function body, so
    /// the staging fallbacks stay ordinary `if`s outside the builder.
    private func auxiliaryEditingHTML(_ task: AuxiliaryTask) -> some WebUI.View {
        let ov = arcConfig.auxiliary.override(for: task)
        let has = ov?.isSet == true
        let stagedName = auxStagedConfig[task.key] ?? auxOverrideConfigName(ov) ?? ""
        let stagedKnown = settings.modelConfigs.contains { $0.name == stagedName }
        let triggerLabel: String
        if stagedName.isEmpty || !stagedKnown {
            triggerLabel = "Main model (auto)"
        } else {
            triggerLabel = stagedName
        }
        return Group {
            Div(class: .auxEditing) {
                Form(method: nil, id: "aux-form-\(task.key)") {
                    Div(class: .auxFields) {
                        Input(name: "aux-task", type: .hidden, value: task.key)
                        FieldLabel(class: .auxField) {
                            Text("Model configuration")
                            Dd {
                                WebUIDropdown(isOpen: auxConfigPickerOpen) {
                                    ArcButton(id: "auxmc-toggle-\(task.key)",
                                              class: .ddTrigger,
                                              extraAttributes: controlAttributes(id: "auxmc-toggle", event: .click, outcome: { _ in
                                                  await self.setAuxConfigPickerOpen(!(await self.auxConfigPickerOpen))
                                                  return .refresh
                                              })) {
                                        DdTriggerLabel { Text(triggerLabel) }
                                        WebUIIcon(.chevronDown, size: .small)
                                    }
                                    .title("Auxiliary model configuration")
                                } panel: {
                                    // only `isOpen` goes to the component: this trigger
                                    // is the boundary, and `id:`/`onSelect:` here are
                                    // register-only (a second handler for the same id).
                                    //
                                    // the panel carries no routing attributes of its own,
                                    // so the picker's wire rides one plain wrapper inside it
                                    // and the rows keep dispatching on `targetId`.
                                    Div {
                                        DdList {
                                            ddRow(id: "auxmc-main-\(task.key)") {
                                                DdModelMain {
                                                    DdRowTitle {
                                                        Text("Main model (auto)")
                                                        if stagedName.isEmpty || !stagedKnown {
                                                            Span(class: ClassName(.ddBadge, .sel)) { Text("SELECTED") }
                                                        }
                                                    }
                                                    DdRowSub {
                                                        Text("Use the chat's main model")
                                                    }
                                                }
                                            }
                                            for c in settings.modelConfigs {
                                                ErasedViews([ddRow(id: "auxmc-\(task.key)-\(enc(c.name))") {
                                                    DdModelMain {
                                                        DdRowTitle {
                                                            Text(c.name)
                                                            if c.name == stagedName {
                                                                Span(class: ClassName(.ddBadge, .sel)) { Text("SELECTED") }
                                                            }
                                                        }
                                                        DdRowSub {
                                                            Text(c.model)
                                                            if !c.provider.isEmpty {
                                                                Text(" @ " + c.provider)
                                                            }
                                                        }
                                                    }
                                                }])
                                            }
                                        }
                                    }
                                    // the picker boundary registers in this render
                                    // pass; the rows keep dispatching on `targetId`.
                                    .control(id: "auxmc", perform: { event in
                                        guard let tid = event.string("targetId") else { return .fragments([]) }
                                        if tid.hasPrefix("auxmc-main-") {
                                            let key = String(tid.dropFirst("auxmc-main-".count))
                                            await self.stageAuxConfig(task: key, name: "")
                                        } else if tid.hasPrefix("auxmc-") {
                                            let rest = String(tid.dropFirst("auxmc-".count))
                                            if let dash = rest.firstIndex(of: "-") {
                                                let key = String(rest[..<dash])
                                                let name = dec(String(rest[rest.index(after: dash)...])) ?? ""
                                                await self.stageAuxConfig(task: key, name: name)
                                            }
                                        }
                                        await self.setAuxConfigPickerOpen(false)
                                        return .refresh
                                    })
                                }
                            }
                        }
                        if let ov, has, auxOverrideConfigName(ov) == nil {
                            let raw = ov.model.isEmpty
                                ? (ov.provider.isEmpty ? "custom override" : "provider: \(ov.provider)")
                                : ov.model + (ov.provider.isEmpty ? "" : " @ " + ov.provider)
                            Div(class: .auxCustomNote) {
                                Text("Currently: ")
                                InlineCode(raw)
                                Text(" — pick a configuration below (or Main model) and Save to replace it; Cancel keeps it.")
                            }
                        }
                    }
                    Div(class: .auxActions) {
                        ArcButton("Save", class: .primaryBtn, type: .submit)
                        ArcButton("Cancel", id: "aux-cancel-\(task.key)", class: .ghostBtn)
                    }
                    // both aux boundaries register in this render pass: the
                    // footer buttons and the picker's rows.
                    .control(id: "aux-edit", perform: auxEditBoundary)
                }
                // the editor form's submit boundary registers here too.
                .control(id: "aux-form", on: .submit, perform: { event in
                    guard let key = event.string("aux-task"), let task = AuxiliaryTask(configKey: key) else { return .fragments([]) }
                    let staged = await self.auxStagedConfig[key] ?? ""
                    if staged.isEmpty {
                        await self.clearAuxOverride(task: task)
                    } else {
                        await self.setAuxOverrideFromConfig(task: task, configName: staged)
                    }
                    await self.clearAuxStage(task: key)
                    await self.setAuxEditing(nil)
                    return .refresh
                })
            }
        }
    }

    /// one auxiliary task's summary row.
    private func auxiliarySummaryHTML(_ task: AuxiliaryTask) -> some WebUI.View {
        let ov = arcConfig.auxiliary.override(for: task)
        let has = ov?.isSet == true

        let summary: String
        if let ov, has {
            if let cfgName = auxOverrideConfigName(ov) {
                summary = cfgName
            } else if !ov.model.isEmpty {
                summary = ov.model + (ov.provider.isEmpty ? "" : " @ " + ov.provider)
            } else if !ov.provider.isEmpty {
                summary = "provider: " + ov.provider
            } else if !ov.baseURL.isEmpty {
                summary = "custom base URL"
            } else {
                summary = "API key override"
            }
        } else {
            summary = "Main model"
        }

        return Group {
            SettingRow {
            Text(task.displayName)
            Small("\(task.detail). Currently: \(summary).")
        } control: {
            Div(class: .auxRight) {
                ArcButton(has ? "Edit" : "Configure", id: "aux-edit-\(task.key)", class: .ghostBtn)
                if has {
                    ArcButton("Reset", id: "aux-reset-\(task.key)", class: .ghostBtn)
                }
            }
            .control(id: "aux-edit", perform: auxEditBoundary)
        }
            .title(task.detail)
        }
    }

    // MARK: - settings · remaining sections

    private func settingsAssistanceSection() -> some WebUI.View {
        SetSection(id: "assistance") {
            Heading("Assistance & approvals", level: .h2)
            DetailCard {
                SettingRow {
                    Text("Smart approval")
                    Small {
                        Text("Flagged commands are assessed by the ")
                        InlineCode("approval")
                        Text(" auxiliary model (reference smart mode): low risk auto-approves, high risk is denied, uncertainty still prompts. Off = classic prompt for every flagged command. ")
                        Text("Turning approvals off entirely always takes precedence over this switch.")
                    }
                } control: {
                    ArcSwitch(id: "set-smart-approval", on: arcConfig.security.approvalMode == ApprovalMode.smart.rawValue,
                              extraAttributes: controlAttributes(id: "set-smart-approval", event: .change, outcome: { event in
                                  // the switch is a view of `security.approvalMode`: on = smart, off =
                                  // manual. `off` (YOLO) renders as off too; flipping it on is an
                                  // explicit request for the smart gate.
                                  await self.setApprovalMode(event.checked == true ? .smart : .manual)
                                  return .refresh
                              }))
                }
                SettingRow {
                    Text("Smart pick-a-path")
                    Small {
                        Text("When a pick-a-path question times out (120 s), the ")
                        InlineCode("clarify")
                        Text(" auxiliary model chooses the best offered answer instead of the agent's unguided judgement.")
                    }
                } control: {
                    ArcSwitch(id: "set-smart-pickapath", on: settings.smartPickAPath,
                              extraAttributes: controlAttributes(id: "set-smart-pickapath", event: .change, outcome: { event in
                                  await self.setSmartPickAPath(event.checked == true)
                                  return .refresh
                              }))
                }
            }
        }
    }

    private func settingsToolPolicySection() -> some WebUI.View {
        SetSection(id: "tool-policy") {
            Heading("Tool policy", level: .h2)
            DetailCard {
                Div(class: ClassName(.setRow, .setRowStack)) {
                    Div(class: .setLabel) {
                        Text("Ordered allow / deny rules")
                        Small {
                            Text("A managed scope over tool calls (")
                            InlineCode("toolPolicy")
                            Text(" in config.json). Rules are applied in order and the last match wins, so the list's order is part of the policy. A deny here outranks the per-tool switches in the Tools panel; nothing here can switch on a tool those switches turned off.")
                        }
                    }
                }
                toolPolicySettingsHTML()
            }
        }
    }

    private func settingsToolPluginsSection() -> some WebUI.View {
        SetSection(id: "tool-plugins") {
            Heading("Tool plugins", level: .h2)
            DetailCard {
                Div(class: ClassName(.setRow, .setRowStack)) {
                    Div(class: .setLabel) {
                        Text("Integrate tools")
                        Small {
                            Text("Tools written as Python scripts or Swift executables, discovered from ")
                            InlineCode("~/.arc/plugins/")
                            Text(" (arc plugin parity). Only the plugins enabled here are visible to the agent.")
                        }
                    }
                }
                pluginSettingsHTML()
            }
        }
    }

    private func settingsMCPSection() -> some WebUI.View {
        SetSection(id: "mcp-servers") {
            Heading("MCP servers", level: .h2)
            DetailCard {
                Div(class: ClassName(.setRow, .setRowStack)) {
                    Div(class: .setLabel) {
                        Text("External tool servers")
                        Small {
                            Text("Child processes speaking the Model Context Protocol over stdio. The agent reaches every one of their tools through the single ")
                            InlineCode("mcp_tool")
                            Text(" bridge; the server list below is the whole of what this panel owns.")
                        }
                    }
                }
                mcpSettingsHTML()
            }
        }
    }

    private func settingsSidebarPluginsSection() -> some WebUI.View {
        SetSection(id: "sidebar-plugins") {
            Heading("Sidebar plugins", level: .h2)
            DetailCard {
                Div(class: ClassName(.setRow, .setRowStack)) {
                    Div(class: .setLabel) {
                        Text("Third-party sidebar tabs")
                        Small {
                            Text("Tab packages added to the arc-agent build (see ")
                            InlineCode("docs/sidebar-tab-plugins.md")
                            Text("). Each tab appears in the rail and renders through the ")
                            InlineCode("SidebarTab")
                            Text(" protocol. Hide/show any plugin tab; reordering happens in the Sidebar tabs chips above.")
                        }
                    }
                }
                sidebarPluginsSettingsHTML()
            }
        }
    }

    private func settingsAboutSection() -> some WebUI.View {
        SetSection(id: "about") {
            Heading("About", level: .h2)
            DetailCard {
                AkvRow(key: "Version",
                       value: "\(ArcAgentCore.version) (webui \(WebUIVersion.version))")
                // `.akv-v nowrap` carries a hover title: AkvRow does not expose the
                // span's own attributes, so this row is built directly.
                Div(class: .akv) {
                    Span(class: .akvK) { Text("Workspace") }
                    Span(class: ClassName(.akvV, .nowrap)) {
                        Text("\(workspaceName(for: activeSessionID)) — \(workspacePath(for: activeSessionID))")
                    }
                    .title(workspacePath(for: activeSessionID))
                }
                AkvRow(key: "Sessions", value: "\(sessions.count)")
                AkvRow(key: "Skills", value: "\(skills.count)")
                AkvRow(key: "Tools", value: "\(registry.allTools.count)")
                AkvRow(key: "Profiles", value: "\(profiles.count)")
            }
        }
    }
}

extension AppState {
    // MARK: Kanban

    func kanbanPanel() -> some WebUI.View {
        Group {
            PanelHead {
                PanelTitle { Text("Kanban") }
                PanelActions {}
            }
            PanelBody {
                // Boards: select among the loaded BoardDocuments.
                for doc in kanbanAgentBoards {
                    let selected = kanbanAgentDoc?.id == doc.id
                    ErasedViews([Div(class: selected ? ClassName(.listRow, .sel) : ClassName(.listRow)) {
                        ArcButton(id: "kba-selboard-\(enc(doc.id))", component: nil, class: .kbPcol) {
                            LrName { Text(doc.name) }
                            LrSub { Text("\(doc.roots.count) root\(doc.roots.count == 1 ? "" : "s")") }
                        }
                    }])
                }
                if kanbanAgentBoards.isEmpty {
                    EmptyHint { Text("No boards loaded yet.") }
                }
                Div(class: .kbPopAnchor) {
                    ArcButton("+ New Board", id: "kba-newboard-menu", component: nil, class: .ghostBtn)
                    Div(class: .kbPop) { ErasedViews([kanbanNewBoardForm()]) }
                }
                if let doc = kanbanAgentDoc {
                    for root in doc.roots {
                        ErasedViews([Div(class: .listRow) {
                            ArcButton(id: "kba-rootopen-\(enc(root.id))", component: nil, class: .kbPcol) {
                                LrName { Text(root.title) }
                                LrSub { Text(root.state.rawValue) }
                            }
                        }])
                    }
                }
            }
            .data("component-id", "kanban")
        }
    }

    /// Board: one scrollable row of columns with their cards (arc-style).
    /// The top bar of the Kanban page: board name on the left, "+ Column" and
    /// "+ Row" on the right. The row button adds a lane — a horizontal
    /// grouping that shares the board's columns.
    func kanbanTopbarHTML() -> some WebUI.View {
        let sel = selectedBoardID()
        let boardName = settings.kanbanBoards.first(where: { $0.id == sel })?.name ?? "Default"
        // The board's name only. Its add menus used to live here as client-side
        // popovers keyed on an `.open` class; the add forms are the panel's now
        // (server state, `addingColumn` / `addingLane`), so this bar carries no
        // controls and no client state at all.
        return Div(class: .kbTopbar) {
            Span(class: .kbTopbarName) { Text(boardName) }
        }
    }

    /// The inline add-column form — lives under the top bar (it creates a
    /// column on the board in the top bar, not a panel row).
    func kanbanAddColumnForm() -> some WebUI.View {
        Form(action: "", method: nil, id: "kb-addcol-form", class: .catAddForm) {
            Input(field: "kb-addcol-name",
                  placeholder: "Column name", type: .text,
                  attributes: [
                    ("data-component-id", "kb-addcol-name"),
                    ("autofocus", ""),
                  ])
            paletteRadios("kb-addcol-color")
            CatAddActions {
                ArcButton("Add", class: .primaryBtn, type: .submit)
                ArcButton("Cancel", id: "kb-addcol-cancel", component: nil, class: .ghostBtn)
            }
        }
        .data("component-id", "kb-addcol-form")
    }

    /// The add-lane popover form — names a new lane ("Lane N" when blank).
    func kanbanAddLaneForm() -> some WebUI.View {
        Form(action: "", method: nil, id: "kb-addlane-form", class: .catAddForm) {
            Input(field: "kb-addlane-name",
                  placeholder: "Lane name", type: .text,
                  attributes: [
                    ("data-component-id", "kb-addlane-name"),
                  ])
            CatAddActions {
                ArcButton("Add", class: .primaryBtn, type: .submit)
                ArcButton("Cancel", id: "kb-addlane-cancel", component: nil, class: .ghostBtn)
            }
        }
        .data("component-id", "kb-addlane-form")
    }

    /// One lane: a header (name + rename) and the board's columns filtered to
    /// the lane's cards. A single lane stretches the full board height; with
    /// several, the lanes area scrolls.
    func kanbanLaneHTML(_ lane: KBLane, _ cols: [KBColumn], firstLaneID: String?, single: Bool) -> some WebUI.View {
        let lid = enc(lane.id)
        return ErasedViews([Div(class: ClassName(.kbLane, single ? .kbLaneSingle : .kbLane)) {
            Div(class: .kbLaneHead) {
                if renamingLaneID == lane.id {
                    ErasedViews([Form(action: "", method: nil, id: "kb-lane-ren-form", class: .catAddForm) {
                        Input(field: "kb-lane-ren-name",
                              placeholder: "Lane name", type: .text,
                              attributes: [
                                ("data-component-id", "kb-lane-ren-name"),
                                ("value", lane.name),
                                ("autofocus", ""),
                              ])
                        Input(name: "kb-lane-ren-id", type: .hidden,
                              attributes: [("value", lane.id)])
                        CatAddActions {
                            ArcButton("Save", class: .primaryBtn, type: .submit)
                            ArcButton("Cancel", id: "kb-lane-ren-cancel", component: nil, class: .ghostBtn)
                        }
                    }
                    .data("component-id", "kb-lane-ren-form")])
                } else {
                    Span(class: .kbLaneName) { Text(lane.name) }
                    ArcButton(id: "kb-renlane-\(lid)", component: nil, class: .iconMini) {
                        WebUIIcon(.edit, size: .small)
                    }
                    .title("Rename lane")
                    ArcButton(id: "kb-ldel-\(lid)", component: nil, class: .iconMiniDanger) {
                        WebUIIcon(.x, size: .small)
                    }
                    .title("Delete lane")
                }
            }
            Div(class: .kbLaneCols) {
                for col in cols {
                    ErasedViews([kanbanColumnHTML(col, lane: lane, isPrimary: lane.id == firstLaneID)])
                }
            }
        }])
    }

    func kanbanMain() -> some WebUI.View {
        kanbanAgentPage()
    }

    /// the 2.9.0 inline-edit control for a kanban name.
    ///
    /// `data-inline-edit` makes the form itself the edit control: a click on the
    /// displayed name (never on a button or link inside) enters local edit mode
    /// and focuses the text field, Escape or the `type="button"` cancel leaves it
    /// with no round trip, and the form's own submit both exits the mode and rides
    /// the pane's existing `kanban` submit wire. the hidden id field is emitted
    /// LAST so the engine's `querySelector('input, textarea')` focuses the text
    /// field rather than the hidden one, and the text field carries the FULL name
    /// (the display may be truncated).
    private func kanbanRename<Display: WebUI.View>(
        field: String,
        inputID: String,
        value: String,
        idField: String,
        idValue: String,
        label: String,
        @ElementBuilder display: () -> Display
    ) -> some WebUI.View {
        Form(method: nil) {
            display()
            // the field's `name` is the wire key; its `id` is what the engine's
            // input-state memo keys on (`formScope|id-or-name`), and WITHOUT one
            // every column's rename field collapsed onto the same key — one
            // value, and one focus target, for all of them (T26, A16c).
            Input(id: inputID, name: field, type: .text, value: value)
                .addClass(.inlineEdit)
                .aria(.label(label))
            ArcButton(class: .iconMini, type: .submit) {
                WebUIIcon(.check, size: .small)
            }
            .title("Save name")
            ArcButton(class: .iconMini, type: .button) {
                WebUIIcon(.x, size: .small)
            }
            .title("Cancel rename")
            Input(name: idField, type: .hidden, value: idValue)
        }
        .behavior(InlineEdit())
        // the pane's own wire: `handleKanban`'s submit branch reads exactly these
        // field names, so the save path is the one the hidden form used.
        .data("component-id", "kanban")
        .data("event", "submit")
    }

    /// One column inside a lane. The lane matters twice: which cards render,
    /// and the add-card button/form, which carries the lane so a new card
    /// lands in the lane row it was added from.
    func kanbanColumnHTML(_ col: KBColumn, lane: KBLane, isPrimary: Bool) -> some WebUI.View {
        let cid = enc(col.id)
        let lid = enc(lane.id)
        let cards = settings.kanbanCards.filter { $0.columnID == col.id && cardBelongsToLane($0, lane, firstLaneID: isPrimary ? lane.id : nil) }
        let addErr = kanbanAddError
        // the error node exists even while empty: the client fills
        // `#kb-addcard-err` after a rejected submit.
        let describedBy: [(String, String)] = addErr == nil ? [] : [("aria-describedby", "kb-addcard-err")]
        return Div(class: .kbCol) {
            Div(class: .kbColHead) {
                // the column NAME is the rename control: clicking it enters local
                // edit mode, so the pencil button that used to sit in the actions
                // row is gone with the overlay editor that served it.
                kanbanRename(field: "kb-col-name", inputID: "kb-col-name-\(cid)", value: col.name,
                             idField: "kb-col-id", idValue: col.id,
                             label: "Rename column") {
                    Span(class: .kbColName) { Text(col.name) }
                        .title("Rename column")
                }
                Span(class: .kbColCount) { Text("\(cards.count)") }
                Div(class: .kbColActions) {
                    ArcButton(id: "kb-bdel-\(cid)", component: nil, class: .iconMiniDanger) {
                        WebUIIcon(.x, size: .small)
                    }
                    .title("Delete column")
                }
            }
            .attribute("style", "--colc:\(col.color)")
            Div(class: .kbCards) {
                if cards.isEmpty {
                    Div(class: .kbEmpty) { Text("No cards") }
                } else {
                    for card in cards {
                        ErasedViews([kanbanCardHTML(card)])
                    }
                }
            }
            if addingCardColumnID == col.id,
               addingCardLaneID == lane.id || (addingCardLaneID == nil && isPrimary) {
                Form(action: "", method: nil, id: "kb-addcard-form", class: .kbAddcardForm) {
                    Input(field: "kb-addcard-name",
                          placeholder: "Card title", type: .text,
                          attributes: [
                            ("data-component-id", "kb-addcard-name"),
                            ("class", addErr == nil ? "text-input" : "text-input input-invalid"),
                            ("aria-invalid", addErr == nil ? "false" : "true"),
                          ] + describedBy)
                        // the form lands by patch: take the caret when nothing
                        // holds it (3.1.0 `FocusOnAppear`, the retired
                        // retired post-patch marker consumer's job).
                        .attribute(FocusOnAppear().attribute())
                    Span { Text(addErr ?? "") }
                        .id("kb-addcard-err")
                        .addClass(.inlineErr)
                    Input(name: "kb-addcard-col", type: .hidden,
                          attributes: [("value", col.id)])
                    Input(name: "kb-addcard-lane", type: .hidden,
                          attributes: [("value", lane.id)])
                    CatAddActions {
                        ArcButton("Add", class: .primaryBtn, type: .submit)
                        ArcButton("Cancel", id: "kb-addcard-cancel", component: nil, class: .ghostBtn)
                    }
                    .attribute("style", "justify-content:flex-end")
                }
                .data("component-id", "kb-addcard-form")
            } else {
                ArcButton(id: "kb-addcard-\(enc("\(col.id)|\(lane.id)"))", component: nil, class: .kbAddcard) {
                    Text("+ Add card")
                }
            }
        }
    }

    func kanbanCardHTML(_ card: KBCard) -> some WebUI.View {
        let encc = enc(card.id)
        let idx = settings.kanbanColumns.firstIndex { $0.id == card.columnID } ?? 0
        // Deletion is confirmed through the shared modal (`kb-del` arms
        // `pendingConfirm`); the ✕ itself never deletes.
        return Div(class: .kbCard) {
            // the same inline-edit shape as the column head: the title is the
            // control, the input holds the FULL title (the display truncates to
            // 70), and the hidden `kb-card-id` rides the form's submit to the
            // existing `kanban` wire.
            kanbanRename(field: "kb-card-title", inputID: "kb-card-title-\(enc(card.id))", value: card.title,
                         idField: "kb-card-id", idValue: card.id,
                         label: "Edit card title") {
                Div(class: .kbCardTitle) { Text(trunc(card.title, 70)) }
                    .title("Edit title")
            }
            Div(class: .kbCardActions) {
                if idx > 0 {
                    ArcButton(id: "kb-movel-\(encc)", component: nil, class: .iconMini) {
                        WebUIIcon(.chevronLeft, size: .small)
                    }
                    .title("Move left")
                }
                if idx < settings.kanbanColumns.count - 1 {
                    ArcButton(id: "kb-mover-\(encc)", component: nil, class: .iconMini) {
                        WebUIIcon(.chevronRight, size: .small)
                    }
                    .title("Move right")
                }
                ArcButton(id: "kb-del-\(encc)", component: nil, class: .iconMiniDanger) {
                    WebUIIcon(.x, size: .small)
                }
                .title("Delete card")
            }
        }
    }

    // MARK: Memory

    func memoryPanel() -> some WebUI.View {
        let items: [(key: String, title: String, sub: String, icon: IconName)] = [
            ("memory", "My Notes", "MEMORY.md", .fileText),
            ("user", "User Profile", "USER.md", .user),
            ("soul", "Agent Soul", "SOUL.md", .star),
            ("context", "Project Context", "AGENTS.md", .folder),
        ]
        return Group {
            PanelHead {
                PanelTitle { Text("Personal Memory") }
            }
            PanelBody {
                for it in items {
                    ArcButton(id: "mem-open-\(it.key)", component: nil,
                              class: ClassName("mem-box\(memoryDoc == it.key ? " active" : "")")) {
                        Span(class: .memGlyph) { WebUIIcon(it.icon, size: .large) }
                        Span(class: .memTxt) {
                            Span(class: .memTitle) { Text(it.title) }
                            Span(class: .memSub) { Text(it.sub) }
                        }
                        Span(class: .memArrow) { Text("›") }
                    }
                }
            }
            .data("component-id", "memory")
            .data("event", "click")
        }
    }

    func memoryMain() -> some WebUI.View {
        Group {
            if let doc = memoryDoc {
                let meta = memoryMeta(doc)
                if doc == "context" {
                    let rootPath = workspaceContextURL()?.path ?? panelWorkspacePath()
                    mainScroll {
                        DetailCard {
                            MemHead {
                                Div {
                                    Heading("Project Context", level: .h1, class: .detailTitle)
                                        .margin(0)
                                    DetailSub { Text(rootPath) }
                                }
                            }
                            DetailBody {
                                if let url = workspaceContextURL(),
                                   let s = try? String(contentsOf: url, encoding: .utf8) {
                                    TrustedMarkup(mdBox(s), from: .markdown)
                                } else {
                                    EmptyHint {
                                        Div {
                                            Text("No AGENTS.md file was found in this workspace (")
                                            InlineCode(panelWorkspacePath())
                                            Text(").")
                                        }
                                        Div { Text("Project context is read automatically when an AGENTS.md is present.") }
                                    }
                                    .attribute("style", "font-size:1em;padding:18px 6px")
                                }
                            }
                            .attribute("style", "margin-top:14px")
                        }
                    }
                } else if memoryEdit {
                    mainScroll {
                        Form(action: "", method: nil, id: "mem-save-form", class: .detailCard) {
                            Heading("Edit \(meta.file)", level: .h1, class: .detailTitle)
                                .margin(0)
                            DetailSub { Text(meta.note) }
                            Input(name: "mem-key", type: .hidden, attributes: [("value", doc)])
                            // one textarea per §-delimited entry section, with a
                            // visible separator between them; the save handler
                            // rejoins in index order with the canonical "\n§\n"
                            // so the stored file keeps the exact entry shape.
                            Group {
                                let sections = MemorySections.splitSections(memoryContent)
                                let editors: [any WebUI.View] = sections.enumerated().flatMap { (idx, section) in
                                    var out: [any WebUI.View] = []
                                    if idx > 0 {
                                        // The § delimiter stays visible in the editor, on
                                        // its own line with air above and below (the stored
                                        // file keeps "\n§\n" — this is display-only).
                                        out.append(MemSep { Text("§") })
                                    }
                                    out.append(TextArea(field: FieldID("mem-content-\(idx)"),
                                                        value: section, rows: 3)
                                        .addClass(.memTextarea)
                                        .data("component-id", "mem-content-\(idx)")
                                        .attribute("spellcheck", "false"))
                                    return out
                                }
                                ErasedViews(editors)
                            }
                            // A refused save (char budget, threat scan, store
                            // failure) is shown here, beside the editor, and the
                            // editor keeps the text: the panel never truncates
                            // a memory to make it fit.
                            if let refusal = memoryError {
                                InlineErr { Text(refusal) }
                                    .id("mem-save-err")
                            }
                            RowActionsMain {
                                ArcButton("Save changes", class: .primaryBtn, type: .submit)
                                ArcButton("Cancel", id: "mem-cancel", component: nil, class: .ghostBtn)
                            }
                        }
                        .data("component-id", "mem-save-form")
                    }
                } else {
                    // §-delimited entries render as sections separated by a
                    // real typed rule (view-layer only — the file keeps its
                    // bytes). Each entry's markdown is rendered server-side.
                    let sections = MemorySections.splitSections(memoryContent)
                    let sectionViews: [any WebUI.View] = sections.enumerated().flatMap { (idx, section) in
                        var out: [any WebUI.View] = []
                        if idx > 0 { out.append(MemSep {}) }
                        out.append(TrustedMarkup(mdBox(section), from: .markdown))
                        return out
                    }
                    let empty = memoryContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    mainScroll {
                        DetailCard {
                            MemHead {
                                Div {
                                    Heading(meta.title, level: .h1, class: .detailTitle)
                                        .margin(0)
                                    DetailSub { Text("\(meta.file) — \(meta.note)") }
                                }
                                ArcButton(id: "mem-edit", component: "mem-edit", class: .iconMini) {
                                    WebUIIcon(.edit, size: .small)
                                }
                                .title("Edit \(meta.file)")
                            }
                            DetailBody {
                                if empty {
                                    EmptyHint {
                                        Text("\(meta.file) is empty. Press ")
                                        WebUIIcon(.edit, size: .small)
                                        Text(" to start writing.")
                                    }
                                } else {
                                    ErasedViews(sectionViews)
                                }
                            }
                            .attribute("style", "margin-top:14px")
                        }
                    }
                }
            } else {
                MainView {
                    Blank {
                        Big { WebUIIcon(.database, size: .extraLarge) }
                        Div { Text("Select a document from the panel.") }
                    }
                }
                .attribute("style", "justify-content:center")
            }
        }

    }

    func memoryMeta(_ key: String) -> (title: String, file: String, note: String) {
        switch key {
        case "user": return ("User Profile", "USER.md", "persistent facts about the user")
        case "soul": return ("Agent Soul", "SOUL.md", "agent identity and disposition")
        case "context": return ("Project Context", "AGENTS.md", "workspace project context")
        default: return ("My Notes", "MEMORY.md", "persistent notes")
        }
    }

    // MARK: Logs

    func logsPanel() -> some WebUI.View {
        let lines = LogCollector.shared.snapshot()
        let info = lines.filter { $0.level == .info }.count
        let warn = lines.filter { $0.level == .warning }.count
        let err = lines.filter { $0.level == .error || $0.level == .critical }.count
        return Group {
            PanelHead {
                PanelTitle { Text("Logs") }
                // the clear control registers in this render pass: id and handler
                // travel with the button through `ArcButton.extraAttributes`.
                ArcButton(
                    id: "log-clear",
                    class: .iconMini,
                    extraAttributes: controlAttributes(id: "log-clear", event: .click, outcome: { _ in
                        LogCollector.shared.clear()
                        return .refresh
                    })
                ) {
                    WebUIIcon(.trash, size: .small)
                }
                .title("Clear logs")
            }
            PanelBody {
                Div(class: .logStats) {
                    LogStat {
                        Span(class: ClassName(.dot, .dotInfo)) {}
                        Text("\(info) info")
                    }
                    .title("Info lines")
                    LogStat {
                        Span(class: ClassName(.dot, .dotWarn)) {}
                        Text("\(warn) warn")
                    }
                    .title("Warning lines")
                    LogStat {
                        Span(class: ClassName(.dot, .dotErr)) {}
                        Text("\(err) error")
                    }
                    .title("Error lines")
                }
                Div(class: .logChips) {
                    for (lvl, label) in [("all", "All"), ("info", "Info"), ("warn", "Warn"), ("error", "Error")] {
                        let active = logFilter == lvl
                        ArcButton(label, id: "log-filter-\(lvl)", component: nil, class: ClassName("chip-btn\(active ? " active" : "")"))
                            .aria(.pressed(active ? .yes : .no))
                    }
                }
                // one boundary for every chip: the level travels as `targetId`,
                // and the registration happens in this render pass.
                .control(id: "log-filter", perform: { event in
                    guard let tid = event.string("targetId"), tid.hasPrefix("log-filter-") else { return .fragments([]) }
                    let lvl = String(tid.dropFirst("log-filter-".count))
                    await self.setLogFilter(lvl)
                    return .refresh
                })
                Div(class: .logPanelNote) { Text("In-app log stream. Captured lines from this process appear here instead of the terminal.") }
            }
        }
    }

    /// Severity filter for the log box: "all" | "info" | "warn" | "error".
    func logMatches(_ line: LogLine) -> Bool {
        switch logFilter {
        case "info": return line.level == .info
        case "warn": return line.level == .warning
        case "error": return line.level == .error || line.level == .critical
        default: return true
        }
    }

    func logLevelClass(_ level: Logger.Level) -> String {
        switch level {
        case .error, .critical: return "lvl-err"
        case .warning: return "lvl-warn"
        case .info: return "lvl-info"
        default: return "lvl-debug"
        }
    }

    func logLineHTML(_ line: LogLine) -> some WebUI.View {
        Div(class: ClassName("log-line \(logLevelClass(line.level))")) {
            Span(class: .logTime) { Text(logTime(line.time)) }
            Span(class: .logLvl) { Text(line.level.rawValue) }
            Span(class: .logMsg) { Text(line.text) }
        }
    }

    /// The filtered, newest-last log body, capped for a responsive live box.
    func logLinesHTML(max: Int = 500) -> some WebUI.View {
        let all = LogCollector.shared.snapshot().filter { logMatches($0) }
        let shown = all.suffix(max)
        return Group {
            if shown.isEmpty {
                EmptyHint { Text("No log lines yet.") }
            } else {
                for line in shown {
                    ErasedViews([logLineHTML(line)])
                }
            }
        }
    }

    /// The `#log-lines` box — the live fragment target. This is the only place
    /// the element is emitted: fragment payloads replace the element they name
    /// (outerHTML semantics), so `logsMain` and both push sites render it here
    /// rather than each spelling the wrapper string.
    func logLinesBox() -> some WebUI.View {
        Div(id: "log-lines", class: .logsLines) {
            logLinesHTML()
        }
    }

    func logsMain() -> some WebUI.View {
        let total = LogCollector.shared.count
        return Div(class: .logsView) {
            Div(class: .logsBox) {
                Div(class: .logsHead) {
                    Span(class: .logsTitle) { Text("Live log stream") }
                    Span(class: .logsMeta) { Text("\(total) lines in buffer") }
                }
                logLinesBox()
            }
        }
    }

    /// Live fragment: only the log box, so the view updates in place while the
    /// server streams new lines.
    func liveLogFragments() async -> [FragmentUpdate] {
        [fragment("log-lines", logLinesBox())]
    }

        // MARK: Workspace panel (right side)

    /// The fixed, vertically-centered rounded toggle on the far right edge.
    ///
    /// ONE shape in both states: the tab is the CLOSED-state handle, and the
    /// sheet hides it on `#ws-panel[data-open]` (UX-30 keeps the header ✕ as
    /// the single close control while the panel is open). That is deliberate
    /// (A17): the open state is the engine's `data-open`, and an engine
    /// dismissal never reaches the server — a server-rendered `hidden` would
    /// then outlive the panel and strand the tab off-screen with no way back in.
    /// A CSS key can only ever describe the DOM it is looking at.
    ///
    /// The wrapper must keep its `data-component-id="workspace"` anchor across
    /// both states: a re-render that drops it makes the engine drop routing
    /// for the region (`[WebUIEngine] Patch for #ws-dock dropped routing
    /// anchor data-component-id=workspace`), which is exactly how closes
    /// used to dead-end.
    func workspaceDockHTML() -> some WebUI.View {
        // 2.11.0's upload zone: a drop lands in the active workspace root (an
        // empty destination composes the bare filename) and the engine's tray
        // reports progress. The dock keeps its `workspace` routing anchor — the
        // collapse tab's click is what that component id serves — so its
        // `upload-complete` is handled on `workspace` rather than a second id on
        // one element (a second component attribute would shadow the anchor).
        UploadZone(id: "ws-dock", destination: .folder(path: ""),
                   component: "workspace", event: .click) {
            ArcButton(id: "w-dock", component: nil,
                      class: .wsDockBtn, type: .button) {
                WebUIIcon(.chevronLeft, size: .medium)
            }
            .title("Open workspace")
        }
    }

    /// The right-hand workspace panel (same width as the left panel).
    func workspacePanelHTML() -> some WebUI.View {
        // the workspace ⋮ menu is a ONE-RENDER latch (A16d), the same shape as
        // `composerPopover`/`rowMenu`: the ⋮ arms it, this render states
        // `data-open`, and every later render states it closed. The engine's
        // dismiss stack owns Escape and the outside click, so there is no
        // client toggle and no `.open` class left to keep in sync.
        let wsMenuOpen = wsMenuArmed
        wsMenuArmed = nil
        // The PANEL is an engine layer too (A17). Its open state is `data-open`,
        // armed with the panel serial as the value: the value is what makes a
        // re-open after an engine dismissal a byte-different render, and
        // `data-dismiss` puts the panel on the dismiss stack so Escape and the
        // click-away close it without a client handler. The sheet keys
        // visibility, the dock's hiding and the exit transition on the
        // attribute — `.hidden`, `.ws-enter` and `.ws-closing` are gone.
        let panelOpen = workspaceOpen ? wsPanelSerial : nil
        // 2.11.0's upload zone: the panel root had no routing anchor of its own
        // (its rows, tools and tree carry `workspace`), so the zone declares
        // `upload-complete` as its only event — a click on the panel's own
        // background routes nowhere — and an empty destination composes the bare
        // filename, which is the workspace root the old client drop wrote to.
        return UploadZone(id: "ws-panel", className: ClassName(.wsPanel),
                          destination: .folder(path: ""),
                          component: "ws-drop", event: .custom("upload-complete")) {
            Div(class: "panel-head ws-head") {
                // the panel head carries no upload control: 2.11.0's zone opens
                // the picker from the panel's own surface, and the engine ignores
                // clicks on a `button` inside it — so the old `#w-upload` was a
                // dead control (the A9 ledger's row). The hint moves here, where
                // it is discoverable and true (A16c).
                PanelTitle { Text("Workspace") }
                    .title("Upload files or drop them here")
                Div(class: .wsTools) {
                    ArcButton(id: "w-new", component: nil, class: .iconMini) {
                        WebUIIcon(.plus, size: .small)
                    }
                    .title("New file")
                    ArcButton(id: "w-newfolder", component: nil, class: .iconMini) {
                        WebUIIcon(.folder, size: .small)
                    }
                    .title("New folder")
                    Div(class: .wsMenuWrap) {
                        ArcButton(id: "w-menu", component: nil, class: .iconMini) {
                            Text("\u{22EE}")   // ⋮ — Text escapes, so emit the char
                        }
                        .title("Workspace options")
                        Div(id: "ws-menu", class: "chat-menu ws-menu") {
                            ArcButton(id: "w-hidden", component: nil,
                                      class: ClassName(showHiddenFiles ? "menu-sel" : "")) {
                                Span(class: .chk) {
                                    if showHiddenFiles {
                                        WebUIIcon(.checkSquare, size: .small)
                                    } else {
                                        WebUIIcon(.square, size: .small)
                                    }
                                }
                                Text("Show hidden files")
                            }
                        }
                        .dismissibleOpen(wsMenuOpen)
                    }
                    .wire(ComponentID("workspace"))
                    // the header ✕ is the panel's single close control while open
                    ArcButton(id: "w-close", component: nil, class: .iconMini) {
                        WebUIIcon(.x, size: .small)
                    }
                    .title("Close workspace")
                }
                .wire(ComponentID("workspace"))
            }
            if wsNewMode != "" {
                Form(action: "", method: nil, id: "ws-new-form", class: .catAddForm) {
                    DetailSub {
                        Text(wsNewMode == "file" ? "New file" : "New folder")
                    }
                    .attribute("style", "margin-bottom:6px")
                    Input(field: "ws-new-name",
                          placeholder: wsNewMode == "file" ? "file name (e.g. notes.txt)" : "folder name",
                          attributes: [
                            ("data-component-id", "ws-new-name"),
                            ("autofocus", ""),
                          ])
                    Input(name: "ws-new-kind", type: .hidden, value: wsNewMode)
                    CatAddActions {
                        ArcButton("Create", class: .primaryBtn, type: .submit)
                        ArcButton("Cancel", id: "ws-new-cancel", component: nil, class: .ghostBtn)
                    }
                    .margin(.top, .two)
                }
                .data("component-id", "ws-new-form")
            }
            wsTreeShell(workspaceBodyHTML())
        }
        .dismissibleOpen(panelOpen)
    }

    /// the `#ws-tree` element: the routing anchor every live patch keys on, with
    /// whatever body it currently shows. the static render passes the panel body
    /// (a preview, or the cached tree); the live scan passes the listing it just
    /// measured. one wrapper, so the anchor and the wire cannot drift apart.
    func wsTreeShell(_ body: some WebUI.View) -> some WebUI.View {
        Div(id: "ws-tree", class: .wsBody) { body }
            .data("root", panelWorkspacePath())
            .wire(ComponentID("workspace"))
    }

    /// The workspace panel body: a file preview pane when a file is open,
    /// otherwise the breadcrumb + file tree (Hermes parity: the right panel
    /// shows both the tree and a preview of the selected file).
    func workspaceBodyHTML() -> some WebUI.View {
        // Never scan the directory for a hidden panel: `workspacePanelHTML`
        // is rendered on every shell build, and the tree walk is synchronous
        // disk I/O — doing it when the panel isn't visible caused the lag
        // spikes. The scan happens on first render after the panel opens.
        Group {
            if workspaceOpen {
                if let path = previewPath {
                    let name = URL(fileURLWithPath: path).lastPathComponent
                    let isMarkdown = path.lowercased().hasSuffix(".md")
                    let content = previewContent
                    Div(class: .wsPreview) {
                        Div(class: .wsPreviewHead) {
                            ArcButton(id: "w-preview-back", component: nil, class: .iconMini) {
                                WebUIIcon(.chevronLeft, size: .small)
                            }
                            .title("Back to files")
                            Span(class: .wsPreviewName) { Text(name) }
                                .title(path + (isMarkdown ? " (markdown)" : ""))
                            // the copy control exists only when there is text to
                            // copy: its value is the server-rendered file text
                            // (A16b), so a preview with no content renders no
                            // button rather than one that cannot do its job. The
                            // engine's `[data-copy]` copies the attribute's text
                            // and owns the "Copied" toast.
                            if let content {
                                ArcButton(id: "ws-preview-copy", component: nil, class: .iconMini,
                                          extraAttributes: Clipboard(text: content).attribute().attributeText) {
                                    WebUIIcon(.copy, size: .small)
                                }
                                .title("Copy content")
                            }
                        }
                        Div(class: .wsPreviewScroll) {
                            // UX-12: wrap text previews (pre-wrap) and render markdown
                            // for .md files — the dock is for glancing, raw markdown
                            // syntax is not readable. Code keeps `white-space: pre`
                            // (via the monospace pre-wrap body, which still wraps).
                            if let content {
                                if isMarkdown {
                                    Div(class: .wsPreviewBody) {
                                        TrustedMarkup(renderMarkdown(content), from: .markdown)
                                    }
                                } else {
                                    Element(.pre, class: .wsPreviewBody) { Text(content) }
                                }
                            } else {
                                // UX-12: an unreadable preview keeps its reason on screen —
                                // `previewNote` names the cause (binary, too large, not utf-8,
                                // read failure); an empty <pre> told the reader nothing.
                                EmptyHint { Text(previewNote ?? "No preview.") }
                            }
                        }
                    }
                } else {
                    WsPath { Text(panelWorkspacePath()) }
                        .title(panelWorkspacePath())
                    workspaceTreeHTML()
                }
            }
        }
    }

    func workspaceTreeHTML() -> some WebUI.View {
        // Render-path cache: repeated shell re-renders of an OPEN panel reuse
        // the last listing instead of rescanning the directory. Keyed by
        // (path, showHidden, expanded set), so switching the workspace,
        // toggling hidden files, or expanding/collapsing a folder all change
        // the key and force a rescan; content mutations clear the cache.
        //
        // the cache holds the built VIEW, not its bytes: a tree is a `Group` of
        // rows, so the fixed point a cache needs is the existential — no second
        // string seam, and no re-render of the rows it already built.
        let path = panelWorkspacePath()
        let key = wsTreeCacheKey(path: path)
        if workspaceTreeCacheKey != key {
            workspaceTreeCacheView = Self.renderWorkspaceTree(
                root: URL(fileURLWithPath: path),
                showHidden: showHiddenFiles,
                expanded: expandedPaths
            )
            workspaceTreeCacheKey = key
        }
        return Group {
            if let cached = workspaceTreeCacheView { ErasedViews([cached]) }
        }
    }

    /// Fresh (non-cached) listing, used by the live workspace scanner so it
    /// detects real filesystem changes rather than serving the render cache.
    /// Stays `-> String`: the scanner diffs bytes against the last pushed
    /// listing, so it wants the wire text, not a view.
    func freshWorkspaceTreeHTML() -> String {
        render(Self.renderWorkspaceTree(
            root: URL(fileURLWithPath: panelWorkspacePath()),
            showHidden: showHiddenFiles,
            expanded: expandedPaths
        ))
    }

    /// Clear the render-path tree cache (called on open + on mutations).
    func clearWorkspaceTreeCache() {
        workspaceTreeCacheKey = nil
        workspaceTreeCacheView = nil
    }

    private func wsTreeCacheKey(path: String) -> String {
        "\(path)|\(showHiddenFiles)|\(expandedPaths.sorted().joined(separator: "\u{1F}"))"
    }

    /// The workspace file tree, bounded (depth ≤ 8, ≤ 600 entries). Reads
    /// `.isDirectory` once per entry and sorts by the cached bool — the old
    /// code re-stat'ed every entry on every sort comparison (O(n·log n) stats),
    /// the dominant cost of an otherwise small listing.
    ///
    /// the walk recurses over the ENTRY LIST, not over a view type: a folder
    /// appends its own row and then its children to the same array, so the
    /// result is one flat `[any View]` and the recursion needs neither
    /// `AnyView` nor a recursive view struct to express.
    static func renderWorkspaceTree(root: URL, showHidden: Bool, expanded: Set<String>) -> some WebUI.View {
        var rows: [any WebUI.View] = []
        var count = 0
        func rel(_ prefix: String, _ name: String) -> String { prefix.isEmpty ? name : prefix + "/" + name }
        func walk(_ dir: URL, prefix: String, depth: Int) {
            guard depth <= 8, count < 600 else { return }
            guard let all = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: []) else { return }
            var entries = all
            if !showHidden { entries = entries.filter { !$0.lastPathComponent.hasPrefix(".") } }
            let tagged = entries.compactMap { u -> (URL, Bool)? in
                let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                return (u, isDir)
            }
            let sorted = tagged.sorted { a, b in
                if a.1 != b.1 { return a.1 }
                return a.0.lastPathComponent.localizedCaseInsensitiveCompare(b.0.lastPathComponent) == .orderedAscending
            }
            let pad = 12 + depth * 15
            for (entry, isDir) in sorted {
                let name = entry.lastPathComponent
                let rp = rel(prefix, name)
                count += 1
                if count > 600 { return }
                let encPath = enc(rp)
                if isDir {
                    let isExp = expanded.contains(rp)
                    rows.append(
                        ArcButton(id: "w-toggle-\(encPath)", component: nil, class: .wsRow) {
                            Span(class: .wsCaret) {
                                if isExp {
                                    WebUIIcon(.chevronDown, size: .small)
                                } else {
                                    WebUIIcon(.chevronRight, size: .small)
                                }
                            }
                            WsIc { WebUIIcon(.folder, size: .small) }
                            WsName { Text(name) }
                            workspaceDeleteX(encPath)
                        }
                        .attribute("style", "padding-left:\(pad)px")
                        .title(rp)
                    )
                    if isExp { walk(entry, prefix: rp, depth: depth + 1) }
                } else {
                    rows.append(
                        ArcButton(id: "w-file-\(encPath)", component: nil, class: .wsRow) {
                            WsIc { WebUIIcon(.file, size: .small) }
                            WsName { Text(name) }
                            workspaceDeleteX(encPath)
                        }
                        .attribute("style", "padding-left:\(pad + 4)px")
                        .title(rp)
                    )
                }
            }
        }
        walk(root, prefix: "", depth: 0)
        if rows.isEmpty { rows.append(EmptyHint { Text("This workspace is empty.") }) }
        return Group { rows }
    }

    /// The hover-revealed delete control on a workspace tree row. The span
    /// carries its own id so the engine reports `w-del-…` as the click's
    /// `targetId` (the ancestor-row contract), diverting the click to the
    /// confirm flow instead of open/expand.
    static func workspaceDeleteX(_ encPath: String) -> some WebUI.View {
        Span(class: .wsDel) { WebUIIcon(.x, size: .small) }
            .id("w-del-\(encPath)")
            .title("Delete")
    }

    func wsFileIcon(_ name: String) -> String {
        return WebUIIcon(.file, size: .small).markup.html
    }
}

// MARK: - Memory / workspace file helpers

extension AppState {
    /// The folder the right-hand workspace panel shows: the active chat's
    /// workspace, or the global default workspace when no chat is open.
    func panelWorkspacePath() -> String {
        workspacePath(for: activeSessionID)
    }

    /// Arm the shared confirmation dialog for deleting a workspace tree
    /// entry. Nothing is touched here — the modal's Delete button does that.
    func armWorkspaceEntryDelete(_ rel: String) {
        // reject traversal before it can reach the dialog body
        guard !rel.contains(".."), !rel.hasPrefix("/") else { return }
        let root = URL(fileURLWithPath: panelWorkspacePath()).standardizedFileURL
        let target = root.appendingPathComponent(rel).standardizedFileURL
        guard target.path != root.path, target.path.hasPrefix(root.path + "/") else { return }
        let name = (rel as NSString).lastPathComponent
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir)
        let directory = exists && isDir.boolValue
        requestConfirm(ConfirmRequest(
            kind: "ws-delete", id: rel,
            title: directory ? "Delete folder?" : "Delete file?",
            body: directory
            ? "The folder “\(name)” and everything inside it will be permanently deleted. This cannot be undone."
            : "The file “\(name)” will be permanently deleted. This cannot be undone."))
    }

    /// Delete a workspace tree entry after confirmation. Resolves the relative
    /// path against the panel's workspace root and refuses anything that
    /// escapes it; clears the render cache so the tree repaints.
    func deleteWorkspaceEntry(_ rel: String) async {
        guard !rel.contains(".."), !rel.hasPrefix("/") else {
            _ = await hint("That path is outside the workspace.", kind: "error")
            return
        }
        let root = URL(fileURLWithPath: panelWorkspacePath()).standardizedFileURL
        let target = root.appendingPathComponent(rel).standardizedFileURL
        guard target.path != root.path, target.path.hasPrefix(root.path + "/") else {
            _ = await hint("That path is outside the workspace.", kind: "error")
            return
        }
        do {
            try FileManager.default.removeItem(at: target)
        } catch {
            _ = await hint("Delete failed: \(error.localizedDescription)", kind: "error")
            return
        }
        clearWorkspaceTreeCache()
        _ = await hint("Deleted \(rel)")
    }

    /// URL of the workspace root directory shown in the right panel.
    func workspaceRootURL() -> URL {
        URL(fileURLWithPath: panelWorkspacePath())
    }

    // MARK: - Composer upload staging

    /// Staging root for composer uploads: `<arc home>/uploads`, with one
    /// subfolder per chat session. Deliberately NOT the workspace — a file
    /// dropped into the chat bar belongs to the conversation, not the project
    /// tree, and must survive workspace switches without polluting either.
    static func chatUploadsRootURL() -> URL {
        ArcHome.root.appendingPathComponent("uploads", isDirectory: true)
    }

    /// The staging folder for one chat's uploads, or nil when the id cannot
    /// name a single directory component (defensive: ids are internal, but a
    /// slashed id would otherwise escape the staging root).
    static func chatUploadDir(sessionID: String) -> URL? {
        let id = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !id.contains("/"), !id.contains("\\"), id != ".", id != ".." else { return nil }
        return ArcHome.root
            .appendingPathComponent("uploads", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
    }

    /// Delete every staged upload that belonged to a deleted chat. Missing
    /// folders are the normal case (a chat with no uploads) and are silent.
    static func removeChatUploads(sessionID: String) {
        guard let dir = Self.chatUploadDir(sessionID: sessionID) else { return }
        // Containment double-check before a recursive delete: the path must
        // still sit directly inside the staging root.
        guard dir.deletingLastPathComponent() == chatUploadsRootURL() else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    /// AGENTS.md / AGENT.md in the workspace root, if present.
    func workspaceContextURL() -> URL? {
        for candidate in ["AGENTS.md", "AGENT.md"] {
            let u = workspaceRootURL().appendingPathComponent(candidate)
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }
}

/// Map a harness tool emoji to its colorless line-drawing equivalent.
/// Unknown or nil emoji render nothing (or a generic file glyph for a
/// non-nil unknown), so no colored emoji ever reaches the UI.
/// the icon a tool's emoji maps to. one table: the view calls it, the legacy
/// string helper calls it, so a new emoji cannot light up in one surface only.
func toolIconName(_ emoji: String?) -> IconName? {
    guard let e = emoji, !e.isEmpty else { return nil }
    switch e {
    case "📋": return .fileText
    case "🔍": return .search
    case "💬": return .messageSquare
    case "➕": return .plus
    case "🗑️", "🗑": return .trash
    case "👥": return .user
    case "📄": return .file
    case "🌐": return .globe
    case "🔄": return .refreshCw
    case "💻": return .terminal
    case "🧠": return .database
    case "✏️", "✏": return .edit
    case "🎯": return .target
    case "⏹️", "⏹": return .stopCircle
    case "📚", "📖": return .book
    case "✅": return .check
    case "🚫": return .x
    default: return .file
    }
}

/// the same table as a view, so a typed row does not carry icon markup.
func toolIcon(_ emoji: String?) -> some WebUI.View {
    Group {
        if let name = toolIconName(emoji) {
            WebUIIcon(name, size: .small)
        }
    }
}

func toolEmojiIcon(_ emoji: String?) -> String {
    guard let name = toolIconName(emoji) else { return "" }
    return WebUIIcon(name, size: .small).markup.html
}


enum WebUIVersion {
    static let version = "1.0.0"
}

// MARK: - Log timestamps

private let logTimeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f
}()

/// Wall-clock label for a log line ("08:19:04").
func logTime(_ date: Date) -> String {
    logTimeFormatter.string(from: date)
}
