/// A parsed document. Nodes live in one array and point at each other by index, so freeing a very
/// deep document can't exhaust the stack.
struct HTMLDocument {
    typealias NodeID = Int

    enum Content {
        case root
        case text(Units)
        case element(name: String, attributes: Attributes)
        /// Comments, declarations and processing instructions. Never shown, but a list counts them.
        case markup
    }

    /// The few attributes that change the text.
    struct Attributes {
        var href: Units?
        var start: Units?
        var type: Units?
        var colspan: Units?
        var rowspan: Units?
    }

    struct Node {
        var content: Content
        var parent: NodeID?
        var firstChild: NodeID?
        var lastChild: NodeID?
        var next: NodeID?
    }

    static let root: NodeID = 0

    private(set) var nodes: [Node] = [Node(content: .root)]

    mutating func append(_ content: Content, to parent: NodeID) -> NodeID {
        let id = nodes.count
        nodes.append(Node(content: content, parent: parent))
        if let last = nodes[parent].lastChild {
            nodes[last].next = id
        } else {
            nodes[parent].firstChild = id
        }
        nodes[parent].lastChild = id
        return id
    }

    mutating func appendText(_ text: some Sequence<UInt16>, to node: NodeID) {
        guard case .text(var existing) = nodes[node].content else { return }
        // Let go of the stored copy first, so appending doesn't copy the whole text each time.
        nodes[node].content = .markup
        existing.append(contentsOf: text)
        nodes[node].content = .text(existing)
    }

    func children(of node: NodeID) -> some Sequence<NodeID> {
        sequence(state: nodes[node].firstChild) { next in
            guard let current = next else { return nil }
            next = nodes[current].next
            return current
        }
    }

    /// The element's name, or nil for anything that isn't a visible element.
    func visibleElementName(_ node: NodeID) -> String? {
        guard case .element(let name, _) = nodes[node].content, name != "script", name != "style" else {
            return nil
        }
        return name
    }

    /// The first nodes that `isWanted` accepts on each path down from `start`, in document order.
    /// `descend` says which other nodes to look inside.
    func outermost(
        from start: NodeID, where isWanted: (NodeID) -> Bool, descend: (NodeID) -> Bool
    ) -> [NodeID] {
        var found: [NodeID] = []
        var pending = Array(children(of: start)).reversed() as [NodeID]
        while let node = pending.popLast() {
            if isWanted(node) {
                found.append(node)
            } else if descend(node) {
                pending.append(contentsOf: Array(children(of: node)).reversed())
            }
        }
        return found
    }
}
