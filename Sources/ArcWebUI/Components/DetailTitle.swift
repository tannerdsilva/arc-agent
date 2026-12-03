import WebUI

/// the `<h1 class="detail-title">` every main pane opens with. most carry a
/// leading icon, and the legacy markup put a single space between icon and
/// text — reproduced here so a typed title is byte-identical to the string it
/// replaced.
///
/// An `ArenaBackedView` over `Element`: the class rides the typed attribute bag
/// and the shared serializer, so the title carries no `beginElement` and no
/// hand-built attribute text (M7).
public struct DetailTitle: ArenaBackedView {
	public let text: String
	public let icon: IconName?
	public let extraClass: ClassName

	public init(_ text: String, icon: IconName? = nil, class extraClass: ClassName = "") {
		self.text = text
		self.icon = icon
		self.extraClass = extraClass
	}

	public var viewNode: ViewNode {
		Element(.h1, [.class(className)]) {
			if let icon {
				WebUIIcon(icon, size: .large)
				Text(" \(text)")
			} else {
				Text(text)
			}
		}.viewNode
	}

	/// `detail-title` alone when the caller adds nothing, `detail-title <extra>`
	/// when it does — the same two spellings the legacy builder emitted.
	private var className: ClassName {
		extraClass.value.isEmpty ? ClassName(.detailTitle) : ClassName(.detailTitle, extraClass)
	}
}
