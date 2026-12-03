import WebUI

/// A settings row: `.set-row` with a label (`.set-label`) and a control.
///
/// Usage: `SettingRow { "Label text" } control: { ... }`
///
/// both cells are stored as the builder's own product (`ViewNode`), so the row
/// renders them without a second wrapper and the erased array no-webui retired
/// has no counterpart here.
///
/// An `ArenaBackedView` over `Element`: two typed elements with a class bag, so
/// the row carries no `beginElement` and no hand-built attribute text (M7).
public struct SettingRow: ArenaBackedView {
	public let label: ViewNode
	public let control: ViewNode

	public init(
		@ElementBuilder label: () -> ViewNode,
		@ElementBuilder control: () -> ViewNode
	) {
		self.label = label()
		self.control = control()
	}

	public var viewNode: ViewNode {
		Element(.div, [.class(.setRow)]) {
			Element(.div, [.class(.setLabel)]) {
				label
			}
			control
		}.viewNode
	}
}
