import Foundation
import Testing

@testable import ArcWebUI

extension ArcWebUITestRoot {
    /// The attribute census: arc's web UI contributes every attribute through the
    /// typed vocabulary, never through a hand-written `.attribute("name", …)` string.
    ///
    /// The census began with the `aria-*`/`data-*` families and now polices every
    /// non-`style` name (`role`, `tabindex`, `title`, `spellcheck`, `autocomplete`,
    /// `min`, `step`, `draggable`, …): M6a moved the last raw pair to an
    /// `ElementAttribute` case, so the floor is zero. `style` moved to the typed
    /// `.style(_:_:)` door in M6b and is policed by `InlineStyleCensusTests`; this
    /// census owns the non-style vocabulary.
    ///
    /// M8 widened the scan from `Sources/ArcWebUI` to the whole `Sources/` tree and
    /// pinned the measured floor as a number. The unit is the package source tree:
    /// a helper target that hand-builds an attribute is the same defect, and a
    /// non-recursive scan could not see one that moved out.
    ///
    /// The reason this is a test and not a convention: a hand-written attribute is a
    /// *string*, so nothing checks that the name is spelled correctly, that the value is
    /// escaped, or that an inactive state omits the attribute rather than emitting an
    /// empty one. `aria-current=""` shipped in the tools panel for exactly that reason
    /// — an empty token that matches nothing, invisible to every reader of the code.
    /// The typed modifiers cannot express it, which is the point.
    @Suite("Attribute census", .serialized)
    struct AttributeCensusTests {

        /// one violation per hand-written attribute, as `file:line  snippet`.
        ///
        /// pure so the pin can be shown to fire on a planted defect without editing
        /// the sources it guards.
        static func violations(in files: [(name: String, text: String)]) -> [String] {
            var found: [String] = []
            for file in files {
                for (index, line) in file.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    // a comment may quote the pattern; only code counts.
                    guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("///") else { continue }
                    for prefix in [".attribute(\"aria-", ".attribute(\"data-",
                                   ".attribute(\"hidden\"", ".attribute(\"checked\"",
                                   ".attribute(\"disabled\"", ".attribute(\"selected\"",
                                   ".attribute(\"required\"", ".attribute(\"readonly\""] {
                        guard let range = trimmed.range(of: prefix) else { continue }
                        let snippet = String(trimmed[range.lowerBound...].prefix(60))
                        found.append("\(file.name):\(index + 1)  \(snippet)")
                    }
                }
            }
            return found
        }

        /// the measured floor at the 6.0.0 closeout (M8): zero. pinned as a number
        /// rather than inferred from `isEmpty`, so the test and the commit name the
        /// same floor.
        static let measuredFloor = 0

        /// the package sources, read recursively from disk beside this test file.
        ///
        /// recursive because the census's unit is the source tree: `Components/`
        /// is where the typed seams live, and a non-recursive scan could not see
        /// an attribute added there. the root is `Sources`, not `Sources/ArcWebUI`,
        /// because a raw pair in a helper target is the same violation.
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

        /// one violation per non-style raw attribute, as `file:line  .attribute("name"`.
        ///
        /// the unit is the *constructor call*, not the key: `.attribute("title", p)`
        /// and `.attribute("tabindex", "\(row)")` are both the untyped path, whatever
        /// the name. `style` is excluded here because the inline-style census owns
        /// that spelling; every other name has an `ElementAttribute` case.
        static func nonStyleRawAttributes(in files: [(name: String, text: String)]) -> [String] {
            var found: [String] = []
            for file in files {
                for (index, line) in file.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    // a comment may quote the pattern; only code counts.
                    guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("///") else { continue }
                    var rest = Substring(trimmed)
                    while let start = rest.range(of: ".attribute(\"") {
                        let after = rest[start.upperBound...]
                        let name = after.prefix { $0 != "\"" }
                        if name != "style" {
                            found.append("\(file.name):\(index + 1)  .attribute(\"\(name)\"")
                        }
                        rest = after
                    }
                }
            }
            return found
        }

        @Test("no hand-written aria-* attribute survives in the web UI")
        func noHandWrittenAria() throws {
            let offenders = Self.violations(in: try Self.packageSources())
                .filter { $0.contains("\"aria-") }
            #expect(offenders.isEmpty, "hand-written aria attributes: \(offenders)")
        }

        @Test("no hand-written boolean attribute survives in the web UI")
        func noHandWrittenBoolean() throws {
            let booleanNames = ["hidden", "checked", "disabled", "selected", "required", "readonly"]
            let offenders = Self.violations(in: try Self.packageSources())
                .filter { line in booleanNames.contains { line.contains("\"\($0)\"") } }
            #expect(offenders.isEmpty, "hand-written boolean attributes: \(offenders)")
        }

        @Test("no hand-written data-* attribute survives in the web UI")
        func noHandWrittenData() throws {
            let offenders = Self.violations(in: try Self.packageSources())
                .filter { $0.contains("\"data-") }
            #expect(offenders.isEmpty, "hand-written data attributes: \(offenders)")
        }

        @Test("the census fires on a planted defect")
        func censusFires() {
            // the guard is worthless if it cannot see the thing it forbids.
            let planted = [
                (name: "Planted.swift", text: "        .attribute(\"aria-current\", active ? \"true\" : \"\")"),
                (name: "Planted.swift", text: "        .attribute(\"data-sid\", s.id)"),
                (name: "Clean.swift", text: "        .aria(.current(.yes))"),
                (name: "Comment.swift", text: "            // .attribute(\"aria-hidden\", \"true\") is the old spelling"),
            ]
            let found = Self.violations(in: planted)
            #expect(found.count == 2, "expected the two real sites only, got: \(found)")
            #expect(found.contains { $0.contains("aria-current") })
            #expect(found.contains { $0.contains("data-sid") })
        }

        @Test("the typed vocabulary is actually used, so the census tests a live surface")
        func typedVocabularyIsUsed() throws {
            let text = try Self.packageSources().map(\.text).joined()
            // if the modifiers were unused, an empty-file census would pass forever.
            #expect(text.contains(".aria("), "no typed aria call site remains")
            #expect(text.contains(".data("), "no typed data call site remains")
            #expect(text.contains(".webuiKey("), "no typed webuiKey call site remains")
        }

        @Test("no non-style attribute is written as a raw pair")
        func noRawNonStyleAttribute() throws {
            // the M6a floor: every name in the vocabulary — role, tabindex,
            // title, spellcheck, autocomplete, min, step, draggable — has an
            // `ElementAttribute` case, and a hand-written pair is the spelling
            // the type already owns. an empty floor is the only passing number.
            let offenders = Self.nonStyleRawAttributes(in: try Self.packageSources())
            #expect(offenders.count == Self.measuredFloor, """
                the raw `.attribute("name", value)` path is retired for every non-style name — \
                each one has an `ElementAttribute` case; measured \(offenders.count), floor \
                \(Self.measuredFloor):
                \(offenders.joined(separator: "\n"))
                """)
        }

        @Test("the raw-attribute census fires on a planted defect")
        func rawAttributeCensusFires() {
            // the floor is worthless if it cannot see the construct it forbids,
            // or if it mistakes `style` (policed by the inline-style census) for a
            // violation.
            let planted: [(name: String, text: String)] = [
                (name: "Planted.swift", text: #"        .attribute("role", "dialog")"#),
                (name: "Planted.swift", text: #"        .attribute("tabindex", "\(row)")"#),
                (name: "Clean.swift", text: #"        .attributes([.role(.dialog)])"#),
                (name: "Clean.swift", text: #"        .attribute("style", "margin-top:6px")"#),
                (name: "Comment.swift", text: #"        // .attribute("role", "dialog") is the old spelling"#),
            ]
            let found = Self.nonStyleRawAttributes(in: planted)
            #expect(found.count == 2, "expected the two real sites only, got: \(found)")
            #expect(found.contains { $0.contains("role") })
            #expect(found.contains { $0.contains("tabindex") })
        }
    }
}