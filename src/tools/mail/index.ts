import type { ToolModule } from '../types.js';

/**
 * iCloud Mail tools (IMAP, imap.mail.me.com:993). Read-only.
 *
 * Planned: list folders, search/list messages, read a message, attachment metadata.
 * Keep IMAP client code in this folder; open a connection per tool call using
 * `context.credentials` and close it before returning.
 */
export const mailTools: ToolModule = {
  name: 'mail',
  register(_server, _context) {
    // Tools land here in the mail PR.
  },
};
