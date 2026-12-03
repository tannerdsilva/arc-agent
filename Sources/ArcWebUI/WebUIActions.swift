import WebUI

// MARK: - panel action families
//
// one typed family per panel surface: the child control emits its action
// identity as `data-action="family~verb~slot"` and registers nothing, and the
// container that holds the family's descendants registers once through
// `.onAction(Family.self, id:)`. the decode runs before the handler, so a frame
// that names another family, carries the wrong number of slots, or has a slot
// that does not decode never reaches a handler.
//
// slot 0 is always the verb; the remaining slots are the payload. `ActionPart`
// writes a url-safe value literally and escapes everything else, so a session
// id, skill name, or board id round-trips without a second encoding step.

/// the two server actions under a message: re-ask the prompt behind a reply, or
/// fork the transcript through it.
///
/// copy is not here on purpose — the engine owns `[data-copy]`, so a copy click
/// never reaches the server and has no action identity to carry.
enum MessageActionRoute: DecodableAction {
	static let family = "message-action"

	case regenerate(sessionID: String, messageIndex: Int)
	case fork(sessionID: String, messageIndex: Int)

	var parts: [ActionPart] {
		switch self {
		case .regenerate(let sessionID, let messageIndex):
			[ActionPart("regenerate"), ActionPart(sessionID), ActionPart(String(messageIndex))]
		case .fork(let sessionID, let messageIndex):
			[ActionPart("fork"), ActionPart(sessionID), ActionPart(String(messageIndex))]
		}
	}

	init?(parts: [ActionPart]) {
		guard parts.count == 3,
			  let verb = parts[0].decoded,
			  let sessionID = parts[1].decoded,
			  !sessionID.isEmpty,
			  let rawIndex = parts[2].decoded,
			  let messageIndex = Int(rawIndex),
			  messageIndex >= 0
		else { return nil }
		switch verb {
		case "regenerate": self = .regenerate(sessionID: sessionID, messageIndex: messageIndex)
		case "fork": self = .fork(sessionID: sessionID, messageIndex: messageIndex)
		default: return nil
		}
	}
}

/// the verbs a todo row offers: flip its done state, run it as a chat message,
/// remove it, run the whole open set, or clear the completed ones.
enum TodoAction: DecodableAction {
	static let family = "todo"

	case toggle(String)
	case remove(String)
	case run(String)
	case runAll
	case clearDone

	var parts: [ActionPart] {
		switch self {
		case .toggle(let id): [ActionPart("toggle"), ActionPart(id)]
		case .remove(let id): [ActionPart("remove"), ActionPart(id)]
		case .run(let id): [ActionPart("run"), ActionPart(id)]
		case .runAll: [ActionPart("run-all")]
		case .clearDone: [ActionPart("clear-done")]
		}
	}

	init?(parts: [ActionPart]) {
		guard let verb = parts.first?.decoded else { return nil }
		let payload = parts.dropFirst()
		switch (verb, payload.count) {
		case ("run-all", 0): self = .runAll
		case ("clear-done", 0): self = .clearDone
		case ("toggle", 1), ("remove", 1), ("run", 1):
			guard let id = payload.first?.decoded, !id.isEmpty else { return nil }
			switch verb {
			case "toggle": self = .toggle(id)
			case "remove": self = .remove(id)
			default: self = .run(id)
			}
		default: return nil
		}
	}
}

/// the run-queue panel: its tab switch, the run controls, the picker, the
/// per-row link/remove affordances, and the inline feed checklist's buttons.
enum QueueAction: DecodableAction {
	static let family = "queue"

	case tab(String)
	case stop
	case runSequential
	case runParallel
	case pickerToggle
	case pickerClose
	case pickerAdd
	case linkApply
	case linkClear
	case inputs(String)
	case remove(String)

	var parts: [ActionPart] {
		switch self {
		case .tab(let tab): [ActionPart("tab"), ActionPart(tab)]
		case .stop: [ActionPart("stop")]
		case .runSequential: [ActionPart("run-sequential")]
		case .runParallel: [ActionPart("run-parallel")]
		case .pickerToggle: [ActionPart("picker-toggle")]
		case .pickerClose: [ActionPart("picker-close")]
		case .pickerAdd: [ActionPart("picker-add")]
		case .linkApply: [ActionPart("link-apply")]
		case .linkClear: [ActionPart("link-clear")]
		case .inputs(let id): [ActionPart("inputs"), ActionPart(id)]
		case .remove(let id): [ActionPart("remove"), ActionPart(id)]
		}
	}

	init?(parts: [ActionPart]) {
		guard let verb = parts.first?.decoded else { return nil }
		let payload = parts.dropFirst()
		switch (verb, payload.count) {
		case ("stop", 0): self = .stop
		case ("run-sequential", 0): self = .runSequential
		case ("run-parallel", 0): self = .runParallel
		case ("picker-toggle", 0): self = .pickerToggle
		case ("picker-close", 0): self = .pickerClose
		case ("picker-add", 0): self = .pickerAdd
		case ("link-apply", 0): self = .linkApply
		case ("link-clear", 0): self = .linkClear
		case ("tab", 1):
			guard let tab = payload.first?.decoded, tab == "tasks" || tab == "queue" else { return nil }
			self = .tab(tab)
		case ("inputs", 1), ("remove", 1):
			guard let id = payload.first?.decoded, !id.isEmpty else { return nil }
			self = verb == "inputs" ? .inputs(id) : .remove(id)
		default: return nil
		}
	}
}

/// one chat row's open affordance: the row body itself. the ⋮ and the menu it
/// opens belong to the `chat-menu` family.
enum ChatRowAction: DecodableAction {
	static let family = "chat-row"

	case open(String)

	var parts: [ActionPart] {
		switch self {
		case .open(let sessionID): [ActionPart("open"), ActionPart(sessionID)]
		}
	}

	init?(parts: [ActionPart]) {
		guard parts.count == 2, parts[0].decoded == "open",
			  let sessionID = parts[1].decoded, !sessionID.isEmpty else { return nil }
		self = .open(sessionID)
	}
}

/// the chat row's “⋮” menu: opening it, swapping its panel to the category
/// picker, renaming, and the row actions the menu runs.
enum ChatMenuAction: DecodableAction {
	static let family = "chat-menu"

	case menu(String)
	case categories(String)
	case categoryBack(String)
	case rename(String)
	case renameCancel
	case copy(String)
	case pin(String)
	case archive(String)
	case duplicate(String)
	case delete(String)
	case uncategorize(String)
	case categorize(categoryID: String, sessionID: String)

	var parts: [ActionPart] {
		switch self {
		case .menu(let id): [ActionPart("menu"), ActionPart(id)]
		case .categories(let id): [ActionPart("categories"), ActionPart(id)]
		case .categoryBack(let id): [ActionPart("category-back"), ActionPart(id)]
		case .rename(let id): [ActionPart("rename"), ActionPart(id)]
		case .renameCancel: [ActionPart("rename-cancel")]
		case .copy(let id): [ActionPart("copy"), ActionPart(id)]
		case .pin(let id): [ActionPart("pin"), ActionPart(id)]
		case .archive(let id): [ActionPart("archive"), ActionPart(id)]
		case .duplicate(let id): [ActionPart("duplicate"), ActionPart(id)]
		case .delete(let id): [ActionPart("delete"), ActionPart(id)]
		case .uncategorize(let id): [ActionPart("uncategorize"), ActionPart(id)]
		case .categorize(let categoryID, let sessionID):
			[ActionPart("categorize"), ActionPart(categoryID), ActionPart(sessionID)]
		}
	}

	init?(parts: [ActionPart]) {
		guard let verb = parts.first?.decoded else { return nil }
		let payload = parts.dropFirst()
		if verb == "rename-cancel" {
			guard payload.isEmpty else { return nil }
			self = .renameCancel
			return
		}
		guard let first = payload.first?.decoded, !first.isEmpty else { return nil }
		switch (verb, payload.count) {
		case ("menu", 1): self = .menu(first)
		case ("categories", 1): self = .categories(first)
		case ("category-back", 1): self = .categoryBack(first)
		case ("rename", 1): self = .rename(first)
		case ("copy", 1): self = .copy(first)
		case ("pin", 1): self = .pin(first)
		case ("archive", 1): self = .archive(first)
		case ("duplicate", 1): self = .duplicate(first)
		case ("delete", 1): self = .delete(first)
		case ("uncategorize", 1): self = .uncategorize(first)
		case ("categorize", 2):
			guard let sessionID = payload.dropFirst().first?.decoded, !sessionID.isEmpty else { return nil }
			self = .categorize(categoryID: first, sessionID: sessionID)
		default: return nil
		}
	}
}

/// the profiles panel: open a row, edit one, bind one to the chat, or delete it.
enum ProfileAction: DecodableAction {
	static let family = "profile"

	case open(String)
	case edit(String)
	case select(String)
	case delete(String)

	var parts: [ActionPart] {
		switch self {
		case .open(let name): [ActionPart("open"), ActionPart(name)]
		case .edit(let name): [ActionPart("edit"), ActionPart(name)]
		case .select(let name): [ActionPart("select"), ActionPart(name)]
		case .delete(let name): [ActionPart("delete"), ActionPart(name)]
		}
	}

	init?(parts: [ActionPart]) {
		guard parts.count == 2, let name = parts[1].decoded, !name.isEmpty else { return nil }
		switch parts[0].decoded {
		case "open": self = .open(name)
		case "edit": self = .edit(name)
		case "select": self = .select(name)
		case "delete": self = .delete(name)
		default: return nil
		}
	}
}

/// the kanban agent page: the top-bar popovers, board pickers, column/card
/// affordances, and the destructive verbs that arm the shared confirm.
///
/// the popover forms' own Cancel buttons are not here: each form is a
/// `data-component-id` submit boundary, and a click inside a boundary whose
/// declared event is `submit` is filtered by the engine before the outer
/// container can see it. those keep their own `kba-pop-close` wire.
enum KanbanAgentAction: DecodableAction {
	static let family = "kba"

	case addColumn
	case addRow
	case addRoot
	case settings
	case selectBoard(String)
	case card(String)
	case columnPopover(String)
	case addCard(columnID: String, laneID: String)
	case deleteLane(String)
	case deleteColumn(String)
	case deleteEdge(String)
	case deleteRoot(String)
	case resumeRoot(String)

	var parts: [ActionPart] {
		switch self {
		case .addColumn: [ActionPart("add-column")]
		case .addRow: [ActionPart("add-row")]
		case .addRoot: [ActionPart("add-root")]
		case .settings: [ActionPart("settings")]
		case .selectBoard(let id): [ActionPart("select-board"), ActionPart(id)]
		case .card(let id): [ActionPart("card"), ActionPart(id)]
		case .columnPopover(let id): [ActionPart("column-popover"), ActionPart(id)]
		case .addCard(let columnID, let laneID):
			[ActionPart("add-card"), ActionPart(columnID), ActionPart(laneID)]
		case .deleteLane(let id): [ActionPart("delete-lane"), ActionPart(id)]
		case .deleteColumn(let id): [ActionPart("delete-column"), ActionPart(id)]
		case .deleteEdge(let id): [ActionPart("delete-edge"), ActionPart(id)]
		case .deleteRoot(let id): [ActionPart("delete-root"), ActionPart(id)]
		case .resumeRoot(let id): [ActionPart("resume-root"), ActionPart(id)]
		}
	}

	init?(parts: [ActionPart]) {
		guard let verb = parts.first?.decoded else { return nil }
		let payload = parts.dropFirst()
		if verb == "add-card" {
			guard payload.count == 2,
				  let columnID = payload.first?.decoded, !columnID.isEmpty,
				  let laneID = payload.dropFirst().first?.decoded, !laneID.isEmpty
			else { return nil }
			self = .addCard(columnID: columnID, laneID: laneID)
			return
		}
		guard payload.count <= 1 else { return nil }
		if payload.isEmpty {
			switch verb {
			case "add-column": self = .addColumn
			case "add-row": self = .addRow
			case "add-root": self = .addRoot
			case "settings": self = .settings
			default: return nil
			}
			return
		}
		guard let id = payload[0].decoded, !id.isEmpty else { return nil }
		switch verb {
		case "select-board": self = .selectBoard(id)
		case "card": self = .card(id)
		case "column-popover": self = .columnPopover(id)
		case "delete-lane": self = .deleteLane(id)
		case "delete-column": self = .deleteColumn(id)
		case "delete-edge": self = .deleteEdge(id)
		case "delete-root": self = .deleteRoot(id)
		case "resume-root": self = .resumeRoot(id)
		default: return nil
		}
	}
}
