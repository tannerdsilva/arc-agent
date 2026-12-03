import Foundation
import Testing

import ArcTheme
import WebUI
import WebUIDesignSystem
@testable import ArcWebUI

// the compile-time link between arc's class vocabulary and the sheet the server
// ships.
//
// `ArcClass` is generated (its header says so), and a generated file with no
// guard is a file that drifts: a rule added to `Theme.css` and not to the enum
// is a class the compiler cannot name, and a case left behind after its rule is
// deleted is a token that renders unstyled while type-checking fine. both are
// silent at runtime, so both are asked here — of the same parser every other
// sheet test uses, `HTMLClassValidator.definedClasses(css:)`, run over the bytes
// the server actually serves.
//
// the last test is the other half of the slice: a class spelled through a
// `ClassName` static is only worth having if it emits what the literal spelling
// emits, so each one is rendered against its string twin and the markup
// compared.

extension ArcWebUITestRoot {
	@Suite("arc class audit", .serialized)
	struct ArcClassAuditTests {

		/// the tokens the enum deliberately does not carry.
		///
		/// empty, and that is the measured answer rather than an omission: every
		/// one of the tokens the sheet declares can be a case. the one whose
		/// camelCase name is a swift keyword (`switch`) is backticked and still
		/// spells `.switch` at a call site, so it needs no exception.
		///
		/// a name belongs here only when it cannot be a case at all — the shape
		/// that would justify one is a class no rule declares, added only by client
		/// js at runtime and kept in the sheet for that reason. each entry added
		/// here carries its reason in a comment, and this set is the only place
		/// such a name may live.
		static let exceptions: Set<String> = [
		// the kb-popover visibility class, applied client-side when the + Column /
		// + Row popover is toggled (`.kb-pop.open`); no Swift rule declares it.
		"open",
	]

		/// the sheet's declared token count, measured when the enum was generated
		/// — a throwaway script over the built `ThemeSheetAssets.text`, 672 tokens
		/// in the merged tree (upstream's kanban and attachment rules included,
		/// less the tokens the engine's behaviours retire as they arrive — the
		/// kanban `+ Column` / `+ Row` popover's four classes went with it; T6's
		/// per-tool row added `tool-off`; D1's SelectionQuote pill added
		/// `selected-text-reply-btn` and its `visible` state, both minted by the
		/// engine and therefore never emitted by arc's own markup; D2's
		/// waiting-approval indicator added `needs-approval` (row ring),
		/// `sess-badge`/`-dot`/`-label` (the row badge) and `rail-dot` (the Chat
		/// rail icon's waiting dot).
		///
		/// this literal is not the guard by itself: `sheetStillMatchesTheMeasurement`
		/// re-counts the live sheet, so a sheet edit fails there with the difference
		/// rather than quietly redefining what the enum was built from.
		static let declaredTokenCount = 694

		// MARK: - both directions

		@Test("no case without a rule")
		func noCaseWithoutARule() {
			let declared = HTMLClassValidator.definedClasses(css: ThemeSheetAssets.text)
			let cases = Set(ArcClass.allCases.map(\.token))
			let invented = cases.subtracting(declared)
			#expect(invented.isEmpty, """
				ArcClass carries tokens the served sheet declares no rule for — the \
				compiler would accept a class that renders unstyled:
				\(invented.sorted().joined(separator: "\n"))
				""")
		}

		@Test("no rule without a case")
		func noRuleWithoutACase() {
			let declared = HTMLClassValidator.definedClasses(css: ThemeSheetAssets.text)
			let cases = Set(ArcClass.allCases.map(\.token))
			let unnameable = declared.subtracting(cases).subtracting(Self.exceptions)
			#expect(unnameable.isEmpty, """
				the served sheet declares classes ArcClass cannot name — add the case, \
				or an exception and its reason:
				\(unnameable.sorted().joined(separator: "\n"))
				""")
		}

		@Test("the case count is the declared count")
		func countIsTheDeclaredCount() {
			#expect(ArcClass.allCases.count == Self.declaredTokenCount - Self.exceptions.count)
		}

		@Test("the live sheet still declares the measured count")
		func sheetStillMatchesTheMeasurement() {
			let declared = HTMLClassValidator.definedClasses(css: ThemeSheetAssets.text)
			#expect(declared.count == Self.declaredTokenCount, """
				the sheet declares \(declared.count) classes, not the \
				\(Self.declaredTokenCount) ArcClass was generated from — regenerate \
				the enum (see its header) and update the measurement.
				""")
		}

		// MARK: - the enum's own shape

		@Test("case names are unique and every token round-trips")
		func casesRoundTrip() {
			#expect(Set(ArcClass.allCases.map(\.token)).count == ArcClass.allCases.count)
			for arcClass in ArcClass.allCases {
				#expect(ArcClass(rawValue: arcClass.token) == arcClass)
				#expect(arcClass.token.isEmpty == false)
			}
		}

		// MARK: - the spelling doors

		/// every raw `ClassName("…")` construction in the given sources, as
		/// `file:line  snippet`.
		///
		/// the typed door is a `ClassName` built from `ArcClass` cases (or
		/// `ClassName(.setRow, .active)`); a string literal bypasses the enum, so
		/// nothing checks that the token has a rule. M6a deleted
		/// `ArcClassNameDoors.swift` and moved every call site to the enum; M8
		/// measured the floor at zero and pins it.
		///
		/// pure so the pin can be shown to fire on a planted defect without editing
		/// the sources it guards.
		static func rawClassNameConstructors(in files: [(name: String, text: String)]) -> [String] {
			var found: [String] = []
			for file in files {
				for (index, line) in file.text
					.split(separator: "\n", omittingEmptySubsequences: false)
					.enumerated() {
					let trimmed = line.trimmingCharacters(in: .whitespaces)
					// a comment may quote the pattern; only code counts.
					guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("///") else { continue }
					guard let range = trimmed.range(of: "ClassName(\"") else { continue }
					let snippet = String(trimmed[range.lowerBound...].prefix(60))
					found.append("\(file.name):\(index + 1)  \(snippet)")
				}
			}
			return found
		}

		/// every Swift source in the package, repo-relative, read beside this test.
		///
		/// the unit is the package source tree: a generated enum and its call
		/// sites can live in different targets.
		private static func packageSources() throws -> [(name: String, text: String)] {
			let root = URL(fileURLWithPath: #filePath)
				.deletingLastPathComponent()   // ArcAgentWebUITests
				.deletingLastPathComponent()   // Tests
				.deletingLastPathComponent()   // package root
				.appendingPathComponent("Sources")
			guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
				Issue.record("expected the package sources beside the tests at \(root.path)")
				return []
			}
			let prefix = root.path + "/"
			var files: [(name: String, text: String)] = []
			for case let url as URL in walker where url.pathExtension == "swift" {
				files.append((url.path.replacingOccurrences(of: prefix, with: ""),
				              try String(contentsOf: url, encoding: .utf8)))
			}
			try #require(files.count > 100, "expected the package sources beside the tests, found \(files.count)")
			return files.sorted { $0.name < $1.name }
		}

		@Test("no ClassName is built from a string literal")
		func noRawClassNameConstructor() throws {
			// the measured floor at the 6.0.0 closeout (M8): zero. a string literal
			// is the 4.x spelling M6a retired; the enum is the only door.
			let offenders = Self.rawClassNameConstructors(in: try Self.packageSources())
			#expect(offenders.isEmpty, """
				`ClassName("…")` bypasses `ArcClass`, so nothing checks the token has a \
				rule; use the enum case (`.setRow`) or `ClassName(.setRow, .active)`:
				\(offenders.joined(separator: "\n"))
				""")
		}

		@Test("the ClassName census fires on a planted defect")
		func rawClassNameCensusFires() {
			let planted: [(name: String, text: String)] = [
				(name: "Planted.swift", text: #"let a = ClassName("set-row")"#),
				(name: "Clean.swift", text: "let b = ClassName(.setRow, .active)"),
				(name: "Comment.swift", text: #"// ClassName("set-row") is the old spelling"#),
			]
			let found = Self.rawClassNameConstructors(in: planted)
			#expect(found.count == 1, "expected the one real site only, got: \(found)")
			#expect(found.first?.contains("ClassName(\"set-row\")") == true)
		}

		@Test("a declared class reads the same as its literal spelling")
		func delegatingInitializersEmitTheSameBytes() {
			// every pair below is the same render written twice: once through the
			// `ClassName` a static or the multi-token initializer builds, once
			// through the `class:` string it stands for. equality is the whole
			// contract — a spelling door exists to change what a call site says,
			// never what the page contains.
			let pairs: [(String, String)] = [
				(
					Div(id: "probe", class: ClassName(.setRow, .active)) { Text("x") }.markup.html,
					Div(id: "probe", class: "set-row active") { Text("x") }.markup.html
				),
				(
					Div(id: "probe", class: .setRow) { Text("x") }.markup.html,
					Div(id: "probe", class: "set-row") { Text("x") }.markup.html
				),
				(
					Span(class: .queueStatus) { Text("x") }.markup.html,
					Span(class: "queue-status") { Text("x") }.markup.html
				),
				(
					Section(id: "probe", class: .setSection) { Text("x") }.markup.html,
					Section(id: "probe", class: "set-section") { Text("x") }.markup.html
				),
				(
					Header(class: .setRow) { Text("x") }.markup.html,
					Header(class: "set-row") { Text("x") }.markup.html
				),
				(
					Element(.div, class: .setRow, id: "probe") { Text("x") }.markup.html,
					Element(.div, class: "set-row", id: "probe") { Text("x") }.markup.html
				),
				(
					Form(method: .get, class: .setRow) { Text("x") }.markup.html,
					Form(method: .get, class: "set-row") { Text("x") }.markup.html
				),
				(
					Heading("x", level: .h2, class: .detailTitle).markup.html,
					Heading("x", level: .h2, class: "detail-title").markup.html
				),
				(
					Label("x", for: "probe", class: .setRow).markup.html,
					Label("x", for: "probe", class: "set-row").markup.html
				),
				(
					Link("x", href: "/probe", class: .setRow).markup.html,
					Link("x", href: "/probe", class: "set-row").markup.html
				),
				(
					ArcButton("x", id: "probe", class: .primaryBtn).markup.html,
					ArcButton("x", id: "probe", class: "primary-btn").markup.html
				),
				(
					ArcButton(id: "probe", class: .iconMini) { Text("x") }.markup.html,
					ArcButton(id: "probe", class: "icon-mini") { Text("x") }.markup.html
				),
				(
					FieldLabel(class: .setRow) { Text("x") }.markup.html,
					FieldLabel(class: "set-row") { Text("x") }.markup.html
				),
				(
					DetailTitle("x", class: .setRow).markup.html,
					DetailTitle("x", class: "set-row").markup.html
				),
				(
					Div { Text("x") }.classes(.setRow, .active).markup.html,
					Div { Text("x") }.classes("set-row", "active").markup.html
				),
				(
					Div { Text("x") }.addClass(.setRow).markup.html,
					Div { Text("x") }.addClass("set-row").markup.html
				),
			]
			for (index, pair) in pairs.enumerated() where pair.0 != pair.1 {
				Issue.record("""
					pair \(index): a declared class rendered differently from its \
					literal spelling
					declared: \(pair.0)
					literal:  \(pair.1)
					""")
			}
		}
	}
}
