import Foundation
import ICloudCore

/// The approved mail changes, written against ``IMAPWriteClient``. Mail is never sent and never
/// permanently deleted: "delete" is a move to Trash, and the only expunge is the move fallback for
/// servers without MOVE (iCloud), which removes the original only once the copy is confirmed.
final class MailWriter<Client: IMAPWriteClient>: Sendable {
    let reader: MailReader<Client>
    private var client: Client { reader.client }

    init(reader: MailReader<Client>) {
        self.reader = reader
    }

    /// Opens the message's folder read-write and checks it is still the mailbox the preview saw.
    private func select(for message: MessageRef) async throws {
        reader.noteOpen(nil, writable: false)
        let uidValidity = try await client.select(message.folder)
        reader.noteOpen(message.folder, writable: true)
        if let uidValidity, uidValidity != message.uidValidity {
            throw ICloudError.changedSincePreview(
                "The folder \"\(message.folder)\" was rebuilt since the preview, so nothing was changed.")
        }
    }

    func setFlag(_ flag: SettableMailFlag, on: Bool, for message: MessageRef) async throws {
        try await select(for: message)
        do {
            try await client.store(flag, add: on, uid: message.uid)
        } catch IMAPFailure.refused {
            throw ICloudError.refused(
                "iCloud did not apply the change. Check the message with mail_read_message before trying again."
            )
        } catch IMAPFailure.noAnswer {
            throw ICloudError.unconfirmedWrite(
                "iCloud did not confirm the change; it may or may not have been applied. Check the message "
                    + "with mail_read_message before trying again.")
        }
    }

    /// Moves one message. With MOVE it is `UID MOVE`. iCloud has no MOVE, so otherwise it is
    /// `UID COPY`, and only once the server has confirmed the copy (COPYUID names the new UID) is
    /// the original removed, with `UID EXPUNGE` of that one UID, never a plain EXPUNGE that would
    /// also purge other messages. Without MOVE or UIDPLUS it refuses.
    func move(_ message: MessageRef, to destination: String) async throws -> MailMoveResult {
        if destination == message.folder {
            throw ICloudError.refused("The message is already in \"\(destination)\".")
        }
        let capabilities = await client.capabilities()
        try await select(for: message)
        let unconfirmed = ICloudError.unconfirmedWrite(
            "iCloud did not confirm the move to \"\(destination)\". The message may be in either folder, or "
                + "in both: check them before trying again.")

        if capabilities.contains("MOVE") {
            do {
                return MailMoveResult(
                    folder: destination, uid: try await client.move(uid: message.uid, to: destination))
            } catch IMAPFailure.refused {
                throw ICloudError.refused("iCloud did not move the message, so it was left in place.")
            } catch IMAPFailure.noAnswer {
                throw unconfirmed
            }
        }
        guard capabilities.contains("UIDPLUS") else {
            throw ICloudError.refused(
                "iCloud did not offer MOVE or UIDPLUS, so the message cannot be moved safely. Nothing was changed."
            )
        }

        let copied: UInt32?
        do {
            copied = try await client.copy(uid: message.uid, to: destination)
        } catch IMAPFailure.refused {
            throw ICloudError.refused(
                "iCloud did not copy the message to \"\(destination)\", so it was left in place.")
        } catch IMAPFailure.noAnswer {
            throw unconfirmed
        }
        guard let copied else {
            // The copy may still have landed: say so, so a retry does not make a second one.
            throw ICloudError.refused(
                "iCloud did not confirm the copy to \"\(destination)\", so the original was left in place. "
                    + "A copy may already be there: check that folder before trying again.")
        }
        // Copy confirmed: remove the original, and only it.
        do {
            try await client.removeCopied(uid: message.uid)
        } catch IMAPFailure.refused {
            throw ICloudError.refused(
                "The message was copied to \"\(destination)\" but the original could not be removed, so "
                    + "it is now in both folders.")
        } catch IMAPFailure.noAnswer {
            throw ICloudError.unconfirmedWrite(
                "The message was copied to \"\(destination)\" but iCloud did not confirm removing the "
                    + "original, so it may be in both folders: check \"\(message.folder)\" before trying again."
            )
        }
        return MailMoveResult(folder: destination, uid: copied)
    }

    /// Saves a draft with `\Draft` (and `\Seen`, as Mail does). Never sent.
    func saveDraft(_ draft: MailDraft, in draftsFolder: String) async throws -> MailMoveResult {
        let content = try DraftComposer.message(draft)
        do {
            return MailMoveResult(
                folder: draftsFolder, uid: try await client.appendDraft(content, to: draftsFolder))
        } catch IMAPFailure.refused {
            throw ICloudError.refused(
                "iCloud did not save the draft. Check Drafts with mail_search_messages before trying again.")
        } catch IMAPFailure.noAnswer {
            throw ICloudError.unconfirmedWrite(
                "iCloud did not confirm the draft; it may or may not have been saved to \"\(draftsFolder)\". "
                    + "Look for it there with mail_search_messages before trying again, because saving it "
                    + "again would add a second copy.")
        }
    }
}
