import Foundation
import Testing
@testable import ArcAgentCore

extension ArcCoreTestRoot {
    /// `D3` — the pure-Swift Mermaid renderer (ratified Option A).
    ///
    /// The renderer is a *server-side* pipeline: a closed ```mermaid fence is
    /// parsed, laid out and emitted as inline SVG; anything it cannot parse
    /// degrades to the escaped code block, never to blank space and never to a
    /// client script. These tests are the contract the markdown parser and the
    /// browser probe both stand on.
    @Suite("Mermaid renderer", .serialized)
    struct MermaidRendererTests {

        // MARK: - Six families

        @Test("flowchart renders nodes, shapes, labelled edges and subgraphs")
        func flowchart() throws {
            let svg = try #require(MermaidRenderer.renderSVG("""
            flowchart LR
              A[Start] --> B{Choice}
              B -->|yes| C[Done]
              B -- retry --> D(Retry)
              subgraph Core
                A
                B
              end
            """))
            #expect(svg.hasPrefix("<svg"))
            #expect(svg.hasSuffix("</svg>"))
            #expect(svg.contains("Start"))
            #expect(svg.contains("Choice"))
            #expect(svg.contains(">yes<"))
            #expect(svg.contains(">retry<"))
            #expect(svg.contains("Core"))          // subgraph title
            #expect(svg.contains("<polygon"))       // diamond
            #expect(svg.contains("marker-end"))
        }

        @Test("sequence diagram renders participants, arrows, notes and alt frames")
        func sequence() throws {
            let svg = try #require(MermaidRenderer.renderSVG("""
            sequenceDiagram
              participant U as User
              participant S as Server
              U->>S: POST /login
              alt valid
                S-->>U: 200 OK
              else invalid
                S-->>U: 401
              end
              Note over U,S: retry with a token
              loop every 30s
                U->>S: ping
              end
            """))
            #expect(svg.contains("User"))
            #expect(svg.contains("Server"))
            #expect(svg.contains("POST /login"))
            #expect(svg.contains("200 OK"))
            #expect(svg.contains(">alt<") || svg.contains("alt valid"))
            #expect(svg.contains("retry with a token"))
            #expect(svg.contains("every 30s"))
            #expect(svg.contains("stroke-dasharray"))  // lifelines / dashed reply
        }

        @Test("state diagram renders transitions, labels and composite groups")
        func stateDiagram() throws {
            let svg = try #require(MermaidRenderer.renderSVG("""
            stateDiagram-v2
              [*] --> Idle
              Idle --> Running : start
              state Running {
                Working --> Paused
              }
              Running --> [*] : finish
            """))
            #expect(svg.contains("Idle"))
            #expect(svg.contains("Running"))
            #expect(svg.contains("Working"))
            #expect(svg.contains(">start<"))
            #expect(svg.contains(">finish<"))
            #expect(svg.contains("<circle"))          // start pseudo-state
        }

        @Test("class diagram renders members and inheritance markers")
        func classDiagram() throws {
            let svg = try #require(MermaidRenderer.renderSVG("""
            classDiagram
              class Animal {
                +String name
                +makeSound()
              }
              class Dog
              Animal <|-- Dog : inherits
              Dog --> Collar : wears
            """))
            #expect(svg.contains("Animal"))
            #expect(svg.contains("Dog"))
            #expect(svg.contains("Collar"))
            #expect(svg.contains("+String name"))
            #expect(svg.contains("+makeSound()"))
            #expect(svg.contains(">inherits<"))
            #expect(svg.contains("marker"))
        }

        @Test("er diagram renders entities, attributes and cardinality")
        func erDiagram() throws {
            let svg = try #require(MermaidRenderer.renderSVG("""
            erDiagram
              CUSTOMER ||--o{ ORDER : places
              CUSTOMER {
                string id PK
                string email
              }
              ORDER {
                string id PK
              }
            """))
            #expect(svg.contains("CUSTOMER"))
            #expect(svg.contains("ORDER"))
            #expect(svg.contains("string id PK"))
            #expect(svg.contains("string email"))
            #expect(svg.contains(">places<"))
        }

        @Test("pie renders slices, legend and title")
        func pie() throws {
            let svg = try #require(MermaidRenderer.renderSVG("""
            pie title Traffic mix
              "GET" : 60
              "POST" : 30
              "DELETE" : 10
            """))
            #expect(svg.contains("Traffic mix"))
            #expect(svg.contains("GET"))
            #expect(svg.contains("POST"))
            #expect(svg.contains("DELETE"))
            #expect(svg.contains("60%"))
            #expect(svg.contains("<path"))
        }

        @Test("every family emits a real canvas, never a zero-size svg")
        func nonZeroCanvas() throws {
            let sources = [
                "flowchart TD\n  A[One] --> B[Two]",
                "sequenceDiagram\n  A->>B: hi",
                "stateDiagram-v2\n  [*] --> A",
                "classDiagram\n  class A {\n    +x\n  }",
                "erDiagram\n  A ||--o{ B : has",
                "pie\n  \"a\" : 1",
            ]
            for source in sources {
                let svg = try #require(MermaidRenderer.renderSVG(source), "no svg for \(source)")
                let fields = svg.components(separatedBy: "\"")
                let viewBox = try #require(fields.first(where: { $0.hasPrefix("0 0 ") }),
                                           "no viewBox for \(source)")
                let numbers = viewBox.split(separator: " ").compactMap { Double($0) }
                #expect(numbers.count == 4, "bad viewBox for \(source): \(viewBox)")
                if numbers.count == 4 {
                    #expect(numbers[2] > 40, "zero-width canvas for \(source)")
                    #expect(numbers[3] > 40, "zero-height canvas for \(source)")
                }
                #expect(!svg.contains("viewBox=\"0 0 0 0\""))
            }
        }

        // MARK: - Escaping

        @Test("labels are html-escaped: tags, quotes, ampersands and entities")
        func labelEscaping() throws {
            let svg = try #require(MermaidRenderer.renderSVG("""
            flowchart TD
              A["<script>alert('x')</script>"] --> B["He said & <b>"]
              B --> C[Say "hi" now]
            """))
            #expect(!svg.contains("<script>"))
            #expect(!svg.contains("<b>"))
            #expect(svg.contains("&lt;script&gt;alert(&#39;x&#39;)&lt;/script&gt;"))
            #expect(svg.contains("He said &amp; &lt;b&gt;"))
            #expect(svg.contains("Say &quot;hi&quot; now"))
            // The source carried into the clipboard is escaped too: an
            // attribute break here would be a second injection route.
            let html = try #require(MermaidRenderer.renderFigure("""
            flowchart TD
              A["</figure><img src=x onerror=alert(1)>"]
            """))
            #expect(!html.contains("<img"))
            #expect(html.contains("&lt;/figure&gt;"))
        }

        @Test("sequence, state, class, er and pie labels are escaped as well")
        func labelEscapingAcrossFamilies() throws {
            let sources = [
                "sequenceDiagram\n  A->>B: <script>x</script>",
                "stateDiagram-v2\n  [*] --> A\n  A : <script>x</script>",
                "classDiagram\n  class A {\n    +<script>x</script>\n  }",
                "erDiagram\n  A ||--o{ B : <script>x</script>",
                "pie\n  \"<script>x</script>\" : 1",
            ]
            for source in sources {
                let svg = try #require(MermaidRenderer.renderSVG(source), "no svg for \(source)")
                #expect(!svg.contains("<script>"), "unescaped script in \(source)")
                #expect(svg.contains("&lt;script&gt;"), "escaped label missing in \(source)")
            }
        }

        // MARK: - Theming

        @Test("every paint is a ThemeCatalog custom property, never a literal colour")
        func cssVariableTheming() throws {
            let sources = [
                "flowchart TD\n  A[One] --> B[Two]",
                "sequenceDiagram\n  A->>B: hi",
                "stateDiagram-v2\n  [*] --> A",
                "classDiagram\n  class A {\n    +x\n  }",
                "erDiagram\n  A ||--o{ B : has",
                "pie\n  \"a\" : 1",
            ]
            for source in sources {
                let svg = try #require(MermaidRenderer.renderSVG(source))
                #expect(svg.contains("var(--text)"), "no --text in \(source)")
                #expect(svg.contains("var(--surface)"), "no --surface in \(source)")
                #expect(svg.contains("var(--border-strong)"), "no --border-strong in \(source)")
                #expect(!svg.contains("fill=\"#"), "literal fill in \(source)")
                #expect(!svg.contains("stroke=\"#"), "literal stroke in \(source)")
            }
            // Muted captions and the accent live where the family paints
            // emphasis (edge captions, notes, pie slices).
            let sequence = try #require(MermaidRenderer.renderSVG("sequenceDiagram\n  A->>B: hi"))
            #expect(sequence.contains("var(--muted)"))
            let pie = try #require(MermaidRenderer.renderSVG("pie\n  \"a\" : 1"))
            #expect(pie.contains("var(--accent)"))
        }

        @Test("the theme sheet carries the mermaid-diagram rules on css variables")
        func sheetRules() throws {
            let url = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()   // ArcAgentCoreTests
                .deletingLastPathComponent()   // Tests
                .deletingLastPathComponent()   // repo
                .appendingPathComponent("Sources/ArcTheme/ChromeSheet.swift")
            let css = try String(contentsOf: url, encoding: .utf8)
            #expect(css.contains(".mermaid-diagram"))
            #expect(css.contains(".mermaid-diagram text"))
            #expect(css.contains("var(--surface)"))
            #expect(css.contains("var(--border-strong)"))
            #expect(css.contains("var(--accent)"))
            #expect(css.contains("var(--muted)"))
        }

        // MARK: - Fence contract

        @Test("a closed mermaid fence becomes a figure carrying inline svg and its source")
        func closedFence() {
            let html = markdownToHTML("""
            before
            ```mermaid
            flowchart LR
              A[Start] --> B[End]
            ```
            after
            """)
            #expect(html.contains("<figure class=\"mermaid-diagram\" role=\"img\" aria-label=\"Mermaid diagram\""))
            #expect(html.contains("<svg"))
            #expect(html.contains("data-copy="))
            #expect(html.contains("Start"))
            #expect(!html.contains("language-mermaid"))
            #expect(html.contains("before"))
            #expect(html.contains("after"))
        }

        @Test("an unclosed streaming fence stays a code block — no svg mid-stream")
        func unclosedFence() {
            let html = markdownToHTML("""
            text
            ```mermaid
            flowchart TD
              A --> B
            """)
            #expect(!html.contains("<svg"))
            #expect(html.contains("<pre><code class=\"language-mermaid\">"))
            #expect(html.contains("flowchart TD"))
            #expect(html.contains("text"))
        }

        @Test("malformed mermaid syntax falls back to an escaped code block")
        func malformedFallback() {
            let html = markdownToHTML("""
            ```mermaid
            this is not a diagram at all
            ```
            """)
            #expect(!html.contains("<svg"))
            #expect(html.contains("<pre><code class=\"language-mermaid\">"))
            #expect(html.contains("this is not a diagram at all"))
        }

        @Test("an empty mermaid fence falls back instead of rendering a blank figure")
        func emptyFence() {
            let html = markdownToHTML("```mermaid\n```")
            #expect(!html.contains("<svg"))
            #expect(!html.contains("<figure"))
            #expect(html.contains("<pre><code class=\"language-mermaid\"></code></pre>"))
        }

        @Test("an unknown graph direction falls back instead of guessing")
        func unknownDirection() {
            let html = markdownToHTML("""
            ```mermaid
            graph XY
              A --> B
            ```
            """)
            #expect(!html.contains("<svg"))
            #expect(html.contains("<pre><code class=\"language-mermaid\">"))
            #expect(html.contains("graph XY"))
        }

        @Test("a mermaid fence is escaped in the fallback, never injected raw")
        func fallbackEscaping() {
            let html = markdownToHTML("""
            ```mermaid
            graph XY
              A["<script>alert(1)</script>"] --> B
            ```
            """)
            #expect(!html.contains("<script>"))
            #expect(html.contains("&lt;script&gt;"))
        }

        @Test("non-mermaid fences keep their code block and language class")
        func otherFences() {
            let html = markdownToHTML("```swift\nlet x = 1\n```")
            #expect(html.contains("<pre><code class=\"language-swift\">let x = 1</code></pre>"))
            #expect(!html.contains("<svg"))
        }
    }
}
