import Testing
@testable import ArcWebUI
import ArcAgentCore
import WebUICore

extension ArcWebUITestRoot {

    /// The invariant pin: every registration that the `Controller` installs is
    /// written out in a `wireGroup_*` registrar, never left to generation. The
    /// only literal-id `wire` calls that remain are the two documented escapes
    /// (`sidebar-plugin-toggle`) plus the `cat-pick` handler (its `contextmenu`
    /// arm rides the string-event overload). Nav is no longer among them: it
    /// registers at render time through the control's own id in `railButton`.
    ///
    /// This is the dispatch-fallback gate the plan pins at Wave 4
    /// (strict-dom's `registeredComponentIDs(in:)` + `WirePairingTests` are not
    /// yet available).
    ///
    /// The proof: drive `wireAll(router)` into a fresh router, then for every
    /// group drive the group's own `wireGroup_<g>(router)` into a fresh router
    /// and assert the exact handler count. Deleting one `wire` line from a
    /// registrar drops exactly one group's count, so this pin turns only one
    /// way. `wireAll` must register exactly 157 at the 6.0.0 closeout (M8):
    /// M5 replaced six boot wires with render-time action containers (the
    /// message footer, the todos panel, the session list, the queue panel, the
    /// profile list and the row menu), so the 163 M3 measured fell to 157. The
    /// six render-time registrations are pinned by their own tests below
    /// (`todosRegisterAtRenderTime`, `sessionListRegistersAtRenderTime`,
    /// `messageFooterRegistersAtRenderTime`), so the boot count and the render
    /// pass are guarded together rather than one number standing in for both.
    ///
    /// The count is read from `hostHandlerCount`, not `handlerCount(in: .default)`:
    /// since no-webui 2.8.0 a registration made without a session lands in the
    /// router's HOST table (§22.1/D1), not in `.default`. `.default` is a real
    /// render session for tokenless pages, and counting it here would read zero
    /// for a fully wired host — a pin that cannot tell "nothing registered" from
    /// "everything registered in the other scope".
    ///
    /// The 12
    /// `nav-\(id)` registrations moved to the render pass (see
    /// `NavRoutingContractTests`), and toasts, insights, logs, the
    /// scheduled-tasks boundary, tools, the context pane and settings followed
    /// (`ToastRenderContractTests`, `InsightsRenderContractTests`,
    /// `LogsRenderContractTests`, `CronRenderContractTests`,
    /// `ToolsRenderContractTests`, `CtxpaneRenderContractTests`,
    /// `SettingsRenderContractTests`), which is why the count sits 38 below the
    /// upstream line's 195 rather than at it.
    @Suite("wiring invariant", .serialized)
    struct WiringInvariantTests {

        private static let push: @Sendable ([FragmentUpdate]) async -> Void = { _ in }

        /// the measured boot registration floor at the 6.0.0 closeout (M8): 157.
        /// the per-group counts below sum the registrars; this number is the
        /// whole host table `wireAll` produces, render-time registrations excluded.
        static let bootHandlerFloor = 157

        /// records the batches a handler hands the door.
        private actor Door {
            private(set) var batches: [[FragmentUpdate]] = []
            nonisolated var push: @Sendable ([FragmentUpdate]) async -> Void {
                { [weak self] updates in await self?.record(updates) }
            }
            private func record(_ updates: [FragmentUpdate]) { batches.append(updates) }
        }

        /// One shared `AppState` for the whole suite. Each test builds its own
        /// router and controller, but reusing a single `AppState` avoids the
        /// per-test `AsyncHTTPClient` teardown trap
        /// (`Fatal error: Client not shut down before the deinit`) that a
        /// fresh `AppState` per test would hit on suite teardown.
        private static let app = AppState(renderFixture: .init())

        @Test("every chat handler is registered after wireGroup_chat")
        func chatGroupHasExactCount() async throws {
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: Self.push)
            controller.wireGroup_chat(router)
            #expect(router.hostHandlerCount == 43, "chat group registration drifted: the session list (`sess-list`) and its rows register at render time, not at boot")
        }

        // settings register at render time across `settingsMain`'s sections,
        // so there is no boot group to count here: see
        // `SettingsRenderContractTests`.

        @Test("every settings_admin handler is registered after wireGroup_settings_admin")
        func settingsAdminGroupHasExactCount() async throws {
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: Self.push)
            controller.wireGroup_settings_admin(router)
            #expect(router.hostHandlerCount == 40, "settings_admin group registration drifted")
        }

        @Test("every skills handler is registered after wireGroup_skills")
        func skillsGroupHasExactCount() async throws {
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: Self.push)
            controller.wireGroup_skills(router)
            #expect(router.hostHandlerCount == 15, "skills group registration drifted")
        }

        @Test("every profiles handler is registered after wireGroup_profiles")
        func profilesGroupHasExactCount() async throws {
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: Self.push)
            controller.wireGroup_profiles(router)
            #expect(router.hostHandlerCount == 10, "profiles group registration drifted: the profile list registers at render time")
        }

        @Test("every mcp handler is registered after wireGroup_mcp")
        func mcpGroupHasExactCount() async throws {
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: Self.push)
            controller.wireGroup_mcp(router)
            #expect(router.hostHandlerCount == 8, "mcp group registration drifted")
        }

        @Test("every chatmenu handler is registered after wireGroup_chatmenu")
        func chatmenuGroupHasExactCount() async throws {
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: Self.push)
            controller.wireGroup_chatmenu(router)
            #expect(router.hostHandlerCount == 5, "chatmenu group registration drifted: the row menu (`chat-menu-actions`) and the rename dialog register at render time")
        }

        @Test("every workspaces handler is registered after wireGroup_workspaces")
        func workspacesGroupHasExactCount() async throws {
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: Self.push)
            controller.wireGroup_workspaces(router)
            #expect(router.hostHandlerCount == 6, "workspaces group registration drifted")
        }

        @Test("every queue handler is registered after wireGroup_queue")
        func queueGroupHasExactCount() async throws {
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: Self.push)
            controller.wireGroup_queue(router)
            #expect(router.hostHandlerCount == 5, "queue group registration drifted: the panel registers at render time")
        }

        // tools register at render time in `toolsPanel`, so there is no boot
        // group to count here: see `ToolsRenderContractTests`.

        @Test("every plugins handler is registered after wireGroup_plugins")
        func pluginsGroupHasExactCount() async throws {
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: Self.push)
            controller.wireGroup_plugins(router)
            #expect(router.hostHandlerCount == 2, "plugins group registration drifted")
        }

        // logs register at render time in `logsPanel`, so there is no boot
        // group to count here: see `LogsRenderContractTests`.

        // toasts register at render time in `toastsShell`, so there is no boot
        // group to count here: see `ToastRenderContractTests` (added with the
        // group).

        // insights register at render time in `insightsPanel`, so there is no
        // boot group to count here: see `InsightsRenderContractTests`.

        @Test("every todos handler is registered after wireGroup_todos")
        func todosGroupHasExactCount() async throws {
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: Self.push)
            controller.wireGroup_todos(router)
            #expect(router.hostHandlerCount == 0,
                    "the todos panel registers at render time (action container + form submit), not at boot")
        }

        @Test("the todos panel registers its container and submit in the render pass")
        func todosRegisterAtRenderTime() async throws {
            let router = EventRouter()
            let html = await RenderContext.$current.withValue(
                RenderContext(router: router, session: .default)
            ) {
                await Self.app.todosTasksHTML().markup.html
            }
            #expect(router.handlerCount(in: .default) == 2,
                    "one action container for the row verbs and one submit for the add form")
            #expect(html.contains("data-component-id=\"todos\""), "the card is the action container")
            #expect(html.contains("data-component-id=\"todo-add-form\""), "the form owns its submit")
        }

        @Test("the session list and row menu register in the render pass")
        func sessionListRegistersAtRenderTime() async throws {
            var fixture = AppState.RenderFixture()
            fixture.sessions = [
                Session(id: "sess-a", title: "Session A", messageCount: 2),
                Session(id: "sess-b", title: "Session B", messageCount: 1),
            ]
            fixture.activeSessionID = "sess-a"
            let app = AppState(renderFixture: fixture)
            let router = EventRouter()
            let html = await RenderContext.$current.withValue(
                RenderContext(router: router, session: .default)
            ) {
                await app.chatPanel().markup.html
            }
            #expect(router.handlerCount(in: .default) == 2,
                    "one chat-row container (`sess-list`) and one row-menu container (`chat-menu-actions`); one registration serves every row")
            #expect(html.contains("data-component-id=\"sess-list\""),
                    "the list body owns the row clicks")
            #expect(html.contains("data-component-id=\"chat-menu-actions\""),
                    "the menu wrapper owns the row menu; it is not `chat-menu`, which the rename form's submit boundary keeps")
            let encA = enc("sess-a")
            #expect(html.contains("id=\"s-open-\(encA)\""),
                    "the row opener keeps the DOM id the browser matrix clicks")
            #expect(html.contains("data-action=\"chat-row~open~sess-a\""),
                    "and the typed action the render-time container decodes")
            #expect(html.contains("id=\"sm-rename-\(encA)\"")
                    && html.contains("id=\"sm-copy-\(encA)\"")
                    && html.contains("id=\"sm-pin-\(encA)\""),
                    "the row menu's entries keep the DOM ids the browser matrix targets")
        }

        @Test("every cron handler is registered after wireGroup_cron")
        func cronGroupHasExactCount() async throws {
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: Self.push)
            controller.wireGroup_cron(router)
            #expect(router.hostHandlerCount == 10,
                    "cron group: 8 schedule-editor change wires + task-search input + deliver preset — `tasks` itself registers at render time through `tasksBoundary`")
        }

        @Test("every regen handler is registered after wireGroup_regen")
        func regenGroupHasExactCount() async throws {
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: Self.push)
            controller.wireGroup_regen(router)
            #expect(router.hostHandlerCount == 1, "regen group registration drifted")
        }

        @Test("the message footer registers its container in the render pass")
        func messageFooterRegistersAtRenderTime() async throws {
            let router = EventRouter()
            let html = await RenderContext.$current.withValue(
                RenderContext(router: router, session: .default)
            ) {
                await Self.app.messageActionsHTML([.fork(sessionID: "sess-a", messageIndex: 1)]).markup.html
            }
            #expect(router.handlerCount(in: .default) == 1,
                    "one container registration serves every typed control in the row")
            #expect(html.contains("data-component-id=\"msg-actions\""))
            #expect(html.contains("data-action=\"message-action~fork~sess-a~1\""))
        }

        @Test("wireAll registers exactly 157 handlers (kanban cards wires included)")
        func wireAllRegistersExactly157() async throws {
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: Self.push)
            await controller.wireAll(router)

            let count = router.hostHandlerCount
            #expect(
                count == Self.bootHandlerFloor,
                "wireAll must register exactly \(Self.bootHandlerFloor) handlers: the message footer, the todos panel, the session list, the queue panel, the profile list and the row menu register at render time now (six fewer boot wires), while the kanban-agent popover forms and close buttons remain, got \(count)")
        }

        /// A non-listed id has no handler: the router answers empty fragments.
        @Test("an unregistered id dispatches to no handler")
        func unregisteredIdDispatchesEmpty() async throws {
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: Self.push)
            await controller.wireAll(router)

            let outcome = await router.dispatch(
                EventData(component: ComponentID("no-such-id"), event: "click", data: [:]))
            #expect(outcome.fragments.isEmpty,
                    "an unregistered id must not answer — the allowlist leaks nothing")
        }

        /// Prove the pin turns: `chat-new` is named by `wireGroup_chat`, so it
        /// answers. The ratchet only turns one direction — a registered id
        /// cannot be untyped.
        ///
        /// "Answers" is an outcome now (no-webui 2.12.0), not a push: the
        /// handler's return type picks the registration, so `chat-new` declares
        /// `HandlerOutcome` and answers `.refresh` — the server re-renders the
        /// dispatch session's page and the edge is never asked.
        @Test("the ratchet turns one direction: registered ids cannot be untyped")
        func ratchetTurnsOneDirection() async throws {
            let door = Door()
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: door.push)
            await controller.wireAll(router)

            let outcome = await router.dispatch(
                EventData(component: ComponentID("chat-new"), event: "click", data: [:]))
            #expect(outcome.isRefresh,
                    "chat-new answers .refresh: the server re-renders the dispatch session's page")
            #expect(await door.batches.isEmpty,
                    "a handler's structure is an outcome, not a push — the edge is not asked")
            #expect(outcome.fragments.isEmpty,
                    "the refresh crosses the outcome, not the socket — the server has nothing to write")
        }

        /// The upload repaint seam: an HTTP upload returns no `FragmentUpdate`,
        /// and 2.11.0's zone dispatches `upload-complete` on the workspace-panel
        /// zone (`ws-drop`) or on the composer form. The panel handler must be
        /// registered, carry no payload work, and answer exactly one refresh —
        /// the tree is re-rendered by the server, never by the client.
        @Test("ws-drop asks the door for a render and writes nothing on the socket")
        func workspaceUploadAsksForRender() async throws {
            let door = Door()
            let router = EventRouter()
            let controller = Controller(app: Self.app, push: door.push)
            await controller.wireAll(router)

            let outcome = await router.dispatch(
                EventData(component: ComponentID("ws-drop"),
                          event: .custom("upload-complete"),
                          data: ["path": .string("notes.txt"), "bytes": .string("3")]))
            #expect(outcome.fragments.isEmpty,
                    "the refresh crosses the outcome, not the originating socket")
            #expect(outcome.isRefresh,
                    "a landed panel upload must ask for exactly one render")
            #expect(await door.batches.isEmpty,
                    "the refresh is the server's, not the edge's — nothing is pushed")
        }
    }
}
