import DAVKit
import Foundation
import ICloudCore

/// One account's contacts over CardDAV, for one tool call.
///
/// Reads send only PROPFIND and REPORT. ``commit(_:)`` is the one write: a conditional PUT of a
/// single vCard inside the caller's own address book home.
struct CardDAVContacts: ContactsWriting {
    let dav: DAVClient
    /// Replaced in tests, so a commit writes a card they can predict.
    var now: @Sendable () -> Date = { Date() }
    var newUID: @Sendable () -> String = { UUID().uuidString }
    /// What error messages tell the caller to do next.
    var advice = ContactsAdvice.plain

    /// vCards per multiget. Kept modest because cards with photos are large.
    private static let batchSize = 100

    // MARK: Reading

    func search(_ query: String, limit: Int) async throws -> ContactSearchResult {
        let found = ContactMatching.sorted(
            try await allContacts(in: try await addressBooks())
                .filter { ContactMatching.matches($0, query: query) }
        )
        return ContactSearchResult(
            contacts: found.prefix(limit).map(\.summary),
            truncated: found.count > limit
        )
    }

    func contact(_ id: ContactID) async throws -> ContactRecord {
        let (record, _) = try await stored(id)
        return record
    }

    func diagnose() async -> DAVDiagnosis {
        var log = DiagnosisLog()
        let home = await log.step("find principal and address book home") { try await dav.home() }
        var books: [URL]?
        if home != nil {
            books = await log.step("list address books", detail: { "\($0.count) address books" }) {
                try await addressBooks()
            }
        }
        var cards: Int?
        if let books {
            cards = await log.step("count contacts", detail: { "\($0) vCards" }) {
                var total = 0
                for book in books { total += try await cardURLs(in: book).count }
                return total
            }
        }
        return DAVDiagnosis(
            ok: cards != nil,
            host: DAVURL.host(of: dav.startURL) ?? "",
            homeHost: home.flatMap(DAVURL.host(of:)),
            steps: log.steps
        )
    }

    // MARK: Writing

    func planCreate(_ fields: ContactChanges) async throws -> PlannedContactWrite {
        let card = try VCardEditor.create(fields)
        let contact = try VCardEditor.read(card)
        let books = try await addressBooks()
        guard let book = books.first else { throw ICloudError.unavailable(.init(code: "NO_ADDRESS_BOOK")) }
        let duplicates = ContactMatching.possibleDuplicates(
            of: contact, in: try await allContacts(in: books))
        return PlannedContactWrite(
            action: .create(addressBook: ResourceName.last(of: book), possibleDuplicates: duplicates),
            after: contact,
            changed: ContactField.allCases,
            vCard: card
        )
    }

    func planUpdate(_ id: ContactID, changes: ContactChanges) async throws -> PlannedContactWrite {
        let (record, data) = try await stored(id)
        guard let version = record.version else {
            throw ICloudError.refused(
                "iCloud did not say which version of the contact this is, so it was not changed")
        }
        let card = try VCardEditor.apply(changes, to: data)
        var after = try VCardEditor.read(card)
        after.summary.id = id
        let changed = VCardEditor.changedFields(from: record.contact, to: after)
        guard !changed.isEmpty else {
            throw ICloudError.refused("Nothing to change: the contact already has those values.")
        }
        return PlannedContactWrite(
            action: .update(before: record.contact, version: version),
            after: after,
            changed: changed,
            vCard: card
        )
    }

    func commit(_ plan: PlannedContactWrite) async throws -> ContactRecord {
        let id: ContactID
        let card: String
        let precondition: DAVPrecondition
        switch plan.action {
        case .create(let addressBook, _):
            let uid = newUID()
            id = ContactID(rawValue: "\(addressBook)/\(uid).vcf")
            card = try VCardEditor.stamp(plan.vCard, at: now(), uid: uid)
            precondition = .create
        case .update(let before, let version):
            id = before.summary.id
            card = try VCardEditor.stamp(plan.vCard, at: now())
            precondition = .etag(version)
        }
        let etag = try await dav.put(
            try await url(of: id),
            body: card,
            precondition: precondition,
            depth: 2,
            messages: writeMessages
        )
        guard let saved = VCardReader.parse(card, id: id) else { throw VCardEditor.unreadable }
        return ContactRecord(contact: saved.contact, version: etag)
    }

    private var writeMessages: DAVWriteMessages {
        DAVWriteMessages(
            changed: "The contact changed in iCloud after the preview, so nothing was saved. Call again "
                + "without confirmToken for a new preview.",
            exists: "A contact with that id already exists, so nothing was saved.",
            checkHint: advice.checkContact,
            outsideHome: "Refusing to write outside your own address book"
        )
    }

    // MARK: CardDAV

    /// Every address book in the home. iCloud has one, named `card`.
    private func addressBooks() async throws(ICloudError) -> [URL] {
        let home = try await dav.home()
        let answer = try await dav.propfind(
            home,
            depth: .members,
            body: "<d:propfind \(dav.service.namespaces)><d:prop><d:resourcetype/></d:prop></d:propfind>"
        )
        return answer.responses.compactMap { response in
            guard response.property("resourcetype")?.has("addressbook") == true,
                let url = answer.url(of: response).map(DAVURL.collection), url != home
            else { return nil }
            return url
        }
    }

    /// Every contact in the address books, without groups and cards that can't be read. All are read
    /// and matched here, since iCloud ignores parts of CardDAV filters.
    private func allContacts(in books: [URL]) async throws(ICloudError) -> [Contact] {
        var contacts: [Contact] = []
        for book in books {
            let name = ResourceName.last(of: book)
            for card in try await cards(in: book) {
                let id = ContactID(rawValue: "\(name)/\(ResourceName.last(of: card.url))")
                if let parsed = VCardReader.parse(card.data, id: id), !parsed.isGroup {
                    contacts.append(parsed.contact)
                }
            }
        }
        return contacts
    }

    /// Listed first and then fetched in batches (as DAVx5 does), rather than with an unfiltered
    /// addressbook-query, to which iCloud returned no contacts.
    private func cards(in book: URL) async throws(ICloudError) -> [DAVResource] {
        let urls = try await cardURLs(in: book)
        var cards: [DAVResource] = []
        for start in stride(from: 0, to: urls.count, by: Self.batchSize) {
            let batch = Array(urls[start..<min(start + Self.batchSize, urls.count)])
            cards += try await dav.multiget(in: book, urls: batch)
        }
        return cards
    }

    /// The members of an address book that aren't collections.
    private func cardURLs(in book: URL) async throws(ICloudError) -> [URL] {
        let answer = try await dav.propfind(
            book,
            depth: .members,
            body: "<d:propfind \(dav.service.namespaces)><d:prop><d:resourcetype/><d:getetag/></d:prop>"
                + "</d:propfind>"
        )
        let prefix = DAVURL.collection(DAVURL.normalise(answer.url)).absoluteString
        return answer.responses.compactMap { response in
            guard let url = answer.url(of: response) else { return nil }
            let text = url.absoluteString
            guard text.hasPrefix(prefix), !text.hasSuffix("/"),
                response.property("resourcetype")?.has("collection") != true
            else { return nil }
            return url
        }
    }

    /// One contact with the card it was read from. Groups count as missing.
    private func stored(_ id: ContactID) async throws(ICloudError) -> (ContactRecord, data: String) {
        guard let card = try await dav.resource(at: try await url(of: id)),
            let parsed = VCardReader.parse(card.data, id: id), !parsed.isGroup
        else {
            throw .notFound("No contact with id \(id.rawValue). \(advice.findContacts)")
        }
        return (ContactRecord(contact: parsed.contact, version: card.etag), card.data)
    }

    /// `addressBook/resource.vcf` as a URL inside the caller's own address book home.
    private func url(of id: ContactID) async throws(ICloudError) -> URL {
        let segments = id.rawValue.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        let names = segments.compactMap { String(Substring($0)) }
        guard names.count == 2, names.allSatisfy(ResourceName.isSafe) else {
            throw .refused("Invalid contact id: \(id.rawValue)")
        }
        let path = names.map(ResourceName.encode).joined(separator: "/")
        guard let url = URL(string: try await dav.home().absoluteString + path) else {
            throw .refused("Invalid contact id: \(id.rawValue)")
        }
        return url
    }
}

/// The name of a collection or resource: one segment of a path.
private enum ResourceName {
    /// The last segment of a URL, decoded.
    static func last(of url: URL) -> String {
        let segment = DAVURL.path(of: url).split(separator: "/").last.map(String.init) ?? ""
        return segment.removingPercentEncoding ?? segment
    }

    /// Whether a name from the caller stays one segment, so an id can't leave the home.
    static func isSafe(_ name: String) -> Bool {
        (1...255).contains(name.utf16.count) && name != "." && name != ".."
            && !name.utf8.contains(UInt8(ascii: "/")) && !name.utf8.contains(UInt8(ascii: "\\"))
    }

    static func encode(_ name: String) -> String {
        name.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
}
