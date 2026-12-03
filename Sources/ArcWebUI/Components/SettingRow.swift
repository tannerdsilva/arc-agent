import WebUI

/// A settings row: `.set-row` with a label (`.set-label`) and a control.
///
/// Usage: `SettingRow { "Label text" } control: { ... }`
///
/// both cells are stored as the builder's own product (`ViewNode`), so the row
/// renders them without a second wrapper and the erased array no-webui retired
/// has no counterpart here.
public struct SettingRow: WebUI.View {
	public let label: ViewNode
	public let control: ViewNode

	public init(
		@ElementBuilder label: () -> ViewNode,
		@ElementBuilder control: () -> ViewNode
	) {
		self.label = label()
		self.control = control()
	}

	public func render(into buffer: inout HTMLBuffer) {
		buffer.beginElement("div", "class=\"set-row\"")
		buffer.endOpenTag()
		buffer.beginElement("div", "class=\"set-label\"")
		buffer.endOpenTag()
		label.render(into: &buffer)
		buffer.endElement()
		control.render(into: &buffer)
		buffer.endElement()
	}
}
