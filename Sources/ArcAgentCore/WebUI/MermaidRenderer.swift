// MARK: - Pure-Swift Mermaid renderer (D3, ratified Option A)
//
// No client script and no vendored payload: a *closed* ```mermaid fence is
// parsed, laid out and emitted as inline SVG on the server. Anything this file
// cannot understand returns `nil`, and the markdown parser degrades to the
// escaped `<pre><code>` block — never blank space, never a script tag.
//
// The renderer is deliberately small: a layered layout (ranks + rows), a
// fixed vocabulary of primitives (rect / line / path / text / circle), and a
// palette that is *only* CSS custom properties, so all 27 ThemeCatalog schemes
// and both modes repaint without a single colour literal in Swift.
//
// Families: flowchart/graph, sequenceDiagram, stateDiagram-v2, classDiagram,
// erDiagram, pie.

public enum MermaidRenderer {

    /// Render Mermaid source to an inline `<svg>` element, or `nil` when the
    /// source is not a diagram this renderer understands.
    public static func renderSVG(_ source: String) -> String? {
        guard source.utf8.count <= 24_000 else { return nil }
        var lines = source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0) }
        lines = lines.map { line in
            line.hasSuffix("\r") ? String(line.dropLast()) : line
        }
        // A leading BOM must not hide the family keyword.
        if let first = lines.first, first.hasPrefix("\u{FEFF}") {
            lines[0] = String(first.dropFirst())
        }
        // Mermaid frontmatter (`---` … `---`) is configuration, not grammar.
        var start = 0
        while start < lines.count, mmTrim(lines[start]).isEmpty || mmTrim(lines[start]).hasPrefix("%%") {
            start += 1
        }
        guard start < lines.count else { return nil }
        if mmTrim(lines[start]) == "---" {
            var j = start + 1
            while j < lines.count, mmTrim(lines[j]) != "---" { j += 1 }
            guard j < lines.count else { return nil }
            start = j + 1
            while start < lines.count, mmTrim(lines[start]).isEmpty || mmTrim(lines[start]).hasPrefix("%%") {
                start += 1
            }
            guard start < lines.count else { return nil }
        }
        let body = Array(lines[start...])
        let head = mmTrim(body[0])
        let family = mmFirstToken(head).lowercased()

        switch family {
        case "flowchart", "graph":
            return FlowParser.render(body)
        case "sequencediagram":
            return SequenceParser.render(body)
        case "statediagram-v2", "statediagram":
            return StateParser.render(body)
        case "classdiagram":
            return ClassParser.render(body)
        case "erdiagram":
            return ERParser.render(body)
        case "pie":
            return PieParser.render(body)
        default:
            return nil
        }
    }

    /// Wrap a rendered diagram in the transcript's figure chrome, carrying the
    /// source on `data-copy` for the engine's clipboard behavior.
    public static func renderFigure(_ source: String) -> String? {
        guard let svg = renderSVG(source) else { return nil }
        let escaped = escape(source)
        return "<figure class=\"mermaid-diagram\" role=\"img\" aria-label=\"Mermaid diagram\""
            + " data-copy=\"\(escaped)\">" + svg + "</figure>"
    }

    /// The fallback: an escaped `<pre><code>` block. Used for unsupported
    /// syntax, parse errors and unclosed streaming fences alike.
    public static func codeBlockHTML(_ source: String, language: String = "mermaid") -> String {
        "<pre><code class=\"language-\(escape(language))\">\(escape(source))</code></pre>"
    }

    // MARK: escaping

    /// Every label, edge caption and attribute value crosses this function
    /// before it reaches the SVG. Five characters is the whole attack surface
    /// of an XML text node or a quoted attribute.
    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default:
                if scalar.value < 0x20 && scalar != "\n" && scalar != "\t" { continue }
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

// MARK: - Shared primitives

/// The only palette this file may name. Each value is a ThemeCatalog token
/// (or a `Theme.css` fallback token): no literal colour appears below.
private enum MMPalette {
    static let text = "var(--text)"
    static let muted = "var(--muted)"
    static let surface = "var(--surface)"
    static let subtle = "var(--sidebar)"
    static let border = "var(--border-strong)"
    static let accent = "var(--accent)"
    static let bg = "var(--bg)"
}

private func mmTrim(_ s: String) -> String {
    var sub = Substring(s)
    while let c = sub.first, c == " " || c == "\t" || c == "\r" || c == "\n" {
        sub = sub.dropFirst()
    }
    while let c = sub.last, c == " " || c == "\t" || c == "\r" || c == "\n" {
        sub = sub.dropLast()
    }
    return String(sub)
}

private func mmFirstToken(_ s: String) -> String {
    let t = mmTrim(s)
    var out = ""
    for c in t {
        if c == " " || c == "\t" || c == ";" { break }
        out.append(c)
    }
    return out
}

private func mmChars(_ s: String) -> [Character] { Array(s) }

private func mmString(_ c: [Character], _ r: Range<Int>) -> String {
    guard r.lowerBound >= 0, r.upperBound <= c.count, r.lowerBound <= r.upperBound else { return "" }
    return String(c[r])
}

private func mmMatch(_ c: [Character], at i: Int, _ literal: String) -> Bool {
    let l = Array(literal)
    guard i >= 0, i + l.count <= c.count else { return false }
    for k in 0..<l.count where c[i + k] != l[k] { return false }
    return true
}

private func mmFind(_ needle: String, in haystack: String, from: Int = 0) -> Int? {
    let h = Array(haystack)
    let n = Array(needle)
    guard !n.isEmpty, h.count >= n.count else { return nil }
    var i = max(0, from)
    while i + n.count <= h.count {
        var ok = true
        for k in 0..<n.count where h[i + k] != n[k] { ok = false; break }
        if ok { return i }
        i += 1
    }
    return nil
}

/// Split on `sep` outside quotes and bracket nesting. Used for `A & B` groups
/// and for Mermaid's `;` statement separator.
private func mmSplitTop(_ s: String, on sep: Character) -> [String] {
    let c = mmChars(s)
    var out: [String] = []
    var depth = 0
    var quoted = false
    var start = 0
    for i in 0..<c.count {
        let ch = c[i]
        if ch == "\"" { quoted.toggle(); continue }
        if quoted { continue }
        if ch == "[" || ch == "(" || ch == "{" { depth += 1 }
        else if ch == "]" || ch == ")" || ch == "}" { depth = max(0, depth - 1) }
        else if ch == sep, depth == 0 {
            out.append(mmString(c, start..<i))
            start = i + 1
        }
    }
    out.append(mmString(c, start..<c.count))
    return out
}

private func mmStripComment(_ s: String) -> String {
    if let i = mmFind("%%", in: s) { return mmString(mmChars(s), 0..<i) }
    return s
}

private func mmNum(_ value: Double) -> String {
    let rounded = (value * 10).rounded() / 10
    if rounded == rounded.rounded(), abs(rounded) < 1e15 {
        return String(Int(rounded))
    }
    return String(rounded)
}

private func mmTextWidth(_ text: String, size: Double) -> Double {
    var w = 0.0
    for scalar in text.unicodeScalars {
        if scalar.value > 0x2E80 { w += size }
        else if scalar == " " { w += size * 0.32 }
        else { w += size * 0.58 }
    }
    return w
}

/// sin/cos without Foundation (the package is macOS-only today, but the
/// renderer stays a pure Swift file): range-reduced Taylor series, ~1e-9.
private enum MMTrig {
    static let pi = 3.14159265358979323846

    static func sin(_ x: Double) -> Double {
        var t = x.truncatingRemainder(dividingBy: 2 * pi)
        if t > pi { t -= 2 * pi }
        if t < -pi { t += 2 * pi }
        var term = t
        var sum = t
        var k = 1.0
        while k < 12 {
            term *= -t * t / ((2 * k) * (2 * k + 1))
            sum += term
            k += 1
        }
        return sum
    }

    static func cos(_ x: Double) -> Double { sin(x + pi / 2) }
}

// MARK: - Canvas

private struct MMCanvas {
    var width: Double
    var height: Double
    var parts: [String] = []

    mutating func add(_ s: String) { parts.append(s) }

    mutating func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double,
                       rx: Double = 6, fill: String, stroke: String,
                       strokeWidth: Double = 1.2, opacity: Double = 1,
                       dash: String? = nil) {
        var style = "fill:\(fill);stroke:\(stroke);stroke-width:\(mmNum(strokeWidth))"
        if opacity < 1 { style += ";fill-opacity:\(mmNum(opacity))" }
        if let dash { style += ";stroke-dasharray:\(dash)" }
        add("<rect x=\"\(mmNum(x))\" y=\"\(mmNum(y))\" width=\"\(mmNum(w))\" height=\"\(mmNum(h))\""
            + " rx=\"\(mmNum(rx))\" style=\"\(style)\"/>")
    }

    mutating func circle(_ cx: Double, _ cy: Double, _ r: Double,
                         fill: String, stroke: String, strokeWidth: Double = 1.2) {
        add("<circle cx=\"\(mmNum(cx))\" cy=\"\(mmNum(cy))\" r=\"\(mmNum(r))\""
            + " style=\"fill:\(fill);stroke:\(stroke);stroke-width:\(mmNum(strokeWidth))\"/>")
    }

    mutating func line(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double,
                       stroke: String, strokeWidth: Double = 1.4,
                       dash: String? = nil, markerStart: String? = nil,
                       markerEnd: String? = nil) {
        var style = "stroke:\(stroke);stroke-width:\(mmNum(strokeWidth));fill:none"
        if let dash { style += ";stroke-dasharray:\(dash)" }
        var attrs = ""
        if let markerStart { attrs += " marker-start=\"url(#\(markerStart))\"" }
        if let markerEnd { attrs += " marker-end=\"url(#\(markerEnd))\"" }
        add("<line x1=\"\(mmNum(x1))\" y1=\"\(mmNum(y1))\" x2=\"\(mmNum(x2))\" y2=\"\(mmNum(y2))\""
            + " style=\"\(style)\"\(attrs)/>")
    }

    mutating func path(_ d: String, stroke: String, strokeWidth: Double = 1.4,
                       fill: String = "none", dash: String? = nil,
                       markerStart: String? = nil, markerEnd: String? = nil) {
        var style = "stroke:\(stroke);stroke-width:\(mmNum(strokeWidth));fill:\(fill)"
        if let dash { style += ";stroke-dasharray:\(dash)" }
        var attrs = ""
        if let markerStart { attrs += " marker-start=\"url(#\(markerStart))\"" }
        if let markerEnd { attrs += " marker-end=\"url(#\(markerEnd))\"" }
        add("<path d=\"\(d)\" style=\"\(style)\"\(attrs)/>")
    }

    mutating func polygon(_ points: [(Double, Double)], fill: String, stroke: String,
                          strokeWidth: Double = 1.2) {
        let pts = points.map { "\(mmNum($0.0)),\(mmNum($0.1))" }.joined(separator: " ")
        add("<polygon points=\"\(pts)\""
            + " style=\"fill:\(fill);stroke:\(stroke);stroke-width:\(mmNum(strokeWidth))\"/>")
    }

    mutating func text(_ s: String, x: Double, y: Double, anchor: String = "middle",
                       fill: String = MMPalette.text, className: String = "mm-label",
                       weight: Int? = nil) {
        let weightAttr = weight.map { " font-weight=\"\($0)\"" } ?? ""
        add("<text class=\"\(className)\" x=\"\(mmNum(x))\" y=\"\(mmNum(y))\""
            + " text-anchor=\"\(anchor)\" dominant-baseline=\"middle\""
            + " style=\"fill:\(fill)\"\(weightAttr)>\(MermaidRenderer.escape(s))</text>")
    }

    func render() -> String {
        let defs = """
        <defs>\
        <marker id="mmArrow" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">\
        <path d="M0,0 L10,5 L0,10 z" style="fill:\(MMPalette.text)"/></marker>\
        <marker id="mmArrowOpen" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="8" markerHeight="8" orient="auto-start-reverse">\
        <path d="M0,0 L10,5 L0,10" style="fill:none;stroke:\(MMPalette.text);stroke-width:1.4"/></marker>\
        <marker id="mmTriangle" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="9" markerHeight="9" orient="auto-start-reverse">\
        <path d="M0,0 L10,5 L0,10 z" style="fill:\(MMPalette.surface);stroke:\(MMPalette.text);stroke-width:1.2"/></marker>\
        <marker id="mmDiamond" viewBox="0 0 12 10" refX="11" refY="5" markerWidth="10" markerHeight="9" orient="auto-start-reverse">\
        <path d="M0,5 L6,0 L12,5 L6,10 z" style="fill:\(MMPalette.text)"/></marker>\
        <marker id="mmDiamondOpen" viewBox="0 0 12 10" refX="11" refY="5" markerWidth="10" markerHeight="9" orient="auto-start-reverse">\
        <path d="M0,5 L6,0 L12,5 L6,10 z" style="fill:\(MMPalette.surface);stroke:\(MMPalette.text);stroke-width:1.2"/></marker>\
        </defs>
        """
        let header = "<svg xmlns=\"http://www.w3.org/2000/svg\" class=\"mermaid-svg\""
            + " viewBox=\"0 0 \(mmNum(width)) \(mmNum(height))\""
            + " width=\"\(mmNum(width))\" height=\"\(mmNum(height))\""
            + " role=\"presentation\" aria-hidden=\"true\" focusable=\"false\""
            + " preserveAspectRatio=\"xMidYMid meet\">"
        return header + defs + parts.joined() + "</svg>"
    }
}

private func mmMarker(_ kind: MMMarker) -> String? {
    switch kind {
    case .none: return nil
    case .arrow: return "mmArrow"
    case .arrowOpen: return "mmArrowOpen"
    case .triangle: return "mmTriangle"
    case .diamond: return "mmDiamond"
    case .diamondOpen: return "mmDiamondOpen"
    }
}

private enum MMMarker {
    case none, arrow, arrowOpen, triangle, diamond, diamondOpen
}

// MARK: - Flow graph model

private enum FlowDirection {
    case td, bt, lr, rl

    init?(_ token: String) {
        switch token.lowercased() {
        case "td", "tb": self = .td
        case "bt": self = .bt
        case "lr": self = .lr
        case "rl": self = .rl
        default: return nil
        }
    }
}

private enum FlowShape {
    case rect, rounded, stadium, diamond, hexagon, circle, cylinder, subroutine
    case smallCircle, doubleCircle
}

private enum FlowNodeKind {
    case plain, classBox, entityBox
}

private struct FlowNode {
    var id: String
    var label: String
    var shape: FlowShape = .rect
    var kind: FlowNodeKind = .plain
    var members: [String] = []
    var group: Int?
    var clusterHeader = false
    var w: Double = 0
    var h: Double = 0
    var cx: Double = 0
    var cy: Double = 0
}

private struct FlowEdge {
    var from: String
    var to: String
    var label: String?
    var dashed = false
    var thick = false
    var startMarker: MMMarker = .none
    var endMarker: MMMarker = .arrow
    var erStart: String?
    var erEnd: String?
}

private struct FlowGroup {
    var title: String
    var members: [String] = []
    var x: Double = 0
    var y: Double = 0
    var w: Double = 0
    var h: Double = 0
}

private struct FlowGraph {
    var direction: FlowDirection = .td
    var order: [String] = []
    var nodes: [String: FlowNode] = [:]
    var edges: [FlowEdge] = []
    var groups: [FlowGroup] = []
    var width: Double = 0
    var height: Double = 0

    mutating func addNode(_ id: String, label: String?, shape: FlowShape?,
                          group: Int?, kind: FlowNodeKind = .plain) {
        if var existing = nodes[id] {
            if let label, !label.isEmpty { existing.label = label }
            if let shape { existing.shape = shape }
            if let group, existing.group == nil { existing.group = group }
            if kind != .plain { existing.kind = kind }
            nodes[id] = existing
            return
        }
        var node = FlowNode(id: id, label: label ?? id, group: group)
        if let shape { node.shape = shape }
        node.kind = kind
        nodes[id] = node
        order.append(id)
        if let group, group < groups.count { groups[group].members.append(id) }
    }

    mutating func assignGroup(_ id: String, _ group: Int) {
        guard var node = nodes[id], node.group == nil else { return }
        node.group = group
        nodes[id] = node
        if group < groups.count, !groups[group].members.contains(id) {
            groups[group].members.append(id)
        }
    }
}

// MARK: - Flow measurement + layered layout

private enum FlowLayout {

    static func measure(_ graph: inout FlowGraph) {
        for id in graph.order {
            guard var node = graph.nodes[id] else { continue }
            switch node.kind {
            case .classBox:
                let widest = max(node.label.count, node.members.map(\.count).max() ?? 0)
                node.w = max(150, mmTextWidth(String(repeating: "x", count: widest), size: 12.5) + 30)
                node.h = 34 + Double(node.members.count) * 18
            case .entityBox:
                let widest = max(node.label.count, node.members.map(\.count).max() ?? 0)
                node.w = max(140, mmTextWidth(String(repeating: "x", count: widest), size: 12.5) + 28)
                node.h = 34 + Double(node.members.count) * 20
            case .plain:
                switch node.shape {
                case .smallCircle:
                    node.w = 18; node.h = 18
                case .doubleCircle:
                    node.w = 24; node.h = 24
                case .circle:
                    let d = max(48, mmTextWidth(node.label, size: 12.5) + 26)
                    node.w = d; node.h = d
                case .diamond:
                    node.w = max(96, mmTextWidth(node.label, size: 12.5) * 1.7 + 42)
                    node.h = 62
                case .hexagon:
                    node.w = max(96, mmTextWidth(node.label, size: 12.5) + 52)
                    node.h = 44
                default:
                    node.w = max(78, mmTextWidth(node.label, size: 13) + 34)
                    node.h = 40
                }
            }
            graph.nodes[id] = node
        }
        // A composite state is one node in the outer flow. Give its header the
        // slot its contents will occupy, so ranks reserve room for the cluster
        // instead of letting it overlap the neighbouring states.
        for g in graph.groups.indices {
            let members = graph.groups[g].members
            guard let headerID = members.first(where: { graph.nodes[$0]?.clusterHeader == true }) else { continue }
            let inner = members.filter { $0 != headerID }
            guard !inner.isEmpty else { continue }
            let innerW = inner.compactMap { graph.nodes[$0]?.w }.max() ?? 100
            let innerH = inner.reduce(0.0) { $0 + (graph.nodes[$1]?.h ?? 0) }
                + 26 * Double(inner.count - 1)
            graph.nodes[headerID]?.w = max(150, innerW + 44)
            graph.nodes[headerID]?.h = innerH + 56
        }
    }

    static func layout(_ graph: inout FlowGraph) {
        measure(&graph)
        guard !graph.order.isEmpty else { return }

        // Longest-path ranks. Cycles are capped at node count, which keeps the
        // pass finite and still places every node.
        var rank: [String: Int] = [:]
        for id in graph.order { rank[id] = 0 }
        let cap = graph.order.count
        var changed = true
        var rounds = 0
        while changed && rounds <= cap {
            changed = false
            rounds += 1
            for edge in graph.edges where edge.from != edge.to {
                guard let a = rank[edge.from], let b = rank[edge.to] else { continue }
                if a + 1 > b && a + 1 < cap {
                    rank[edge.to] = a + 1
                    changed = true
                }
            }
        }

        let rankCount = (rank.values.max() ?? 0) + 1
        var rows = Array(repeating: [String](), count: rankCount)
        for id in graph.order { rows[rank[id] ?? 0].append(id) }

        let orderIndex = Dictionary(uniqueKeysWithValues: graph.order.enumerated().map { ($1, $0) })
        for r in 0..<rankCount {
            rows[r].sort { a, b in
                let ga = graph.nodes[a]?.group ?? Int.max
                let gb = graph.nodes[b]?.group ?? Int.max
                if ga != gb { return ga < gb }
                return (orderIndex[a] ?? 0) < (orderIndex[b] ?? 0)
            }
        }

        let margin = 30.0
        let nodeGap = 38.0
        let rankGap = 66.0

        if graph.direction == .td || graph.direction == .bt {
            let rowHeights = rows.map { row in row.compactMap { graph.nodes[$0]?.h }.max() ?? 0 }
            let rowWidths = rows.map { row in
                row.reduce(0.0) { $0 + (graph.nodes[$1]?.w ?? 0) }
                    + nodeGap * Double(max(0, row.count - 1))
            }
            let maxWidth = rowWidths.max() ?? 0
            var y = margin
            for r in 0..<rankCount {
                var x = margin + (maxWidth - rowWidths[r]) / 2
                for id in rows[r] {
                    guard var node = graph.nodes[id] else { continue }
                    node.cx = x + node.w / 2
                    node.cy = y + rowHeights[r] / 2
                    graph.nodes[id] = node
                    x += node.w + nodeGap
                }
                y += rowHeights[r] + rankGap
            }
            let height = y - rankGap + margin
            let width = maxWidth + margin * 2
            graph.width = width
            graph.height = height
            for id in graph.order {
                guard var node = graph.nodes[id] else { continue }
                if graph.direction == .bt { node.cy = height - node.cy }
                graph.nodes[id] = node
            }
            placeGroups(&graph, width: width, height: height)
        } else {
            let colWidths = rows.map { row in row.map { graph.nodes[$0]?.w ?? 0 }.max() ?? 0 }
            let colHeights = rows.map { row in
                row.reduce(0.0) { $0 + (graph.nodes[$1]?.h ?? 0) }
                    + nodeGap * Double(max(0, row.count - 1))
            }
            let maxHeight = colHeights.max() ?? 0
            var x = margin
            for r in 0..<rankCount {
                var y = margin + (maxHeight - colHeights[r]) / 2
                for id in rows[r] {
                    guard var node = graph.nodes[id] else { continue }
                    node.cx = x + colWidths[r] / 2
                    node.cy = y + node.h / 2
                    graph.nodes[id] = node
                    y += node.h + nodeGap
                }
                x += colWidths[r] + rankGap
            }
            let width = x - rankGap + margin
            let height = maxHeight + margin * 2
            graph.width = width
            graph.height = height
            for id in graph.order {
                guard var node = graph.nodes[id] else { continue }
                if graph.direction == .rl { node.cx = width - node.cx }
                graph.nodes[id] = node
            }
            placeGroups(&graph, width: width, height: height)
        }
    }

    private static func placeGroups(_ graph: inout FlowGraph, width: Double, height: Double) {
        for g in graph.groups.indices {
            let members = graph.groups[g].members
            let headerID = members.first { graph.nodes[$0]?.clusterHeader == true }
            let inner = members.filter { graph.nodes[$0]?.clusterHeader != true }

            if let headerID, var header = graph.nodes[headerID], !inner.isEmpty {
                // A composite state: its header is the slot the outer layout
                // ranked; the inner states stack inside that slot.
                let totalH = inner.reduce(0.0) { $0 + (graph.nodes[$1]?.h ?? 0) }
                    + 26 * Double(max(0, inner.count - 1))
                var y = header.cy - totalH / 2
                for id in inner {
                    guard var node = graph.nodes[id] else { continue }
                    node.cx = header.cx
                    node.cy = y + node.h / 2
                    graph.nodes[id] = node
                    y += node.h + 26
                }
                graph.groups[g].x = max(2, header.cx - header.w / 2)
                graph.groups[g].y = max(2, header.cy - header.h / 2)
                graph.groups[g].w = min(width - 4, header.w)
                graph.groups[g].h = min(height - 4, header.h)
                header.w = graph.groups[g].w
                header.h = graph.groups[g].h
                graph.nodes[headerID] = header
                continue
            }

            var xs: [Double] = []
            var ys: [Double] = []
            for id in inner {
                guard let node = graph.nodes[id] else { continue }
                xs.append(node.cx - node.w / 2)
                xs.append(node.cx + node.w / 2)
                ys.append(node.cy - node.h / 2)
                ys.append(node.cy + node.h / 2)
            }
            guard let minX = xs.min(), let maxX = xs.max(),
                  let minY = ys.min(), let maxY = ys.max() else { continue }
            let pad = 16.0
            graph.groups[g].x = max(2, minX - pad)
            graph.groups[g].y = max(2, minY - pad - 20)
            graph.groups[g].w = min(width - 4, maxX + pad) - graph.groups[g].x
            graph.groups[g].h = min(height - 4, maxY + pad) - graph.groups[g].y
        }
    }

    static func draw(_ graph: FlowGraph, into canvas: inout MMCanvas, family: MMDrawFamily) {
        // Clusters behind everything.
        for group in graph.groups {
            canvas.rect(group.x, group.y, group.w, group.h, rx: 10,
                        fill: MMPalette.subtle, stroke: MMPalette.border,
                        strokeWidth: 1.1, opacity: 0.45, dash: "5 4")
            canvas.text(group.title, x: group.x + 10, y: group.y + 14,
                        anchor: "start", fill: MMPalette.muted, className: "mm-title")
        }

        for edge in graph.edges {
            drawEdge(edge, graph: graph, into: &canvas, family: family)
        }

        for id in graph.order {
            guard let node = graph.nodes[id], !node.clusterHeader else { continue }
            drawNode(node, into: &canvas, family: family)
        }
    }

    private static func drawEdge(_ edge: FlowEdge, graph: FlowGraph,
                                 into canvas: inout MMCanvas, family: MMDrawFamily) {
        guard let from = graph.nodes[edge.from], let to = graph.nodes[edge.to] else { return }
        let dash = edge.dashed ? "6 4" : nil
        let width = edge.thick ? 2.6 : 1.4

        if edge.from == edge.to {
            let r = max(from.w, from.h) / 2
            let d = "M \(mmNum(from.cx + from.w * 0.35)) \(mmNum(from.cy - 4))"
                + " C \(mmNum(from.cx + from.w * 0.95 + 26)) \(mmNum(from.cy - 34))"
                + " \(mmNum(from.cx + from.w * 0.95 + 26)) \(mmNum(from.cy + 34))"
                + " \(mmNum(from.cx + from.w * 0.35)) \(mmNum(from.cy + 4))"
            canvas.path(d, stroke: MMPalette.border, strokeWidth: width,
                        dash: dash, markerEnd: mmMarker(edge.endMarker))
            if let label = edge.label {
                canvas.text(label, x: from.cx + from.w / 2 + 32, y: from.cy,
                            fill: MMPalette.muted, className: "mm-edge-label")
            }
            _ = r
            return
        }

        let start = boundaryPoint(from, toward: to)
        let end = boundaryPoint(to, toward: from)
        canvas.line(start.0, start.1, end.0, end.1, stroke: MMPalette.border,
                    strokeWidth: width, dash: dash,
                    markerStart: mmMarker(edge.startMarker),
                    markerEnd: mmMarker(edge.endMarker))

        if family == .er {
            drawCardinality(edge.erStart, at: start, toward: end, into: &canvas)
            drawCardinality(edge.erEnd, at: end, toward: start, into: &canvas)
        }

        if let label = edge.label, !label.isEmpty {
            let midX = (start.0 + end.0) / 2
            let midY = (start.1 + end.1) / 2
            let w = mmTextWidth(label, size: 11.5) + 10
            canvas.rect(midX - w / 2, midY - 9, w, 18, rx: 4,
                        fill: MMPalette.bg, stroke: MMPalette.bg, strokeWidth: 0)
            canvas.text(label, x: midX, y: midY, fill: MMPalette.muted,
                        className: "mm-edge-label")
        }
    }

    private static func boundaryPoint(_ a: FlowNode, toward b: FlowNode) -> (Double, Double) {
        let dx = b.cx - a.cx
        let dy = b.cy - a.cy
        guard dx != 0 || dy != 0 else { return (a.cx, a.cy) }
        let hw = max(6, a.w / 2)
        let hh = max(6, a.h / 2)
        let scale = 1 / max(abs(dx) / hw, abs(dy) / hh)
        return (a.cx + dx * scale, a.cy + dy * scale)
    }

    private static func drawCardinality(_ token: String?, at point: (Double, Double),
                                        toward other: (Double, Double),
                                        into canvas: inout MMCanvas) {
        guard let token, !token.isEmpty else { return }
        var dx = other.0 - point.0
        var dy = other.1 - point.1
        let len = max(0.001, (dx * dx + dy * dy).squareRoot())
        dx /= len
        dy /= len
        let nx = -dy
        let ny = dx
        var t = token
        if t == "{" || t == "}" { t = "{" }

        func bar(_ distance: Double) {
            let cxp = point.0 + dx * distance
            let cyp = point.1 + dy * distance
            canvas.line(cxp + nx * 7, cyp + ny * 7, cxp - nx * 7, cyp - ny * 7,
                        stroke: MMPalette.text, strokeWidth: 1.4)
        }
        func circle(_ distance: Double) {
            canvas.circle(point.0 + dx * distance, point.1 + dy * distance, 4,
                          fill: MMPalette.bg, stroke: MMPalette.text, strokeWidth: 1.3)
        }
        func crowFoot(_ distance: Double, opening: Double) {
            let cxp = point.0 + dx * distance
            let cyp = point.1 + dy * distance
            for spread in [-opening, 0, opening] {
                canvas.line(cxp, cyp,
                            point.0 + nx * spread, point.1 + ny * spread,
                            stroke: MMPalette.text, strokeWidth: 1.2)
            }
        }

        var chars = Array(t)
        // The token is written outside-in in the source; draw left-to-right.
        var distance = 10.0
        while !chars.isEmpty {
            let ch = chars.removeFirst()
            switch ch {
            case "|": bar(distance); distance += 6
            case "o": circle(distance + 3); distance += 11
            case "{": crowFoot(distance, opening: 8); distance += 0
            default: break
            }
        }
    }

    private static func drawNode(_ node: FlowNode, into canvas: inout MMCanvas, family: MMDrawFamily) {
        let x = node.cx - node.w / 2
        let y = node.cy - node.h / 2

        switch node.kind {
        case .classBox:
            canvas.rect(x, y, node.w, node.h, rx: 6,
                        fill: MMPalette.surface, stroke: MMPalette.border)
            canvas.rect(x, y, node.w, 30, rx: 6,
                        fill: MMPalette.subtle, stroke: MMPalette.border)
            canvas.line(x, y + 30, x + node.w, y + 30,
                        stroke: MMPalette.border, strokeWidth: 1)
            canvas.text(node.label, x: x + 10, y: y + 15,
                        anchor: "start", fill: MMPalette.text, weight: 600)
            for (index, member) in node.members.enumerated() {
                canvas.text(member, x: x + 10, y: y + 44 + Double(index) * 18,
                            anchor: "start", fill: MMPalette.muted, className: "mm-member")
            }
            return
        case .entityBox:
            canvas.rect(x, y, node.w, node.h, rx: 4,
                        fill: MMPalette.surface, stroke: MMPalette.border)
            canvas.rect(x, y, node.w, 30, rx: 4,
                        fill: MMPalette.subtle, stroke: MMPalette.border)
            canvas.text(node.label, x: x + 10, y: y + 15,
                        anchor: "start", fill: MMPalette.text, weight: 600)
            for (index, member) in node.members.enumerated() {
                canvas.text(member, x: x + 10, y: y + 44 + Double(index) * 20,
                            anchor: "start", fill: MMPalette.muted, className: "mm-member")
            }
            return
        case .plain:
            break
        }

        switch node.shape {
        case .smallCircle:
            canvas.circle(node.cx, node.cy, 8, fill: MMPalette.text, stroke: MMPalette.text)
        case .doubleCircle:
            canvas.circle(node.cx, node.cy, 10, fill: MMPalette.surface, stroke: MMPalette.text)
            canvas.circle(node.cx, node.cy, 6.5, fill: MMPalette.surface, stroke: MMPalette.text)
        case .circle:
            canvas.circle(node.cx, node.cy, min(node.w, node.h) / 2,
                          fill: MMPalette.surface, stroke: MMPalette.border)
            canvas.text(node.label, x: node.cx, y: node.cy, fill: MMPalette.text)
        case .diamond:
            canvas.polygon([
                (node.cx, node.cy - node.h / 2),
                (node.cx + node.w / 2, node.cy),
                (node.cx, node.cy + node.h / 2),
                (node.cx - node.w / 2, node.cy),
            ], fill: MMPalette.surface, stroke: MMPalette.border)
            canvas.text(node.label, x: node.cx, y: node.cy, fill: MMPalette.text)
        case .hexagon:
            let inset = 14.0
            canvas.polygon([
                (x + inset, y),
                (x + node.w - inset, y),
                (x + node.w, node.cy),
                (x + node.w - inset, y + node.h),
                (x + inset, y + node.h),
                (x, node.cy),
            ], fill: MMPalette.surface, stroke: MMPalette.border)
            canvas.text(node.label, x: node.cx, y: node.cy, fill: MMPalette.text)
        case .cylinder:
            let ry = 7.0
            let d = "M \(mmNum(x)) \(mmNum(y + ry))"
                + " Q \(mmNum(x)) \(mmNum(y)) \(mmNum(x + 10)) \(mmNum(y))"
                + " H \(mmNum(x + node.w - 10))"
                + " Q \(mmNum(x + node.w)) \(mmNum(y)) \(mmNum(x + node.w)) \(mmNum(y + ry))"
                + " V \(mmNum(y + node.h - ry))"
                + " Q \(mmNum(x + node.w)) \(mmNum(y + node.h)) \(mmNum(x + node.w - 10)) \(mmNum(y + node.h))"
                + " H \(mmNum(x + 10))"
                + " Q \(mmNum(x)) \(mmNum(y + node.h)) \(mmNum(x)) \(mmNum(y + node.h - ry)) Z"
            canvas.path(d, stroke: MMPalette.border, strokeWidth: 1.2, fill: MMPalette.surface)
            canvas.path("M \(mmNum(x)) \(mmNum(y + ry)) Q \(mmNum(node.cx)) \(mmNum(y + ry * 3))"
                        + " \(mmNum(x + node.w)) \(mmNum(y + ry))",
                        stroke: MMPalette.border, strokeWidth: 1.1)
            canvas.text(node.label, x: node.cx, y: node.cy, fill: MMPalette.text)
        case .subroutine:
            canvas.rect(x, y, node.w, node.h, rx: 2,
                        fill: MMPalette.surface, stroke: MMPalette.border)
            canvas.line(x + 8, y, x + 8, y + node.h, stroke: MMPalette.border, strokeWidth: 1)
            canvas.line(x + node.w - 8, y, x + node.w - 8, y + node.h,
                        stroke: MMPalette.border, strokeWidth: 1)
            canvas.text(node.label, x: node.cx, y: node.cy, fill: MMPalette.text)
        case .stadium:
            canvas.rect(x, y, node.w, node.h, rx: node.h / 2,
                        fill: MMPalette.surface, stroke: MMPalette.border)
            canvas.text(node.label, x: node.cx, y: node.cy, fill: MMPalette.text)
        case .rounded:
            canvas.rect(x, y, node.w, node.h, rx: 8,
                        fill: MMPalette.surface, stroke: MMPalette.border)
            canvas.text(node.label, x: node.cx, y: node.cy, fill: MMPalette.text)
        case .rect:
            canvas.rect(x, y, node.w, node.h, rx: 5,
                        fill: MMPalette.surface, stroke: MMPalette.border)
            canvas.text(node.label, x: node.cx, y: node.cy, fill: MMPalette.text)
        }
        _ = family
    }
}

private enum MMDrawFamily { case flow, sequence, state, klass, er, pie }

// MARK: - Flowchart / graph parser

private enum FlowParser {

    static func render(_ lines: [String]) -> String? {
        let head = mmTrim(lines[0])
        let tokens = head.split(separator: " ").map(String.init)
        var direction: FlowDirection = .td
        if tokens.count > 1 {
            let raw = tokens[1].hasSuffix(";") ? String(tokens[1].dropLast()) : tokens[1]
            guard let parsed = FlowDirection(raw) else { return nil }
            direction = parsed
        }
        var graph = FlowGraph(direction: direction)
        var groupStack: [Int] = []

        for rawLine in lines.dropFirst() {
            for statement in mmSplitTop(mmStripComment(rawLine), on: ";") {
                let line = mmTrim(statement)
                if line.isEmpty { continue }
                if line.hasPrefix("subgraph") {
                    var title = mmTrim(String(line.dropFirst("subgraph".count)))
                    if let open = title.firstIndex(of: "["), let close = title.lastIndex(of: "]") {
                        let inner = String(title[title.index(after: open)..<close])
                        title = mmTrim(inner.isEmpty ? String(title[..<open]) : inner)
                    }
                    graph.groups.append(FlowGroup(title: title.isEmpty ? "group" : title))
                    groupStack.append(graph.groups.count - 1)
                    continue
                }
                if line == "end" {
                    if !groupStack.isEmpty { groupStack.removeLast() }
                    continue
                }
                if line.hasPrefix("direction ") { continue }
                if isDirective(line) { continue }
                let group = groupStack.last
                if let edges = parseEdgeLine(line, group: group, graph: &graph) {
                    graph.edges.append(contentsOf: edges)
                    continue
                }
                if let ref = parseNodeRef(line) {
                    graph.addNode(ref.id, label: ref.label, shape: ref.shape, group: group)
                }
            }
        }

        guard !graph.order.isEmpty else { return nil }
        if graph.order.count > 160 { return nil }
        FlowLayout.layout(&graph)
        var canvas = MMCanvas(width: graph.width, height: graph.height)
        FlowLayout.draw(graph, into: &canvas, family: .flow)
        return canvas.render()
    }

    private static func isDirective(_ line: String) -> Bool {
        let first = mmFirstToken(line)
        switch first {
        case "style", "classDef", "class", "linkStyle", "click", "accTitle", "accDescr":
            return true
        default:
            return false
        }
    }

    private struct NodeRef {
        var id: String
        var label: String?
        var shape: FlowShape?
    }

    private static func parseNodeRef(_ raw: String) -> NodeRef? {
        var text = mmTrim(raw)
        if text.isEmpty { return nil }
        // Mermaid class suffix `:::name` is decoration.
        if let i = mmFind(":::", in: text) { text = mmString(mmChars(text), 0..<i) }
        let c = mmChars(text)
        var i = 0
        while i < c.count {
            let ch = c[i]
            if ch == "[" || ch == "(" || ch == "{" || ch == ">" || ch == " " || ch == "\t" { break }
            i += 1
        }
        let id = mmString(c, 0..<i)
        guard !id.isEmpty else { return nil }
        let rest = mmTrim(mmString(c, i..<c.count))
        if rest.isEmpty { return NodeRef(id: id, label: nil, shape: nil) }

        func inner(_ dropFront: Int, _ dropBack: Int) -> String {
            let rc = mmChars(rest)
            guard rc.count >= dropFront + dropBack else { return "" }
            return mmString(rc, dropFront..<(rc.count - dropBack))
        }
        func unquote(_ s: String) -> String {
            let t = mmTrim(s)
            if t.count >= 2, t.hasPrefix("\""), t.hasSuffix("\"") {
                return String(t.dropFirst().dropLast())
            }
            return t
        }

        if rest.hasPrefix("(((") && rest.hasSuffix(")))") {
            return NodeRef(id: id, label: unquote(inner(3, 3)), shape: .circle)
        }
        if rest.hasPrefix("((") && rest.hasSuffix("))") {
            return NodeRef(id: id, label: unquote(inner(2, 2)), shape: .circle)
        }
        if rest.hasPrefix("[[") && rest.hasSuffix("]]") {
            return NodeRef(id: id, label: unquote(inner(2, 2)), shape: .subroutine)
        }
        if rest.hasPrefix("[(") && rest.hasSuffix(")]") {
            return NodeRef(id: id, label: unquote(inner(2, 2)), shape: .cylinder)
        }
        if rest.hasPrefix("{{") && rest.hasSuffix("}}") {
            return NodeRef(id: id, label: unquote(inner(2, 2)), shape: .hexagon)
        }
        if rest.hasPrefix("[") && rest.hasSuffix("]") {
            return NodeRef(id: id, label: unquote(inner(1, 1)), shape: .rect)
        }
        if rest.hasPrefix("(") && rest.hasSuffix(")") {
            return NodeRef(id: id, label: unquote(inner(1, 1)), shape: .stadium)
        }
        if rest.hasPrefix("{") && rest.hasSuffix("}") {
            return NodeRef(id: id, label: unquote(inner(1, 1)), shape: .diamond)
        }
        if rest.hasPrefix(">") && rest.hasSuffix("]") {
            return NodeRef(id: id, label: unquote(inner(1, 1)), shape: .rect)
        }
        // An unrecognized suffix is not a node reference we can draw.
        return nil
    }

    private struct ArrowHit {
        var end: Int
        var style: FlowArrow
        var label: String?
    }

    private enum FlowArrow {
        case solid, dashed, thick, none, both
    }

    private static func matchArrow(_ c: [Character], at i: Int) -> ArrowHit? {
        if mmMatch(c, at: i, "<-->") {
            return ArrowHit(end: i + 4, style: .both, label: nil)
        }
        if mmMatch(c, at: i, "-.->") {
            return ArrowHit(end: i + 4, style: .dashed, label: nil)
        }
        if mmMatch(c, at: i, "-->") {
            return ArrowHit(end: i + 3, style: .solid, label: nil)
        }
        if mmMatch(c, at: i, "---") {
            return ArrowHit(end: i + 3, style: .none, label: nil)
        }
        if mmMatch(c, at: i, "==>") {
            return ArrowHit(end: i + 3, style: .thick, label: nil)
        }
        // Inline caption: `-- caption -->`, `== caption ==>`, `-. caption .->`
        if let hit = matchInlineLabel(c, at: i) { return hit }
        if mmMatch(c, at: i, "->") {
            return ArrowHit(end: i + 2, style: .solid, label: nil)
        }
        if mmMatch(c, at: i, "--") {
            return ArrowHit(end: i + 2, style: .none, label: nil)
        }
        if mmMatch(c, at: i, "==") {
            return ArrowHit(end: i + 2, style: .thick, label: nil)
        }
        return nil
    }

    private static func matchInlineLabel(_ c: [Character], at i: Int) -> ArrowHit? {
        var opener = 0
        var style: FlowArrow = .solid
        var closers: [String] = []
        if mmMatch(c, at: i, "--") {
            opener = 2; style = .solid; closers = ["-->"]
        } else if mmMatch(c, at: i, "==") {
            opener = 2; style = .thick; closers = ["==>"]
        } else if mmMatch(c, at: i, "-.") {
            opener = 2; style = .dashed; closers = [".->"]
        } else {
            return nil
        }
        var j = i + opener
        while j < c.count, c[j] == " " { j += 1 }
        if j >= c.count { return nil }
        if c[j] == ">" || c[j] == "-" || c[j] == "." { return nil }
        // Find the closing arrow; the label is everything between.
        var k = j
        while k < c.count {
            for closer in closers where mmMatch(c, at: k, closer) {
                let label = mmTrim(mmString(c, j..<k))
                guard !label.isEmpty else { return nil }
                return ArrowHit(end: k + closer.count, style: style, label: label)
            }
            k += 1
        }
        return nil
    }

    private static func parseEdgeLine(_ line: String, group: Int?,
                                      graph: inout FlowGraph) -> [FlowEdge]? {
        let c = mmChars(line)
        var segments: [String] = []
        var arrows: [FlowArrow] = []
        var labels: [String?] = []
        var segmentStart = 0
        var i = 0
        var found = false
        while i < c.count {
            guard let hit = matchArrow(c, at: i) else {
                i += 1
                continue
            }
            var end = hit.end
            var label = hit.label
            if end < c.count, c[end] == "|" {
                var k = end + 1
                while k < c.count, c[k] != "|" { k += 1 }
                if k < c.count {
                    label = mmTrim(mmString(c, (end + 1)..<k))
                    end = k + 1
                }
            }
            segments.append(mmTrim(mmString(c, segmentStart..<i)))
            arrows.append(hit.style)
            labels.append(label)
            segmentStart = end
            i = end
            found = true
        }
        guard found else { return nil }
        segments.append(mmTrim(mmString(c, segmentStart..<c.count)))
        guard segments.count == arrows.count + 1 else { return nil }

        var edges: [FlowEdge] = []
        for index in 0..<arrows.count {
            let left = mmSplitTop(segments[index], on: "&")
            let right = mmSplitTop(segments[index + 1], on: "&")
            guard !left.isEmpty, !right.isEmpty else { return nil }
            var leftRefs: [NodeRef] = []
            var rightRefs: [NodeRef] = []
            for part in left {
                guard let ref = parseNodeRef(part) else { return nil }
                leftRefs.append(ref)
            }
            for part in right {
                guard let ref = parseNodeRef(part) else { return nil }
                rightRefs.append(ref)
            }
            for from in leftRefs {
                graph.addNode(from.id, label: from.label, shape: from.shape, group: group)
                if let group { graph.assignGroup(from.id, group) }
            }
            for to in rightRefs {
                graph.addNode(to.id, label: to.label, shape: to.shape, group: group)
                if let group { graph.assignGroup(to.id, group) }
            }
            for from in leftRefs {
                for to in rightRefs {
                    var edge = FlowEdge(from: from.id, to: to.id, label: labels[index])
                    switch arrows[index] {
                    case .solid: edge.endMarker = .arrow
                    case .dashed: edge.endMarker = .arrow; edge.dashed = true
                    case .thick: edge.endMarker = .arrow; edge.thick = true
                    case .none: edge.endMarker = .none
                    case .both: edge.startMarker = .arrow; edge.endMarker = .arrow
                    }
                    edges.append(edge)
                }
            }
        }
        return edges.isEmpty ? nil : edges
    }
}

// MARK: - Sequence diagram

private enum NotePosition { case over, left, right }

private struct SeqParticipant {
    var id: String
    var label: String
}

private struct SeqEvent {
    enum Kind { case message, note, frameStart, frameElse, frameEnd }
    var kind: Kind
    var from = ""
    var to = ""
    var text = ""
    var note: NotePosition = .over
    var dashed = false
    var openArrow = false
    var cross = false
    var y: Double = 0
    var frame: Int = 0
}

private struct SeqFrame {
    var title: String
    var startY: Double = 0
    var endY: Double = 0
    var elseY: Double = 0
    var elseTitle: String?
}

private enum SequenceParser {

    static func render(_ lines: [String]) -> String? {
        var participants: [SeqParticipant] = []
        var seen: [String: Int] = [:]
        var events: [SeqEvent] = []
        var frames: [SeqFrame] = []
        var frameStack: [Int] = []

        func ensure(_ id: String) -> String {
            let key = mmTrim(id)
            if seen[key] == nil {
                seen[key] = participants.count
                participants.append(SeqParticipant(id: key, label: key))
            }
            return key
        }
        func label(_ id: String, _ value: String) {
            if let index = seen[id] {
                participants[index].label = value
            }
        }

        for rawLine in lines.dropFirst() {
            let line = mmTrim(mmStripComment(rawLine))
            if line.isEmpty { continue }
            let lower = line.lowercased()

            if lower.hasPrefix("participant ") || lower.hasPrefix("actor ") {
                let rest = mmTrim(String(line.dropFirst(lower.hasPrefix("participant ") ? 12 : 6)))
                let parts = rest.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(String.init)
                guard let id = parts.first else { continue }
                let key = ensure(id)
                if parts.count >= 3, parts[1].lowercased() == "as" {
                    label(key, parts[2])
                }
                continue
            }
            if lower == "autonumber" { continue }
            if lower.hasPrefix("activate ") || lower.hasPrefix("deactivate ")
                || lower.hasPrefix("destroy ") || lower.hasPrefix("create ") {
                continue
            }
            if isFrameStart(lower) {
                let kind = mmFirstToken(line)
                var title = mmTrim(String(line.dropFirst(kind.count)))
                if lower.hasPrefix("critical") { title = mmTrim(String(line.dropFirst(8))) }
                frames.append(SeqFrame(title: title.isEmpty ? kind : "\(kind) \(title)"))
                frameStack.append(frames.count - 1)
                var event = SeqEvent(kind: .frameStart)
                event.frame = frames.count - 1
                events.append(event)
                continue
            }
            if lower == "else" || lower.hasPrefix("else ") {
                let title = mmTrim(String(line.dropFirst(4)))
                if let frame = frameStack.last {
                    frames[frame].elseTitle = title.isEmpty ? nil : title
                }
                var event = SeqEvent(kind: .frameElse)
                event.frame = frameStack.last ?? 0
                events.append(event)
                continue
            }
            if lower == "end" {
                if !frameStack.isEmpty {
                    var event = SeqEvent(kind: .frameEnd)
                    event.frame = frameStack.removeLast()
                    events.append(event)
                }
                continue
            }

            if let colon = mmFind(":", in: line) {
                let left = mmTrim(mmString(mmChars(line), 0..<colon))
                let text = mmTrim(mmString(mmChars(line), (colon + 1)..<mmChars(line).count))
                if lower.hasPrefix("note") {
                    if let note = parseNote(left, text: text, ensure: ensure) {
                        events.append(note)
                    }
                    continue
                }
                if let message = parseMessage(left, text: text, ensure: ensure) {
                    events.append(message)
                }
                continue
            }
        }

        guard !participants.isEmpty, !events.isEmpty else { return nil }
        if participants.count > 12 || events.count > 120 { return nil }

        // Assign vertical bands.
        let colW = 172.0
        let leftPad = 44.0
        let topY = 24.0
        let boxH = 34.0
        var y = topY + boxH + 48
        var frameStart: [Int: Double] = [:]
        for index in events.indices {
            switch events[index].kind {
            case .message:
                events[index].y = y
                y += 44
            case .note:
                events[index].y = y
                y += 60
            case .frameStart:
                events[index].y = y
                frameStart[events[index].frame] = y - 10
                y += 32
            case .frameElse:
                events[index].y = y
                y += 24
            case .frameEnd:
                events[index].y = y
                y += 18
            }
        }
        for index in frames.indices {
            frames[index].startY = frameStart[index] ?? (topY + boxH + 30)
        }
        // A frame's `else` divider and end are recorded by the events in order.
        var open: [Int] = []
        for event in events {
            switch event.kind {
            case .frameStart: open.append(event.frame)
            case .frameElse:
                if event.frame < frames.count { frames[event.frame].elseY = event.y }
            case .frameEnd:
                if event.frame < frames.count { frames[event.frame].endY = event.y + 12 }
                if let last = open.last, last == event.frame { open.removeLast() }
            default: break
            }
        }
        for index in frames.indices where frames[index].endY == 0 {
            frames[index].endY = y + 12
        }

        let width = max(460, leftPad * 2 + colW * Double(participants.count))
        let bottomY = y + 26
        let height = bottomY + boxH + 30
        var canvas = MMCanvas(width: width, height: height)

        func center(_ id: String) -> Double {
            let index = seen[id] ?? 0
            return leftPad + colW * Double(index) + colW / 2
        }

        // Frames sit behind the arrows.
        for frame in frames {
            let minX = center(participants.first?.id ?? "") - 64
            let maxX = center(participants.last?.id ?? "") + 64
            canvas.rect(minX, frame.startY, maxX - minX, frame.endY - frame.startY,
                        rx: 6, fill: MMPalette.bg, stroke: MMPalette.border, strokeWidth: 1.1)
            let tabW = max(42, mmTextWidth(frame.title, size: 11.5) + 22)
            canvas.rect(minX, frame.startY, tabW, 20, rx: 4,
                        fill: MMPalette.subtle, stroke: MMPalette.border, strokeWidth: 1)
            canvas.text(frame.title, x: minX + 8, y: frame.startY + 10,
                        anchor: "start", fill: MMPalette.text, className: "mm-frame-title")
            if let elseTitle = frame.elseTitle {
                canvas.line(minX, frame.elseY, maxX, frame.elseY,
                            stroke: MMPalette.border, strokeWidth: 1, dash: "4 4")
                canvas.text(elseTitle, x: minX + 8, y: frame.elseY + 11,
                            anchor: "start", fill: MMPalette.muted, className: "mm-edge-label")
            }
        }

        // Lifelines and participant boxes.
        for participant in participants {
            let x = center(participant.id)
            canvas.line(x, topY + boxH, x, bottomY - 4,
                        stroke: MMPalette.border, strokeWidth: 1, dash: "4 4")
            canvas.rect(x - 66, topY, 132, boxH, rx: 6,
                        fill: MMPalette.surface, stroke: MMPalette.border)
            canvas.text(participant.label, x: x, y: topY + boxH / 2, fill: MMPalette.text)
            canvas.rect(x - 66, bottomY - 4, 132, boxH, rx: 6,
                        fill: MMPalette.surface, stroke: MMPalette.border)
            canvas.text(participant.label, x: x, y: bottomY + boxH / 2 - 4, fill: MMPalette.text)
        }

        for event in events {
            switch event.kind {
            case .message:
                let x1 = center(event.from)
                let x2 = center(event.to)
                let dash = event.dashed ? "5 4" : nil
                if event.from == event.to {
                    let d = "M \(mmNum(x1 + 4)) \(mmNum(event.y - 6))"
                        + " C \(mmNum(x1 + 58)) \(mmNum(event.y - 34))"
                        + " \(mmNum(x1 + 58)) \(mmNum(event.y + 18))"
                        + " \(mmNum(x1 + 4)) \(mmNum(event.y + 10))"
                    canvas.path(d, stroke: MMPalette.text, strokeWidth: 1.3, dash: dash,
                                markerEnd: event.openArrow ? "mmArrowOpen" : "mmArrow")
                    canvas.text(event.text, x: x1 + 66, y: event.y, anchor: "start",
                                fill: MMPalette.muted, className: "mm-edge-label")
                } else {
                    let direction: Double = x2 > x1 ? -1 : 1
                    canvas.line(x1 + direction * 2, event.y, x2 - direction * 2, event.y,
                                stroke: MMPalette.text, strokeWidth: 1.3, dash: dash,
                                markerEnd: event.cross ? nil : (event.openArrow ? "mmArrowOpen" : "mmArrow"))
                    if event.cross {
                        canvas.line(x2 - 5, event.y - 5, x2 + 5, event.y + 5,
                                    stroke: MMPalette.text, strokeWidth: 1.6)
                        canvas.line(x2 - 5, event.y + 5, x2 + 5, event.y - 5,
                                    stroke: MMPalette.text, strokeWidth: 1.6)
                    }
                    canvas.text(event.text, x: (x1 + x2) / 2, y: event.y - 10,
                                fill: MMPalette.muted, className: "mm-edge-label")
                }
            case .note:
                let a = center(event.from)
                let b = center(event.to)
                let minX = min(a, b) - 78
                let maxX = max(a, b) + 78
                canvas.rect(minX, event.y - 17, maxX - minX, 34, rx: 4,
                            fill: MMPalette.subtle, stroke: MMPalette.border, strokeWidth: 1)
                canvas.text(event.text, x: (minX + maxX) / 2, y: event.y,
                            fill: MMPalette.text, className: "mm-note")
            default:
                break
            }
        }

        return canvas.render()
    }

    private static func isFrameStart(_ lower: String) -> Bool {
        for word in ["alt", "loop", "opt", "par", "critical", "break", "rect"] {
            if lower == word || lower.hasPrefix(word + " ") { return true }
        }
        return false
    }

    private static func parseNote(_ left: String, text: String,
                                  ensure: (String) -> String) -> SeqEvent? {
        let lower = left.lowercased()
        var body = left
        var position: NotePosition = .over
        if lower.hasPrefix("note over ") {
            body = String(left.dropFirst("note over ".count))
            position = .over
        } else if lower.hasPrefix("note left of ") {
            body = String(left.dropFirst("note left of ".count))
            position = .left
        } else if lower.hasPrefix("note right of ") {
            body = String(left.dropFirst("note right of ".count))
            position = .right
        } else if lower.hasPrefix("note ") {
            body = String(left.dropFirst("note ".count))
        } else {
            return nil
        }
        let names = mmSplitTop(body, on: ",").map { mmTrim($0) }.filter { !$0.isEmpty }
        guard let first = names.first else { return nil }
        let from = ensure(first)
        let to = names.count > 1 ? ensure(names[1]) : from
        var event = SeqEvent(kind: .note)
        event.from = from
        event.to = to
        event.text = text
        event.note = position
        return event
    }

    private static func parseMessage(_ left: String, text: String,
                                     ensure: (String) -> String) -> SeqEvent? {
        let c = mmChars(left)
        let operators = ["-->>", "->>", "--x", "-x", "--)", "-)", "-->", "->"]
        for op in operators {
            guard let at = mmFind(op, in: left) else { continue }
            let from = mmTrim(mmString(c, 0..<at))
            let toStart = at + op.count
            guard toStart <= c.count else { return nil }
            let to = mmTrim(mmString(c, toStart..<c.count))
            guard !from.isEmpty, !to.isEmpty else { return nil }
            var event = SeqEvent(kind: .message)
            event.from = ensure(from)
            event.to = ensure(to)
            event.text = text
            event.dashed = op.hasPrefix("--")
            event.openArrow = op.hasSuffix(")")
            event.cross = op.hasSuffix("x")
            return event
        }
        return nil
    }
}

// MARK: - State diagram

private enum StateParser {

    static func render(_ lines: [String]) -> String? {
        var graph = FlowGraph(direction: .td)
        var groupStack: [Int] = []
        var names: [String: String] = [:]

        func mapped(_ raw: String) -> String {
            let t = mmTrim(raw)
            if t == "[*]" { return "$start" }
            return t
        }

        for rawLine in lines.dropFirst() {
            let line = mmTrim(mmStripComment(rawLine))
            if line.isEmpty { continue }
            if line.hasPrefix("state ") && line.hasSuffix("{") {
                var title = mmTrim(String(line.dropFirst(6).dropLast()))
                if let open = title.firstIndex(of: "["), let close = title.lastIndex(of: "]") {
                    title = String(title[title.index(after: open)..<close])
                }
                graph.groups.append(FlowGroup(title: title))
                let index = graph.groups.count - 1
                groupStack.append(index)
                // The composite state itself is an edge endpoint: make it a
                // header node whose bbox is the cluster.
                graph.addNode(title, label: title, shape: .rounded, group: nil)
                graph.nodes[title]?.clusterHeader = true
                graph.nodes[title]?.group = index
                graph.groups[index].members.append(title)
                continue
            }
            if line == "}" {
                if !groupStack.isEmpty { groupStack.removeLast() }
                continue
            }
            if line.hasPrefix("state ") || line.hasPrefix("note ") { continue }
            if line.hasPrefix("direction ") { continue }

            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let head = mmTrim(String(parts[0]))
            let label = parts.count > 1 ? mmTrim(String(parts[1])) : nil

            guard let arrow = findTransition(head) else {
                if let label {
                    // `State : description` renames the state.
                    let id = mapped(head)
                    names[id] = label
                }
                continue
            }
            let leftRaw = mmTrim(String(head[..<arrow.index]))
            let rightRaw = mmTrim(String(head[arrow.index...].dropFirst(arrow.token.count)))
            guard !leftRaw.isEmpty, !rightRaw.isEmpty else { continue }
            // `[*]` is the start pseudo-state on the left of an arrow and the
            // end pseudo-state on the right; they are different nodes.
            let from = leftRaw == "[*]" ? "$start" : leftRaw
            let to = rightRaw == "[*]" ? "$end" : rightRaw

            let group = groupStack.last
            if from == "$start" {
                graph.addNode("$start", label: "", shape: .smallCircle, group: nil)
            } else {
                graph.addNode(from, label: names[from], shape: .rounded, group: group)
                if let group { graph.assignGroup(from, group) }
            }
            if to == "$end" {
                graph.addNode("$end", label: "", shape: .doubleCircle, group: nil)
            } else {
                graph.addNode(to, label: names[to], shape: .rounded, group: group)
                if let group { graph.assignGroup(to, group) }
            }
            var edge = FlowEdge(from: from, to: to)
            edge.label = label
            graph.edges.append(edge)
            _ = groupStack
        }

        // Apply `State : label` renames after parsing.
        for (id, label) in names {
            if var node = graph.nodes[id] {
                node.label = label
                graph.nodes[id] = node
            }
        }

        guard !graph.order.isEmpty else { return nil }
        if graph.order.count > 120 { return nil }
        FlowLayout.layout(&graph)
        var canvas = MMCanvas(width: graph.width, height: graph.height)
        FlowLayout.draw(graph, into: &canvas, family: .state)
        return canvas.render()
    }

    private struct Transition {
        var index: String.Index
        var token: String
    }

    private static func findTransition(_ line: String) -> Transition? {
        let c = mmChars(line)
        var i = 0
        while i < c.count {
            for token in ["-->", "->"] where mmMatch(c, at: i, token) {
                return Transition(index: line.index(line.startIndex, offsetBy: i), token: token)
            }
            i += 1
        }
        return nil
    }
}

// MARK: - Class diagram

private enum ClassParser {

    static func render(_ lines: [String]) -> String? {
        var graph = FlowGraph(direction: .td)
        var currentClass: String?
        var inBraces = false

        func ensureClass(_ name: String) {
            if graph.nodes[name] == nil {
                graph.addNode(name, label: name, shape: .rect, group: nil, kind: .classBox)
            }
        }

        for rawLine in lines.dropFirst() {
            let line = mmTrim(mmStripComment(rawLine))
            if line.isEmpty { continue }

            if inBraces, let name = currentClass {
                if line == "}" {
                    inBraces = false
                    currentClass = nil
                    continue
                }
                if graph.nodes[name] != nil {
                    graph.nodes[name]?.members.append(line)
                }
                continue
            }
            if line.hasPrefix("class ") {
                let rest = mmTrim(String(line.dropFirst(6)))
                if rest.hasSuffix("{") {
                    let name = mmTrim(String(rest.dropLast()))
                    currentClass = name
                    inBraces = true
                    ensureClass(name)
                } else {
                    ensureClass(rest)
                }
                continue
            }
            if line.hasPrefix("direction ") || line.hasPrefix("%%") { continue }

            if let relation = parseRelation(line) {
                ensureClass(relation.from)
                ensureClass(relation.to)
                var edge = FlowEdge(from: relation.from, to: relation.to, label: relation.label)
                edge.startMarker = relation.start
                edge.endMarker = relation.end
                edge.dashed = relation.dashed
                graph.edges.append(edge)
                continue
            }

            // `Class : +member()` adds a member to an existing/declared class.
            if let colon = mmFind(":", in: line) {
                let name = mmTrim(mmString(mmChars(line), 0..<colon))
                let member = mmTrim(mmString(mmChars(line), (colon + 1)..<mmChars(line).count))
                if !name.isEmpty, !member.isEmpty, !name.contains(" ") {
                    ensureClass(name)
                    graph.nodes[name]?.members.append(member)
                }
            }
        }

        guard !graph.order.isEmpty else { return nil }
        if graph.order.count > 100 { return nil }
        FlowLayout.layout(&graph)
        var canvas = MMCanvas(width: graph.width, height: graph.height)
        FlowLayout.draw(graph, into: &canvas, family: .klass)
        return canvas.render()
    }

    private struct Relation {
        var from: String
        var to: String
        var label: String?
        var start: MMMarker = .none
        var end: MMMarker = .none
        var dashed = false
    }

    private static func parseRelation(_ line: String) -> Relation? {
        let tokens: [(String, Bool, Bool)] = [
            ("<|--", true, false),
            ("--|>", false, true),
            ("<|..", true, true),
            ("..|>", false, true),
            ("*--", true, false),
            ("--*", false, true),
            ("o--", true, false),
            ("--o", false, true),
            ("<..", true, true),
            ("..>", false, true),
            ("<--", true, false),
            ("-->", false, true),
            ("--", false, false),
            ("..", false, false),
        ]
        for (token, atStart, _) in tokens {
            guard let at = mmFind(token, in: line), at > 0 else { continue }
            let c = mmChars(line)
            let from = mmTrim(mmString(c, 0..<at))
            var rest = mmTrim(mmString(c, (at + token.count)..<c.count))
            guard !from.isEmpty, !from.contains(" ") else { continue }
            var label: String?
            if let colon = mmFind(":", in: rest) {
                label = mmTrim(mmString(mmChars(rest), (colon + 1)..<mmChars(rest).count))
                rest = mmTrim(mmString(mmChars(rest), 0..<colon))
            }
            guard !rest.isEmpty, !rest.contains(" ") else { continue }
            var relation = Relation(from: from, to: rest, label: label)
            if token.contains("|") {
                let marker: MMMarker = .triangle
                if atStart { relation.start = marker } else { relation.end = marker }
            } else if token.contains("*") {
                let marker: MMMarker = .diamond
                if atStart { relation.start = marker } else { relation.end = marker }
            } else if token.contains("o") {
                let marker: MMMarker = .diamondOpen
                if atStart { relation.start = marker } else { relation.end = marker }
            } else if token.contains(">") || token.contains("<") {
                let marker: MMMarker = token.contains("..") ? .arrowOpen : .arrow
                if atStart { relation.start = marker } else { relation.end = marker }
            }
            relation.dashed = token.contains("..")
            return relation
        }
        return nil
    }
}

// MARK: - ER diagram

private enum ERParser {

    static func render(_ lines: [String]) -> String? {
        var graph = FlowGraph(direction: .td)
        var currentEntity: String?
        var inBraces = false

        func ensureEntity(_ name: String) {
            if graph.nodes[name] == nil {
                graph.addNode(name, label: name, shape: .rect, group: nil, kind: .entityBox)
            }
        }

        for rawLine in lines.dropFirst() {
            let line = mmTrim(mmStripComment(rawLine))
            if line.isEmpty { continue }
            if inBraces, let name = currentEntity {
                if line == "}" {
                    inBraces = false
                    currentEntity = nil
                    continue
                }
                graph.nodes[name]?.members.append(line)
                continue
            }
            if line.hasSuffix("{") {
                let name = mmTrim(String(line.dropLast())).split(separator: " ").map(String.init).first ?? ""
                if !name.isEmpty {
                    ensureEntity(name)
                    currentEntity = name
                    inBraces = true
                }
                continue
            }
            if line == "}" { inBraces = false; continue }
            if let relation = parseRelation(line) {
                ensureEntity(relation.leftName)
                ensureEntity(relation.rightName)
                var edge = FlowEdge(from: relation.leftName, to: relation.rightName,
                                    label: relation.label)
                edge.startMarker = .none
                edge.endMarker = .none
                edge.erStart = relation.leftCard
                edge.erEnd = relation.rightCard
                graph.edges.append(edge)
            }
        }

        guard !graph.order.isEmpty else { return nil }
        if graph.order.count > 80 { return nil }
        FlowLayout.layout(&graph)
        var canvas = MMCanvas(width: graph.width, height: graph.height)
        FlowLayout.draw(graph, into: &canvas, family: .er)
        return canvas.render()
    }

    private struct Relation {
        var leftName: String
        var leftCard: String
        var rightCard: String
        var rightName: String
        var label: String?
    }

    private static func parseRelation(_ line: String) -> Relation? {
        var body = line
        var label: String?
        if let colon = mmFind(":", in: body) {
            label = mmTrim(mmString(mmChars(body), (colon + 1)..<mmChars(body).count))
            body = mmTrim(mmString(mmChars(body), 0..<colon))
        }
        // A cardinality token contains either `--` or `..`; the entity name is
        // the first token, the symbols sit between name and connector.
        let c = mmChars(body)
        var split = -1
        var i = 0
        while i + 1 < c.count {
            if (c[i] == "-" && c[i + 1] == "-") || (c[i] == "." && c[i + 1] == ".") {
                split = i
                break
            }
            i += 1
        }
        guard split >= 0 else { return nil }
        let left = mmTrim(mmString(c, 0..<split))
        var rightStart = split + 2
        while rightStart < c.count, c[rightStart] == "-" || c[rightStart] == "." { rightStart += 1 }
        let right = mmTrim(mmString(c, rightStart..<c.count))

        func splitName(_ s: String, leading: Bool) -> (String, String)? {
            let tokens = s.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard !tokens.isEmpty else { return nil }
            if leading {
                // symbols come first, then the name
                var symbol = ""
                var name = ""
                for token in tokens {
                    if name.isEmpty, token.allSatisfy({ "|o{}".contains($0) }) {
                        symbol += token
                    } else {
                        name += (name.isEmpty ? "" : " ") + token
                    }
                }
                guard !name.isEmpty else { return nil }
                return (name, symbol)
            } else {
                // name first, symbols are the trailing token
                guard tokens.count >= 2 else { return (tokens[0], "") }
                let last = tokens[tokens.count - 1]
                if last.allSatisfy({ "|o{}".contains($0) }) {
                    return (tokens.dropLast().joined(separator: " "), last)
                }
                return (s, "")
            }
        }

        guard let (leftName, leftCard) = splitName(left, leading: false),
              let (rightName, rightCard) = splitName(right, leading: true) else { return nil }
        return Relation(leftName: leftName, leftCard: leftCard,
                        rightCard: rightCard, rightName: rightName, label: label)
    }
}

// MARK: - Pie

private enum PieParser {

    private struct Slice {
        var label: String
        var value: Double
    }

    static func render(_ lines: [String]) -> String? {
        var title = ""
        var slices: [Slice] = []

        for (index, rawLine) in lines.enumerated() {
            var line = mmTrim(mmStripComment(rawLine))
            if index == 0, line.lowercased().hasPrefix("pie") {
                line = mmTrim(String(line.dropFirst(3)))
            }
            if line.isEmpty { continue }
            let lower = line.lowercased()
            if lower.hasPrefix("title ") {
                title = mmTrim(String(line.dropFirst(6)))
                continue
            }
            if lower == "showdata" || lower == "pie" { continue }
            if let colon = mmFind(":", in: line) {
                var label = mmTrim(mmString(mmChars(line), 0..<colon))
                let valueText = mmTrim(mmString(mmChars(line), (colon + 1)..<mmChars(line).count))
                if label.hasPrefix("\""), label.hasSuffix("\""), label.count >= 2 {
                    label = String(label.dropFirst().dropLast())
                }
                guard !label.isEmpty, let value = Double(valueText), value >= 0 else { return nil }
                slices.append(Slice(label: label, value: value))
            }
        }
        guard !slices.isEmpty else { return nil }
        let total = slices.reduce(0.0) { $0 + $1.value }
        guard total > 0 else { return nil }
        if slices.count > 20 { return nil }

        let radius = 82.0
        let titleHeight = title.isEmpty ? 0.0 : 34.0
        let cx = 40.0 + radius
        let cy = 24.0 + titleHeight + radius
        var legendWidth = 0.0
        for slice in slices {
            legendWidth = max(legendWidth, mmTextWidth(slice.label, size: 12.5) + 74)
        }
        let width = cx + radius + 40 + legendWidth + 24
        let height = max(cy + radius + 28, 24 + titleHeight + Double(slices.count) * 24 + 24)
        var canvas = MMCanvas(width: width, height: height)

        if !title.isEmpty {
            canvas.text(title, x: width / 2, y: 22,
                        fill: MMPalette.text, className: "mm-title", weight: 600)
        }

        canvas.circle(cx, cy, radius + 2,
                      fill: MMPalette.surface, stroke: MMPalette.border, strokeWidth: 1.2)

        let opacities = [1.0, 0.78, 0.58, 0.42, 0.28, 0.18]
        var angle = -90.0
        for (index, slice) in slices.enumerated() {
            let sweep = slice.value / total * 360
            let end = angle + sweep
            let a0 = angle * MMTrig.pi / 180
            let a1 = end * MMTrig.pi / 180
            let x0 = cx + radius * MMTrig.cos(a0)
            let y0 = cy + radius * MMTrig.sin(a0)
            let x1 = cx + radius * MMTrig.cos(a1)
            let y1 = cy + radius * MMTrig.sin(a1)
            let large = sweep > 180 ? 1 : 0
            let d = "M \(mmNum(cx)) \(mmNum(cy)) L \(mmNum(x0)) \(mmNum(y0))"
                + " A \(mmNum(radius)) \(mmNum(radius)) 0 \(large) 1 \(mmNum(x1)) \(mmNum(y1)) Z"
            let opacity = opacities[index % opacities.count]
            var style = "fill:\(MMPalette.accent);stroke:\(MMPalette.bg);stroke-width:2"
            if opacity < 1 { style += ";fill-opacity:\(mmNum(opacity))" }
            canvas.add("<path d=\"\(d)\" style=\"\(style)\"/>")

            // Percentage inside the slice, when it is wide enough to read.
            if sweep >= 24 {
                let mid = (angle + end) / 2 * MMTrig.pi / 180
                let tx = cx + radius * 0.62 * MMTrig.cos(mid)
                let ty = cy + radius * 0.62 * MMTrig.sin(mid)
                canvas.text("\(mmNum((slice.value / total * 100).rounded()))%",
                            x: tx, y: ty, fill: MMPalette.bg, className: "mm-slice-label", weight: 600)
            }
            angle = end
        }

        // Legend.
        let legendX = cx + radius + 34
        var legendY = 24.0 + (title.isEmpty ? 0 : titleHeight) + 10
        for (index, slice) in slices.enumerated() {
            let opacity = opacities[index % opacities.count]
            var style = "fill:\(MMPalette.accent);stroke:\(MMPalette.border);stroke-width:1"
            if opacity < 1 { style += ";fill-opacity:\(mmNum(opacity))" }
            canvas.add("<rect x=\"\(mmNum(legendX))\" y=\"\(mmNum(legendY - 6))\""
                + " width=\"12\" height=\"12\" rx=\"2\" style=\"\(style)\"/>")
            canvas.text(slice.label, x: legendX + 20, y: legendY,
                        anchor: "start", fill: MMPalette.text, className: "mm-legend")
            let percent = mmNum((slice.value / total * 100).rounded())
            canvas.text("\(percent)%", x: width - 18, y: legendY,
                        anchor: "end", fill: MMPalette.muted, className: "mm-legend-value")
            legendY += 24
        }

        return canvas.render()
    }
}
