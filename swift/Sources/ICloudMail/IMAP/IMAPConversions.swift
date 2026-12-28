import Foundation
import NIOCore
import NIOIMAPCore
import OrderedCollections

/// Turns what the IMAP parser hands out into the plain values the mail code works with. Pure
/// functions: no connection, no state.
enum IMAPConversions {
    // MARK: Folders

    /// A folder name as text. Names that are not valid modified UTF-7 come out as sent.
    static func path(_ name: MailboxName) -> String {
        let whole = try? MailboxPath(name: name, pathSeparator: nil)
        return whole?.displayStringComponents(omittingEmptySubsequences: false).first
            ?? String(decoding: name.bytes, as: UTF8.self)
    }

    static func folder(_ info: MailboxInfo) -> IMAPFolder {
        let attributes = info.attributes.map { String($0).lowercased() }
        let uses = ["\\all", "\\archive", "\\drafts", "\\flagged", "\\junk", "\\sent", "\\trash"]
        let marked = attributes.first { uses.contains($0) }
        return IMAPFolder(
            path: path(info.path.name),
            delimiter: info.path.pathSeparator.map { String($0) } ?? "",
            selectable: !attributes.contains("\\noselect") && !attributes.contains("\\nonexistent"),
            specialUse: marked.map { "\\" + $0.dropFirst().prefix(1).uppercased() + $0.dropFirst(2) },
            subscribed: attributes.contains("\\subscribed"))
    }

    /// What a folder is for, judged by its name. iCloud does not mark its folders, so the usual
    /// English names are the only clue; a server that does mark them is only asked about INBOX.
    static func specialUse(named path: String, marked: Bool) -> String? {
        let name = path.lowercased()
        if name == "inbox" { return "\\Inbox" }
        guard !marked else { return nil }
        switch name {
        case "sent messages", "sent", "sent items", "sent mail": return "\\Sent"
        case "deleted messages", "trash", "deleted items", "bin": return "\\Trash"
        case "drafts", "draft": return "\\Drafts"
        case "archive", "archives": return "\\Archive"
        case "junk", "spam", "junk e-mail", "junk mail", "bulk mail": return "\\Junk"
        default: return nil
        }
    }

    // MARK: Search

    /// The SEARCH key for a query, and whether it holds text that needs `CHARSET UTF-8`.
    static func searchKey(_ query: IMAPSearchQuery) -> (key: SearchKey, needsCharset: Bool) {
        var keys: [SearchKey] = []
        var needsCharset = false
        func text(_ value: String?, _ make: (ByteBuffer) -> SearchKey) {
            guard let value, !value.isEmpty else { return }
            if !value.utf8.allSatisfy({ $0 < 0x80 }) { needsCharset = true }
            keys.append(make(ByteBuffer(string: value)))
        }
        if let range = query.uids {
            let uids = MessageIdentifierRange(
                UID(rawValue: range.lowerBound)...UID(rawValue: range.upperBound))
            keys.append(.uid(.set(MessageIdentifierSetNonEmpty(range: uids))))
        }
        if query.unseen { keys.append(.unseen) }
        if query.flagged { keys.append(.flagged) }
        if let since = query.since.flatMap(day) { keys.append(.since(since)) }
        if let before = query.before.flatMap(day) { keys.append(.before(before)) }
        text(query.from) { .from($0) }
        text(query.to) { .to($0) }
        text(query.subject) { .subject($0) }
        text(query.text) { .text($0) }
        switch keys.count {
        case 0: return (.all, false)
        case 1: return (keys[0], needsCharset)
        default: return (.and(keys), needsCharset)
        }
    }

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar
    }()

    /// IMAP compares dates by day. The day is taken in UTC.
    static func day(_ date: Date) -> IMAPCalendarDay? {
        let parts = utc.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
        return IMAPCalendarDay(year: year, month: month, day: day)
    }

    // MARK: Fetch

    static func apply(_ attribute: MessageAttribute, to message: inout IMAPMessage?) {
        switch attribute {
        case .uid(let uid): message?.uid = uid.rawValue
        case .flags(let flags): message?.flags = Set(flags.map { String($0) })
        case .envelope(let envelope): message?.envelope = self.envelope(envelope)
        case .internalDate(let date): message?.internalDate = self.date(date)
        case .rfc822Size(let size): message?.size = size
        case .body(.valid(let structure), _): message?.structure = node(structure, path: [])
        default: break
        }
    }

    static func date(_ date: ServerMessageDate) -> Date? {
        let parts = date.components
        var components = DateComponents()
        (components.year, components.month, components.day) = (parts.year, parts.month, parts.day)
        (components.hour, components.minute, components.second) = (parts.hour, parts.minute, parts.second)
        return utc.date(from: components)?.addingTimeInterval(TimeInterval(-parts.zoneMinutes * 60))
    }

    static func envelope(_ envelope: Envelope) -> IMAPEnvelope {
        IMAPEnvelope(
            subject: envelope.subject.map { MIMEDecoding.decodedWords(string($0)) },
            date: envelope.date.flatMap { MessageDate.parse(String($0)) },
            from: addresses(envelope.from), to: addresses(envelope.to), cc: addresses(envelope.cc),
            bcc: addresses(envelope.bcc), replyTo: addresses(envelope.reply),
            messageID: envelope.messageID.map { String($0) }, inReplyTo: envelope.inReplyTo.map { String($0) }
        )
    }

    private static func string(_ buffer: ByteBuffer) -> String {
        String(decoding: buffer.readableBytesView, as: UTF8.self)
    }

    /// Addresses in order. A group's members are listed; the group's name is not an address.
    static func addresses(_ list: [EmailAddressListElement]) -> [MailAddress] {
        list.flatMap { element -> [MailAddress] in
            switch element {
            case .singleAddress(let address): [self.address(address)].compactMap { $0 }
            case .group(let group): group.children.compactMap(self.address)
            }
        }
    }

    private static func address(_ address: EmailAddress) -> MailAddress? {
        let name = address.personName.map { MIMEDecoding.decodedWords(string($0)) }
        let mailbox = address.mailbox.map(string)
        let host = address.host.map(string)
        let full: String? =
            switch (mailbox, host) {
            case (let mailbox?, let host?) where !host.isEmpty: "\(mailbox)@\(host)"
            case (let mailbox?, _): mailbox
            default: nil
            }
        if (name ?? "").isEmpty && (full ?? "").isEmpty { return nil }
        return MailAddress(name: (name ?? "").isEmpty ? nil : name, address: full)
    }

    /// The structure tree with the part numbers IMAP fetches by: children of the root multipart
    /// are 1, 2..., theirs 1.1, 1.2... An attached message is one part and is not opened.
    static func node(_ structure: BodyStructure, path: [Int]) -> IMAPBodyNode {
        let part = path.isEmpty ? nil : path.map(String.init).joined(separator: ".")
        switch structure {
        case .multipart(let multipart):
            var node = IMAPBodyNode(
                type: "multipart/\(String(multipart.mediaSubtype).lowercased())", part: part)
            if let more = multipart.extension {
                node.parameters = lowercasedKeys(more.parameters)
                apply(more.dispositionAndLanguage?.disposition, to: &node)
            }
            node.children = multipart.parts.enumerated().map { index, child in
                self.node(child, path: path + [index + 1])
            }
            return node
        case .singlepart(let single):
            let type: String =
                switch single.kind {
                case .basic(let media): "\(String(media.topLevel))/\(String(media.sub))"
                case .text(let text): "text/\(String(text.mediaSubtype))"
                case .message(let message): "message/\(String(message.message))"
                }
            var node = IMAPBodyNode(type: type.lowercased(), part: part)
            node.parameters = lowercasedKeys(single.fields.parameters)
            node.encoding = single.fields.encoding.map { String($0) }
            node.size = single.fields.octetCount
            node.contentID = single.fields.id
            apply(single.extension?.dispositionAndLanguage?.disposition, to: &node)
            return node
        }
    }

    private static func apply(_ disposition: BodyStructure.Disposition?, to node: inout IMAPBodyNode) {
        guard let disposition else { return }
        node.disposition = disposition.kind.rawValue
        node.dispositionParameters = lowercasedKeys(disposition.parameters)
    }

    /// Parameters by lower-case name, decoded: RFC 2231 (`filename*=utf-8''na%C3%AFve.txt`, or one
    /// value split over `filename*0`, `filename*1`...) and RFC 2047 words. Mail apps write any file
    /// name that is long or not ASCII this way, Apple Mail among them.
    private static func lowercasedKeys(_ pairs: OrderedDictionary<String, String>) -> [String: String] {
        var seen: Set<String> = []
        var raw: [(name: String, value: String)] = []
        // The first of two parameters with one name wins.
        for (key, value) in pairs where seen.insert(key.lowercased()).inserted { raw.append((key, value)) }
        return MIMEDecoding.decodedParameters(raw)
    }

    // MARK: Writes

    /// The new UID from a COPYUID code, only when it pairs exactly this one source UID with one
    /// destination UID. Anything else is not a confirmation.
    static func copiedUID(_ code: ResponseTextCode?, source: UInt32) -> UInt32? {
        guard case .uidCopy(let copy)? = code, copy.sourceUIDs.count == 1, copy.destinationUIDs.count == 1,
            let from = copy.sourceUIDs.first, let to = copy.destinationUIDs.first,
            from.range.lowerBound == from.range.upperBound, from.range.lowerBound.rawValue == source,
            to.range.lowerBound == to.range.upperBound
        else { return nil }
        return to.range.lowerBound.rawValue
    }
}

/// Parses the Date header of a message (RFC 5322, and the old forms mail still carries).
enum MessageDate {
    private static let months = [
        "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
    ]
    private static let zones = [
        "ut": 0, "utc": 0, "gmt": 0, "z": 0, "est": -300, "edt": -240, "cst": -360, "cdt": -300, "mst": -420,
        "mdt": -360, "pst": -480, "pdt": -420,
    ]

    /// The longest text read as a date. A real one is a few dozen characters; the header is the
    /// sender's, and the pattern below takes time that grows with the square of what it is given.
    static let maxLength = 256

    static func parse(_ value: String) -> Date? {
        guard value.utf8.count <= maxLength else { return nil }
        // Drop comments such as "(UTC)" and the day name before the comma.
        var text = value.replacing(/\([^)]*\)/, with: " ")
        if let comma = text.firstIndex(of: ",") { text = String(text[text.index(after: comma)...]) }
        let fields = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" })
        guard fields.count >= 4, let day = Int(fields[0]), (1...31).contains(day),
            let month = months.firstIndex(of: fields[1].prefix(3).lowercased()), var year = Int(fields[2])
        else { return nil }
        // Two-digit years, as RFC 5322 reads them.
        if fields[2].count <= 2 {
            year += year < 50 ? 2000 : 1900
        } else if fields[2].count == 3 {
            year += 1900
        }
        let clock = fields[3].split(separator: ":").map { Int($0) }
        guard clock.count == 2 || clock.count == 3, let hour = clock[0], let minute = clock[1],
            let second = clock.count == 3 ? clock[2] : 0, (0...23).contains(hour), (0...59).contains(minute),
            (0...60).contains(second)
        else { return nil }
        var offset = 0
        if fields.count > 4 {
            let zone = fields[4]
            if let sign = zone.first, sign == "+" || sign == "-", zone.count == 5,
                let digits = Int(zone.dropFirst())
            {
                offset = (digits / 100 * 60 + digits % 100) * (sign == "-" ? -1 : 1)
            } else {
                offset = zones[zone.lowercased()] ?? 0
            }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let components = DateComponents(
            year: year, month: month + 1, day: day, hour: hour, minute: minute, second: second)
        guard let date = calendar.date(from: components),
            calendar.component(.day, from: date) == day || second == 60
        else { return nil }
        return date.addingTimeInterval(TimeInterval(-offset * 60))
    }
}
