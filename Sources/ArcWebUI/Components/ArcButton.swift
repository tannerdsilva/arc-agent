import WebUI

/// A typed button that replaces `Helpers.btn(...)` and every literal `<button>`.
///
/// Content has exactly one source: a text label, or a view builder — never both.
/// The two initializers below are the macro's generated pair, written out now
/// that the open tag is typed: the label form takes the text unlabelled, the
/// builder form takes the closure last.
///
/// `component: nil` and `component: ""` both omit `data-component-id` — the
/// engine matches on attribute presence, so `data-component-id=""` would shadow
/// its container and swallow the click. A non-empty component emits the attribute.
///
/// `routing` is the typed escape for the four sites whose `data-component-id`
/// differs from their `id` (`cb-send`→`stop-turn`, `sk-edit`→`skill-edit`,
/// `sk-delete`→`skill-delete`, `skill-new-main`→`skill-new`). When `routing` is
/// non-nil it wins over `component`; otherwise `component` is used as before.
///
/// `disabled` and `hidden` emit the framework's bare presence spelling, never
/// `name="false"`, and are omitted when false.
///
/// `attributes` is the typed seam a render-time call site used to fill with
/// raw attribute text: behaviors (`DismissStack`, `FocusReturn`,
/// `Clipboard`, `DrawerToggle`) and vocabulary values (`Aria`) ride the same
/// `[ElementAttribute]` bag the element serializes. `control` is the typed
/// registration door — the arena resolves it against the render pass, registers
/// the handler and folds the routing pair into this element's own open tag.
public struct ArcButton: ArenaBackedView {

	public enum ButtonType: String, Sendable {
		case button = "button"
		case submit = "submit"
	}

	public var id: String? = nil
	public var component: String? = nil
	public var routing: ComponentID? = nil
	public var `class`: ClassName
	public var type: ButtonType = .button
	public var tabIndex: Int? = nil
	public var disabled: Bool = false
	public var hidden: Bool = false
	/// typed extras, in the caller's order — replaces the retired raw-string
	/// seam. emitted after `id` and before the routing identity, the slot the
	/// old seam occupied.
	public var attributes: [ElementAttribute] = []
	/// the render-time interaction this button carries (replaces
	/// `controlAttributes` text): the arena registers it and folds its pair in.
	public var control: ControlBinding? = nil

	let content: ViewNode

	public init(
		_ label: String,
		id: String? = nil,
		component: String? = nil,
		routing: ComponentID? = nil,
		class: ClassName,
		type: ButtonType = .button,
		tabIndex: Int? = nil,
		disabled: Bool = false,
		hidden: Bool = false,
		attributes: [ElementAttribute] = [],
		control: ControlBinding? = nil
	) {
		self.id = id
		self.component = component
		self.routing = routing
		self.class = `class`
		self.type = type
		self.tabIndex = tabIndex
		self.disabled = disabled
		self.hidden = hidden
		self.attributes = attributes
		self.control = control
		self.content = Text(label).viewNode
	}

	public init(
		id: String? = nil,
		component: String? = nil,
		routing: ComponentID? = nil,
		class: ClassName,
		type: ButtonType = .button,
		tabIndex: Int? = nil,
		disabled: Bool = false,
		hidden: Bool = false,
		attributes: [ElementAttribute] = [],
		control: ControlBinding? = nil,
		@ElementBuilder views: () -> ViewNode
	) {
		self.id = id
		self.component = component
		self.routing = routing
		self.class = `class`
		self.type = type
		self.tabIndex = tabIndex
		self.disabled = disabled
		self.hidden = hidden
		self.attributes = attributes
		self.control = control
		self.content = views()
	}

	public var viewNode: ViewNode {
		var bag: [ElementAttribute] = []
		if let id { bag.append(.id(id)) }
		// emitted before `component` so a control that supplies its own
		// data-component-id keeps the attribute where it has always sat.
		bag += attributes
		let componentId = routing.map { $0.value } ?? component
		if let componentId, !componentId.isEmpty {
			bag.append(.data(name: "component-id", value: componentId))
		}
		if !self.class.value.isEmpty {
			bag.append(.class(self.class))
		}
		bag.append(.type(type.rawValue))
		if let tabIndex { bag.append(.tabindex(tabIndex)) }
		if disabled { bag.append(.flag(.disabled)) }
		if hidden { bag.append(.flag(.hidden)) }
		return Element(.button, bag, control: control) { content }.viewNode
	}
}
