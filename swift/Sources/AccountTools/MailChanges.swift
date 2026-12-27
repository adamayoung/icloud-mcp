import ICloudMail
import JSONKit
import ServerSupport

/// How a folder or calendar compares with the cursor.
enum TrackState: String, JSONRepresentable {
    /// Not in the cursor. Nothing is reported, and the new cursor tracks it from now.
    case baseline
    /// iCloud can no longer compare: another UIDVALIDITY, or an expired sync token. The new cursor
    /// starts again from now, and anything in between can't be reported.
    case reset
    case ok
    /// iCloud gave the calendar no sync token, as for subscribed calendars, so it can't be tracked.
    case untracked
}

/// New mail per folder since a cursor.
struct MailChanges: Sendable {
    struct Folder: Sendable {
        var path: String
        var state: TrackState
        /// Only filled in when the state is `ok`.
        var new = NewMailPage(total: 0, messages: [])
    }

    var folders: [Folder] = []
    /// The folders' counters, for the next cursor.
    var next: [String: ChangeCursor.Folder] = [:]

    init(
        in paths: [String], since cursor: ChangeCursor?, limit: Int, _ session: any MailReadSession
    ) async throws {
        for path in paths {
            let now = try await session.mailboxState(of: path)
            let validity = String(now.uidValidity)
            next[path] = ChangeCursor.Folder(v: validity, n: Int(now.uidNext))

            guard let before = cursor?.mail?[path] else {
                folders.append(Folder(path: path, state: .baseline))
                continue
            }
            guard before.v == validity else {
                folders.append(Folder(path: path, state: .reset))
                continue
            }
            var folder = Folder(path: path, state: .ok)
            // With nothing new, the folder isn't even opened.
            if let first = UInt32(exactly: before.n), first < now.uidNext {
                folder.new = try await session.newMessages(
                    in: path, uids: first..<now.uidNext, limit: limit)
            }
            folders.append(folder)
        }
    }

    var json: JSON {
        [
            "newCount": JSON(folders.reduce(0) { $0 + $1.new.total }),
            "folders": .array(folders.map(\.json)),
        ]
    }
}

extension MailChanges.Folder {
    fileprivate var json: JSON {
        [
            "folder": JSON(path),
            "state": JSON(state),
            "newCount": JSON(new.total),
            "messages": .array(new.messages.map(\.json)),
            "truncated": JSON(new.total > new.messages.count),
        ]
    }
}

extension NewMailMessage {
    fileprivate var json: JSON {
        [
            "uid": JSON(uid),
            "subject": JSON(subject),
            "from": .array(from.map { ["name": JSON($0.name), "address": JSON($0.address)] }),
            "date": JSON(date?.iso8601Milliseconds),
            "seen": JSON(seen),
            "hasAttachments": JSON(hasAttachments),
            "mailingList": JSON(mailingList),
        ]
    }
}
