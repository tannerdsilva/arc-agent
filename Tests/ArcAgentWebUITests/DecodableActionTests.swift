import Foundation
import Testing
import WebUI
import WebUICore

@testable import ArcWebUI

/// the typed action families: the wire identity round-trips, a malformed frame
/// decodes to `nil`, and a container's `.onAction` registration never hands a
/// foreign family's frame to its handler.
///
/// the frame shapes are minted the way the page mints them (`key.wireID`), then
/// read back through the same `ActionKey(wireID:)` the router uses, so the two
/// halves cannot drift while this suite stays green.
extension ArcWebUITestRoot {

    @Suite("decodable action", .serialized)
    struct DecodableActionTests {

        /// one frame the client could have produced: the action's own identity,
        /// split and decoded again.
        private static func roundTrip<A: DecodableAction>(_ action: A) -> A? {
            guard let key = ActionKey(wireID: action.key.wireID) else { return nil }
            return A(key: key, event: EventData(component: ComponentID("probe"), event: .click))
        }

        /// a frame spelled by hand, for the malformed cases the encoder cannot
        /// mint.
        private static func decode<A: DecodableAction>(_ wire: String, as: A.Type) -> A? {
            guard let key = ActionKey(wireID: wire) else { return nil }
            return A(key: key, event: EventData(component: ComponentID("probe"), event: .click))
        }

        private static let session = "sess/with.dots-and_underscores"
        private static let todoID = "todo 1/ü&x"

        // MARK: round trip

        @Test("message actions round-trip through the wire identity")
        func messageActionsRoundTrip() throws {
            let regenerate = try #require(Self.roundTrip(
                MessageActionRoute.regenerate(sessionID: Self.session, messageIndex: 9)))
            #expect(regenerate == .regenerate(sessionID: Self.session, messageIndex: 9))

            let fork = try #require(Self.roundTrip(
                MessageActionRoute.fork(sessionID: Self.session, messageIndex: 0)))
            #expect(fork == .fork(sessionID: Self.session, messageIndex: 0))
            #expect(MessageActionRoute.regenerate(sessionID: Self.session, messageIndex: 9).key.wireID
                    != MessageActionRoute.fork(sessionID: Self.session, messageIndex: 9).key.wireID,
                    "regenerate and fork must not share an identity")
        }

        @Test("a payload-free todo action writes the bare verb")
        func payloadFreeTodoWritesBareVerb() {
            #expect(TodoAction.runAll.key.wireID == "todo~run-all")
            #expect(TodoAction.clearDone.key.wireID == "todo~clear-done")
            #expect(Self.roundTrip(TodoAction.runAll) == .runAll)
            #expect(Self.roundTrip(TodoAction.clearDone) == .clearDone)
        }

        @Test("todo row actions round-trip a payload with spaces and slashes")
        func todoRowRoundTrip() throws {
            let toggle = try #require(Self.roundTrip(TodoAction.toggle(Self.todoID)))
            #expect(toggle == .toggle(Self.todoID))
            #expect(try #require(Self.roundTrip(TodoAction.run(Self.todoID))) == .run(Self.todoID))
            #expect(try #require(Self.roundTrip(TodoAction.remove(Self.todoID))) == .remove(Self.todoID))
            // the escaped form is what makes the payload reversible; the literal
            // spelling would have lost the space and the slash.
            #expect(TodoAction.toggle(Self.todoID).key.wireID.contains("@"))
        }

        // MARK: malformed rejection

        @Test("another family's frame decodes to nothing")
        func foreignFamilyRejected() {
            #expect(Self.decode("queue~run-all", as: TodoAction.self) == nil)
            #expect(Self.decode("message-action~fork~sess-a~2", as: TodoAction.self) == nil)
            #expect(Self.decode("todo~toggle~a", as: MessageActionRoute.self) == nil)
        }

        @Test("a missing slot decodes to nothing")
        func missingSlotRejected() {
            #expect(Self.decode("todo~toggle", as: TodoAction.self) == nil)
            #expect(Self.decode("message-action~fork~sess-a", as: MessageActionRoute.self) == nil)
            #expect(Self.decode("todo~run-all~extra-none", as: TodoAction.self) == nil)
        }

        @Test("an extra slot decodes to nothing")
        func extraSlotRejected() {
            #expect(Self.decode("todo~run-all~x", as: TodoAction.self) == nil)
            #expect(Self.decode("todo~toggle~x~y", as: TodoAction.self) == nil)
            #expect(Self.decode("message-action~fork~sess-a~1~2", as: MessageActionRoute.self) == nil)
        }

        @Test("an undecodable slot decodes to nothing")
        func undecodableSlotRejected() {
            // `_` is outside the literal alphabet and the segment carries no
            // escape marker, so `ActionPart.decoded` answers nil.
            #expect(Self.decode("todo~toggle~not_literal", as: TodoAction.self) == nil)
            // `@` promises base64url that is not there.
            #expect(Self.decode("todo~toggle~@!!!", as: TodoAction.self) == nil)
            #expect(Self.decode("message-action~fork~sess-a~not-a-number", as: MessageActionRoute.self) == nil)
            #expect(Self.decode("message-action~fork~sess-a~-1", as: MessageActionRoute.self) == nil)
        }

        @Test("an unknown verb decodes to nothing")
        func unknownVerbRejected() {
            #expect(Self.decode("todo~explode~x", as: TodoAction.self) == nil)
            #expect(Self.decode("message-action~pin~sess-a~1", as: MessageActionRoute.self) == nil)
        }

        // MARK: the emitted attribute

        @Test("a typed child emits data-action and registers nothing")
        func typedChildEmitsDataActionOnly() async {
            let html = await ArcButton("Fork", component: nil, class: "ghost-btn")
                .action(MessageActionRoute.fork(sessionID: "sess-a", messageIndex: 3))
                .markup.html
            #expect(html.contains("data-action=\"message-action~fork~sess-a~3\""),
                    "the identity must ride data-action: \(html)")
            #expect(!html.contains("data-component-id"),
                    "a typed child must not route itself — the container owns the registration: \(html)")
        }

        // MARK: the container door

        /// a handler that counts the frames it was handed, so "never reaches the
        /// handler" is observed rather than assumed.
        private actor Counter {
            private(set) var count = 0
            func bump() { count += 1 }
        }

        @Test("a foreign family's frame never reaches the container handler")
        func foreignFrameNeverReachesHandler() async throws {
            let router = EventRouter()
            let counter = Counter()
            let html = await RenderContext.$current.withValue(
                RenderContext(router: router, session: .default)
            ) {
                await Div(id: "probe") {
                    Text("row")
                }
                .onAction(MessageActionRoute.self, id: "probe") { _, _ in
                    await counter.bump()
                    return .refresh
                }
                .markup.html
            }
            #expect(html.contains("data-component-id=\"probe\""))
            #expect(router.handlerCount(in: .default) == 1)

            // a frame of this family reaches the handler once…
            let own = await router.dispatch(EventData(
                component: ComponentID("probe"), event: .click,
                data: ["actionKey": .string("message-action~fork~sess-a~3")]))
            #expect(own.isRefresh)
            #expect(await counter.count == 1)

            // …and a foreign family, a malformed frame, and a missing key do not.
            for wire in ["queue~run-all", "message-action~fork~sess-a", "message-action~fork~sess_a~3"] {
                let outcome = await router.dispatch(EventData(
                    component: ComponentID("probe"), event: .click,
                    data: ["actionKey": .string(wire)]))
                #expect(outcome.fragments.isEmpty, "\(wire) must answer with no fragments")
                #expect(!outcome.isRefresh, "\(wire) must not re-render")
            }
            let empty = await router.dispatch(EventData(
                component: ComponentID("probe"), event: .click, data: [:]))
            #expect(empty.fragments.isEmpty)
            #expect(await counter.count == 1, "only the decodable frame reaches the handler")
        }

        @Test("the message footer renders one container and typed children")
        func messageFooterShape() async {
            let app = AppState(renderFixture: .init())
            let action = MessageAction.regenerate(sessionID: "sess-a", messageIndex: 4)
            let html = await app.messageActionsHTML([action]).markup.html
            #expect(html.components(separatedBy: "data-component-id=\"msg-actions\"").count - 1 == 1,
                    "one container for the row: \(html)")
            #expect(html.contains("data-action=\"message-action~regenerate~sess-a~4\""),
                    "the regenerate control carries its typed identity: \(html)")
            #expect(!html.contains("id=\"regen-"), "the row no longer routes by element id: \(html)")
        }

        /// a control that carries both attributes can never reach its container:
        /// `findComponent` stops at the control itself, and the engine's
        /// `actionKey` walk stops before the boundary element.
        @Test("no typed child is also an event boundary")
        func typedChildrenAreNotBoundaries() async {
            let controls = await RenderedMarkup.allControls()
            #expect(controls.count > 50, "the rendered scan found \(controls.count) controls — the scan is broken")
            let offenders = controls
                .filter { $0.tag.contains("data-action=") && $0.tag.contains("data-component-id=") }
                .map { "\($0.region): \($0.tag.prefix(140))" }
            #expect(offenders.isEmpty,
                    "a typed child must register nothing; these carry a boundary too:\n\(offenders.joined(separator: "\n"))")
        }
    }
}
