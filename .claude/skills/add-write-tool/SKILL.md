---
name: add-write-tool
description: Add or change an icloud-mcp tool that changes iCloud (mail, calendar or contacts) using the preview-then-commit confirmWrite flow, with the safety tests, audit labels and docs it needs.
---

# Add a write tool

Use this for any tool that changes iCloud state. For read-only tools use `add-mcp-tool` instead.
Read `CLAUDE.md` rule 1 and the "Writes" section of `docs/architecture.md` first.

## 0. Is it allowed?

The approved writes are listed in `CLAUDE.md` rule 1. If the new tool is not one of them, or it
would send mail, permanently delete anything (`\Deleted`, expunge outside `moveMessage`, emptying
Trash, deleting a mailbox, calendar or contact), act on many items at once, or invite people to
events: **stop and ask the project owner.** Don't build it behind a flag.

## 1. Shape the preview

Decide what the user must see to agree, and what proves the item hasn't changed since:

- **What will happen**: `action`, the item as the user knows it (subject/title/name, folder or
  calendar), and each changed field as `{ from, to }`.
- **Version**: mail uses the UID and current flags; calendar and contacts show the DAV ETag as
  `version`. If it changes, the commit returns a new preview instead of writing.
- **Side effects**: anyone iCloud will email (calendar `notifies`), what happens to the original
  (moved to Trash, not deleted), `alreadyDone: true` when it's a no-op.
- **Deterministic**: the returned preview is hashed into the token and recomputed on the commit
  call. No timestamps, random ids or unordered lists in it. Keep generated values (new UID,
  DTSTAMP, Message-ID) in a closure for `commit` or generate them at commit time.
- Throw from `preview` to refuse (not found, read-only calendar, someone else's event). Nothing is
  written and the area's error mapping turns it into a tool error.

## 2. Upstream write (plain functions)

- **Mail**: add to `src/tools/mail/writes.ts`, taking an `ImapWriteSession` and opening folders
  with `withWritableMailbox`. Add methods to `ImapWriteSession` (`writeSession.ts`), never to the
  read-only `ImapSession`. Moves go through `moveMessage`; don't call `messageDelete` anywhere else.
  Drafts are built in `compose.ts` (reject CR/LF in headers, validate addresses).
- **Calendar**: build or edit the `.ics` in `src/tools/calendar/edit.ts` during the preview, then
  `CalDavClient.putObject` / `deleteObject` with the ETag the preview read (`If-Match`, or
  `If-None-Match: *` to create). Only resources inside the caller's calendar home; ids validated
  with the helpers in `common.ts`.
- **Contacts**: line-level edits in `src/tools/contacts/vcardWrite.ts` so properties the tool
  doesn't model survive; one conditional `CardDavClient.putCard`.

- **No answer isn't a failure**: a timeout or dropped connection after the write was sent must say
  it may or may not have been saved, and where to look (see `UnconfirmedWriteError` in mail and
  calendar). A retry of a create or a draft makes a second copy.

## 3. Register it

```ts
server.registerTool(
  '<area>_<verb>_<noun>',
  {
    title: 'Short title',
    description:
      'What it changes. Two steps: without confirmToken it returns a preview and a ' +
      'confirmToken and changes nothing.',
    inputSchema: z.object({ ...ids, field: z.string().max(200).describe('…'), confirmToken }),
    annotations: WRITE, // DESTRUCTIVE_WRITE if it removes or replaces something
  },
  ({ confirmToken: token, ...args }) =>
    run(context, '<tool>', async () =>
      jsonResult(
        await confirmWrite(context, {
          tool: '<tool>',
          args, // after zod defaults, without confirmToken
          confirmToken: token,
          preview: async () => ({ action: '…', item: '…', changes: {} }),
          commit: async (preview) => ({ changed: '…' }),
          audit: (preview, result) => ({ id: '…', title: '…', fields: 'a,b' }),
        }),
      ),
    ),
);
```

- `confirmToken` and `WRITE`/`DESTRUCTIVE_WRITE` come from `src/tools/write.ts`.
- The area's error mapper must call `writeErrorResult(error)` first (mail `toToolError`,
  calendar `run` in `common.ts`, contacts `run`): it already does in all three areas.
- **Audit labels** are flat and metadata only: ids, folder, subject or title, changed field
  _names_, counts, `alreadyDone`. Never bodies, notes, addresses, field values, tokens or the
  Apple ID. Strings are cut to 120 chars for you.
- If the server's overall behaviour changes, check `SERVER_INSTRUCTIONS` in
  `src/mcp/server.ts` still reads true.

## 4. Tests (`test/<area>/`)

Copy the `connect` helper from `test/contacts/write.test.ts` (or `test/mail/writes.test.ts`),
which wires a `WriteConfirmer`, a captured logger and the fake. Cover:

- Registration: write annotations (`readOnlyHint: false`, the right `destructiveHint`) and a
  `confirmToken` input.
- **First call changes nothing**: status `preview`, and the fake recorded no PUT/DELETE/STORE/
  COPY/APPEND.
- **Token commits once**: second call with the token returns `status: 'done'` and the fake shows
  exactly one write; a third call with the same token is refused and writes nothing.
- **Token bound to the action**: with other arguments it returns `status: 'changed'` (a new
  preview) and writes nothing; with another tool or another Apple ID (share one `WriteConfirmer`
  between two `connect`s with different `appleId`s) it's refused as not valid.
- **Changed meanwhile**: mutate the fake between preview and commit; expect `status: 'changed'`
  and no write.
- Refusals: not found, read-only/subscribed calendar, invalid ids, no-op changes.
- Auth failure: `reportAuthFailure` called, and neither result text nor log lines contain the
  password.
- Audit: one `"msg":"audit"` line on commit with the expected labels and without content (look
  for the body/notes/addresses in `lines`).
- For mail, if you touched flags or moves, make sure the source-scanning tests in
  `test/mail/writes.test.ts` still pass; extend their allow-lists only for a reviewed reason.

`npx vitest run test/<area>` while iterating.

## 5. Docs and gate

- Add the tool to the area's write table in `README.md` (and the approved list in `CLAUDE.md` if
  the owner approved a new kind of write).
- `npm run format && npm run check`.
- In the PR, say what the preview shows, what is refused, that `npm run check` passed, and
  whether it was smoke-tested against real iCloud (only possible from a machine that can reach
  iCloud; see the `icloud-smoke-test` skill). Never commit without the preview step: a live test
  should show the preview, then commit once.
