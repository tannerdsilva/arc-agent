import WebUI

/// The chat transcript scroller: one open tag that states the engine's three
/// scroll consequences — follow across deltas (`data-follow`), the reading
/// keys (`data-reading-keys`) and the per-session position memory
/// (`data-scroll-key`, keyed by conversation) — plus the focusability the
/// reading keys need. The engine writes `data-follow-state="away"` itself;
/// that output is never an input here.
///
/// **A component, not a modifier chain**, for the same reason `ArcUploadZone` is
/// one: `chatMain()` participates in the shell's `TupleView`, and four more
/// modifier nodes on this element segfault every render (measured: signal 11
/// in the render-parity suite — the D-5(a′) bad pack-copy retain, not a stack
/// overflow). The attributes are the element's own typed bag now, so the open
/// tag is one `Element(.div, attributes)` and the chain stays empty.
///
/// `session` is the conversation id, not a constant key: a rail return
/// restores this chat's offset and a session switch never inherits another
/// chat's. The engine ignores an empty key, so an unauthenticated render emits
/// none.
struct ChatScroller: ArenaBackedView {
    /// the id the scroller is keyed by — `chat-scroll` in the chat panel.
    var id: String
    /// the conversation this transcript belongs to; the scroll-memory key.
    var session: String
    let content: ViewNode

    init(
        id: String = "chat-scroll",
        session: String,
        @ElementBuilder content: () -> ViewNode
    ) {
        self.id = id
        self.session = session
        self.content = content()
    }

    var viewNode: ViewNode {
        var attributes: [ElementAttribute] = []
        attributes.append(.id(id))
        attributes.append(.class(ClassName(.chatScroll)))
        attributes.append(.data(name: "session", value: session))
        attributes.append(.attribute(ScrollFollowAttribute(mode: .bottom)))
        attributes.append(.attribute(ReadingKeysAttribute()))
        if !session.isEmpty {
            attributes.append(.attribute(ScrollKeyAttribute(key: session)))
        }
        // `data-reading-keys` acts only while the region contains focus.
        attributes.append(.tabindex(0))
        return Element(.div, attributes) { content }.viewNode
    }
}
