public import Foundation

#if canImport(FoundationXML)
    import FoundationXML
#endif

/// One element of a DAV answer. Names are local names: the namespace prefix a server chose is
/// dropped, and elements are found by local name alone, as iCloud's answers need.
public struct DAVXMLElement: Sendable, Equatable {
    public var name: String
    public var namespace: String
    public var attributes: [String: String]
    public var children: [DAVXMLElement]
    /// The element's own character data, with surrounding white space removed.
    public var content: String

    public init(
        name: String,
        namespace: String = "",
        attributes: [String: String] = [:],
        children: [DAVXMLElement] = [],
        content: String = ""
    ) {
        self.name = name
        self.namespace = namespace
        self.attributes = attributes
        self.children = children
        self.content = content
    }

    /// The first child with this local name.
    public func first(_ name: String) -> DAVXMLElement? {
        children.first { $0.name == name }
    }

    /// Every child with this local name, in order.
    public func all(_ name: String) -> [DAVXMLElement] {
        children.filter { $0.name == name }
    }

    public func has(_ name: String) -> Bool {
        first(name) != nil
    }

    /// The element's text, or nil when it holds other elements or attributes and no text of its own.
    public var text: String? {
        if content.isEmpty && !(children.isEmpty && attributes.isEmpty) { return nil }
        return content
    }

    /// The text of the first `href` child.
    public var firstHref: String? {
        first("href")?.text
    }

    /// Parses a document and returns its root element, or nil when it is not well-formed XML.
    /// External entities are never resolved.
    public static func parse(_ data: Data) -> DAVXMLElement? {
        let builder = TreeBuilder()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = builder
        guard parser.parse(), !builder.failed else { return nil }
        return builder.root
    }
}

/// Builds the element tree. Depth is bounded because the answer may not be from iCloud in a test,
/// and a parser should never be the thing that falls over.
private final class TreeBuilder: NSObject, XMLParserDelegate {
    private static let maxDepth = 64
    private var stack: [DAVXMLElement] = []
    var root: DAVXMLElement?
    var failed = false

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        guard stack.count < Self.maxDepth else {
            failed = true
            parser.abortParsing()
            return
        }
        stack.append(
            DAVXMLElement(name: elementName, namespace: namespaceURI ?? "", attributes: attributeDict))
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard !stack.isEmpty else { return }
        stack[stack.count - 1].content += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard !stack.isEmpty else { return }
        stack[stack.count - 1].content += String(decoding: CDATABlock, as: UTF8.self)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard var element = stack.popLast() else { return }
        element.content = trimmed(element.content)
        if stack.isEmpty {
            root = element
        } else {
            stack[stack.count - 1].children.append(element)
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: any Error) {
        failed = true
    }

    /// Trims by scalar: a CR or LF next to a combining mark must still count as white space.
    private func trimmed(_ text: String) -> String {
        let scalars = text.unicodeScalars
        let isSpace: (Unicode.Scalar) -> Bool = { $0.properties.isWhitespace }
        guard let start = scalars.firstIndex(where: { !isSpace($0) }),
            let end = scalars.lastIndex(where: { !isSpace($0) })
        else { return "" }
        return String(scalars[start...end])
    }
}

/// Escapes text for an XML request body.
public func davEscapeXML(_ value: String) -> String {
    var out = ""
    for scalar in value.unicodeScalars {
        switch scalar {
        case "<", ">", "&", "'", "\"": out += "&#\(scalar.value);"
        default: out.unicodeScalars.append(scalar)
        }
    }
    return out
}
