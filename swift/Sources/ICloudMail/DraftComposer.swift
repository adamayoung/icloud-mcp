import Foundation
import ICloudCore

/// Builds the message a draft is saved as. It is only ever appended to Drafts: nothing in this
/// module can send it.
enum DraftComposer {
    /// An RFC 5322 message: plain text, UTF-8, base64 body.
    static func message(_ draft: MailDraft, now: Date = Date(), messageID: String? = nil) throws -> Data {
        let domain = draft.from.split(separator: "@", omittingEmptySubsequences: false).dropFirst().first.map(
            String.init)
        var headers: [(String, String)] = [
            ("From", draft.from),
            ("Date", date(now)),
            ("Message-ID", messageID ?? "<\(randomHex(12)).draft@\(domain ?? "localhost")>"),
            ("Subject", encodedWord(draft.subject)),
        ]
        if !draft.to.isEmpty { headers.append(("To", draft.to.joined(separator: ", "))) }
        if !draft.cc.isEmpty { headers.append(("Cc", draft.cc.joined(separator: ", "))) }
        if !draft.bcc.isEmpty { headers.append(("Bcc", draft.bcc.joined(separator: ", "))) }
        if let inReplyTo = draft.inReplyTo { headers.append(("In-Reply-To", inReplyTo)) }
        if !draft.references.isEmpty {
            headers.append(("References", draft.references.joined(separator: " ")))
        }
        headers += [
            ("MIME-Version", "1.0"),
            ("Content-Type", "text/plain; charset=utf-8"),
            ("Content-Transfer-Encoding", "base64"),
            // Lets Apple Mail open it as an editable draft.
            ("X-Uniform-Type-Identifier", "com.apple.mail-draft"),
        ]
        for (name, value) in headers where value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" })
        {
            throw ICloudError.refused("Header \(name) contains a line break")
        }
        let text = draft.body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(
            of: "\n", with: "\r\n")
        let body = Data(text.utf8).base64EncodedString()
        var lines: [Substring] = []
        var rest = body[...]
        while !rest.isEmpty {
            lines.append(rest.prefix(76))
            rest = rest.dropFirst(76)
        }
        let head = headers.map { "\($0.0): \($0.1)" }.joined(separator: "\r\n")
        return Data("\(head)\r\n\r\n\(lines.joined(separator: "\r\n"))\r\n".utf8)
    }

    /// `Thu, 14 Dec 2026 16:30:00 +0000`.
    private static func date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss '+0000'"
        return formatter.string(from: date)
    }

    private static func randomHex(_ bytes: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<bytes).map { _ in
            String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator))
        }.joined()
    }

    /// RFC 2047 encodes a header value if it is not plain printable ASCII.
    static func encodedWord(_ value: String) -> String {
        if value.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }) { return value }
        // Encode in chunks of whole characters so no encoded word splits a UTF-8 sequence.
        var words: [String] = []
        var chunk = ""
        for scalar in value.unicodeScalars {
            if (chunk + String(scalar)).utf8.count > 45 {
                words.append(chunk)
                chunk = ""
            }
            chunk.unicodeScalars.append(scalar)
        }
        if !chunk.isEmpty { words.append(chunk) }
        return words.map { "=?UTF-8?B?\(Data($0.utf8).base64EncodedString())?=" }.joined(separator: " ")
    }
}
