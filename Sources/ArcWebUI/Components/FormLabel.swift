import WebUI

/// a `<label for="…">` whose content is more than one string — the create form
/// needs `Name` followed by a `Required` tag inside the SAME label element, and
/// `Label` only takes a plain string.
///
/// both shapes are separate types on purpose: `FieldLabel` wraps a field it
/// does not name, this one names a field it does not wrap. merging them would
/// make `for` optional and let a label drift away from its control.
///
/// the element is built through `Element(.label, [.for(target)])`: `for` is the
/// typed `.for` attribute, escaped once at the shared serializer. an
/// `ArenaBackedView`, so the builder composes it without a `rawRender` bridge
/// (M7).
public struct FormLabel: ArenaBackedView {
	public let target: String
	public let content: ViewNode

	public init(for target: String, @ElementBuilder content: () -> ViewNode) {
		self.target = target
		self.content = content()
	}

	public var viewNode: ViewNode {
		Element(.label, [.for(target)]) { content }.viewNode
	}
}
