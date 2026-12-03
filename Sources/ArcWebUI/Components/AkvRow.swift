import WebUI

/// A key/value row: `.akv` wrapping `.akv-k` and `.akv-v` spans.
///
/// The value can be a plain string (escaped) or a view tree.
///
/// An `ArenaBackedView` over `Element`/`ViewNode`: the row is three typed
/// elements with a class bag, so it carries no `beginElement` and no hand-built
/// attribute text (M7).
public struct AkvRow: ArenaBackedView {
	public let key: ViewNode
	public let value: ViewNode

	public init(
		@ElementBuilder key: () -> ViewNode,
		@ElementBuilder value: () -> ViewNode
	) {
		self.key = key()
		self.value = value()
	}

	public var viewNode: ViewNode {
		Element(.div, [.class(.akv)]) {
			Element(.span, [.class(.akvK)]) {
				key
			}
			Element(.span, [.class(.akvV)]) {
				value
			}
		}.viewNode
	}
}

extension AkvRow {
	/// the plain-string row: both cells are one escaped string.
	public init(key: String, value: String) {
		self.init(key: { Text(key) }, value: { Text(value) })
	}
}
