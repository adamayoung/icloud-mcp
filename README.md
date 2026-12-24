# icloud-mcp

A [Model Context Protocol](https://modelcontextprotocol.io) server for **iCloud Mail**
(IMAP), **iCloud Calendar** (CalDAV) and **iCloud Contacts** (CardDAV), served over the Streamable HTTP transport.
Reads change nothing. Writes (filing mail, drafts, calendar events, contacts) only happen after a
preview the user has confirmed, mail is never sent, and mail is never permanently deleted.

The server stores **no credentials**. Callers authenticate with their Apple ID and an
[app-specific password](https://support.apple.com/en-us/102654), either as HTTP Basic on every
request (Claude Code and other clients that send headers) or through the server's own OAuth
sign-in (Claude.ai, Claude Desktop and mobile), where they travel inside encrypted tokens that only
the client holds.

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

| Method & path     | Auth            | Purpose                                                                                                     |
| ----------------- | --------------- | ----------------------------------------------------------------------------------------------------------- |
| `POST /mcp`       | Basic or Bearer | MCP Streamable HTTP endpoint (stateless, JSON responses), for protocol revision 2026-07-28 and earlier ones |
| `GET/DELETE /mcp` | n/a             | `405`: no standalone SSE stream or sessions in stateless mode                                               |
| `GET /healthz`    | none            | Liveness: `{"status":"ok","version":"…"}`                                                                   |

With OAuth on (`PUBLIC_URL` and `OAUTH_TOKEN_KEY` set), the server is also its own OAuth 2.1
authorization server:

| Method & path                                     | Purpose                                                      |
| ------------------------------------------------- | ------------------------------------------------------------ |
| `GET /.well-known/oauth-protected-resource[/mcp]` | RFC 9728 protected resource metadata                         |
| `GET /.well-known/oauth-authorization-server`     | RFC 8414 authorization server metadata                       |
| `POST /register`                                  | RFC 7591 dynamic client registration (public clients)        |
| `GET /authorize`                                  | Sign-in page: Apple ID + app-specific password               |
| `POST /login`                                     | Sign-in form target; checks with iCloud, redirects with code |
| `POST /token`                                     | Authorization code (S256 PKCE) and refresh token grants      |

## Configuration

All settings are environment variables. The only secret is `OAUTH_TOKEN_KEY`, and only when OAuth
is on. See [`.env.example`](.env.example).

| Variable                          | Default    | Meaning                                                                        |
| --------------------------------- | ---------- | ------------------------------------------------------------------------------ |
| `HOST`                            | `0.0.0.0`  | Interface to listen on                                                         |
| `PORT`                            | `3000`     | Port to listen on                                                              |
| `LOG_LEVEL`                       | `info`     | `debug`, `info`, `warn`, `error` or `silent`                                   |
| `ALLOWED_HOSTS`                   | (empty)    | Comma-separated `Host` values accepted on `/mcp` (DNS rebinding guard)         |
| `ALLOWED_APPLE_IDS`               | (empty)    | Comma-separated Apple IDs allowed to use the server; empty allows any          |
| `AUTH_FAILURE_LIMIT`              | `10`       | Failed auth attempts per client IP per window before `429`                     |
| `AUTH_FAILURE_WINDOW_SECONDS`     | `900`      | Length of that window                                                          |
| `READ_CALLS_PER_MINUTE`           | `120`      | Read tool calls per Apple ID per minute                                        |
| `READ_CALLS_PER_HOUR`             | `1500`     | Read tool calls per Apple ID per hour                                          |
| `WRITE_CALLS_PER_MINUTE`          | `30`       | Write tool calls (previews and commits) per Apple ID per minute                |
| `WRITE_CALLS_PER_HOUR`            | `300`      | Write tool calls per Apple ID per hour                                         |
| `TRUST_PROXY`                     | `loopback` | Who may set `X-Forwarded-For`: `loopback`, or a hop count (`1` on App Service) |
| `PUBLIC_URL`                      | (empty)    | Public origin, e.g. `https://mcp.example.com`. With the key, turns OAuth on    |
| `OAUTH_TOKEN_KEY`                 | (empty)    | **Secret.** 32 random bytes, base64 (`openssl rand -base64 32`)                |
| `OAUTH_ACCESS_TOKEN_TTL_SECONDS`  | `3600`     | Access token lifetime                                                          |
| `OAUTH_REFRESH_TOKEN_TTL_SECONDS` | `2592000`  | How long a sign-in lasts (30 days), however often it's refreshed               |
| `OAUTH_REDIRECT_URIS`             | (empty)    | Extra exact redirect URIs clients may register, besides Claude's and loopback  |

## Auth design

### What the caller sends

There are two ways in. Both end up as the same per-request `AppleCredentials`, so the tools don't
know or care which one was used.

#### Claude.ai, Claude Desktop and mobile: OAuth

Those apps only support OAuth for custom connectors, so with `PUBLIC_URL` and `OAUTH_TOKEN_KEY` set
the server acts as its own OAuth 2.1 authorization server. Add it in Claude under **Settings →
Connectors → Add custom connector** with the URL `https://<your host>/mcp` and no client ID. Claude
then:

1. Calls `/mcp`, gets `401` with `WWW-Authenticate: Bearer resource_metadata="…"`, and reads the
   protected resource and authorization server metadata.
2. Registers itself (`POST /register`). The `client_id` it gets back is the client's own metadata,
   sealed with the server key, so nothing is stored.
3. Opens `/authorize` in your browser. You enter your Apple ID and an app-specific password. The
   server checks them against `ALLOWED_APPLE_IDS` and then with iCloud (an IMAP login), and
   redirects back to Claude with a 60-second, single-use authorization code.
4. Exchanges the code with its PKCE verifier at `/token` for an access token (1 hour) and a refresh
   token. Refreshing re-checks the password with iCloud and rotates the refresh token.

**No credentials are stored on the server.** Codes and tokens are AES-256-GCM envelopes holding the
Apple ID, the app-specific password and an expiry, sealed with `OAUTH_TOKEN_KEY`. Only Claude holds
them; the server decrypts the access token on each request, exactly as it decodes a Basic header.
The one thing the server remembers, in memory only, is the random ids of codes and refresh tokens
already used, so each can be redeemed once.

The trade-offs, and how they're bounded:

- **A stolen refresh token carries the app-specific password** (encrypted). Without the server key
  it's opaque, and it stops working when the sign-in reaches `OAUTH_REFRESH_TOKEN_TTL_SECONDS`
  (30 days), when it's used once, or as soon as you revoke the app-specific password at
  [account.apple.com](https://account.apple.com) (the next refresh fails with `invalid_grant`).
- **`OAUTH_TOKEN_KEY` is the crown jewel.** Anyone with it and a token can read the password inside.
  Keep it in a secret store (the App Service deploy keeps it in Key Vault), never in the repo or
  workflow. Rotating it signs everyone out.
- **Redirects are allowlisted.** Clients can only register `https://claude.ai/api/mcp/auth_callback`,
  loopback `http://localhost|127.0.0.1:<any port>/…` (Claude Code), and anything in
  `OAUTH_REDIRECT_URIS`, so a phishing client can't have your sign-in sent to its own site. The
  sign-in page names where you're going and warns for loopback redirects.
- **Restarts forget used ids**, so a code or refresh token spent just before a restart could be
  redeemed once more within its lifetime. That's the price of having no database.

#### Claude Code and other header-capable clients: HTTP Basic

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

Custom `X-Apple-Id` / `X-Apple-Password` headers were rejected (same security, less standard).
OAuth was added later for the Claude apps that can't send headers, without a token store: see
above. Claude Code can use either; with OAuth on, `claude mcp add` without `--header` signs in
through the browser.

### Credentials never persist

- **Stateless transport.** Each `POST /mcp` builds a fresh MCP server and transport, runs the
  request, and drops both. There are no MCP sessions, so there is nowhere for credentials to linger
  between requests.
- **Request-scoped context.** The auth middleware parses the header (or opens the bearer token) into an `AppleCredentials`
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
- **Failed-auth rate limit.** Malformed credentials, allowlist rejections, iCloud rejections
  (reported by tools via `context.reportAuthFailure()`) and failed OAuth sign-ins count against
  the client IP. Past `AUTH_FAILURE_LIMIT` in a window, the IP gets `429` with `Retry-After` until
  the window ends. Credentials iCloud is still checking count as possible failures, so different
  ones sent at the same time can't pass the limit; parallel requests with the same credentials
  count once. This also stops the server being used to brute-force Apple IDs. Bearer
  requests skip it: a token can't be guessed, and all Claude.ai traffic shares Anthropic's IPs.
  The OAuth endpoints also have the MCP SDK's per-IP request limits, and the sign-in page takes at
  most 10 attempts a minute and 60 an hour per Apple ID. Apps already signed in aren't affected.
- **Host check.** Set `ALLOWED_HOSTS` to the public hostname(s) to reject requests with any other
  `Host` header on `/mcp`. The App Service deploy sets this for you.
- **Small bodies.** JSON bodies over 1 MB are refused, and only after auth succeeds.
- **Tool call limits.** A safety net against an agent stuck in a loop: every tool call counts
  against the Apple ID, with separate per-minute and per-hour budgets for reads and for writes
  (tools not annotated `readOnlyHint: true`; a write's preview and commit both count). Over a
  limit, the call isn't run and returns a tool error (`isError: true`) saying which limit and when
  to try again. Counters are in memory, keyed by a hash of the Apple ID, and reset on restart.

### Audit log

Every committed write (or a commit that fails) logs one JSON line with `"msg":"audit"`: the tool,
`outcome` (`done` or `failed`), the caller (`basic`, or `oauth` with the client's registered name
and a short fingerprint of its client id) and `target`, a few labels of what was touched: folder
and UID, a subject or event title, ids, which fields changed, how many recipients. Never bodies,
notes, addresses, field values, tokens, passwords or the Apple ID. Previews aren't logged. On App
Service these lines go to Log Analytics; see [docs/deploy.md](docs/deploy.md).

## Calendar tools

Over CalDAV at `caldav.icloud.com`. The calendar home is discovered on each call through the
principal, so nothing about the account is cached between requests. The read tools send only
`PROPFIND` and `REPORT`; the [write tools](#calendar-write-tools) change one event at a time, only
after a confirmed preview.

| Tool                       | What it returns                                                                                                |
| -------------------------- | -------------------------------------------------------------------------------------------------------------- |
| `calendar_list_calendars`  | Calendars that hold events: `id`, name, description, colour, time zone, read-only and `subscribed` flags       |
| `calendar_list_events`     | Occurrences overlapping `start`..`end` (up to 366 days), across all or chosen calendars                        |
| `calendar_search_events`   | Occurrences in `start`..`end` whose title, location, notes, organizer, attendees or categories contain `query` |
| `calendar_find_free_slots` | Free gaps of at least `durationMinutes` in `start`..`end`, inside working hours, in `timeZone`                 |
| `calendar_get_event`       | One event in full (calendar name, description, organizer, attendees, RRULE, alarm triggers, attachments, ...)  |
| `calendar_read_attachment` | One attachment of an event (by `index` from `calendar_get_event`) as content a model can see: see below        |

- **Subscribed calendars** (webcal, e.g. a Google Calendar added in Calendar on the Mac with
  Location: iCloud) are listed with `subscribed: true`. iCloud stores only a link to the feed
  (CalendarServer's `subscribed` resource type and `source` property), so the event tools fetch
  the feed on each call and read its events. The fetch never sends your Apple credentials, uses
  HTTPS only (`webcal://` becomes `https://`), refuses private, loopback and link-local addresses
  on every redirect hop, and stops at 20 MB or 20 seconds. The feed URL usually holds a secret
  token, so it never appears in results or logs. If a feed fails, the other calendars are still
  returned and the result lists it under `unavailableCalendars`. Feed event ids are
  `calendarId/<hash of UID>.ics`. The changes feed doesn't track subscribed calendars.
- **Recurring events are expanded** client-side with [ical.js](https://github.com/kewisch/ical.js),
  honouring `RRULE`, `RDATE`, `EXDATE` and moved or edited occurrences. Each occurrence carries a
  `recurrenceId` that `calendar_get_event` accepts.
- **Times** are ISO 8601 with an offset, shown in the event's own zone, or in `timeZone` if given.
  All-day events use plain dates with an exclusive end, like iCalendar. Floating times (no zone)
  are returned without an offset. A zone with no IANA name (Outlook's `Pacific Standard Time`) gives
  times with the right offset and `timeZone: null`. Dates and times without an offset in arguments are read in
  `timeZone` (default UTC).
- **Ids** are `calendarId` (the collection name, e.g. `home`) and `calendarId/resource.ics` for
  events. They are resolved inside the caller's own calendar home and nowhere else.
- **Free slots** default to 09:00 to 17:00, Monday to Friday (`workdayStart`, `workdayEnd`,
  `workingDays`). Every occurrence is busy except ones marked free (`TRANSP:TRANSPARENT`) or
  cancelled, so a busy all-day event (annual leave, say) blocks its whole day; all-day events
  marked free don't. Set `includeAllDayEvents` to false to ignore all-day events. Each slot is the
  whole free gap, not cut into `durationMinutes` pieces. Invitations you declined never block.
  Ones you answered maybe don't block either: a slot they overlap lists them under
  `tentativeOverlaps` (set `tentativeIsBusy` to make them block). Unanswered invitations block.
- **Your reply** to an invitation is `myResponse` on every event: `accepted`, `tentative` (maybe),
  `declined`, `needs-action` (not answered), `delegated`, or `organizer` if you sent it; `null`
  when the event has no attendees or you can't be found among them. "You" is any address in your
  iCloud account's `calendar-user-address-set` (looked up only when the range has an
  invitation), plus any `myEmails` the caller passes. A subscribed feed is usually someone's own
  calendar invited under another address (a work Google account, say), so its owner is
  inferred: the one address that is an attendee of every event with attendees (Google's private
  feed lists only the owner). An address in `X-WR-CALNAME` settles it; without one, it takes at
  least two invitations that don't all come from one other organizer, because that address could be
  a guest the owner always invites. If that's ambiguous nobody is inferred, so pass the address in
  `myEmails`.
- **Malformed events** (no valid start, a broken repeat rule) are left out without affecting the
  rest. The result counts them under `unreadableEvents` and names up to 20. Free slots can't take
  their time into account.
- **Status** is `confirmed`, `tentative` or `cancelled`. Apple Calendar only writes `STATUS` on
  invitations, so an event without one is reported as `confirmed`.
- **Alarms** come back as triggers: `{ action, minutesBefore, relativeTo, at }`, e.g.
  `minutesBefore: 15, relativeTo: "start"` for "15 minutes before", or an absolute `at` instant.
  Apple's `ACTION:NONE` placeholder alarms are left out.
- **Search** is a case-insensitive substring match done by the server after expanding the range,
  so it finds moved or renamed occurrences of a series too.
- **Credentials only go to `*.icloud.com` over HTTPS.** Redirects are followed by hand and each hop
  is checked, and a CalDAV `401` counts towards the failed-auth rate limit.

### Calendar write tools

Each works in two calls, as described in [Write tools](#write-tools-preview-then-commit): the first
returns a preview and changes nothing, the second (with the `confirmToken`) writes.

| Tool                             | What it does                                                                                                                                                                                                                         |
| -------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `calendar_create_event`          | New event in one of your calendars: title, start/end (a date-only start makes it all-day), zone, location, notes, busy/free, alerts, repeat rule                                                                                     |
| `calendar_update_event`          | Change only the fields passed (null clears location, notes or repeat rule), on the whole series or one occurrence (`recurrenceId`, matched in `listedTimeZone`); series changes reach moved occurrences that still had the old value |
| `calendar_delete_event`          | Delete an event or series, or one occurrence (`recurrenceId`, added as an `EXDATE`)                                                                                                                                                  |
| `calendar_respond_to_invitation` | Accept, decline or reply maybe (`tentative`) to an invitation, for the series or one occurrence; iCloud tells the organizer                                                                                                          |

- **Only your own calendars.** Subscribed calendars and calendars shared with you read-only are
  refused, and so is anything outside your calendar home. Other people's invitations can only be
  answered with `calendar_respond_to_invitation`, never edited or deleted.
- **Nobody is invited.** New events have no attendees, so creating one emails nobody. If you
  organized an event that has attendees, iCloud emails them when you update or delete it; the
  preview lists them under `notifies`, including guests invited to a single occurrence when you
  change the whole series. If you organized it under an address that isn't on your
  iCloud account, pass that address in `myEmails` to update or delete it.
- **Zones that aren't IANA names.** An event whose time zone is only named by its own
  `VTIMEZONE` (such as Outlook's `Tokyo Standard Time`) can be retimed only by giving both
  `start` and `end`, so a time you keep is never re-read in another zone.
- **Conditional writes.** Updates, deletes and replies are a `PUT` or `DELETE` with `If-Match` on
  the ETag the preview read (shown as `version`), and new events use `If-None-Match: *`. If the
  event changed in between, you get a fresh preview (or an error, if iCloud catches it at write
  time) and nothing is written. If iCloud never confirms a write (a timeout), the error says it may
  or may not have been saved, so check before trying again.
- **Times.** Times without an offset are read in `timeZone`, which defaults to the event's own zone,
  then the calendar's, then UTC. Timed events are written with `TZID` and a `VTIMEZONE` built from
  the server's time zone data (a yearly `RRULE` where the zone has one, as Apple writes them), so
  repeating events keep their local time across DST changes. A new event without `end` lasts an
  hour (all-day: one day); an update without `end` keeps the event's length.
- **Series.** Moving a whole series moves its weekdays, its end date (`UNTIL`), its cancelled and
  extra dates, and the occurrences that were only edited (not moved) with it; a new length reaches
  the occurrences that still had the old one. The preview lists the occurrences that keep their own
  start or length. When the new days can't be told from the new start (a Monday and Wednesday
  series moved to start on a Wednesday, or "first Monday of the month"), it asks for
  `recurrenceRule` too. Changing one occurrence adds an override (`RECURRENCE-ID`) copied from the
  series. Removing the repeat rule drops the series' exceptions too.
- **Alerts** (`alarmMinutesBefore`) replace the event's existing alerts. Repeat rules are iCalendar
  `RRULE`s, daily or slower.

## Contacts tools

Over CardDAV at `contacts.icloud.com`. The address book home is discovered on each call through
the principal, like calendar. Reads send only `PROPFIND` and `REPORT`; the two write tools work in
[two steps](#write-tools-preview-then-commit) and end in one conditional `PUT`.

| Tool                       | What it returns                                                                                                                                       |
| -------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------- |
| `contacts_search_contacts` | Contacts matching every word of `query` (name, nickname, org, title, email, phone): `id`, name, organization, emails, phones                          |
| `contacts_get_contact`     | One contact in full: names, org, department and units below it, emails, phones, postal addresses, URLs, birthday and other dates, related names, note |
| `contacts_create_contact`  | Write. Previews the new contact plus `possibleDuplicates` (same name, email or phone), then saves it and returns its `contactId`                      |
| `contacts_update_contact`  | Write (destructive). Previews each changed field as `{ from, to }`, then saves it                                                                     |

- **Search runs on the server, not in iCloud.** iCloud ignores parts of CardDAV filters, so each
  search lists the address book with a `Depth: 1` `PROPFIND`, fetches the cards in batches of 100
  with `addressbook-multiget`, and matches locally. (An unfiltered `addressbook-query` returned
  no contacts from iCloud.) Case and accents are ignored, and phone
  numbers match however they are written (`07700 900123` finds `+44 7700 900123`).
- **Groups are left out**, photos are never returned (only `hasPhoto`), and notes are cut at
  10,000 characters. Apple's labels (`_$!<Mobile>!$_`, `X-ABLabel`) come back as plain lowercase
  labels such as `mobile`, `home` or a custom one.
- **Ids** are `addressBookId/resource.vcf` (iCloud has one address book, `card`). They are
  resolved inside the caller's own address book home and nowhere else.
- **Credentials only go to `*.icloud.com` over HTTPS**, with the same hand-checked redirects as
  calendar, and a CardDAV `401` counts towards the failed-auth rate limit.
- **Writing contacts.** Both write tools take names, nickname, organization, department, job
  title, emails, phones, postal addresses, URLs, birthday (`YYYY-MM-DD`, or `--MM-DD` without a
  year) and note. On update a field left out stays as it is, `null` clears it, and a list
  (`emails`, `phones`, `addresses`, `urls`) replaces the whole list. Labels such as `home`,
  `work`, `mobile` and `work fax` become vCard types; `other`, `homepage` and custom labels become Apple's
  `X-ABLabel`. Updates edit the stored card line by line, so the photo, other dates, related
  names, social profiles and anything else the server doesn't manage are kept exactly, as are
  entries you send back unchanged. Units below the department (`subDepartments`) are kept when the
  organization or department changes, and only go when both are cleared, which the preview shows.
- **Writes are conditional.** A new card is `PUT` with `If-None-Match: *` under a fresh UUID; an
  update with `If-Match` on the ETag the preview read (the preview's `version`), so an edit made
  elsewhere in between means a new preview rather than a lost change. A write never follows a
  redirect and only ever goes to a single `.vcf` inside the caller's own address book. There is no
  delete, and contact groups can't be changed.

## Write tools: preview, then commit

Every tool that changes anything works in two calls, so nothing changes until the user has seen
exactly what will happen:

1. Called **without** `confirmToken`, it changes nothing and returns
   `{ status: "preview", preview, confirmToken, expiresAt, next }`. `preview` is what would change,
   worked out from iCloud's current state.
2. Called again with **the same arguments plus `confirmToken`**, it re-checks the preview and, if
   nothing moved, does the write and returns `{ status: "done", … }`.

The confirm token is an AES-256-GCM envelope under a key derived (HKDF) from `OAUTH_TOKEN_KEY`, or a
random per-process key when OAuth is off. It holds no arguments or mail, only:

- the tool name and a fingerprint of the Apple ID, so it can't be used for another action or by
  another account;
- a hash of the arguments and the preview, so swapping arguments or a change in iCloud (say the
  message was moved meanwhile) returns `status: "changed"` with a fresh preview instead of writing;
- a 10-minute expiry and a random id that's remembered once used, so it works once.

The server stays stateless: like OAuth codes, only used token ids are kept, in memory. Write tools
are annotated `readOnlyHint: false`, plus `destructiveHint: true` when they remove or replace
something.

Hard limits, whatever the arguments: **mail is never sent** (there is no SMTP code at all) and
**mail is never permanently deleted** (deleting moves to Trash; the only delete is of a draft).

## Mail tools

All mail tools open a fresh IMAP connection to `imap.mail.me.com:993` with the request's
credentials and log out before returning. Read tools open every folder with `EXAMINE` and fetch
bodies with `BODY.PEEK`, so reading never marks anything as read, moves or changes it.

| Tool                      | What it does                                                                                                                                                                                                                                                                                                                                                                                   |
| ------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `mail_list_folders`       | Every folder with its path, special use (Inbox, Sent, Drafts, Trash, Junk, Archive) and total/unread counts.                                                                                                                                                                                                                                                                                   |
| `mail_search_messages`    | Newest-first message list for one folder (default `INBOX`), filtered by `since`/`before` day, `from`, `to`, `subject`, `text`, unread, flagged. Paged with `limit` (max 100) and `offset`/`nextOffset`.                                                                                                                                                                                        |
| `mail_search_all_folders` | Searches every folder at once with the same filters and merges matches newest first, each with its `folder`. Skips Trash/Junk unless asked; `folders`/`excludeFolders` narrow it. Searches several folders at once, likely ones first. Stops after `timeBudgetSeconds` (default 40) and returns partial results with `complete: false`. Paged with `limit` (max 50) and `offset`/`nextOffset`. |
| `mail_list_unread`        | Unread messages in one folder (default `INBOX`), newest first, optionally received `since` a day, with the unread `total`. Paged like `mail_search_messages`.                                                                                                                                                                                                                                  |
| `mail_read_message`       | Headers, body as plain text (HTML-only mail converted to text, truncated at `maxBodyChars`; `bodyTruncated` says when text is missing) and attachment metadata, by `folder` + `uid`.                                                                                                                                                                                                           |
| `mail_get_attachments`    | Attachment metadata only (filename, MIME type, size, part number). Read one with `mail_read_attachment`.                                                                                                                                                                                                                                                                                       |
| `mail_read_attachment`    | One attachment (`folder`, `uid`, `part`) as content a model can see: see [Attachments](#attachments). Read-only (`BODY.PEEK` under `EXAMINE`).                                                                                                                                                                                                                                                 |

Messages are addressed by `folder` + `uid` as returned by `mail_search_messages`, `mail_search_all_folders` and `mail_list_unread`.

### Attachments

`mail_read_attachment` and `calendar_read_attachment` return an attachment in a form a model can
look at. The result is a JSON block describing it (filename, type, size, format), then:

- **Images** (PNG, JPEG, GIF, WebP, up to 5 MB) as MCP image content.
- **PDFs** as their extracted text, page by page (with [unpdf](https://github.com/unjs/unpdf)).
  Scanned PDFs without a text layer say so; there is no OCR.
- **Text formats** (plain text, Markdown, CSV, HTML converted to text, JSON, XML, `.ics`, `.vcf`)
  as text, decoded from their charset.

The type is sniffed from the bytes first, since senders often label PDFs and photos
`application/octet-stream`. Anything over 10 MB, and other types (HEIC photos, Office documents,
zip files, attached emails), return an error saying why. Text is cut at `maxChars` (default
50,000) with `truncated: true`.

Calendar attachments come in three kinds, shown as `source` in `calendar_get_event`: `inline`
(stored in the event, base64), `icloud` (an RFC 8607 managed attachment uploaded to iCloud, with
a `MANAGED-ID`, downloaded with `GET` and the caller's credentials, only from `*.icloud.com` over
HTTPS; a redirect to Apple's content host `*.icloud-content.com` is followed without
credentials, anything else is refused) and `link` (any other URL, returned but never fetched).
Subscribed calendars' attachments are only read when inline.

### Mail write tools

All of these [preview first and only write on a confirmed second call](#write-tools-preview-then-commit).
Previews only `EXAMINE`; the commit `SELECT`s the folder.

| Tool                      | What it does                                                                                                                                                   |
| ------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `mail_mark_read`          | Mark one message read (`read: true`, default) or unread (`\Seen`).                                                                                             |
| `mail_flag_message`       | Flag (`flagged: true`, default) or unflag one message (`\Flagged`).                                                                                            |
| `mail_move_message`       | Move one message to another folder (`to`). Returns its new `folder` + `uid`.                                                                                   |
| `mail_archive_message`    | Move one message to the Archive folder.                                                                                                                        |
| `mail_trash_message`      | Move one message to Trash (`Deleted Messages`). Refuses mail already in Trash. Destructive hint.                                                               |
| `mail_create_draft`       | Save a new plain-text email (`to`, `cc`, `bcc`, `subject`, `body`, optional `from`, default the Apple ID) to Drafts with `\Draft`. Never sent.                 |
| `mail_create_reply_draft` | Save a reply to `folder` + `uid` to Drafts: `Re:` subject, `In-Reply-To` and `References`, original quoted below (`quoteOriginal`), `replyAll` to Cc the rest. |
| `mail_delete_draft`       | Delete one draft (a `\Draft` message in Drafts) by moving it to Trash. Refuses anything else. Destructive hint.                                                |

**Mail is never sent and never permanently deleted.** There is no SMTP code or dependency. No
tool can set `\Deleted`, empty or delete from Trash, or delete a folder. iCloud has no IMAP `MOVE`,
so a move is `UID COPY` and, only once iCloud confirms the copy with `COPYUID`, a `UID EXPUNGE` of
that one UID (`UIDPLUS`). A plain `EXPUNGE`, which would also purge other mail marked `\Deleted`,
is never sent: without `MOVE` or `UIDPLUS` the move is refused. `test/mail/writes.test.ts` checks
the source for any other path to a permanent delete. iCloud itself empties Trash after 30 days.

iCloud IMAP has no cross-folder search (no `MULTISEARCH`), so `mail_search_all_folders` opens
each folder with `EXAMINE`, runs `SEARCH`, and fetches only the received date of the matches.
For more than a few folders it opens up to four extra connections with the same credentials
(one per 8 folders, five in all) that take folders from a shared queue, and closes them before
the result is returned; if iCloud refuses an extra connection the search carries on with fewer.
Inbox, Sent and Archive go first, then the largest folders, so running out of time loses the
least likely ones. It then merges the matches and fetches full summaries for the requested
page only. Folders not reached come back as a count grouped by top-level folder; passing a
top-level folder in `folders` searches everything under it. Folders that `LIST-STATUS` shows are empty (or have nothing unread, for `unreadOnly`)
are skipped without being opened. A folder with more than 500 matches contributes only its newest
500, listed in `cappedFolders`.

## Account tools

Tools that span mail and calendar. Like the rest, they only read: folders are checked with IMAP
`STATUS` or opened with `EXAMINE`, and DAV requests are `PROPFIND` and `REPORT`.

| Tool                    | What it does                                                                                                                                                                                |
| ----------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `account_list_changes`  | What changed since a `cursor` from an earlier call: new mail in up to 5 folders (sender, subject, date, mailing-list flag; never bodies) and events added, changed or removed per calendar. |
| `account_get_identity`  | Who the credentials belong to, as iCloud describes the account: display name and email addresses, preferred first.                                                                          |
| `account_diagnose_mail` | IMAP step by step (TLS login, `LIST`, `STATUS INBOX`) with timings, the server's capabilities, and why a failed step failed.                                                                |
| `account_diagnose_dav`  | CalDAV (`caldav.icloud.com`) and CardDAV (`contacts.icloud.com`) discovery step by step with timings, the shard host each home lives on, and how many vCards the address books hold.        |

- **The changes cursor carries all the state.** The server stores nothing, so the cursor holds,
  per folder, the `UIDVALIDITY` and `UIDNEXT` seen last time, and per calendar the RFC 6578 sync
  token. Call without a cursor to set a baseline, then pass back the `cursor` from each result.
  New mail is the UIDs between the old and new `UIDNEXT`. Calendars whose sync token hasn't moved
  cost no extra request; the others get a `sync-collection` `REPORT` and a `calendar-multiget` for
  what changed. An event counts as `added` if its `CREATED` is after the cursor was issued.
- **States.** `baseline` means the folder or calendar wasn't in the cursor and is tracked from now.
  `reset` means iCloud can't compare any more (`UIDVALIDITY` changed or the sync token expired),
  so it starts again from now. `untracked` means iCloud gave the calendar no sync token (always so for subscribed calendars).
- **The cursor isn't secret.** It's deflated JSON in base64url (`c2.`), with no credentials.
  Older uncompressed `c1.` cursors are still accepted. Tampering with it only
  changes where the caller's own query starts; it's validated before use.
- **Diagnostics never echo upstream error text,** only our own description plus a status or
  socket error code (for example `HTTP 503` or `ENOTFOUND`), and they report hosts, not URLs,
  since iCloud paths contain the account's numeric id. Rejected credentials still count towards
  the failed-auth rate limit.

## Project layout

```
src/
  index.ts              entry point: config, logger, listen, graceful shutdown
  config.ts             env parsing and validation (zod)
  http/app.ts           Express app: /healthz, /mcp, logging, error handling
  auth/credentials.ts   AppleCredentials (redacting) + Basic header parser
  auth/middleware.ts    Basic + bearer auth on /mcp, allowlist, rate-limit check
  auth/rateLimiter.ts   per-IP failed-auth limiter
  oauth/                OAuth 2.1 server: sealed tokens, provider, sign-in page, router
  mcp/context.ts        ToolContext handed to every tool module
  mcp/server.ts         builds a per-request McpServer and registers tool modules
  auth/callLimiter.ts   per-Apple-ID tool call limits
  audit/audit.ts        audit log line for committed writes
  write/confirm.ts      sealed single-use confirm tokens for write tools
  tools/index.ts        list of tool modules
  tools/types.ts        ToolModule interface
  tools/result.ts       jsonResult / errorResult helpers
  tools/write.ts        confirmWrite: preview, then commit
  tools/mail/           iCloud Mail (IMAP) tools
  tools/calendar/       iCloud Calendar (CalDAV) tools
  tools/contacts/       iCloud Contacts (CardDAV) tools
  tools/account/        changes feed, identity and connection diagnostics (mail + DAV)
  tools/attachment/     attachment bytes -> MCP content (images, PDF text, text)
test/                   vitest + supertest, with fakes for IMAP, CalDAV and CardDAV
docs/                   architecture.md (how it fits together), deploy.md (Azure)
```

[`docs/architecture.md`](docs/architecture.md) walks through a request, auth, the write flow and
limits. Contributors using Claude Code get [`CLAUDE.md`](CLAUDE.md) and the skills in
`.claude/skills/` (adding read and write tools, smoke testing, shipping).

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

Rules: read tools are **read-only** (`readOnlyHint: true`); tools that change anything go through
`confirmWrite` (see [Write tools](#write-tools-preview-then-commit)). All tools open and close their upstream connection within the call, never return or log the
credentials, and call `context.reportAuthFailure()` when iCloud rejects them.
