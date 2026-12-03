import Testing
import Foundation

/// the vocabulary census: the strings no-webui now has a type for must not come
/// back as strings.
///
/// each check names the defect it prevents, because a census that only counts
/// is a census nobody can act on.
///
/// the census began with `Views.swift` and grew in M8 into the package-wide
/// ratchet: the 4.x erased-view vocabulary, the registration macros, the
/// hand-built attribute text and the raw buffer authoring path are all measured
/// at their floors here, so the 6.0.0 adoption cannot regress one file at a
/// time.

extension ArcWebUITestRoot {
	@Suite("attribute vocabulary census", .serialized)
	struct VocabularyCensusTests {

		/// one occurrence of a retired spelling, as `file:line  needle  snippet`.
		struct Hit: CustomStringConvertible {
			let file: String
			let line: Int
			let needle: String
			let snippet: String

			var description: String { "\(file):\(line)  \(needle)  \(snippet)" }
		}

		private static func viewsSource() throws -> String {
			let url = URL(fileURLWithPath: #filePath)
				.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
				.appendingPathComponent("Sources/ArcWebUI/Views.swift")
			return try String(contentsOf: url, encoding: .utf8)
		}

		/// every Swift source in the package, read recursively from disk beside
		/// this test file.
		///
		/// the unit is the source tree, not one directory: the retired spellings
		/// were spread across `ArcWebUI` and are just as wrong if one reappears in
		/// `ArcTheme` or a tool target.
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
			// an empty or moved directory would make every pin below pass vacuously.
			try #require(files.count > 100, "expected the package sources beside the tests, found \(files.count)")
			return files.sorted { $0.name < $1.name }
		}

		/// a comment may quote a retired spelling — three `ArcRing` doc comments
		/// explain the SVG exception — but a comment is not a call site.
		private static func isComment(_ line: Substring) -> Bool {
			let trimmed = line.trimmingCharacters(in: .whitespaces)
			return trimmed.hasPrefix("//") || trimmed.hasPrefix("///") || trimmed.hasPrefix("*")
		}

		/// every code occurrence of the given needles, one hit per needle per line.
		///
		/// pure so the pin can be shown to fire on a planted defect without editing
		/// the sources it guards.
		static func occurrences(of needles: [String],
		                        in files: [(name: String, text: String)]) -> [Hit] {
			var found: [Hit] = []
			for file in files {
				for (index, line) in file.text
					.split(separator: "\n", omittingEmptySubsequences: false)
					.enumerated() {
					guard !isComment(line) else { continue }
					let trimmed = line.trimmingCharacters(in: .whitespaces)
					for needle in needles {
						guard let range = trimmed.range(of: needle) else { continue }
						found.append(Hit(file: file.name,
						                 line: index + 1,
						                 needle: needle,
						                 snippet: String(trimmed[range.lowerBound...].prefix(60))))
					}
				}
			}
			return found
		}

		/// the raw buffer-authoring sites: `beginElement(` and its paired
		/// `endOpenTag(`.
		static func bufferElementSites(in files: [(name: String, text: String)]) -> [Hit] {
			occurrences(of: ["beginElement(", "endOpenTag("], in: files)
		}

		// MARK: - Views.swift's own vocabulary

		@Test("every escaping seam names its source")
		func trustSeamsAreEnumerated() throws {
			let source = try Self.viewsSource()
			// `Raw(.trusted(…))` says only "trust me": it carried no reason, so the
			// only way to audit the escaping bypasses was to read the file.
			#expect(!source.contains("Raw(.trusted("),
			        "use `TrustedMarkup(_, from:)` so the seam states what makes it safe")
			let seams = source.components(separatedBy: "TrustedMarkup(").count - 1
			#expect(seams >= 10, "expected the known seams (markdown, plugin, icon, tool text); found \(seams)")
		}

		@Test("accessible names go through the typed aria modifier")
		func ariaIsTyped() throws {
			let source = try Self.viewsSource()
			#expect(!source.contains(#".attribute("aria-label""#),
			        "`.aria(.label(…))` carries the same bytes and cannot be misspelled")
			#expect(!source.contains(#".attribute("aria-pressed""#),
			        "`.aria(.pressed(.yes/.no))` is the typed spelling")
		}

		@Test("presence-only attributes are flags, not empty values")
		func presencesAreFlags() throws {
			let source = try Self.viewsSource()
			// `hidden=""` and `hidden` are not interchangeable with "absent", which is
			// why this was counterintuitive enough to need a type.
			#expect(!source.contains(".attribute(\"hidden\", \"\")"),
			        "`.flag(.hidden)` emits the bare attribute and nothing when false")
		}

		@Test("client wiring is one call, not two attributes")
		func wiringIsOneCall() throws {
			let source = try Self.viewsSource()
			// a component id and its event are one decision: pairing them by hand is
			// how a control renders, matches its element, and never fires.
			// every event declaration is typed now: `.wire` for the client-owned
			// path, `.on`/`.onClick` for the server-owned one.
			#expect(!source.contains(#".attribute("data-event""#),
			        "`.wire(_:)` emits both attributes together")
		}

		@Test("hand-written style attributes carry no layout decisions")
		func styleAttributesAreData() throws {
			let source = try Self.viewsSource()
			// the rule: a `style` attribute may hold `--*` declarations and nothing
			// else — the arithmetic belongs to the sheet. M6b moved the last
			// hand-written style out of this file, so the ratchet is now a floor:
			// any `style=\` in Views.swift is a regression, not a budget.
			let inline = source.components(separatedBy: "style=\\\"").count - 1
			#expect(inline == 0, "inline style occurrences reappeared: \(inline)")
		}

		// MARK: - the retired 4.x vocabulary

		@Test("the erased-view vocabulary is gone from every source target")
		func erasedViewSpellingsAreGone() throws {
			// `ErasedViews`/`ModifiedView`/`ForEach1` were the 4.x view-tree
			// internals. 6.0's flat `ViewNode` arena replaced them; a reappearance
			// is the 512 KB stack cliff returning, not a style choice.
			let offenders = Self.occurrences(
				of: ["ErasedViews", "ModifiedView", "ForEach1"],
				in: try Self.packageSources())
			#expect(offenders.isEmpty, """
				the erased 4.x view vocabulary is back; use the flat `ViewNode` arena:
				\(offenders.map(\.description).joined(separator: "\n"))
				""")
		}

		@Test("the registration-macro vocabulary is gone")
		func macroWiringIsGone() throws {
			// M3 retired 14 `@WireGroup` macros and 162 `@Wired` annotations onto
			// explicit `wireGroup_*` registrars. a macro is not a registration: it
			// hides the count the wiring invariant pins.
			let offenders = Self.occurrences(
				of: ["@Wired", "@WireGroup"],
				in: try Self.packageSources())
			#expect(offenders.isEmpty, """
				the retired registration macros are back; register through an explicit \
				`wireGroup_*` registrar:
				\(offenders.map(\.description).joined(separator: "\n"))
				""")
		}

		@Test("hand-built attribute text is gone from every source target")
		func attributeTextBuildersAreGone() throws {
			// M2 replaced `attributeText`/`controlAttributes(` with
			// `ElementAttribute` bags and `ControlBinding`; a raw string here cannot
			// be checked for spelling, escaping, or an absent-vs-empty flag.
			let offenders = Self.occurrences(
				of: ["attributeText", "controlAttributes("],
				in: try Self.packageSources())
			#expect(offenders.isEmpty, """
				hand-built attribute text is back; use `ElementAttribute` bags and \
				`ControlBinding`:
				\(offenders.map(\.description).joined(separator: "\n"))
				""")
		}

		@Test("the SVG ring is the only raw-buffer exception, and it stays bounded")
		func beginElementIsConfinedToTheSVGRing() throws {
			// the documented exception, with its reason: `Element` needs a `Tag`,
			// 6.0's `Tag` has no `svg` case (D1) and its validating `init` traps on
			// an unknown name — so an SVG ring can only be authored through
			// `HTMLBuffer.beginElement`, or through the `Raw(.trusted(…))` door this
			// phase exists to close. pin the exact count and the one file that may
			// hold it, so the exception cannot grow.
			let sites = Self.bufferElementSites(in: try Self.packageSources())
			let files = Set(sites.map(\.file))
			#expect(files.count == 1 && files.allSatisfy { $0.hasSuffix("Components/ArcRing.swift") }, """
				`beginElement(`/`endOpenTag(` escaped `Components/ArcRing.swift`; \
				`Element` is the authoring path everywhere else:
				\(sites.map(\.description).joined(separator: "\n"))
				""")
			#expect(sites.count == 6, """
				the SVG ring exception must stay at 3 `beginElement(` + 3 \
				`endOpenTag(` sites (6 total); measured \(sites.count):
				\(sites.map(\.description).joined(separator: "\n"))
				""")
		}

		// MARK: - the census's own proof

		@Test("the retired-vocabulary census fires on a planted defect")
		func censusFiresOnAPlantedDefect() {
			// the guard is worthless if it cannot see the thing it forbids, or if
			// it counts a doc-comment mention as a call site.
			let planted: [(name: String, text: String)] = [
				(name: "Planted.swift", text: "let views = ErasedViews([AnyView()])"),
				(name: "Planted.swift", text: "/// the old beginElement( exception is documented here"),
				(name: "Planted.swift", text: "buffer.beginElement(\"circle\", \"\")"),
				(name: "Clean.swift", text: "let ring = ArcRing(percentage: 40)"),
			]
			let erased = Self.occurrences(of: ["ErasedViews"], in: planted)
			#expect(erased.count == 1, "expected the one real site, got: \(erased.map(\.description))")
			#expect(erased.first?.line == 1)
			let raw = Self.bufferElementSites(in: planted)
			#expect(raw.count == 1, "a doc-comment mention must not count: \(raw.map(\.description))")
			#expect(raw.first?.file == "Planted.swift")
		}
	}
}
