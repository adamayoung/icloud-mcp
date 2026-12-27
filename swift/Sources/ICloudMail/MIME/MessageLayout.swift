/// One text part to download for the body.
struct TextPart: Sendable, Equatable {
    enum Kind: String, Sendable {
        case plain = "text/plain"
        case html = "text/html"
    }

    var part: String
    var kind: Kind
    /// Declared charset, lower case.
    var charset: String?
    /// The transfer encoding, lower case.
    var encoding: String?
    /// Whether the text is `format=flowed`, and whether its soft breaks drop a space (`delsp=yes`).
    var flowed = false
    var delSp = false
    /// Encoded size on the server in bytes.
    var size: Int?
}

/// A stretch of the body, in up to two renderings of the same text: `plain` holds only text/plain
/// parts, `html` has at least one text/html part. Either can be empty, never both. A rendering has
/// several parts when attachments split it (Apple Mail does this around inline files).
struct BodySection: Sendable, Equatable {
    var plain: [TextPart] = []
    var html: [TextPart] = []
}

/// An attachment, with what is needed to download and decode it.
struct AttachmentPart: Sendable, Equatable {
    var info: MailAttachmentInfo
    var charset: String?
    var encoding: String?
}

struct MessageLayout: Sendable, Equatable {
    /// The readable body, in reading order. Each section follows the one before it.
    var body: [BodySection] = []
    var attachments: [AttachmentPart] = []

    /// Works out which parts of a BODYSTRUCTURE tree are the readable body and which are
    /// attachments. Every unnamed `text/plain` or `text/html` leaf without an `attachment`
    /// disposition is body text, including text that follows an attachment. In a
    /// multipart/alternative those leaves are renderings of the same text, so they make one
    /// section; anywhere else each is a section of its own. All other leaves are attachments.
    /// Embedded messages (`message/rfc822`) are reported as one attachment and not descended into.
    init(_ root: IMAPBodyNode?) {
        guard let root else { return }
        body = visit(root)
    }

    private mutating func visit(_ node: IMAPBodyNode) -> [BodySection] {
        let type = node.type.lowercased()
        if type.hasPrefix("multipart/") {
            var children: [[BodySection]] = []
            for child in node.children { children.append(visit(child)) }
            return type == "multipart/alternative"
                ? Self.mergeAlternatives(children) : children.flatMap { $0 }
        }

        // A single-part message's root has no number; it is fetched as part 1.
        let part = node.part ?? "1"
        let disposition = node.disposition.flatMap {
            MailAttachmentInfo.Disposition(rawValue: $0.lowercased())
        }
        let filename = node.dispositionParameters["filename"] ?? node.parameters["name"]
        let charset = node.parameters["charset"]?.lowercased()
        let encoding = node.encoding?.lowercased()

        if let kind = TextPart.Kind(rawValue: type), disposition != .attachment, filename == nil {
            let text = TextPart(
                part: part, kind: kind, charset: charset, encoding: encoding,
                flowed: node.parameters["format"]?.lowercased() == "flowed",
                delSp: node.parameters["delsp"]?.lowercased() == "yes",
                size: node.size)
            return [kind == .plain ? BodySection(plain: [text]) : BodySection(html: [text])]
        }

        attachments.append(
            AttachmentPart(
                info: MailAttachmentInfo(
                    part: part, filename: filename, mimeType: type, size: node.size,
                    disposition: disposition, contentID: node.contentID),
                charset: charset, encoding: encoding))
        return []
    }

    /// The children of a multipart/alternative as one section: the first plain and first HTML one.
    private static func mergeAlternatives(_ children: [[BodySection]]) -> [BodySection] {
        let withText = children.filter { !$0.isEmpty }
        let plain = withText.first { $0.allSatisfy { !$0.plain.isEmpty } }
        let html = withText.first { $0.contains { !$0.html.isEmpty } }
        if plain == nil, html == nil { return [] }
        return [
            BodySection(
                plain: (plain ?? []).flatMap(\.plain),
                html: (html ?? []).flatMap { $0.html.isEmpty ? $0.plain : $0.html })
        ]
    }
}
