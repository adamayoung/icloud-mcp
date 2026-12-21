import { readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import type { ListResponse } from 'imapflow';
import { describe, expect, it, vi } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import type { ToolContext } from '../../src/mcp/context.js';
import { createMcpServer } from '../../src/mcp/server.js';
import { createMailTools } from '../../src/tools/mail/index.js';
import type { ImapWriteSession } from '../../src/tools/mail/writeSession.js';
import { createLogger } from '../../src/util/logger.js';
import { WriteConfirmer } from '../../src/write/confirm.js';
import { createFakeSession, message, type FakeMailbox } from './fakeSession.js';

const APPLE_ID = 'me@icloud.com';
const PASSWORD = 'abcd-efgh-ijkl-mnop';

const folder = (path: string, specialUse?: string): ListResponse => ({
  path,
  pathAsListed: path,
  name: path,
  delimiter: '/',
  parent: [],
  parentPath: '',
  flags: new Set(),
  specialUse,
  listed: true,
  subscribed: true,
});

const FOLDERS = [
  folder('INBOX', '\\Inbox'),
  folder('Archive', '\\Archive'),
  folder('Deleted Messages', '\\Trash'),
  folder('Drafts', '\\Drafts'),
  folder('Receipts'),
];

function mailboxes(): Record<string, FakeMailbox> {
  return {
    INBOX: {
      messages: [
        message(1, {
          envelope: {
            subject: 'Lunch?',
            from: [{ name: 'Alice', address: 'alice@example.com' }],
            to: [{ address: APPLE_ID }, { address: 'bob@example.com' }],
            cc: [{ address: 'carol@example.com' }],
            messageId: '<1@example.com>',
          },
          headers: Buffer.from('References: <0@example.com>\r\n\r\n'),
        }),
        message(2, { flags: new Set(['\\Seen', '\\Flagged']) }),
        // One the user sent themselves (Mail files a copy when you Cc yourself).
        message(5, {
          envelope: {
            subject: 'Dinner',
            from: [{ address: APPLE_ID }],
            to: [{ address: 'dave@example.com' }, { address: APPLE_ID }],
            cc: [{ address: 'erin@example.com' }],
            messageId: '<5@example.com>',
          },
        }),
      ],
      parts: { '1:1': 'Shall we get lunch?\nThursday works.' },
    },
    Archive: { messages: [] },
    'Deleted Messages': { messages: [message(7)] },
    Drafts: {
      messages: [message(3, { flags: new Set(['\\Draft', '\\Seen']) }), message(4)],
    },
    Receipts: { messages: [] },
  };
}

async function setup(
  options: { capabilities?: string[]; confirmer?: WriteConfirmer; appleId?: string } = {},
) {
  const fake = createFakeSession(mailboxes(), FOLDERS);
  if (options.capabilities !== undefined) {
    fake.capabilities.clear();
    for (const c of options.capabilities) fake.capabilities.set(c, true);
  }
  const connectForWrites = vi.fn(() => Promise.resolve(fake.session as ImapWriteSession));
  const lines: string[] = [];
  const reportAuthFailure = vi.fn();
  const appleId = options.appleId ?? APPLE_ID;
  const context: ToolContext = {
    credentials: new AppleCredentials(appleId, PASSWORD),
    logger: createLogger({ level: 'debug', sink: (line) => lines.push(line) }),
    reportAuthFailure,
    confirmations: (options.confirmer ?? new WriteConfirmer()).forAccount(appleId),
  };
  const server = createMcpServer(context, [createMailTools(vi.fn(), connectForWrites)]);
  const client = new Client({ name: 'test', version: '0.0.0' });
  const [a, b] = InMemoryTransport.createLinkedPair();
  await Promise.all([server.connect(b), client.connect(a)]);
  const call = async (name: string, args: Record<string, unknown>) => {
    const result = await client.callTool({ name, arguments: args });
    return {
      isError: result.isError === true,
      data: (result.structuredContent ?? {}) as Record<string, unknown> & {
        confirmToken?: string;
      },
      text: (result.content as { text: string }[])[0]?.text ?? '',
    };
  };
  /** Preview, then commit with the token. */
  const confirm = async (name: string, args: Record<string, unknown>) => {
    const preview = await call(name, args);
    expect(preview.isError, preview.text).toBe(false);
    expect(preview.data.status).toBe('preview');
    const writesAfterPreview = [...fake.writes];
    const done = await call(name, { ...args, confirmToken: preview.data.confirmToken });
    return { preview, done, writesAfterPreview };
  };
  return { ...fake, client, call, confirm, lines, reportAuthFailure, connectForWrites };
}

const WRITE_TOOLS = [
  'mail_archive_message',
  'mail_create_draft',
  'mail_create_reply_draft',
  'mail_delete_draft',
  'mail_flag_message',
  'mail_mark_read',
  'mail_move_message',
  'mail_trash_message',
];

describe('mail write tools', () => {
  it('registers the write tools with write annotations and a confirmToken input', async () => {
    const { client } = await setup();
    const { tools } = await client.listTools();
    const writes = tools.filter((t) => t.annotations?.readOnlyHint === false);
    expect(writes.map((t) => t.name).sort()).toEqual(WRITE_TOOLS);
    for (const tool of writes) {
      expect(tool.inputSchema.properties).toHaveProperty('confirmToken');
      const destructive = ['mail_trash_message', 'mail_delete_draft'].includes(tool.name);
      expect(tool.annotations?.destructiveHint).toBe(destructive);
    }
    // Nothing that sends.
    expect(tools.map((t) => t.name).filter((n) => /send|submit|expunge|empty/.test(n))).toEqual([]);
  });

  it('changes nothing on the first call of any write tool', async () => {
    const { call, writes, opens } = await setup();
    const args: Record<string, Record<string, unknown>> = {
      mail_archive_message: { folder: 'INBOX', uid: 1 },
      mail_create_draft: { to: ['alex@example.com'], subject: 'Hi', body: 'Hello' },
      mail_create_reply_draft: { folder: 'INBOX', uid: 1, body: 'Yes!' },
      mail_delete_draft: { uid: 3 },
      mail_flag_message: { folder: 'INBOX', uid: 1 },
      mail_mark_read: { folder: 'INBOX', uid: 1 },
      mail_move_message: { folder: 'INBOX', uid: 1, to: 'Receipts' },
      mail_trash_message: { folder: 'INBOX', uid: 1 },
    };
    for (const tool of WRITE_TOOLS) {
      const result = await call(tool, args[tool] ?? {});
      expect(result.isError, `${tool}: ${result.text}`).toBe(false);
      expect(result.data).toMatchObject({ status: 'preview', confirmToken: expect.any(String) });
    }
    expect(writes).toEqual([]);
    // Previews only ever EXAMINE.
    expect(opens.every((o) => o.readOnly === true && o.released)).toBe(true);
  });

  it('marks a message read, then unread', async () => {
    const { confirm, writes } = await setup();
    const { preview, done, writesAfterPreview } = await confirm('mail_mark_read', {
      folder: 'INBOX',
      uid: 1,
    });
    expect(writesAfterPreview).toEqual([]);
    expect(preview.data.preview).toMatchObject({
      action: 'Mark as read',
      message: { folder: 'INBOX', uid: 1, subject: 'Lunch?' },
      read: { from: false, to: true },
    });
    expect(done.data).toMatchObject({ status: 'done', read: true });
    expect(writes).toEqual(['STORE INBOX 1 +\\Seen']);

    await confirm('mail_mark_read', { folder: 'INBOX', uid: 1, read: false });
    expect(writes.at(-1)).toBe('STORE INBOX 1 -\\Seen');
  });

  it('audits a move with where the message was and went, not who sent it', async () => {
    const { confirm, lines } = await setup();
    await confirm('mail_archive_message', { folder: 'INBOX', uid: 1 });
    const audit = lines
      .map((line) => JSON.parse(line) as Record<string, unknown>)
      .find((line) => line.msg === 'audit');
    expect(audit).toMatchObject({
      tool: 'mail_archive_message',
      outcome: 'done',
      target: { folder: 'INBOX', uid: 1, to: 'Archive', movedToFolder: 'Archive' },
    });
    expect(JSON.stringify((audit as { target: unknown }).target)).not.toContain('@');
  });

  it('flags and unflags', async () => {
    const { confirm, writes } = await setup();
    await confirm('mail_flag_message', { folder: 'INBOX', uid: 1 });
    await confirm('mail_flag_message', { folder: 'INBOX', uid: 2, flagged: false });
    expect(writes).toEqual(['STORE INBOX 1 +\\Flagged', 'STORE INBOX 2 -\\Flagged']);
  });

  it('skips the write when the message is already in that state', async () => {
    const { confirm, writes } = await setup();
    const { preview, done } = await confirm('mail_flag_message', { folder: 'INBOX', uid: 2 });
    expect(preview.data.preview).toMatchObject({ alreadyDone: true });
    expect(done.data.status).toBe('done');
    expect(writes).toEqual([]);
  });

  it('moves with UID COPY then a UID EXPUNGE of that one message when iCloud lacks MOVE', async () => {
    const { confirm, writes, session } = await setup();
    const { done } = await confirm('mail_move_message', {
      folder: 'INBOX',
      uid: 1,
      to: 'Receipts',
    });
    expect(done.data).toMatchObject({
      status: 'done',
      movedTo: { folder: 'Receipts', uid: 1 },
    });
    expect(writes).toEqual(['COPY INBOX 1 Receipts', 'EXPUNGE INBOX 1 uid=true']);
    expect(session.messageDelete).toHaveBeenCalledWith('1', { uid: true });
  });

  it('uses UID MOVE when the server has it', async () => {
    const { confirm, writes, session } = await setup({ capabilities: ['IMAP4rev1', 'MOVE'] });
    await confirm('mail_archive_message', { folder: 'INBOX', uid: 1 });
    expect(writes).toEqual(['MOVE INBOX 1 Archive']);
    expect(session.messageDelete).not.toHaveBeenCalled();
  });

  it('refuses to move without MOVE or UIDPLUS rather than risk a plain EXPUNGE', async () => {
    const { confirm, writes } = await setup({ capabilities: ['IMAP4rev1'] });
    const { done } = await confirm('mail_trash_message', { folder: 'INBOX', uid: 1 });
    expect(done.isError).toBe(true);
    expect(done.text).toMatch(/cannot be moved safely/);
    expect(writes).toEqual([]);
  });

  it('leaves the original in place when iCloud does not confirm the copy', async () => {
    const { confirm, writes, session } = await setup();
    session.messageCopy.mockImplementationOnce(() =>
      Promise.resolve({
        path: 'INBOX',
        destination: 'Receipts',
        uidValidity: 1n,
        uidMap: new Map<number, number>(),
      }),
    );
    const { done } = await confirm('mail_move_message', {
      folder: 'INBOX',
      uid: 1,
      to: 'Receipts',
    });
    expect(done.isError).toBe(true);
    // The copy may have landed, so it must not read as "nothing happened, try again".
    expect(done.text).toMatch(/A copy may already be there/);
    expect(done.text).not.toMatch(/Could not reach/);
    expect(writes).toEqual([]);
    expect(session.messageDelete).not.toHaveBeenCalled();
  });

  it('moves a message to Trash, never deleting it', async () => {
    const { confirm, writes, session } = await setup();
    const { preview, done } = await confirm('mail_trash_message', { folder: 'INBOX', uid: 1 });
    expect(preview.data.preview).toMatchObject({ action: 'Move to Trash', to: 'Deleted Messages' });
    expect(done.data).toMatchObject({ movedTo: { folder: 'Deleted Messages' } });
    expect(writes).toEqual(['COPY INBOX 1 Deleted Messages', 'EXPUNGE INBOX 1 uid=true']);
    expect(session.messageFlagsAdd).not.toHaveBeenCalledWith(
      expect.anything(),
      ['\\Deleted'],
      expect.anything(),
    );
  });

  it('refuses to trash mail already in Trash, so nothing is ever removed from Trash', async () => {
    const { call, writes } = await setup();
    const result = await call('mail_trash_message', { folder: 'Deleted Messages', uid: 7 });
    expect(result.isError).toBe(true);
    expect(result.text).toMatch(/already in "Deleted Messages"/);
    expect(writes).toEqual([]);
  });

  it('refuses a move to the same folder or a folder that does not exist', async () => {
    const { call } = await setup();
    expect(
      (await call('mail_move_message', { folder: 'INBOX', uid: 1, to: 'INBOX' })).text,
    ).toMatch(/already in/);
    expect((await call('mail_move_message', { folder: 'INBOX', uid: 1, to: 'Nope' })).text).toMatch(
      /does not exist/,
    );
    expect((await call('mail_mark_read', { folder: 'INBOX', uid: 99 })).text).toMatch(
      /No message with UID 99/,
    );
  });

  it('does not move when the message was replaced after the preview', async () => {
    const { call, writes, session } = await setup();
    const preview = await call('mail_trash_message', { folder: 'INBOX', uid: 1 });
    // UIDVALIDITY changed: UID 1 may now be a different message.
    session.status.mockImplementation((path: string) =>
      Promise.resolve({ path, messages: 1, uidValidity: 99n, uidNext: 10 }),
    );
    const result = await call('mail_trash_message', {
      folder: 'INBOX',
      uid: 1,
      confirmToken: preview.data.confirmToken,
    });
    expect(result.data.status).toBe('changed');
    expect(writes).toEqual([]);
  });

  it('will not use a token for a different message or a different tool', async () => {
    const { call, writes } = await setup();
    const preview = await call('mail_flag_message', { folder: 'INBOX', uid: 1 });
    const other = await call('mail_flag_message', {
      folder: 'INBOX',
      uid: 2,
      flagged: false,
      confirmToken: preview.data.confirmToken,
    });
    expect(other.data.status).toBe('changed');
    const trash = await call('mail_trash_message', {
      folder: 'INBOX',
      uid: 1,
      confirmToken: preview.data.confirmToken,
    });
    expect(trash.isError).toBe(true);
    expect(trash.text).toMatch(/not valid/);
    expect(writes).toEqual([]);
  });

  it("will not use another Apple ID's token", async () => {
    const confirmer = new WriteConfirmer();
    const mine = await setup({ confirmer });
    const theirs = await setup({ confirmer, appleId: 'them@icloud.com' });
    const preview = await mine.call('mail_trash_message', { folder: 'INBOX', uid: 1 });
    const result = await theirs.call('mail_trash_message', {
      folder: 'INBOX',
      uid: 1,
      confirmToken: preview.data.confirmToken,
    });
    expect(result.isError).toBe(true);
    expect(theirs.writes).toEqual([]);
  });

  it('saves a new draft to Drafts, never sending it', async () => {
    const { confirm, writes, appended } = await setup();
    const { preview, done } = await confirm('mail_create_draft', {
      to: ['alex@example.com'],
      cc: ['sam@example.com'],
      subject: 'Café plans ☕',
      body: 'See you at 10.\nA',
    });
    expect(preview.data.preview).toMatchObject({
      action: 'Save draft (not sent)',
      folder: 'Drafts',
      draft: { from: APPLE_ID, to: ['alex@example.com'], subject: 'Café plans ☕' },
    });
    expect(done.data).toMatchObject({ status: 'done', savedTo: { folder: 'Drafts', uid: 5 } });
    expect(writes).toEqual(['APPEND Drafts \\Draft \\Seen']);
    const raw = appended[0] ?? '';
    expect(raw).toMatch(/^From: me@icloud.com\r\n/);
    expect(raw).toContain('To: alex@example.com\r\n');
    expect(raw).toContain('Cc: sam@example.com\r\n');
    expect(raw).toContain('Subject: =?UTF-8?B?');
    expect(raw).toContain('X-Uniform-Type-Identifier: com.apple.mail-draft');
    const body = raw.split('\r\n\r\n')[1] ?? '';
    expect(Buffer.from(body.replace(/\r\n/g, ''), 'base64').toString('utf8')).toBe(
      'See you at 10.\r\nA',
    );
  });

  it.each(['mail_create_draft', 'mail_create_reply_draft'])(
    'says a draft may have been saved when iCloud never answers %s',
    async (tool) => {
      const { confirm, session, lines } = await setup();
      session.append.mockRejectedValueOnce(
        Object.assign(new Error('Socket timeout'), { code: 'ETIMEOUT' }),
      );
      const { done } = await confirm(
        tool,
        tool === 'mail_create_draft'
          ? { to: ['alex@example.com'], subject: 'Lunch', body: 'secret body' }
          : { folder: 'INBOX', uid: 1, body: 'secret body' },
      );
      expect(done.isError).toBe(true);
      expect(done.text).toMatch(/may or may not have been saved to "Drafts"/);
      expect(done.text).toMatch(/second copy/);
      expect(done.text).not.toMatch(/Could not reach/);
      const log = lines.join('\n');
      expect(log).toContain('ETIMEOUT');
      expect(log).not.toContain(PASSWORD);
      expect(log).not.toContain('secret body');
    },
  );

  it('does not suggest a draft was saved when iCloud refused it', async () => {
    const { confirm, session } = await setup();
    session.append.mockRejectedValueOnce(
      Object.assign(new Error('Command failed'), { responseStatus: 'NO', responseText: 'Quota' }),
    );
    const { done } = await confirm('mail_create_draft', { subject: 'Lunch', body: 'Hi' });
    expect(done.isError).toBe(true);
    expect(done.text).not.toMatch(/may or may not/);
  });

  it('rejects header injection and bad addresses before touching iCloud', async () => {
    const { call, connectForWrites } = await setup();
    for (const args of [
      { to: ['alex@example.com'], subject: 'Hi\r\nBcc: evil@example.com', body: 'x' },
      { to: ['not an address'], body: 'x' },
      { to: ['a@example.com\r\nBcc: evil@example.com'], body: 'x' },
      { to: Array.from({ length: 51 }, (_, i) => `a${i}@example.com`), body: 'x' },
    ]) {
      expect((await call('mail_create_draft', args)).isError).toBe(true);
    }
    expect(connectForWrites).not.toHaveBeenCalled();
  });

  it('saves a threaded, quoted reply-all draft', async () => {
    const { confirm, appended } = await setup();
    const { preview } = await confirm('mail_create_reply_draft', {
      folder: 'INBOX',
      uid: 1,
      body: 'Thursday it is.',
      replyAll: true,
    });
    expect(preview.data.preview).toMatchObject({
      replyingTo: { folder: 'INBOX', uid: 1, subject: 'Lunch?' },
      draft: {
        to: ['alice@example.com'],
        // The original's other recipients, without me.
        cc: ['bob@example.com', 'carol@example.com'],
        subject: 'Re: Lunch?',
        inReplyTo: '<1@example.com>',
        references: ['<0@example.com>', '<1@example.com>'],
      },
    });
    const draft = (preview.data.preview as { draft: { body: string } }).draft;
    expect(draft.body).toMatch(
      /^Thursday it is\.\n\nOn .*, Alice wrote:\n\n> Shall we get lunch\?\n> Thursday works\.\n$/,
    );
    const raw = appended[0] ?? '';
    expect(raw).toContain('In-Reply-To: <1@example.com>\r\n');
    expect(raw).toContain('References: <0@example.com> <1@example.com>\r\n');
  });

  it('replies to the sender only by default', async () => {
    const { call } = await setup();
    const result = await call('mail_create_reply_draft', {
      folder: 'INBOX',
      uid: 1,
      body: 'Yes',
      quoteOriginal: false,
    });
    expect(result.data.preview).toMatchObject({
      draft: { to: ['alice@example.com'], cc: [], body: 'Yes' },
    });
  });

  it('replies to your own sent message to the people you sent it to', async () => {
    const { call } = await setup();
    const result = await call('mail_create_reply_draft', {
      folder: 'INBOX',
      uid: 5,
      body: 'Forgot to say',
      quoteOriginal: false,
      replyAll: true,
    });
    expect(result.data.preview).toMatchObject({
      draft: { to: ['dave@example.com'], cc: ['erin@example.com'] },
    });
  });

  it('deletes a draft by moving it to Trash', async () => {
    const { confirm, writes } = await setup();
    const { done } = await confirm('mail_delete_draft', { uid: 3 });
    expect(done.data).toMatchObject({ status: 'done', movedTo: { folder: 'Deleted Messages' } });
    expect(writes).toEqual(['COPY Drafts 3 Deleted Messages', 'EXPUNGE Drafts 3 uid=true']);
  });

  it('refuses to delete a message in Drafts that is not marked as a draft', async () => {
    const { call, writes } = await setup();
    const result = await call('mail_delete_draft', { uid: 4 });
    expect(result.isError).toBe(true);
    expect(result.text).toMatch(/not marked as a draft/);
    expect(writes).toEqual([]);
  });

  it('reports rejected credentials without leaking them', async () => {
    const { client } = await setup();
    void client;
    const lines: string[] = [];
    const reportAuthFailure = vi.fn();
    const context: ToolContext = {
      credentials: new AppleCredentials(APPLE_ID, PASSWORD),
      logger: createLogger({ level: 'debug', sink: (line) => lines.push(line) }),
      reportAuthFailure,
      confirmations: new WriteConfirmer().forAccount(APPLE_ID),
    };
    const rejecting = vi.fn(() =>
      Promise.reject(Object.assign(new Error('auth'), { authenticationFailed: true })),
    );
    const server = createMcpServer(context, [createMailTools(vi.fn(), rejecting)]);
    const c = new Client({ name: 'test', version: '0.0.0' });
    const [a, b] = InMemoryTransport.createLinkedPair();
    await Promise.all([server.connect(b), c.connect(a)]);
    const result = await c.callTool({
      name: 'mail_trash_message',
      arguments: { folder: 'INBOX', uid: 1 },
    });
    expect(result.isError).toBe(true);
    expect(reportAuthFailure).toHaveBeenCalledTimes(1);
    expect(JSON.stringify(result) + lines.join('\n')).not.toContain(PASSWORD);
  });

  it('never logs the password or mail content on a commit', async () => {
    const { confirm, lines } = await setup();
    await confirm('mail_create_draft', {
      to: ['alex@example.com'],
      subject: 'Lunch',
      body: 'secret body',
    });
    const log = lines.join('\n');
    const audit = lines
      .map((line) => JSON.parse(line) as Record<string, unknown>)
      .find((line) => line.msg === 'audit');
    expect(audit).toMatchObject({
      tool: 'mail_create_draft',
      outcome: 'done',
      target: { folder: 'Drafts', subject: 'Lunch', recipients: 1, reply: false, savedToUid: 5 },
    });
    expect(log).not.toContain(PASSWORD);
    expect(log).not.toContain('secret body');
    expect(log).not.toContain('alex@example.com');
  });
});

/** Source-level guards: the code that could permanently delete or send mail doesn't exist. */
describe('mail can never be sent or permanently deleted', () => {
  const files = (dir: string): string[] =>
    readdirSync(dir).flatMap((name) => {
      const path = join(dir, name);
      return statSync(path).isDirectory() ? files(path) : [path];
    });
  const sources = files('src').map((path) => ({ path, text: readFileSync(path, 'utf8') }));
  const packageJson = readFileSync('package.json', 'utf8');

  it('has no SMTP or mail-sending code or dependency', () => {
    for (const { path, text } of sources) {
      expect(text, path).not.toMatch(/smtp|nodemailer|sendMail|submission/i);
    }
    expect(packageJson).not.toMatch(/smtp|nodemailer/i);
  });

  it('only calls messageDelete in the confirmed-copy move fallback', () => {
    const callers = sources.filter(({ text }) => /\.messageDelete\(/.test(text));
    expect(callers.map((c) => c.path)).toEqual([join('src', 'tools', 'mail', 'writes.ts')]);
    const text = callers[0]?.text ?? '';
    expect(text.match(/\.messageDelete\(/g)).toHaveLength(1);
    // ...after the copy is confirmed and UIDPLUS checked, by UID.
    const at = text.indexOf('.messageDelete(');
    expect(text.lastIndexOf("caps.has('UIDPLUS')", at)).toBeGreaterThan(-1);
    expect(text.lastIndexOf('newUid === undefined', at)).toBeGreaterThan(-1);
    expect(text.slice(at, at + 60)).toContain('{ uid: true }');
  });

  it('never expunges, sets \\Deleted, replaces flags or deletes folders anywhere else', () => {
    for (const { path, text } of sources) {
      expect(text, path).not.toMatch(
        /messageFlagsSet|mailboxDelete|mailboxRename|\.expunge\(|'EXPUNGE'|"EXPUNGE"/,
      );
      expect(text, path).not.toMatch(/['"]\\\\Deleted['"]/);
    }
  });

  it('only lets write tools set \\Seen or \\Flagged', async () => {
    const { setFlag } = await import('../../src/tools/mail/writes.js');
    const { session, writes } = createFakeSession(mailboxes(), FOLDERS);
    const ref = {
      folder: 'INBOX',
      uid: 1,
      uidValidity: '1',
      subject: null,
      from: [],
      date: null,
      seen: false,
      flagged: false,
      draft: false,
    };
    await expect(setFlag(session, ref, '\\Deleted' as '\\Seen', true)).rejects.toThrow(/Refusing/);
    expect(writes).toEqual([]);
  });
});
