import WebUI

/// A toggle switch: `label.switch > input[type=checkbox][data-no-restore] +
/// span.track + span.knob`. Used at 13 sites.
///
/// `component: nil` and `component: ""` both omit `data-component-id`.
/// `on` emits the framework's bare `checked`; `value` is the checkbox's `value`
/// attribute (several arc switches carry `sk-toggle-<enc>` / `ts-<enc>` there and
/// their change wires read it).
///
/// `attributes` is the typed seam a render-time call site used to fill with
/// raw attribute text; `control` is the typed registration door — the arena
/// registers the handler and folds the routing pair into the input's own open tag.
public struct ArcSwitch: ArenaBackedView {
	public let id: String
	public let on: Bool
	public let component: String?
	public let event: String?
	public let value: String?
	public let ariaLabel: String?
	/// typed extras emitted after the routing identity — the slot the old seam
	/// occupied.
	public var attributes: [ElementAttribute] = []
	/// the render-time interaction this switch carries (replaces
	/// `controlAttributes` text).
	public var control: ControlBinding? = nil

	public init(
		id: String,
		on: Bool,
		component: String? = nil,
		event: String? = nil,
		value: String? = nil,
		ariaLabel: String? = nil,
		attributes: [ElementAttribute] = [],
		control: ControlBinding? = nil
	) {
		self.id = id
		self.on = on
		self.component = component
		self.event = event
		self.value = value
		self.ariaLabel = ariaLabel
		self.attributes = attributes
		self.control = control
	}

	public var viewNode: ViewNode {
		var input: [ElementAttribute] = [.type("checkbox"), .id(id)]
		if let component, !component.isEmpty {
			input.append(.data(name: "component-id", value: component))
		}
		if let event, !event.isEmpty {
			input.append(.data(name: "event", value: event))
		}
		input += attributes
		if let value, !value.isEmpty {
			input.append(.value(value))
		}
		input.append(.behavior(NoRestore()))
		if let ariaLabel, !ariaLabel.isEmpty {
			input.append(.aria([.label(ariaLabel)]))
		}
		if on { input.append(.flag(.checked)) }
		return Element(.label, [.class(ClassName("switch"))]) {
			VoidElement(.input, input, control: control)
			Element(.span, [.class(ClassName("track"))])
			Element(.span, [.class(ClassName("knob"))])
		}.viewNode
	}
}
