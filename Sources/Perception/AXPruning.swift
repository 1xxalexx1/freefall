import Foundation
import FreefallCore
import Safety

/// Plain-data copy of one AX element. Produced by an `AXTreeExtracting` implementation.
public struct AXNodeSnapshot: Sendable, Equatable {
    public var role: String
    public var subrole: String?
    public var title: String?
    public var label: String?
    public var value: String?
    /// Frame in CG global (top-left origin) coordinates.
    public var frame: Rect
    public var isEnabled: Bool
    public var isFocused: Bool
    public var actions: [String]
    public var children: [AXNodeSnapshot]
    /// Live reference used to resolve the current frame later. nil for synthetic nodes.
    public var handle: ElementHandle?

    public init(role: String, subrole: String? = nil, title: String? = nil, label: String? = nil,
                value: String? = nil, frame: Rect, isEnabled: Bool = true, isFocused: Bool = false,
                actions: [String] = [], children: [AXNodeSnapshot] = [], handle: ElementHandle? = nil) {
        self.role = role; self.subrole = subrole; self.title = title; self.label = label
        self.value = value; self.frame = frame; self.isEnabled = isEnabled; self.isFocused = isFocused
        self.actions = actions; self.children = children; self.handle = handle
    }
}

/// One node of the pruned tree handed to the model.
public struct AXNode: Sendable, Equatable {
    /// "e1", "e2", ... assigned depth-first.
    public let id: String
    /// Short lowercase role without the "AX" prefix, e.g. "button".
    public let role: String
    public let label: String?
    /// Value snippet, at most 80 characters. nil for secure fields.
    public let value: String?
    public let bounds: Rect
    public let isEnabled: Bool
    public let isFocused: Bool
    public let isInteractive: Bool
    /// True when the node was a secure text field (value dropped, label "secure field").
    public let isSecure: Bool

    public init(id: String, role: String, label: String?, value: String?, bounds: Rect,
                isEnabled: Bool = true, isFocused: Bool = false, isInteractive: Bool = false, isSecure: Bool = false) {
        self.id = id; self.role = role; self.label = label; self.value = value; self.bounds = bounds
        self.isEnabled = isEnabled; self.isFocused = isFocused; self.isInteractive = isInteractive; self.isSecure = isSecure
    }

    /// `e12 button "Search" (410,22,60,24)` (value and flags appended when present).
    public func renderedLine() -> String {
        var s = id + " " + role
        if let label, !label.isEmpty { s += " \"" + label.replacingOccurrences(of: "\"", with: "'") + "\"" }
        if let value, !value.isEmpty { s += " value=\"" + value.replacingOccurrences(of: "\"", with: "'") + "\"" }
        s += " (\(Int(bounds.x.rounded())),\(Int(bounds.y.rounded())),\(Int(bounds.width.rounded())),\(Int(bounds.height.rounded())))"
        if !isEnabled { s += " [disabled]" }
        if isFocused { s += " [focused]" }
        if isSecure { s += " [secure]" }
        return s
    }
}

public struct PrunedAXTree: Sendable {
    public var nodes: [AXNode]
    public var interactiveCount: Int
    /// True when maxNodes or maxDepth cut the tree short.
    public var truncated: Bool
    /// id -> live handle for nodes that had one.
    public var handles: [String: ElementHandle]

    public static let empty = PrunedAXTree(nodes: [], interactiveCount: 0, truncated: false, handles: [:])

    public init(nodes: [AXNode], interactiveCount: Int, truncated: Bool, handles: [String: ElementHandle]) {
        self.nodes = nodes; self.interactiveCount = interactiveCount; self.truncated = truncated; self.handles = handles
    }

    public func node(id: String) -> AXNode? { nodes.first { $0.id == id } }

    /// One line per node.
    public func render() -> String {
        var out = ""
        out.reserveCapacity(nodes.count * 48)
        for (i, n) in nodes.enumerated() {
            if i > 0 { out += "\n" }
            out += n.renderedLine()
        }
        return out
    }
}

public enum AXNodePruner {
    public static let snippetLimit = 80

    static let interactiveRoles: Set<String> = [
        "button", "link", "textfield", "textarea", "searchfield", "checkbox", "radiobutton", "menuitem",
        "menubutton", "menubaritem", "popupbutton", "slider", "combobox", "tab", "tabbutton", "switch",
        "stepper", "incrementor", "disclosuretriangle", "colorwell", "segmentedcontrol", "securetextfield",
        "datefield", "toolbarbutton", "menu"
    ]
    static let textRoles: Set<String> = ["statictext", "heading", "text"]
    static let noiseRoles: Set<String> = ["scrollbar", "valueindicator", "splitter", "growarea"]
    static let pressAction = "AXPress"

    struct State {
        var nodes: [AXNode] = []
        var handles: [String: ElementHandle] = [:]
        var interactive = 0
        var truncated = false
    }

    /// Reduces `root` to visible, interactive or text-bearing nodes with deterministic depth-first ids.
    public static func prune(root: AXNodeSnapshot, windowFrame: Rect, maxNodes: Int = 300, maxDepth: Int = 20,
                             redaction: RedactionPolicy) -> PrunedAXTree {
        var st = State()
        st.nodes.reserveCapacity(min(maxNodes, 512))
        visit(root, depth: 0, st: &st, window: windowFrame, maxNodes: maxNodes, maxDepth: maxDepth, redaction: redaction)
        return PrunedAXTree(nodes: st.nodes, interactiveCount: st.interactive, truncated: st.truncated, handles: st.handles)
    }

    static func shortRole(_ raw: String) -> String {
        let r = raw.hasPrefix("AX") ? raw.dropFirst(2) : Substring(raw)
        return r.lowercased()
    }

    static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s.allSatisfy({ $0.isWhitespace }) ? nil : s
    }

    static func snippet(_ s: String) -> String {
        var t = s
        if t.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\t" }) {
            t = String(t.map { ($0 == "\n" || $0 == "\r" || $0 == "\t") ? " " : $0 })
        }
        if t.count > snippetLimit { return String(t.prefix(snippetLimit - 1)) + "…" }
        return t
    }

    static func intersects(_ a: Rect, _ b: Rect) -> Bool {
        a.x < b.maxX && a.maxX > b.x && a.y < b.maxY && a.maxY > b.y
    }

    private static func visit(_ n: AXNodeSnapshot, depth: Int, st: inout State, window: Rect,
                              maxNodes: Int, maxDepth: Int, redaction: RedactionPolicy) {
        let sized = n.frame.width > 0 && n.frame.height > 0
        if sized && !intersects(n.frame, window) { return }   // whole subtree is outside the window

        let role = shortRole(n.role)
        let secure = redaction.shouldRedactNode(role: n.role, subrole: n.subrole)
        var keptHere = false

        if sized && !noiseRoles.contains(role) {
            let interactive = secure || interactiveRoles.contains(role) || n.actions.contains(pressAction)
            var label = nonEmpty(n.title) ?? nonEmpty(n.label)
            var value = nonEmpty(n.value)
            if secure {
                label = "secure field"; value = nil
            } else if textRoles.contains(role), label == nil {
                label = value; value = nil
            } else if let v = value, v == label {
                value = nil
            }
            if interactive || label != nil || value != nil {
                if st.nodes.count >= maxNodes { st.truncated = true; return }
                let id = "e\(st.nodes.count + 1)"
                st.nodes.append(AXNode(id: id, role: role, label: label.map(snippet), value: value.map(snippet),
                                       bounds: n.frame, isEnabled: n.isEnabled, isFocused: n.isFocused,
                                       isInteractive: interactive, isSecure: secure))
                if interactive { st.interactive += 1 }
                if let h = n.handle { st.handles[id] = h }
                keptHere = true
            }
        }
        if secure && keptHere { return }
        if n.children.isEmpty { return }
        if depth >= maxDepth { st.truncated = true; return }
        for c in n.children {
            if st.nodes.count >= maxNodes { st.truncated = true; return }
            visit(c, depth: depth + 1, st: &st, window: window, maxNodes: maxNodes, maxDepth: maxDepth, redaction: redaction)
        }
    }
}
