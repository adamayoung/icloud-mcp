import Foundation

/// The marker `account_list_changes` hands back.
///
/// The server keeps no state, so everything needed to answer "what changed since then" travels in the
/// cursor. It is deflated JSON in base64url (`c2.`; the older uncompressed `c1.` is still read), the
/// same as the TypeScript server's, so cursors work across both. It is not encrypted or signed: it
/// holds no credentials, and a tampered one can only make the caller's own query start from somewhere
/// else. Everything in it is still checked, and folder paths and calendar ids are only used to look up
/// folders and calendars the caller asks about now.
struct ChangeCursor: Sendable, Equatable {
    static let maxLength = 32_768
    /// A crafted cursor can't balloon in memory past this.
    private static let maxJSONLength = 256 * 1024
    private static let plainPrefix = "c1."
    private static let prefix = "c2."

    struct Folder: Sendable, Equatable, Codable {
        /// UIDVALIDITY, as decimal digits.
        var v: String
        /// UIDNEXT.
        var n: Int
    }

    /// When it was issued, in milliseconds since 1970.
    var issued: Int
    /// Per mail folder, its UID counters.
    var mail: [String: Folder]?
    /// Per calendar id, its sync token (RFC 6578).
    var calendars: [String: String]?

    var issuedAt: Date { Date(timeIntervalSince1970: Double(issued) / 1000) }

    /// Not a cursor this server issued.
    struct Invalid: Error, Equatable {
        static let message =
            "That cursor is not one this server issued (or it was cut short). Call account_list_changes "
            + "without a cursor to start again."
    }

    func encoded() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Self.prefix + Self.base64URL(try Deflate.compress(encoder.encode(self)))
    }

    init(issued: Int, mail: [String: Folder]? = nil, calendars: [String: String]? = nil) {
        self.issued = issued
        self.mail = mail
        self.calendars = calendars
    }

    init(decoding text: String) throws(Invalid) {
        guard text.utf8.count <= Self.maxLength,
            text.hasPrefix(Self.prefix) || text.hasPrefix(Self.plainPrefix),
            var json = Self.data(base64URL: text.dropFirst(Self.prefix.count))
        else { throw Invalid() }
        do {
            if text.hasPrefix(Self.prefix) {
                json = try Deflate.decompress(json, limit: Self.maxJSONLength)
            }
            self = try JSONDecoder().decode(ChangeCursor.self, from: json)
        } catch {
            throw Invalid()
        }
        guard isValid else { throw Invalid() }
    }

    private var isValid: Bool {
        func fits(_ text: String, _ limit: Int) -> Bool { (1...limit).contains(text.utf16.count) }
        let folders = (mail ?? [:]).allSatisfy { path, folder in
            fits(path, 512) && fits(folder.v, 20) && folder.n > 0
                && folder.v.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
        }
        let tokens = (calendars ?? [:]).allSatisfy { id, token in fits(id, 255) && fits(token, 2048) }
        return issued >= 0 && issued <= 9_007_199_254_740_991 && folders && tokens
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    private static func data(base64URL text: Substring) -> Data? {
        // The standard alphabet's own characters are not allowed, only the URL-safe ones.
        guard !text.utf8.contains(where: { "+/=".utf8.contains($0) }) else { return nil }
        let padding = String(repeating: "=", count: (4 - text.utf8.count % 4) % 4)
        return Data(
            base64Encoded: text.replacing("-", with: "+").replacing("_", with: "/") + padding)
    }
}

extension ChangeCursor: Codable {
    private enum CodingKeys: String, CodingKey {
        case issued = "t"
        case mail
        case calendars = "cal"
    }
}
