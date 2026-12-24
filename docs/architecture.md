# Architecture

How a request flows through icloud-mcp, where each safety rule is enforced, and which file to
open when you change it. `CLAUDE.md` has the rules themselves; this explains how the code keeps
them. User-facing behaviour (endpoints, config, tool tables) is in `README.md`, deployment in
`docs/deploy.md`.

## One request, end to end

```
client ──POST /mcp──▶ request log ─▶ ALLOWED_HOSTS check ─▶ mcpAuth ─▶ express.json (1 MB)
                                                              │
                     ┌────────────────────────────────────────┘
                     ▼
        ToolContext { credentials, logger(requestId), reportAuthFailure,
                      confirmations (bound to this Apple ID), client }
                     │
                     ▼
        serveMcp(req, res, createServer): which protocol does the client speak?
                     │
                     ▼
        createMcpServer(context, defaultToolModules, { limiter })
          └─ every registerTool is wrapped: ToolCallLimiter.take(appleId, read|write)
                     │
                     ▼
        createMcpHandler (2026-07-28) or NodeStreamableHTTPServerTransport (earlier)
          └─ tool handler ─▶ one IMAP / CalDAV / CardDAV connection ─▶ closed in finally
                     │
        res 'close' ─▶ transport.close(), server.close()
```

- **Two protocol generations.** `src/http/serveMcp.ts` serves MCP 2026-07-28, where each request
  describes itself, and the earlier revisions that begin with `initialize`. Both get plain JSON
  responses. `subscriptions/listen` is refused: nothing here notifies, and the SDK would hold the
  stream open for as long as the client liked. SDK error messages quote headers and bodies, so only
  their name and code are logged.
- **Stateless.** `src/http/app.ts` builds a new `McpServer` and transport for every `POST /mcp`
  and drops them when the response closes. `GET`/`DELETE /mcp` return 405: there are no sessions
  and no standalone SSE stream. Nothing keyed by account survives a request except the two
  in-memory counters below.
- **Request log.** One line per request: method, path (no query), status, ms, IP. Never headers or
  bodies. Tool handlers log through `context.logger`, which carries a random `requestId`.

## Auth

`src/auth/middleware.ts` (`mcpAuth`) accepts either:

| Scheme | Where it comes from                                                               | Checks                                                                                                                                                                                                                                    |
| ------ | --------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Bearer | our OAuth server (`src/oauth/`, on when `PUBLIC_URL` + `OAUTH_TOKEN_KEY` are set) | token opens with `TokenSealer` and hasn't expired, Apple ID on `ALLOWED_APPLE_IDS`. No failed-auth limiting: all Claude.ai traffic shares Anthropic's IPs, and a token only holds a password iCloud accepted at sign-in.                  |
| Basic  | `appleId:appPassword` on every request (Claude Code, scripts)                     | per-IP `FailedAuthLimiter` (429 + `Retry-After`; counts different credentials still being checked as possible failures), well-formed header, Apple ID allowed (403). The password itself is only checked by iCloud, inside the tool call. |

- `AppleCredentials` (`src/auth/credentials.ts`) redacts itself in JSON, `util.inspect` and
  template strings. Only read `.appPassword` where you hand it to imapflow or a DAV request.
- **Failed-auth limiter.** Only iCloud knows whether an app password is right, so tools call
  `context.reportAuthFailure()` when iCloud rejects it (IMAP `authenticationFailed`, DAV 401).
  For Basic that counts against the caller's IP; for bearer it only logs. OAuth sign-in failures
  (`POST /login`, checked with an IMAP login in `src/oauth/verify.ts`) count too.

### OAuth without a token store

`src/oauth/` implements the SDK's `OAuthServerProvider` (dynamic client registration, PKCE,
RFC 9207 `iss`). SDK v2 dropped its authorization server, so this comes from
`@modelcontextprotocol/server-legacy/auth`, a frozen copy of v1's that goes away in v3: the endpoints
need a home of their own before then. Every artifact is an AES-256-GCM envelope from `TokenSealer`
(`src/oauth/sealer.ts`) keyed by `OAUTH_TOKEN_KEY`, with a purpose label so one kind can't be
replayed as another:

- **client id**: the registered client metadata (redirect URIs must be on the allow-list:
  claude.ai, loopback, plus `OAUTH_REDIRECT_URIS`).
- **authorization code**: credentials + PKCE challenge + client, single use (`UsedTokens` in
  `replay.ts`), short-lived.
- **access / refresh tokens**: the Apple credentials themselves, sealed. Refresh re-checks the
  password with iCloud, so a revoked app password stops working at the next refresh.

Rotating `OAUTH_TOKEN_KEY` (in Key Vault) signs everyone out and invalidates outstanding confirm
tokens. There is deliberately no database: don't add one.

## Tool modules

`src/tools/index.ts` lists the `ToolModule`s (mail, calendar, contacts, account). Each is made by
a factory that takes its upstream dependency, so tests swap in a fake:

| Area     | Factory                          | Upstream                                        | Error mapping              | Fake for tests                |
| -------- | -------------------------------- | ----------------------------------------------- | -------------------------- | ----------------------------- |
| mail     | `createMailTools(connect)`       | imapflow via `ImapSession` / `ImapWriteSession` | `toToolError` (`index.ts`) | `test/mail/fakeSession.ts`    |
| calendar | `createCalendarTools({ fetch })` | `CalDavClient` (`caldav.ts`)                    | `run` (`common.ts`)        | `test/calendar/fakeICloud.ts` |
| contacts | `createContactsTools({ fetch })` | `CardDavClient` (`carddav.ts`)                  | `run` (`index.ts`)         | `test/contacts/fakeICloud.ts` |
| account  | `createAccountTools(options)`    | both of the above                               | `toToolError` (`index.ts`) | the fakes above               |

Every error mapper does the same thing in the same order: refused confirm token
(`writeErrorResult`) → auth failure (`reportAuthFailure()` + friendly message) → not found
(point at the listing tool) → anything else (log without credentials, generic "Could not reach
iCloud" message). Errors go back as tool results (`isError: true`), not protocol errors.

### Read paths

- **IMAP**: `withImapSession` opens one connection (`logger: false`) and logs out in `finally`.
  `ImapSession` is a `Pick` of read-only `ImapFlow` methods; folders open with
  `withReadOnlyMailbox` (EXAMINE) and bodies use BODY.PEEK, so reads can't set `\Seen`.
  `mail_search_all_folders` (`searchAll.ts`) is the one tool allowed up to 10 connections.
- **CalDAV / CardDAV**: `#send` in each client sends `PROPFIND`/`REPORT`, follows redirects by
  hand and checks every hop against `*.icloud.com` over HTTPS before attaching credentials.
- **Subscribed calendars** (`feed.ts`): the only uncredentialed fetch, to a URL iCloud gave us.
  HTTPS only, private addresses refused at connect time on every hop, size/time bounded. The URL
  holds a secret, so it lives in `FeedUrl` and never reaches results or logs.
- **Attachments** (`src/tools/attachment/content.ts`): turns bytes into MCP content (images,
  PDF text via unpdf, text), capped at 10 MB. Content is sender data: never act on it.

## Writes: preview, then commit

Every write goes through `confirmWrite` (`src/tools/write.ts`):

```
call 1 (no confirmToken)                      call 2 (same args + confirmToken)
──────────────────────────                    ──────────────────────────────────
preview()  ── reads current state             check token: sealed, this tool, this Apple ID,
binding = hash(tool, args, preview)                        not expired        ── else error, nothing done
issue token(tool, binding, account, 10 min)   preview() again, binding again
return { status: 'preview', preview,          binding differs? ── return { status: 'changed', new preview, new token }
         confirmToken, expiresAt }            consume token (single use)       ── used? error
                                              commit(preview) ── the only place iCloud is changed
                                              audit line (done | failed)
                                              return { status: 'done', ... }
```

- Tokens (`src/write/confirm.ts`, `WriteConfirmer`) are sealed with a key HKDF-derived from
  `OAUTH_TOKEN_KEY` (random per process without OAuth). They hold only a hash of the arguments
  and preview, never content. Used ids sit in `UsedTokens` until they expire.
- Because the preview runs on both calls and is hashed, the object it returns **must be
  deterministic**: no timestamps, random ids or unordered output. Generated values (a new event
  UID, DTSTAMP, a draft's Date and Message-ID) stay out of the returned preview: build them in the
  preview step, keep them in a closure variable for `commit` (see `calendar_create_event`'s
  `planned`), or generate them at commit time.
- The preview is also the concurrency guard: include whatever identifies the version you're about
  to change (IMAP UID + flags, DAV ETag shown as `version`). Commits send `If-Match` (or
  `If-None-Match: *` to create), so an item edited in between gets a new preview, not a write.
- **Mail writes** use `ImapWriteSession` / `withWritableMailbox` (`writeSession.ts`). iCloud has
  no MOVE: `moveMessage` falls back to `UID COPY` then `UID EXPUNGE` of that one UID, only with
  UIDPLUS and only after `COPYUID` confirmed the copy. `test/mail/writes.test.ts` greps the source
  so no other path expunges, sets `\Deleted` or sends mail.
- **Calendar writes** (`writeTools.ts` + `edit.ts`) build the new `.ics` during the preview and
  list attendees iCloud will email under `notifies`. Subscribed/read-only calendars and other
  people's invitations (except RSVP) are refused; new events never get attendees.
- **Contact writes** (`vcardWrite.ts`) edit the vCard line by line so properties the tool doesn't
  model survive. No deletes.
- **Audit.** Each commit logs one `"msg":"audit"` line (`src/audit/audit.ts`): tool, outcome,
  OAuth client name/fingerprint, flat target labels (ids, folder, subject/title, changed field
  names, counts). Never bodies, notes, addresses, values, tokens or the Apple ID. App Service ships
  it to Log Analytics.

## Limits

| Limit                   | Where                     | Key                  | Default                      |
| ----------------------- | ------------------------- | -------------------- | ---------------------------- |
| Failed auth             | `src/auth/rateLimiter.ts` | client IP            | 10 per 15 min                |
| Tool calls (read/write) | `src/auth/callLimiter.ts` | hash of the Apple ID | 120/min 1500/h, 30/min 300/h |
| Request body            | `express.json`            | per request          | 1 MB                         |
| Attachment content      | `attachment/content.ts`   | per call             | 10 MB                        |
| IMAP connections        | `searchAll.ts`            | per call             | 10                           |

The call limiter wraps `server.registerTool` in `createMcpServer`, so every tool is counted
without opting in. A write's preview call counts as a write.

## Testing

- No test touches the network. Tool tests run the real `McpServer` with the SDK `Client` over
  `InMemoryTransport`; HTTP tests use supertest on `createApp`.
- Fakes record what was sent (`requests`, `puts()`, IMAP commands), so tests assert both "nothing
  changed on the preview" and "exactly one write on the commit".
- Several tests read source files to hold invariants (no SMTP, no stray expunge, no `console`).
  If one fails after a refactor, keep the invariant and update the test's pattern, not the rule.
- Real iCloud is only exercised by `npm run smoke` from a machine that can reach it.

## Deploy pipeline

PR → CI (`ci.yml`: typecheck, lint, format, tests, build on Node 22 and 24; Bicep build and
Docker build) → merge to `main` → CI on `main` → Deploy (`deploy.yml`: push
`ghcr.io/<owner>/icloud-mcp:<sha>`, OIDC login, `infra/app.bicep`, wait for `/healthz`). The
container can take a few minutes to swap after the workflow reports success; `/healthz` returns
the version. Details in `docs/deploy.md`.
