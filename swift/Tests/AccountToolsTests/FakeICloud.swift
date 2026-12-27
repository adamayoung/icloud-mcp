import Foundation
import ICloudCalendar
import ICloudContacts
import ICloudCore
import ICloudMail
import Synchronization

/// Something a test never expects the account tools to call.
struct NotExpected: Error {}

/// Folders and their new messages. Only reading is possible.
final class FakeMail: MailConnecting {
    let states: [String: MailboxState]
    let page: NewMailPage
    let failure: ICloudError?
    let diagnosis: MailDiagnosis
    private let log = Mutex<[String]>([])

    init(
        states: [MailboxState] = [MailboxState(path: "INBOX", uidValidity: 77, uidNext: 3)],
        page: NewMailPage = NewMailPage(total: 0, messages: []),
        failure: ICloudError? = nil,
        diagnosis: MailDiagnosis = MailDiagnosis(
            ok: true, host: "imap.mail.me.com", port: 993, authenticated: true, steps: [])
    ) {
        self.states = Dictionary(uniqueKeysWithValues: states.map { ($0.path, $0) })
        self.page = page
        self.failure = failure
        self.diagnosis = diagnosis
    }

    var calls: [String] { log.withLock { $0 } }
    fileprivate func note(_ call: String) { log.withLock { $0.append(call) } }

    func withReadSession<Result: Sendable>(
        _ credentials: AppleCredentials, _ work: @Sendable (any MailReadSession) async throws -> Result
    ) async throws -> Result {
        note("connect")
        if let failure, failure == .authenticationRejected { throw failure }
        return try await work(Session(mail: self))
    }

    func withWriteSession<Result: Sendable>(
        _ credentials: AppleCredentials, _ work: @Sendable (any MailWriteSession) async throws -> Result
    ) async throws -> Result { throw NotExpected() }

    func searchAllFolders(
        _ search: AllFoldersSearch, credentials: AppleCredentials
    ) async throws -> AllFoldersSearchResult { throw NotExpected() }

    func verifyLogin(_ credentials: AppleCredentials) async throws { throw NotExpected() }

    func diagnose(_ credentials: AppleCredentials) async -> MailDiagnosis { diagnosis }

    struct Session: MailReadSession {
        let mail: FakeMail

        var serverInfo: MailServerInfo { get async { MailServerInfo(capabilities: []) } }

        func mailboxState(of folder: String) async throws -> MailboxState {
            mail.note("status \(folder)")
            guard let state = mail.states[folder] else {
                throw ICloudError.notFound("No folder. Use mail_list_folders to see valid paths.")
            }
            return state
        }

        func newMessages(in folder: String, uids: Range<UInt32>, limit: Int) async throws -> NewMailPage {
            mail.note("new \(folder) \(uids) \(limit)")
            if let failure = mail.failure { throw failure }
            return mail.page
        }

        func folders() async throws -> [MailFolder] { throw NotExpected() }
        func search(_ search: MailSearch) async throws -> MailSearchPage { throw NotExpected() }
        func message(in folder: String, uid: UInt32, maxBodyCharacters: Int) async throws -> MailMessage {
            throw NotExpected()
        }
        func attachments(in folder: String, uid: UInt32) async throws -> [MailAttachmentInfo] {
            throw NotExpected()
        }
        func downloadAttachment(
            in folder: String, uid: UInt32, part: String, maxBytes: Int
        ) async throws -> DownloadedMailAttachment { throw NotExpected() }
        func messageRef(in folder: String, uid: UInt32) async throws -> MessageRef { throw NotExpected() }
        func path(of folder: SpecialMailFolder) async throws -> String { throw NotExpected() }
        func replySource(in folder: String, uid: UInt32) async throws -> MailReplySource {
            throw NotExpected()
        }
    }
}

/// Calendars whose changes are given per calendar id.
final class FakeCalendar: CalendarProviding, CalendarReading {
    let collections: [CalendarCollection]
    let changes: [String: CalendarChanges]
    let owner: CalendarPrincipal
    let failure: ICloudError?
    let diagnosis: DAVDiagnosis
    private let log = Mutex<[String]>([])

    init(
        _ collections: [CalendarCollection] = [],
        changes: [String: CalendarChanges] = [:],
        owner: CalendarPrincipal = CalendarPrincipal(emails: []),
        failure: ICloudError? = nil,
        diagnosis: DAVDiagnosis = DAVDiagnosis(ok: true, host: "caldav.icloud.com", steps: [])
    ) {
        self.collections = collections
        self.changes = changes
        self.owner = owner
        self.failure = failure
        self.diagnosis = diagnosis
    }

    var calls: [String] { log.withLock { $0 } }

    func reader(for credentials: AppleCredentials) -> any CalendarReading { self }
    func writer(for credentials: AppleCredentials) -> any CalendarWriting {
        preconditionFailure("The account tools never write")
    }

    func principal() async throws -> CalendarPrincipal {
        if let failure { throw failure }
        return owner
    }

    func calendars() async throws -> [CalendarCollection] {
        log.withLock { $0.append("list") }
        if let failure { throw failure }
        return collections
    }

    func changes(
        in calendarID: String, since syncToken: String, limit: Int, displayTimeZone: String?
    ) async throws -> CalendarChanges {
        log.withLock {
            $0.append("changes \(calendarID) \(syncToken) \(limit) \(displayTimeZone ?? "-")")
        }
        guard let changes = changes[calendarID] else { throw NotExpected() }
        return changes
    }

    func diagnose() async -> DAVDiagnosis { diagnosis }

    func events(_ query: EventQuery) async throws -> EventListing { throw NotExpected() }
    func event(_ id: EventID, recurrenceID: String?, options: EventReadOptions) async throws -> EventRecord {
        throw NotExpected()
    }
    func attachment(
        _ index: Int, of id: EventID, recurrenceID: String?, options: EventReadOptions, maxBytes: Int
    ) async throws -> EventAttachmentContent { throw NotExpected() }
}

struct FakeContacts: ContactsProviding, ContactsReading {
    var diagnosis = DAVDiagnosis(ok: true, host: "contacts.icloud.com", steps: [])

    func reader(for credentials: AppleCredentials) -> any ContactsReading { self }
    func writer(for credentials: AppleCredentials) -> any ContactsWriting {
        preconditionFailure("The account tools never write")
    }
    func diagnose() async -> DAVDiagnosis { diagnosis }
    func search(_ query: String, limit: Int) async throws -> ContactSearchResult { throw NotExpected() }
    func contact(_ id: ContactID) async throws -> ContactRecord { throw NotExpected() }
}
