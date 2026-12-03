import ArcTheme
import Foundation
import Testing
import WebUIDesignSystem
@testable import ArcWebUI

// the class-vocabulary adoption ratchet.
//
// `ArcClass` covers every token the sheet declares, and a class value that is
// built from state is now a case list — `ClassName(.ddPop, .when(open, .on))` —
// rather than a string that happens to contain the right words. what is left is
// one shape of debt, and this suite pins it so it may only shrink:
//
//   * **a token declared by no sheet** — `insights-main`, `visible`, `btn` and
//     their siblings. `ArcClass` cannot name them (a case without a rule fails
//     `ArcClassAuditTests.noCaseWithoutARule`), so the site keeps a string
//     literal; deleting the site or writing the rule is a design decision, not
//     a migration.
//
// the scans below read a class value as the literal at the `class:` label. a
// value assembled from cases never matches, which is why the interpolated count
// is the second half of the pin — an interpolated value is a string-built class
// whatever else is true of it, and it must stay at zero.
extension ArcWebUITestRoot {
	@Suite("class vocabulary adoption", .serialized)
	struct ArcClassAdoptionTests {

		/// static class tokens still spelled as strings — every one of them a
		/// token no sheet declares.
		static let residualStaticTokens: Set<String> = [
			// declared by no sheet — ArcClass cannot name them
			"approval-title", "arch-ico", "btn", "chat-menu-items", "clarify-title",
			"ctx-swatches", "dd-list-profile", "insights-main",
			// `ins-more-row` rode the local `El`'s attribute tuple, so the
			// `class:` scan never saw it; the Element migration exposed it.
			// no sheet declares it (`HostStylesheetContractTests` pins it dead),
			// so `ArcClass` cannot name it either.
			"ins-more-row",
			"pill-other", "queue-card",
			"queue-loop-count-label", "skill-cat-title",
			"thinking-detail", "todo-list", "visible", "ws-head", "ws-menu", "yolo-text",
			// the workspace popover's hook class: ux-gates selects `.dd-pop-ws`,
			// and no sheet rule declares it (so no case can name it).
			"dd-pop-ws",
			// the ENGINE's drawer focus target: the framework sheet declares it,
			// arc's does not, so `ArcClass` cannot name it (A13)
			"drawer__panel",
			// the multi-token popover values still carry their declared half as
			// a case and their undeclared half as text; the scan sees both tokens.
			"dd-pop", "chat-menu",
			// static values whose sibling token is a case, kept whole because the
			// class list must keep its order and its unstyled half.
			"approval-card", "clarify-card", "clarify-pill", "dd-list",
			"main-scroll", "panel-head", "tc-detail", "todo-card",
		]

		/// sites whose class value is interpolated (`\(` inside the literal).
		/// zero: every state-dependent class is a `ClassName.when` slot now, and
		/// the last one (`log-line \(level)`) names its level's case.
		static let residualInterpolatedSites = 0

		static func sources() -> [(String, String)] {
			let root = URL(fileURLWithPath: #filePath)
				.deletingLastPathComponent()   // ArcAgentWebUITests
				.deletingLastPathComponent()   // Tests
				.deletingLastPathComponent()   // package root
				.appendingPathComponent("Sources/ArcWebUI")
			guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
				return []
			}
			var out: [(String, String)] = []
			for case let url as URL in walk where url.pathExtension == "swift" {
				if let text = try? String(contentsOf: url, encoding: .utf8) {
					out.append((url.lastPathComponent, text))
				}
			}
			return out.sorted { $0.0 < $1.0 }
		}

		@Test("the only static class strings left are the pinned residual set")
		func residualStaticTokensOnly() {
			var found = Set<String>()
			for (_, text) in Self.sources() {
				for match in text.matches(of: /class:\s*(?:ClassName\()?"((?:[^"\\]|\\.)*)"/) {
					let body = String(match.1)
					if body.contains("\\(") { continue }
					for token in body.split(separator: " ") { found.insert(String(token)) }
				}
			}
			let unexpected = found.subtracting(Self.residualStaticTokens)
			#expect(unexpected.isEmpty, """
				class tokens spelled as strings that ArcClass can name — name the case instead:
				\(unexpected.sorted().joined(separator: "\n"))
				""")
			let stale = Self.residualStaticTokens.subtracting(found)
			#expect(stale.isEmpty, """
				pinned as residual, but no longer present — shrink the list:
				\(stale.sorted().joined(separator: "\n"))
				""")
		}

		@Test("interpolated class values are a pinned count")
		func interpolatedClassValuesArePinned() {
			var count = 0
			for (_, text) in Self.sources() {
				for match in text.matches(of: /class:\s*(?:ClassName\()?"((?:[^"\\]|\\.)*)"/) where String(match.1).contains("\\(") {
					count += 1
				}
			}
			#expect(count == Self.residualInterpolatedSites,
			        "interpolated class sites: \(count), pinned \(Self.residualInterpolatedSites) — every state-dependent class is a `ClassName.when` slot")
		}

		@Test("no class name is constructed from a string literal")
		func noStringLiteralClassNames() {
			// the `class:` scan above only sees a literal that sits at the label.
			// a class name built from a literal and handed to a helper would slip
			// past it, so the constructor itself is pinned: a token comes from
			// `ArcClass`, and a multi-token value is a `.when` list.
			var found: [String] = []
			for (name, text) in Self.sources() where text.contains("ClassName(\"") {
				found.append(name)
			}
			#expect(found.isEmpty, """
				class names built from a string literal — use a token or a `.when` slot:
				\(found.sorted().joined(separator: "\n"))
				""")
		}

		@Test("no class name is constructed from a string variable")
		func noVariableClassNames() {
			// `ClassName(someString)` is the literal defect one indirection out:
			// the value was assembled somewhere the scan cannot see. the argument
			// must be a token (`.`), another `ClassName`, or a literal (caught
			// above); a bare identifier is a string-built class — with exactly one
			// sanctioned pass-through, `t.kind`, whose type is `Toast.Kind`, a
			// `CSSClass`, so the type checker already knows the vocabulary.
			var found: [String] = []
			for (name, text) in Self.sources() {
				for (index, rawLine) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
					let line = rawLine.trimmingCharacters(in: .whitespaces)
					// a comment may quote the pattern; only code counts.
					guard !line.hasPrefix("//"), !line.hasPrefix("///") else { continue }
					var rest = Substring(line)
					while let start = rest.firstMatch(of: /ClassName\(/) {
						let after = rest[start.range.upperBound...].drop(while: { $0 == " " })
						let argument = after.prefix { $0 != ")" && $0 != "," }
						if let first = argument.first, first.isLetter || first == "_" {
							found.append("\(name):\(index + 1)  ClassName(\(argument))")
						}
						rest = after
					}
				}
			}
			#expect(found.count == 1, """
				class names built from a string variable — name the token(s) instead:
				\(found.joined(separator: "\n"))
				""")
			#expect(found.first?.contains("ClassName(t.kind)") == true, """
				the one identifier argument must be the typed `Toast.Kind` pass-through:
				\(found.joined(separator: "\n"))
				""")
		}

	}
}
