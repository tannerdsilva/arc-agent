import Foundation
import Testing
import ArcAgentCore
import WebUI
import WebUICore

@testable import ArcWebUI

extension ArcWebUITestRoot {
    /// D1 — "Reply with Section" end to end.
    ///
    /// The server half of this feature survived the client-overlay eradication
    /// (`AppState.addPendingContext`, the chip renderer, `handleSelectionContextAdd`,
    /// `composeWithPendingContexts`); what was dropped with `overlay.js` was the
    /// client that raised the pill and sent the selection. no-webui 6.0.0 ships
    /// that client as a behavior (`data-selection-quote`), so arc's whole half is
    /// the attribute on the scroller, the pill's appearance in the sheet, and this
    /// contract: the engine's frame is
    /// `{ component, event: "click", data: { payload: <selectedText> } }`, which is
    /// exactly what `wire(router, id: "selection-context-add", …)` already answers.
    @Suite("Selection quote contract", .serialized)
    struct SelectionQuoteContractTests {

        // MARK: - readers

        /// the scroller's open tag out of a rendered chat pane.
        static func scrollerTag(_ html: String) -> String? {
            html.range(of: #"<div [^>]*id="chat-scroll"[^>]*>"#, options: .regularExpression)
                .map { String(html[$0]) }
        }

        /// the fixture chat the quote region lives in (sess-a, one message).
        static func chatApp() -> AppState {
            var fixture = AppState.RenderFixture()
            fixture.activeSessionID = "sess-a"
            fixture.sessions = [
                Session(id: "sess-a", createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                        updatedAt: Date(timeIntervalSince1970: 1_700_000_000), title: "Chat",
                        messageCount: 1, messages: [Message(role: .user, content: "hi")]),
            ]
            return AppState(renderFixture: fixture)
        }

        /// one quote click through the real boot wiring: the engine's frame shape,
        /// component id and event, with the selection in `payload`.
        static func clickQuote(_ controller: Controller, _ router: EventRouter, text: String) async -> HandlerOutcome {
            await router.dispatch(EventData(
                component: ComponentID("selection-context-add"), event: "click",
                data: ["payload": .string(text)]))
        }

        // MARK: - (a) the scroller declares the region

        @Test("the chat scroller carries the engine's quote region and its label")
        func scrollerDeclaresQuoteRegion() async {
            let tag = Self.scrollerTag(await RenderedMarkup.chatMain())
            #expect(tag != nil, "the chat pane must render #chat-scroll")
            #expect(tag?.contains(#"data-selection-quote="selection-context-add|Reply with Section""#) == true,
                    "the scroller must be the engine's quote root, naming the handler arc wires: \(tag ?? "no tag")")
            // the engine binds per root; the component half has to be the id
            // `wireGroup_chat` registers, or the click is a dropped frame.
            #expect(tag?.contains("data-selection-quote=\"selection-context-add|") == true,
                    "the quote root must dispatch arc's `selection-context-add`: \(tag ?? "no tag")")
        }

        @Test("attaching the behavior leaves the scroller's existing attributes in order")
        func scrollerAttributeOrderIsIntact() async {
            let tag = Self.scrollerTag(await RenderedMarkup.chatMain()) ?? ""
            let order = ["id=\"chat-scroll\"", "class=\"chat-scroll\"", "data-session=",
                         "data-follow=\"bottom\"", "data-reading-keys", "data-scroll-key=",
                         "tabindex=\"0\"", "data-selection-quote="]
            var cursor = tag.startIndex
            for attribute in order {
                guard let found = tag.range(of: attribute, range: cursor..<tag.endIndex) else {
                    Issue.record("`\(attribute)` is missing from the scroller open tag or out of order: \(tag)")
                    return
                }
                cursor = found.upperBound
            }
        }

        // MARK: - (b) the click becomes a pending context chip

        @Test("a quote click adds a Context chip the composer renders")
        func quoteClickAddsChip() async {
            let app = Self.chatApp()
            let controller = Controller(app: app, push: { _ in })
            let router = EventRouter()
            await controller.wireAll(router)

            let selected = "let answer = 42\nprint(answer)"
            _ = await Self.clickQuote(controller, router, text: selected)

            let contexts = await app.pendingContexts
            #expect(contexts.count == 1, "one quote click must stage exactly one context block")
            #expect(contexts.first?.name == "Context 1", "arc parity names chips positionally: \(contexts)")
            #expect(contexts.first?.text == selected, "the payload must ride through verbatim")

            let composer = await app.composerHTML().markup.html
            #expect(composer.contains("id=\"composer-selection-chips\""),
                    "the composer must render the chip region it declares")
            #expect(composer.contains("data-component-id=\"selection-context-del\""),
                    "the chip region must be wired to the handler its ✕ dispatches: the browser gate presses this control and nothing else")
            #expect(composer.contains("Context 1"), "the chip must name the block")
            #expect(composer.contains("data-selection-id=\"ctx-1\""),
                    "the chip must carry the id its remove control targets")
            #expect(composer.contains("class=\"selection-context-remove\""),
                    "the chip must render the ✕ control the gate resolves by id")
            #expect(composer.contains("let answer = 42"),
                    "the chip's blockquote preview must show the selection")
        }

        // MARK: - (c) the chip's remove control drops it

        @Test("removing the chip drops it from the composer")
        func removingChipDropsIt() async {
            let app = Self.chatApp()
            let controller = Controller(app: app, push: { _ in })
            let router = EventRouter()
            await controller.wireAll(router)

            _ = await Self.clickQuote(controller, router, text: "quoted text")
            #expect(await app.pendingContexts.count == 1, "precondition: the chip is staged")

            _ = await router.dispatch(EventData(
                component: ComponentID("selection-context-del"), event: "click",
                data: ["targetId": .string("ctx-1")]))

            #expect(await app.pendingContexts.isEmpty, "the chip's ✕ must remove its block")
            let composer = await app.composerHTML().markup.html
            #expect(!composer.contains("id=\"composer-selection-chips\""),
                    "an empty pending set must render no chip region")
            #expect(!composer.contains("Context 1"), "the removed chip must not survive in the composer")
        }

        // MARK: - (d) the sent message inlines the blockquote

        @Test("the message the turn receives carries the Context blockquote form")
        func sentMessageInlinesContext() async {
            let app = Self.chatApp()
            let controller = Controller(app: app, push: { _ in })
            let router = EventRouter()
            await controller.wireAll(router)

            _ = await Self.clickQuote(controller, router, text: "first line\nsecond line")

            // `submitChat` hands exactly this string to `runTurn`/`queueSend`
            // (`withContexts`), so it is the message the model receives.
            let sent = await app.composeWithPendingContexts("What does this mean?")
            #expect(sent == "What does this mean?\n\n**Context 1:**\n> first line\n> second line",
                    "the context must inline as `**Context N:**` + blockquote lines; got: \(sent)")

            // and the block is consumed exactly once: a second compose (the next
            // turn) must not inline it again.
            await app.clearPendingContexts()
            let after = await app.composeWithPendingContexts("next")
            #expect(after == "next", "a cleared pending set must not leave a blockquote behind: \(after)")
        }
    }
}
