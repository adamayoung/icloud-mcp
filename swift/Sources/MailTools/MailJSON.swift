import Foundation
import ICloudMail
import JSONKit

// How mail values look in a tool's answer. Names and order are those of the TypeScript server.

extension Date {
    /// `2026-12-01T10:00:00.000Z`, as JavaScript writes a date.
    var mailJSON: JSON {
        .string(
            formatted(
                .iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(
                    separator: .omitted)))
    }
}

extension MailAddress {
    var json: JSON { ["name": JSON(name), "address": JSON(address)] }
}

extension MailFolder {
    var json: JSON {
        [
            "path": .string(path), "name": .string(name), "delimiter": .string(delimiter),
            "specialUse": JSON(specialUse), "subscribed": .bool(subscribed), "selectable": .bool(selectable),
            "messages": JSON(messages), "unseen": JSON(unseen),
        ]
    }
}

extension MessageSummary {
    var fields: JSONObject {
        [
            "uid": JSON(uid), "subject": JSON(subject), "from": .array(from.map(\.json)),
            "to": .array(to.map(\.json)), "date": date?.mailJSON ?? .null, "seen": .bool(seen),
            "flagged": .bool(flagged), "answered": .bool(answered), "hasAttachments": .bool(hasAttachments),
            "size": JSON(size), "messageId": JSON(messageID),
        ]
    }
}

extension MailSearchPage {
    var fields: JSONObject {
        [
            "folder": .string(folder), "total": JSON(total), "offset": JSON(offset), "limit": JSON(limit),
            "nextOffset": JSON(nextOffset), "messages": .array(messages.map { .object($0.fields) }),
        ]
    }
}

extension MailAttachmentInfo {
    var json: JSON {
        [
            "part": .string(part), "filename": JSON(filename), "mimeType": .string(mimeType),
            "size": JSON(size),
            "disposition": JSON(disposition?.rawValue), "contentId": JSON(contentID),
        ]
    }
}

extension MailMessage {
    var fields: JSONObject {
        summary.fields.merging([
            "folder": .string(folder), "cc": .array(cc.map(\.json)), "bcc": .array(bcc.map(\.json)),
            "replyTo": .array(replyTo.map(\.json)), "inReplyTo": JSON(inReplyTo),
            "bodyFormat": .string(bodyFormat.rawValue), "body": .string(body),
            "bodyTruncated": .bool(bodyTruncated),
            "attachments": .array(attachments.map(\.json)),
        ])
    }
}

extension AllFoldersSearchResult {
    var fields: JSONObject {
        [
            "total": JSON(total), "offset": JSON(offset), "limit": JSON(limit),
            "nextOffset": JSON(nextOffset),
            "messages": .array(
                messages.map { .object($0.summary.fields.merging(["folder": .string($0.folder)])) }),
            "complete": .bool(complete), "foldersSearched": JSON(foldersSearched),
            "foldersSkippedEmpty": JSON(foldersSkippedEmpty),
            "foldersNotSearched": [
                "count": JSON(foldersNotSearched.count),
                "topLevel": .array(
                    foldersNotSearched.topLevel.map {
                        ["folder": .string($0.folder), "count": JSON($0.count)]
                    }),
            ],
            "failedFolders": .array(failedFolders.map { .string($0) }),
            "unknownFolders": .array(unknownFolders.map { .string($0) }),
            "cappedFolders": .array(
                cappedFolders.map { ["folder": .string($0.folder), "matches": JSON($0.matches)] }),
            "connections": JSON(connections),
            "elapsedMs": JSON(Int((elapsed / .milliseconds(1)).rounded())),
            "note": note.map { .string($0) },
        ]
    }
}

extension MessageRef {
    /// What a preview says about the message: enough for the user to recognise it.
    var shown: JSONObject {
        [
            "folder": .string(folder), "uid": JSON(uid), "uidValidity": .string(String(uidValidity)),
            "subject": JSON(subject), "from": .array(from.map(\.json)), "date": date?.mailJSON ?? .null,
        ]
    }

    /// Audit labels: where it was and its subject, never its sender or body.
    var audited: JSONObject { ["folder": .string(folder), "uid": JSON(uid), "subject": JSON(subject)] }
}

extension MailMoveResult {
    var json: JSON { ["folder": .string(folder), "uid": JSON(uid)] }
}

extension MailDraft {
    var json: JSON {
        [
            "from": .string(from), "to": JSON(to), "cc": JSON(cc), "bcc": JSON(bcc),
            "subject": .string(subject),
            "body": .string(body), "inReplyTo": JSON(inReplyTo), "references": JSON(references),
        ]
    }
}
