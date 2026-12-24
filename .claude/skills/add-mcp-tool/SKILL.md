---
name: add-mcp-tool
description: Add a new read-only MCP tool (or a new tool area) to icloud-mcp end to end, from upstream IMAP/CalDAV logic through registration, tests, README and npm run check.
---

# Add an MCP tool

Use this when adding a read tool to `src/tools/mail`, `calendar`, `contacts` or `account`, or a new
tool area. Read `CLAUDE.md` first: the read-only and credential rules there are not optional.
`docs/architecture.md` explains the request flow and where each rule is enforced.

## 0. Check it fits

A read tool must only read. If the tool changes anything in iCloud, use the `add-write-tool`
skill instead: writes must be on the approved list in `CLAUDE.md` rule 1 and go through
`confirmWrite`. Never send mail or permanently delete mail. Anything not on the list: stop and ask.

## 1. Upstream logic (plain functions, no MCP)

- **Mail:** add a function to `src/tools/mail/operations.ts` that takes an `ImapSession`. Open
  folders only with `withReadOnlyMailbox(session, path, work)`. If you need an `ImapFlow` method
  that isn't in the `ImapSession` `Pick` in `session.ts`, add it only if it's a read; never add
  `messageFlagsAdd/Set/Remove`, `append`, `messageCopy/Move/Delete`, `mailboxCreate/Delete/Rename`.
  Throw `NotFoundError` for missing messages. Map raw imapflow objects to small plain JSON types.
- **Calendar:** add a method to `CalDavClient` in `src/tools/calendar/caldav.ts` that goes through
  the existing private `#send` (PROPFIND or REPORT only, manual redirects, host check, 401 ->
  `CalDavError` with `isAuthFailure`). Parse iCalendar in `events.ts` with ical.js and handle
  times with the helpers in `time.ts`. Subscribed calendars read their feed through `feed.ts`
  (uncredentialed, URL from iCloud only); never fetch a URL the caller supplied.
- **Contacts:** add a method to `CardDavClient` in `src/tools/contacts/carddav.ts` (same `#send`
  rules) and parse/match vCards in `vcard.ts`.
- **Attachments / binary content:** turn bytes into MCP content with
  `src/tools/attachment/content.ts` (10 MB cap); treat the content as untrusted sender data.
- **New area** (e.g. contacts): create `src/tools/<area>/` with the same split: a connector or
  client that takes `AppleCredentials` and talks only to an iCloud host over TLS, operations, and
  an `index.ts` exporting `create<Area>Tools(deps)` plus a default `<area>Tools`. Add it to
  `defaultToolModules` in `src/tools/index.ts`.

## 2. Register the tool (`src/tools/<area>/index.ts`)

```ts
server.registerTool(
  'mail_<verb>_<noun>',
  {
    title: 'Short title',
    description: 'What it returns, how ids/dates work, and that it changes nothing.',
    inputSchema: z.object({
      folder, // reuse shared zod fields where they exist
      limit: z.number().int().min(1).max(100).default(25),
    }),
    annotations: READ_ONLY, // readOnlyHint: true, destructiveHint: false, openWorldHint: true
  },
  (args) => run('mail_<verb>_<noun>', async (s) => ({ ...(await yourOperation(s, args)) })),
);
```

- Go through the area's existing wrapper (`run` -> `runTool`/`toToolError` in mail, `run` in
  calendar `common.ts` and contacts, `run` -> `toToolError` in account) so auth failures call `context.reportAuthFailure()` and errors become
  `errorResult(...)` without leaking credentials. Extend the error mapping there, not per tool.
- `.describe()` every input, bound every string/array/number, and return ids that the area's
  other tools accept.
- Results go out as `jsonResult({...})`: an object, not an array at the top level.
- If the tool changes what the server can do overall, check `SERVER_INSTRUCTIONS` in
  `src/mcp/server.ts` still reads true.

## 3. Tests

Add to `test/<area>/`:

- Operation tests against the fake (`test/mail/fakeSession.ts`, `test/calendar/fakeICloud.ts` or
  `test/contacts/fakeICloud.ts`; extend the fake rather than mocking ad hoc). For mail, assert the mailbox was opened read-only.
- Tool tests through the MCP `Client` + `InMemoryTransport` (copy `connectClient` from
  `test/<area>/tools.test.ts`): update the tool registration/annotation test, add a happy path,
  the auth-failure path (`reportAuthFailure` called, `PASSWORD` absent from result text and
  logs), not-found, and input validation edges.

Run just your area while iterating: `npx vitest run test/<area>`.

## 4. Docs

Add a row to the tool table for the area in `README.md`, and any new behaviour notes below it. If
it's a new area or changes the request flow, update `CLAUDE.md`'s layout and
`docs/architecture.md`. If you want it in the real-iCloud smoke run, add a call to the default
suite in `scripts/smoke.ts`.

## 5. Gate

```sh
npm run format && npm run check
```

All of it must pass before you push (CI runs the same checks on Node 22 and 24). If you can reach iCloud (usually
only on your own machine, not a cloud session), also run the `icloud-smoke-test` skill with
`npm run smoke -- <tool> '<json args>'`. Then follow the `ship-pr` skill: in the PR, list the new
tool, say `npm run check` passed, and say whether it was smoke-tested against real iCloud.
