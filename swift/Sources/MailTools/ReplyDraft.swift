import Foundation
import ICloudMail

/// How a reply is put together: who it goes to, its subject, its thread and the quoted original.
enum ReplyDraft {
    /// "Re: " in front, unless it is there already.
    static func subject(_ subject: String?) -> String {
        let base = (subject ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if base.lowercased().hasPrefix("re:") { return base }
        return "Re: \(base)".trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Message ids from a References header plus the parent's id, newest last, at most 20.
    static func references(_ references: String?, parent: String?) -> [String] {
        var ids = (references ?? "").matches(of: /<[^<>\s]+>/).map { String($0.output) }
        if let parent, !ids.contains(parent) { ids.append(parent) }
        return Array(ids.suffix(20))
    }

    /// The reply body: the user's text, then the original quoted with "> ".
    static func quote(_ text: String, date: Date?, from: String?, body: String) -> String {
        let when = date.map { "On \(readable($0)), " } ?? ""
        let quoted = body.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? ">" : "> \($0)" }
            .joined(separator: "\n")
        // Not a pattern: `\s+$` takes time that grows with the square of a long run of spaces.
        var text = text[...]
        while let last = text.last, last.isWhitespace { text.removeLast() }
        return "\(text)\n\n\(when)\(from ?? "someone") wrote:\n\n\(quoted)\n"
    }

    private static let months = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sept", "Oct", "Nov", "Dec",
    ]

    /// A date as a person would write it in a reply, e.g. "14 Dec 2026 at 16:30 UTC".
    static func readable(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let parts = calendar.dateComponents([.day, .month, .year, .hour, .minute], from: date)
        let month = months[((parts.month ?? 1) - 1) % 12]
        let two = { (value: Int?) in String(format: "%02d", value ?? 0) }
        return "\(parts.day ?? 1) \(month) \(parts.year ?? 0) at \(two(parts.hour)):\(two(parts.minute)) UTC"
    }

    /// The draft for a reply to `source`, written by `from` on the account `appleID`.
    static func draft(
        to source: MailReplySource, body: String, from: String, appleID: String, replyAll: Bool,
        quoteOriginal: Bool
    ) -> MailDraft {
        let me: Set<String> = [from.lowercased(), appleID.lowercased()]
        func addresses(_ list: [MailAddress]) -> [String] {
            list.compactMap(\.address).filter { !$0.isEmpty }
        }
        func isMe(_ address: String) -> Bool { me.contains(address.lowercased()) }

        var to = addresses(source.replyTo.isEmpty ? source.ref.from : source.replyTo)
        // Replying to your own sent message goes to the people you sent it to, as Mail does.
        if !to.isEmpty, to.allSatisfy(isMe) {
            var recipients: [String] = []
            for address in addresses(source.to) where !isMe(address) && !recipients.contains(address) {
                recipients.append(address)
            }
            if !recipients.isEmpty { to = recipients }
        }
        var seen = me.union(to.map { $0.lowercased() })
        var cc: [String] = []
        if replyAll {
            for address in addresses(source.to + source.cc) where seen.insert(address.lowercased()).inserted {
                cc.append(address)
            }
        }
        let sender = source.ref.from.first
        return MailDraft(
            from: from, to: to, cc: cc, bcc: [], subject: subject(source.ref.subject),
            body: quoteOriginal
                ? quote(body, date: source.ref.date, from: sender?.name ?? sender?.address, body: source.body)
                : body,
            inReplyTo: source.messageID, references: references(source.references, parent: source.messageID))
    }
}
