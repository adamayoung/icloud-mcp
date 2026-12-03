# icloud-mcp

A read-only [Model Context Protocol](https://modelcontextprotocol.io) server for **iCloud Mail**
(IMAP), **iCloud Calendar** (CalDAV) and **iCloud Contacts** (CardDAV), served over the Streamable HTTP transport.

The server stores **no credentials**. Every request carries the caller's Apple ID and an
[app-specific password](https://support.apple.com/en-us/102654), which live only for that request.

> Status: scaffold. The HTTP transport, auth and tool plumbing are in place; mail and calendar
> tools are being added in `src/tools/mail` and `src/tools/calendar`.

## Quick start

```sh
npm ci
npm run build
node dist/index.js           # listens on 0.0.0.0:3000
curl http://localhost:3000/healthz
```

For development, `npm run dev` runs from source with reload. `npm run check` runs typecheck, lint,
format check and tests (the same as CI). `npm run smoke` exercises a running server against a real
iCloud account (see `.claude/skills/icloud-smoke-test`).

## Endpoints

| Method & path     | Auth  | Purpose                                                       |
| ----------------- | ----- | ------------------------------------------------------------- |
| `POST /mcp`       | Basic | MCP Streamable HTTP endpoint (stateless, JSON responses)      |
| `GET/DELETE /mcp` | n/a   | `405`: no standalone SSE stream or sessions in stateless mode |
| `GET /healthz`    | none  | Liveness: `{"status":"ok","version":"…"}`                     |

## Configuration

All settings are environment variables; none are secrets. See [`.env.example`](.env.example).

| Variable                      | Default    | Meaning                                                                        |
| ----------------------------- | ---------- | ------------------------------------------------------------------------------ |
| `HOST`                        | `0.0.0.0`  | Interface to listen on                                                         |
| `PORT`                        | `3000`     | Port to listen on                                                              |
| `LOG_LEVEL`                   | `info`     | `debug`, `info`, `warn`, `error` or `silent`                                   |
| `ALLOWED_HOSTS`               | (empty)    | Comma-separated `Host` values accepted on `/mcp` (DNS rebinding guard)         |
| `ALLOWED_APPLE_IDS`           | (empty)    | Comma-separated Apple IDs allowed to use the server; empty allows any          |
| `AUTH_FAILURE_LIMIT`          | `10`       | Failed auth attempts per client IP per window before `429`                     |
| `AUTH_FAILURE_WINDOW_SECONDS` | `900`      | Length of that window                                                          |
| `TRUST_PROXY`                 | `loopback` | Who may set `X-Forwarded-For`: `loopback`, or a hop count (`1` on App Service) |

## Auth design

### What the caller sends

Standard HTTP Basic auth on every `POST /mcp`:

```
Authorization: Basic base64("<apple-id>:<app-specific-password>")
```

For example, with Claude Code:

```sh
claude mcp add --transport http icloud https://<vm>.<tailnet>.ts.net/mcp \
  --header "Authorization: Basic $(printf '%s' 'you@icloud.com:abcd-efgh-ijkl-mnop' | base64)"
```

Use an **app-specific password**, never your Apple ID password. You can revoke it at any time at
[account.apple.com](https://account.apple.com) without affecting anything else.

### Why HTTP Basic

- **It is exactly what iCloud wants.** IMAP and CalDAV both take an Apple ID and an app-specific
  password. Basic carries that pair in one standard header, with no translation layer and nothing
  to issue, store or rotate on the server.
- **Every MCP client can send it.** Clients that support remote servers let you set static
  headers; a custom scheme or OAuth would need client work or a server-side token store.
- **Standard semantics.** Missing credentials get `401` with `WWW-Authenticate: Basic`, so
  generic HTTP tooling behaves correctly.

The alternatives were weighed and rejected for v1: custom `X-Apple-Id` / `X-Apple-Password`
headers (same security, less standard), and OAuth (needs a token store and an authorization
server, i.e. credentials on the server, which is the thing we are avoiding).

### Credentials never persist

- **Stateless transport.** Each `POST /mcp` builds a fresh MCP server and transport, runs the
  request, and drops both. There are no MCP sessions, so there is nowhere for credentials to linger
  between requests.
- **Request-scoped context.** The auth middleware parses the header into an `AppleCredentials`
  object on `res.locals`. Tool modules receive it through a `ToolContext` that exists only for that
  request (`src/mcp/context.ts`).
- **Redacted by construction.** `AppleCredentials` keeps the password in a private field and
  redacts itself in `JSON.stringify`, `util.inspect`/`console.log` and string interpolation, so an
  accidental log line prints `[REDACTED]`.
- **No credential logging.** The request log records method, path, status, timing and IP only,
  never headers or bodies. The Apple ID is treated as personal data and is not logged either. A
  test asserts the log contains neither the password, the header, nor the Apple ID.
- **`no-console` lint rule.** All output goes through the structured logger.

### Transport security

Basic auth is only as safe as the channel. **Always put TLS in front of the server**; never expose
plain HTTP. The production deployment is Azure App Service, which terminates HTTPS and forwards
to the container (see [docs/deploy.md](docs/deploy.md)). `TRUST_PROXY` decides who may set
`X-Forwarded-For`: by default only a proxy on the same machine (`loopback`); on App Service it's
`1`, trusting only the front end's own hop, so rate limiting sees the real client IP but can't be
spoofed by callers. Ports that App Service appends to the forwarded IP are dropped.

### Abuse protection

The server can't check an app-specific password itself; only iCloud can. So:

- **Apple ID allowlist.** Set `ALLOWED_APPLE_IDS` to your own Apple ID and every other one gets
  `403` before any iCloud connection is made. Strongly recommended if the endpoint is public.
- **Failed-auth rate limit.** Malformed credentials, allowlist rejections, and iCloud rejections
  (reported by tools via `context.reportAuthFailure()`) count against the client IP. Past
  `AUTH_FAILURE_LIMIT` in a window, the IP gets `429` with `Retry-After` until the window ends.
  This also stops the server being used to brute-force Apple IDs.
- **Host check.** Set `ALLOWED_HOSTS` to the public hostname(s) to reject requests with any other
  `Host` header on `/mcp`. The App Service deploy sets this for you.
- **Small bodies.** JSON bodies over 1 MB are refused, and only after auth succeeds.

## Calendar tools

Read-only, over CalDAV at `caldav.icloud.com`. The calendar home is discovered on each call through
the principal, so nothing about the account is cached between requests.

| Tool                      | What it returns                                                                         |
| ------------------------- | --------------------------------------------------------------------------------------- |
| `calendar_list_calendars` | Calendars that hold events: `id`, name, description, colour, time zone, read-only flag  |
| `calendar_list_events`    | Occurrences overlapping `start`..`end` (up to 366 days), across all or chosen calendars |
| `calendar_get_event`      | One event in full (description, organizer, attendees, RRULE, alarms count, ...)         |

- **Recurring events are expanded** client-side with [ical.js](https://github.com/kewisch/ical.js),
  honouring `RRULE`, `RDATE`, `EXDATE` and moved or edited occurrences. Each occurrence carries a
  `recurrenceId` that `calendar_get_event` accepts.
- **Times** are ISO 8601 with an offset, shown in the event's own zone, or in `timeZone` if given.
  All-day events use plain dates with an exclusive end, like iCalendar. Floating times (no zone)
  are returned without an offset. Dates and times without an offset in arguments are read in
  `timeZone` (default UTC).
- **Ids** are `calendarId` (the collection name, e.g. `home`) and `calendarId/resource.ics` for
  events. They are resolved inside the caller's own calendar home and nowhere else.
- **Credentials only go to `*.icloud.com` over HTTPS.** Redirects are followed by hand and each hop
  is checked, and a CalDAV `401` counts towards the failed-auth rate limit.

## Contacts tools

Read-only, over CardDAV at `contacts.icloud.com`. The address book home is discovered on each call
through the principal, like calendar.

| Tool                       | What it returns                                                                                                              |
| -------------------------- | ---------------------------------------------------------------------------------------------------------------------------- |
| `contacts_search_contacts` | Contacts matching every word of `query` (name, nickname, org, title, email, phone): `id`, name, organization, emails, phones |
| `contacts_get_contact`     | One contact in full: names, org, emails, phones, postal addresses, URLs, birthday and other dates, related names, note       |

- **Search runs on the server, not in iCloud.** iCloud's support for CardDAV text-match filters
  isn't documented, so each search fetches the address book once (`addressbook-query` with no
  filter) and matches locally. Phone numbers also match on digits alone (`7700900123`).
- **Groups are left out**, photos are never returned (only `hasPhoto`), and notes are cut at
  10,000 characters. Apple's labels (`_$!<Mobile>!$_`, `X-ABLabel`) come back as plain lowercase
  labels such as `mobile`, `home` or a custom one.
- **Ids** are `addressBookId/resource.vcf` (iCloud has one address book, `card`). They are
  resolved inside the caller's own address book home and nowhere else.
- **Credentials only go to `*.icloud.com` over HTTPS**, with the same hand-checked redirects as
  calendar, and a CardDAV `401` counts towards the failed-auth rate limit.

## Mail tools

All mail tools open a fresh IMAP connection to `imap.mail.me.com:993` with the request's
credentials and log out before returning. Every folder is opened with `EXAMINE` and bodies are
fetched with `BODY.PEEK`, so nothing is ever marked as read, moved or changed.

| Tool                   | What it does                                                                                                                                                                                            |
| ---------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `mail_list_folders`    | Every folder with its path, special use (Inbox, Sent, Drafts, Trash, Junk, Archive) and total/unread counts.                                                                                            |
| `mail_search_messages` | Newest-first message list for one folder (default `INBOX`), filtered by `since`/`before` day, `from`, `to`, `subject`, `text`, unread, flagged. Paged with `limit` (max 100) and `offset`/`nextOffset`. |
| `mail_read_message`    | Headers, body as plain text (HTML-only mail converted to text, truncated at `maxBodyChars`) and attachment metadata, by `folder` + `uid`.                                                               |
| `mail_get_attachments` | Attachment metadata only (filename, MIME type, size, part number). Contents are never downloaded.                                                                                                       |

Messages are addressed by `folder` + `uid` as returned by `mail_search_messages`.

## Project layout

```
src/
  index.ts              entry point: config, logger, listen, graceful shutdown
  config.ts             env parsing and validation (zod)
  http/app.ts           Express app: /healthz, /mcp, logging, error handling
  auth/credentials.ts   AppleCredentials (redacting) + Basic header parser
  auth/middleware.ts    Basic auth, allowlist, rate-limit check
  auth/rateLimiter.ts   per-IP failed-auth limiter
  mcp/context.ts        ToolContext handed to every tool module
  mcp/server.ts         builds a per-request McpServer and registers tool modules
  tools/index.ts        list of tool modules
  tools/types.ts        ToolModule interface
  tools/result.ts       jsonResult / errorResult helpers
  tools/mail/           iCloud Mail (IMAP) tools
  tools/calendar/       iCloud Calendar (CalDAV) tools
  tools/contacts/       iCloud Contacts (CardDAV) tools
test/                   vitest + supertest
```

### Adding tools

Each area is a `ToolModule` whose `register(server, context)` is called once per request:

```ts
export const mailTools: ToolModule = {
  name: 'mail',
  register(server, context) {
    server.registerTool(
      'mail_list_folders',
      {
        description: 'List iCloud Mail folders',
        annotations: { readOnlyHint: true },
      },
      async () => {
        const { appleId, appPassword } = context.credentials;
        // connect to imap.mail.me.com:993 with appleId/appPassword, then close
        // on an auth failure: context.reportAuthFailure(); return errorResult('…')
        return jsonResult({ folders: [] });
      },
    );
  },
};
```

Rules for v1: tools are **read-only** (`readOnlyHint: true`, nothing that sends, moves, deletes
or edits), open and close their upstream connection within the call, never return or log the
credentials, and call `context.reportAuthFailure()` when iCloud rejects them.
