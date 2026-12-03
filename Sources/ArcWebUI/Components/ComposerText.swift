import WebUI
import WebUICore

/// The composer's textarea: one open tag that carries every consequence the
/// engine reads off it — the autogrow pass (`data-autogrow`), the draft's
/// per-chat identity and its server-rendered seed (no-webui 2.16.0's
/// `data-draft-id` / `data-draft-value`), the submit gesture and its clear
/// (no-webui 2.17.0's `data-submit-on-enter="plain"` /
/// `data-clear-on-submit`), and the routing attributes the composer's own
/// listeners key on.
///
/// **A component, not a modifier chain.** `chatMain()` participates in the
/// shell's `TupleView`, and the two draft behaviors on this textarea were the
/// fourth reproduction of D-5(a′): signal 11 in the render parity suite the
/// moment `DraftIdentity` + `DraftSeed` joined a six-modifier chain. Writing
/// the attributes into the element's own open tag adds the markup and leaves
/// the chain empty — the same mitigation `ChatScroller` and `ArcUploadZone` carry.
/// The tag is now a single `Element(.textarea, bag)` whose bag holds the typed
/// `ElementAttribute` values directly, so there is still no chain: the open tag
/// is the element's, not a stack of wrappers.
///
/// `session` is the conversation this draft belongs to, not a constant key: the
/// engine's identity change (a session switch) writes `seed` and rewrites
/// `webui-draft:<session>`, so the reader's unsubmitted text never leaks into
/// another chat. A same-identity patch leaves the reader's keystrokes alone.
/// `seed` travels separately from the element's own value because `value` is
/// written as the textarea's text content, which the engine's state restore
/// overwrites with the pre-patch value.
struct ComposerText: ArenaBackedView {
    /// the field identity — `id` and `name`, one spelling.
    var field: FieldID
    /// the routing identity the engine dispatches `data-event` on.
    var component: String
    var placeholder: String
    /// the server's text: both the rendered content and the draft's seed.
    var value: String
    /// the conversation whose draft this is.
    var session: String
    var rows: Int

    init(
        field: FieldID,
        component: String,
        placeholder: String = "",
        value: String = "",
        session: String,
        rows: Int = 1
    ) {
        self.field = field
        self.component = component
        self.placeholder = placeholder
        self.value = value
        self.session = session
        self.rows = rows
    }

    var viewNode: ViewNode {
        var attributes: [ElementAttribute] = []
        attributes.append(.id(field.rawValue))
        attributes.append(.name(field.rawValue))
        attributes.append(.rows(rows))
        if !placeholder.isEmpty {
            attributes.append(.placeholder(placeholder))
        }
        attributes.append(.data(name: "component-id", value: component))
        attributes.append(.attribute(AutogrowAttribute()))
        // `data-session` is read by the round4 UX-40 gate, which witnesses the
        // switch by it; the identity below is the engine's own key.
        attributes.append(.data(name: "session", value: session))
        attributes.append(.attribute(DraftIdentityAttribute(key: session)))
        attributes.append(.attribute(DraftSeedAttribute(text: value)))
        // the sheet's `.composer-bar textarea` rule owns the box: `min-height:
        // 24px` and the `max-height: 180px` cap the old client resizer computed
        // in JS both live there, so the element carries no inline style.
        attributes.append(.data(name: "prevent-enter", value: "send"))
        // the submit gesture is the ENGINE's (no-webui 2.17.0): `.plain` submits
        // on Enter and leaves Shift+Enter a newline, the binder returns early on
        // an IME composition, and `data-clear-on-submit` empties the field on
        // the submit event. A textarea opts in by value, never by presence.
        attributes.append(.attribute(SubmitOnEnterAttribute(mode: .plain)))
        attributes.append(.attribute(ClearOnSubmitAttribute()))
        // focus on appearance (no-webui 3.1.0, A16d): boot and every patch that
        // inserts/replaces this textarea put the caret here when NOTHING holds
        // focus — the new-chat click and the post-submit re-render both land
        // here, and a reader mid-field elsewhere is never interrupted. It
        // retires the overlay's new-chat caret and the post-patch marker seam.
        attributes.append(.attribute(FocusOnAppearAttribute()))
        return Element(.textarea, attributes) { Text(value) }.viewNode
    }
}
