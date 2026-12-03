import Foundation
import Testing
import WebUI

/// the inline-style census.
///
/// arc used to spell its inline CSS as raw text: `.attribute("style", "margin-top:14px")`.
/// a raw style value is a string, so nothing checks the property name, splits a
/// multi-declaration shorthand, or tells a length from a keyword. M6b moved every
/// site in `Sources/` through no-webui 6.0's typed `.style` door — a
/// `CSSProperty`/`CSSLength` pair where the vocabulary names the property, and
/// `.custom(String)` only for a keyword, a multi-value shorthand, or a property
/// the vocabulary does not carry. the floor is zero, and this census is the
/// ratchet that keeps it there.
extension ArcWebUITestRoot {
	@Suite("inline style census", .serialized)
	struct InlineStyleCensusTests {

		// MARK: - the scan

		/// every raw style attribute in the given sources, as `file:line  snippet`.
		///
		/// pure so the pin can be shown to fire on a planted defect without editing
		/// the sources it guards.
		static func rawStyleAttributes(in files: [(name: String, text: String)]) -> [String] {
			var found: [String] = []
			for file in files {
				for (index, line) in file.text
					.split(separator: "\n", omittingEmptySubsequences: false)
					.enumerated() {
					let trimmed = line.trimmingCharacters(in: .whitespaces)
					// a comment may quote the pattern; only code counts.
					guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("///") else { continue }
					guard let range = trimmed.range(of: #".attribute("style""#) else { continue }
					let snippet = String(trimmed[range.lowerBound...].prefix(72))
					found.append("\(file.name):\(index + 1)  \(snippet)")
				}
			}
			return found
		}

		/// every Swift source in the package, read recursively from disk beside this
		/// test file.
		///
		/// the unit is the source tree, not one directory: a raw style attribute in a
		/// helper target is still a raw style attribute, and a scan rooted at
		/// `Sources/ArcWebUI` could not see one that moved out.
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
				let name = url.path.replacingOccurrences(of: prefix, with: "")
				files.append((name, try String(contentsOf: url, encoding: .utf8)))
			}
			// an empty or moved directory would make the pin below pass vacuously.
			try #require(files.count > 100, "expected the package sources beside the tests, found \(files.count)")
			return files.sorted { $0.name < $1.name }
		}

		// MARK: - the pins

		/// the measured floor at the 6.0.0 closeout (M8): zero. pinned as a number
		/// rather than inferred from `isEmpty`, so the test and the commit name the
		/// same floor.
		static let measuredFloor = 0

		@Test("no raw style attribute remains under Sources")
		func rawStyleAttributesAreGone() throws {
			let offenders = Self.rawStyleAttributes(in: try Self.packageSources())
			#expect(offenders.count == Self.measuredFloor, """
				\(offenders.count) raw `.attribute("style", …)` site(s) remain (floor \
				\(Self.measuredFloor)):
				\(offenders.joined(separator: "\n"))
				use `.style(.width, .percent(100))`, `.padding(.top, .px(8))`, `.cssVar(…)`, \
				or `.style(.custom("property"), .custom("value"))` with a stated reason — \
				a raw style text cannot be checked by the compiler.
				""")
		}

		@Test("the typed style doors are in use, so the census guards a live surface")
		func typedStyleDoorsAreUsed() throws {
			// if every site were still raw, the pin above would be the only guard —
			// and it would pass by never moving. these assert the migration this
			// census exists to protect actually happened, one assertion per door
			// the migration used.
			let text = try Self.packageSources().map(\.text).joined()
			for door in [
				".width(.percent(",         // the percentage width on the context bars
				".height(.percent(",        // the daily-graph bars
				".margin(.top, .px(",       // the per-edge margin with no space token
				".padding(.left, .px(",     // the workspace tree's indent
				".padding(vertical: .px(",  // the two-value padding shorthand
				".style(.margin, .custom(", // a three- or four-value margin shorthand
				".style(.color, .var(",     // a design-token colour
				".cssVar(",                 // a `--custom-property` payload
				".textAlign(.left)",        // a keyword through the property enum
			] {
				#expect(text.contains(door), "the typed style door \(door) has no call site")
			}
		}

		@Test("the typed door emits the canonical declaration spelling")
		func typedDoorSpellingIsCanonical() {
			// the declared delta of M6b: `.attribute("style", "margin-top:14px")`
			// becomes `margin-top: 14px;` — one space after the colon, one
			// semicolon per declaration. pin it, so a future emitter change is a
			// failing test rather than a silent golden recapture.
			let html = Div(id: "probe") { Text("x") }
				.margin(.top, .px(14))
				.style(.padding, .custom("4px 2px 10px"))
				.markup.html
			#expect(html.contains(#"style="margin-top: 14px; padding: 4px 2px 10px;""#),
			        "the typed door must emit `prop: value;` per declaration: \(html)")
		}

		@Test("chained style modifiers fold into one attribute in call order")
		func chainedDeclarationsFoldInOrder() {
			// the property that makes a multi-declaration migration safe: several
			// `.style` calls on one element produce ONE `style` attribute, with the
			// declarations in the order written.
			let html = Div(id: "probe") { Text("x") }
				.width(.percent(100))
				.style(.maxWidth, .percent(100))
				.style(.color, .var("--muted"))
				.markup.html
			#expect(html.contains(#"style="width: 100%; max-width: 100%; color: var(--muted);""#),
			        "a chained style must keep one attribute and its declaration order: \(html)")
		}

		@Test("the census fires on a planted defect")
		func censusFires() {
			// the guard is worthless if it cannot see the thing it forbids, and a
			// commented-out mention must not count as a defect.
			let planted: [(name: String, text: String)] = [
				(name: "Planted.swift", text: #"        .attribute("style", "margin-top:7px")"#),
				(name: "Planted.swift", text: #"        .attribute("style", "--colc:#E5484D")"#),
				(name: "Clean.swift", text: #"        .margin(.top, .px(7))"#),
				(name: "Clean.swift", text: #"        .style(.custom("white-space"), .custom("pre-wrap"))"#),
				(name: "Comment.swift", text: #"        // .attribute("style", "margin-top:6px") is the old spelling"#),
			]
			let found = Self.rawStyleAttributes(in: planted)
			#expect(found.count == 2, "expected the two real sites only, got: \(found)")
			#expect(found.contains { $0.contains("margin-top:7px") })
			#expect(found.contains { $0.contains("--colc") })
		}
	}
}
