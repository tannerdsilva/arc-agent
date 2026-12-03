import WebUI

/// a `<label>` that wraps a field rather than naming one (`Label` takes a plain
/// string). the aux override editor needs the label to contain its dropdown.
///
/// the element is built through `Element(.label, class:)`: the class rides the
/// typed attribute bag and the shared serializer, not a hand-written attribute
/// string. an `ArenaBackedView`, so the builder composes it without a
/// `rawRender` bridge (M7).
public struct FieldLabel: ArenaBackedView {
	public let cls: ClassName
	public let content: ViewNode

	public init(class cls: ClassName, @ElementBuilder content: () -> ViewNode) {
		self.cls = cls
		self.content = content()
	}

	public var viewNode: ViewNode {
		Element(.label, class: cls) { content }.viewNode
	}
}
