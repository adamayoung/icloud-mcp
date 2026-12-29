# Swift port

The Swift port of the server, built beside the TypeScript code in `src/`. The TypeScript server is
the one in production until cutover. This folder is deployed to a separate staging app only, and a
merge that only touches `swift/` does not run the production deploy.

```sh
cd swift
scripts/check.sh     # format lint, build with warnings as errors, tests. THE gate for swift/
swift build
swift test
swift format --in-place --recursive --configuration .swift-format Package.swift Sources Tests
```

Swift 6.4.4, language mode 6. CI (`.github/workflows/swift.yml`) runs `scripts/check.sh` in the
`swift:6.4.4-noble` image. `Package.swift` opens in Xcode as it is.

It also builds and passes its tests on a Mac. There the PDF tests are skipped unless `pdftotext` is
installed (`brew install poppler`), and the memory limit on `pdftotext` does not apply.

## Server and image

`App` reads the same environment variables as the TypeScript server (see `ServerConfig`) and serves
`/healthz` and `POST /mcp`, in protocol version 2026-07-28 and the earlier ones that start with
`initialize`. Every request to `/mcp` goes through these steps, each in its own file:

1. `HostCheck` (in `Endpoints.swift`): the `Host` must be in `ALLOWED_HOSTS`, when that is set.
2. `Authenticator`: Basic credentials or an access token, and the limit on failed sign-ins. This is
   before the body is read.
3. `MCPEndpoint`: reads up to 1 MB, then makes an MCP server for this one request with its
   credentials. Nothing is kept when it has been answered.

Add a tool area to the server in `Modules.swift`. In debug builds only, `ICLOUD_DAV_URL` points
calendar and contacts at a test server.

```sh
swift run icloud-mcp                    # http://localhost:3000/healthz
scripts/build-release.sh                # Linux: stripped release binary in .build/image/
docker build -f Dockerfile -t icloud-mcp-swift .build/image
```

The image is `ubuntu:noble` plus `libcurl4`, `libxml2`, `ca-certificates`, `tzdata` and
`poppler-utils`, with the one binary, run as a non-root user. CI builds it and checks `/healthz` in a
running container.
`/healthz` adds the commit the image was built from when the build passes `BUILD_COMMIT`.

## Staging

When the Swift workflow passes on `main`, `.github/workflows/swift-staging.yml` wraps the binary it
built in the image, pushes it as `ghcr.io/<owner>/icloud-mcp-swift:<commit>`, applies
`infra/staging.bicep` and waits until `/healthz` reports that commit. **Deploy Swift staging → Run
workflow** redeploys the latest build. The job summary shows the URL.

Staging is a second web app on the shared App Service plan, at its default `azurewebsites.net`
hostname. It can't reach production:

- It has its own resource group, `rg-icloud-mcp-staging`. The identity the workflow signs in as is
  Contributor there and Website Contributor on the plan, which lets it run an app on the plan but
  not change the plan or the other apps.
- Azure trusts that identity only for jobs in the GitHub environment `staging`, which only `main` can
  use, and trusts the production identity only for jobs outside any environment. Neither workflow
  can sign in as the other.
- Its token key is in its own Key Vault, so tokens from one server are useless on the other.
- Its image is a separate ghcr.io package. Production's is `icloud-mcp`.

It shares the production allow-list (the `ALLOWED_APPLE_IDS` repo secret) and redirect list. It has
no uptime test or alert, and its logs go to its own capped Log Analytics workspace.

One-time setup, signed in to the Azure and GitHub CLIs as an owner: `swift/infra/staging-setup.sh`.
To remove staging: remove its identity's role on the plan, `az group delete -n rg-icloud-mcp-staging`,
then delete the GitHub environment.

## Modules

A target may import from any layer below it and never from its own layer or above. The exception
is inside the MCP layer, where the tool targets use `MCPToolKit`.

| Layer            | Targets                                                                                                        | Rule                                                                                           |
| ---------------- | -------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| HTTP edge        | `App`                                                                                                          | The only target that imports the HTTP framework                                                |
| MCP and sign-in  | `MailTools`, `CalendarTools`, `ContactsTools`, `AccountTools`, `MCPToolKit`, `OAuthServer`                     | No HTTP framework. Only `MCPToolKit` sees the MCP SDK, and `OAuthServer` sees no iCloud module |
| iCloud modules   | `ICloudMail`, `ICloudCalendar`, `ICloudContacts`, `AttachmentContent`                                          | No MCP, no HTTP server, no knowledge of each other                                             |
| Shared libraries | `ICloudCore`, `DAVKit`, `ContentLineKit`, `ICalRecurrence`, `HTMLText`, `Charsets`, `JSONKit`, `ServerSupport` | `ICalRecurrence` imports Foundation only                                                       |

Every target has its own test target, `<Target>Tests`.

The boundaries are held twice: by the dependencies in `Package.swift`, and by
`Tests/BoundaryTests`, which reads the imports of every source file and fails when a target
imports something its row does not allow. SwiftPM alone lets an undeclared import through when the
module happens to be built, so the test is the one to trust. It also fails on `print(` in server
code. To change a boundary, change `Package.swift` and the table in the test together, and say why
in the PR.

The iCloud modules also name no MCP tool. Where an error says what to do next ("Use
`mail_list_folders` to see valid paths."), the sentence comes from an advice value the module is
given: `MailAdvice`, `CalendarAdvice`, `ContactsAdvice`. Each has a `plain` wording, and the tool
target beside it defines `.tools`, which `App/Modules.swift` passes in. A new message that points at
a tool gets a new field there. `Tests/BoundaryTests` fails when a tool name appears in a module
below the tools.

## Public APIs

- `ICloudCore` is implemented: `AppleCredentials` (redacts itself everywhere), `ICloudError` (the
  one error type the iCloud modules throw, with messages that are safe to show), `HostRule` and
  `ICloudEndpoints` (credentials only go to `*.icloud.com` over HTTPS), `Change` and the diagnosis
  types. `ICloudEndpoints.testing(dav:)` and `HostRule.testServer(_:)` only exist in debug builds,
  so a release build cannot be pointed away from iCloud.
- `DAVKit`, `ICloudMail`, `ICloudContacts` and `AttachmentContent` are implemented, see below.
- `ICloudCalendar` reads calendars, events, feeds and attachments, and plans and commits event writes.
- Tool targets depend on the protocols (`MailConnecting`, `CalendarProviding`, `ContactsProviding`,
  `AttachmentConverting`) and tests pass fakes, as the TypeScript factories do.
- Reads and writes are separate types. `MailReadSession` has no write method and
  `MailWriteSession` adds only flags, move and save draft. Calendar and contacts writes are
  plan, then commit: a plan changes nothing, and planning twice gives an equal plan for the
  confirm token to bind to.
- What a calendar read returns keeps event times and recurrence ids as the text the tools show,
  because that text depends on the zone the caller asked for; `ExpandedEvent` carries the instants
  as `Date`. Inside `ICloudCalendar` times are `ICalRecurrence` types (`ICalTime`, `ICalDuration`,
  `ICalZone`). The times a write takes become typed with the write code.

## Mail

`ICloudMail` talks IMAP with a small client of its own, built on Apple's swift-nio-imap parser and
encoder. No mail library is used: the package holds no SMTP code at all, and the client logs nothing.
`ICloudMailConnector` is the real `MailConnecting`; sign-in uses its `verifyLogin`.

- `IMAP/IMAPClient.swift` is the seam: `IMAPReadClient` and `IMAPWriteClient` list every IMAP
  operation the mail code may use. `MailReader`, `MailWriter` and `AllFoldersSearcher` are written
  against them and tested with `FakeIMAP`.
- `IMAP/IMAPSession.swift` is the only file that builds IMAP commands, and its header lists them
  all. Bodies are fetched with `BODY.PEEK` under `EXAMINE`. Only `\Seen` and `\Flagged` can be set.
  The one expunge is `removeCopied`: `UID EXPUNGE` of one UID, after `COPYUID` confirmed the copy,
  only with UIDPLUS; if the server refuses it, the `\Deleted` mark is taken off again. Read tools get
  `ReadOnlyIMAPSession`, which cannot reach a write.
- `IMAP/IMAPConnection.swift` is one connection: TLS with certificate and host name checks, a
  timeout on the connect, the greeting and every command, and limits on line, literal and buffered
  sizes. It never reconnects and never sends a command twice. After any failure it is closed and
  every later call fails without touching the network, so a write that got no answer is reported
  as unconfirmed (`ICloudError.unconfirmedWrite`) and never replayed.
- Errors carry a short code (`TIMEOUT`, `CONNECTION_CLOSED`, `RESPONSE_TOO_LARGE`...) and never
  the server's text, the Apple ID or the password, which is read in one place: the LOGIN command.
- iCloud has no SPECIAL-USE, so Trash, Archive, Drafts, Sent and Junk are found by their English
  names (`IMAPConversions.specialUse`). imapflow knows more languages; that iCloud's folders
  use the English names is from the live account, not from Apple's documentation.
- `Tests/ICloudMailTests/MailSafetyTests.swift` holds the mail rules by reading the source (no
  SMTP, no stray expunge or `\Deleted`, no fetch without PEEK). Keep the rule when it fails.
- `BrokenServerTests` plays a broken server from a script: silence, a dropped connection, nonsense,
  far too much data, a write with no answer.
- The `Dovecot…Tests` run the public API against a real IMAP server and are skipped without one.
  `scripts/mail-test-server.sh start` runs a throwaway Dovecot that, like iCloud, offers no MOVE;
  then `export ICLOUD_MAIL_TEST_IMAP=127.0.0.1:11143`. CI does this.
- `MailTools` is the 15 mail tools on `MCPToolKit`, listed in `App/Modules.swift`. Their names,
  schemas and answers match the TypeScript ones (`MailJSON.swift` holds the answer shapes,
  `ReplyDraft.swift` the reply subject, references and quote). A write plans and commits on one
  connection. `mail_read_attachment` downloads on the connection, closes it, then hands the bytes
  to `AttachmentContent`. Its tests use `FakeMail`, a `MailConnecting` that records every change.

## Tokens

`ServerSupport` holds the sealed tokens: `TokenSealer` (OAuth client ids, codes, access and refresh
tokens), `WriteConfirmer` (confirm tokens for writes, behind the `WriteConfirmations` protocol) and
`UsedTokens` (ids of single-use tokens already spent, the only thing kept in memory). Layout, keys
and hashes are those of the TypeScript server, so each server opens the other's tokens and nobody
has to sign in again at cutover. `Tests/ServerSupportTests` holds that to the vectors in
`test/fixtures/tokens`, which the TypeScript tests read too: they stand for tokens people already
hold, so never mint new ones to make a test pass.

## Sign-in

`OAuthServer` is the server's own OAuth 2.1 authorization server: the metadata documents,
`/register`, `/authorize`, the sign-in page and `POST /login`, and `/token`, with the limits on them.
It is written by hand, because neither the MCP Swift SDK nor Hummingbird has one.

- It takes an `OAuthRequest` and gives an `OAuthResponse`, both plain values, so it imports no HTTP
  framework. `App` asks `handles(path:)`, calls `handle(_:)` and writes the answer; nil means the
  path (or a method `/login` doesn't take) is not its own.
- What it needs from outside comes in as protocols: `CredentialVerifying` (the IMAP login check),
  `SignInFailureLimiting` (the per-IP failed-auth limiter shared with `/mcp`),
  `SignInAttemptLimiting` (attempts per Apple ID) and `OAuthLogging`. It never sees mail or MCP.
- For `/mcp`, `credentials(forAccessToken:)` and `client(forAccessToken:)` read a bearer token, and
  `resourceMetadataURL` goes in the `WWW-Authenticate` challenge.
- Nothing is stored. Client ids, pending sign-ins, codes and tokens are sealed envelopes; the
  memory it keeps is the ids of spent codes and refresh tokens and the per-IP request counts.

Its answers are the TypeScript server's, byte for byte, because Claude, ChatGPT and Meta Muse were
all tested against those. `Tests/Fixtures/OAuthServer/exchanges.jsonl` holds 147 requests with what
the TypeScript server answered (status, headers, body and log lines), and
`TypeScriptExchangeTests` sends the same requests to the Swift code and compares.
`npx tsx swift/Tests/Fixtures/OAuthServer/generate.mjs` rewrites the file from the TypeScript
server; don't edit it by hand. `FlowTests` are the TypeScript flow tests, plus a sign-in that the
TypeScript server began (the tokens in `test/fixtures/tokens`) and the Swift code finishes.

Known differences, all on input no real client sends:

- URLs are read by a small strict parser, not a browser's. A redirect URI or resource with a user
  name, a space, a backslash, or a loopback address written another way (`http://127.1/`) is
  refused where the TypeScript server would normalise it.
- A registration with a wrong `logo_uri` or `tos_uri` is refused with the same error code but a
  simpler description.
- Responses carry no `ETag`, and a compressed request body is read as it is.
- The limits on `/authorize`, `/token` and `/register` count each address in its own 15-minute
  window from its first request. The TypeScript ones share one timer.

## Writing tools

A tool area is a `ToolModule` made with the iCloud module it uses, so tests pass a fake. It lists
`ToolDefinition`s and imports `MCPToolKit` and `JSONKit`, never the MCP SDK.
`Tests/MCPToolKitTests/SampleTools.swift` is a complete small area.

```swift
static let folder = Parameter.required("folder", .string(min: 1, max: 512), "Folder path.")
static let limit = Parameter.defaulted("limit", .integer(1...100), 25, "Messages per page.")

.read("mail_search_messages", title: "...", description: "...", parameters: [folder, limit]) { arguments, context in
    let page = try await search(try arguments[folder], limit: try arguments[limit], context.credentials)
    return .json(["count": JSON(page.count), "nextOffset": JSON(page.nextOffset)])
}
```

- A `Parameter` is an argument's schema, check, default and Swift type in one place: `required`,
  `defaulted`, `optional` (nil when left out) and `clearable` (a `Change`: left out keeps, null clears).
- `.write` tools get a `WriteContext`, and `confirm(plan:preview:commit:audit:)` is the only way they
  can answer. It makes the preview, checks and uses up the confirm token, commits and writes the audit
  line. The `confirmToken` argument is added for them.
- In a `JSONObject` literal a nil value leaves the key out and `.null` is null. `JSON(optional)` gives
  null for nil. Keys keep their order in the text a model reads.
- Throw `ICloudError` as it comes, or `ToolError` for a message of the tool's own. The registry reports
  rejected credentials, logs what needs logging and answers. `message(for:)` on the module replaces the
  words. Never catch `authenticationRejected` without calling `reportAuthFailure()`.
- `.timeZone` is an IANA zone name in any case; the tool gets it in the case Foundation needs.
- The registry checks arguments and counts calls against the account's limits before a handler runs.

Tests use `ToolTester`, which calls tools through the registry and records the log, the audit lines and
reported sign-in failures. Compare each tool's `listing` with `GoldenTools.listing(of:)`, what the
TypeScript server says about it.

## AccountTools

The tools that span mail, calendar and contacts: `account_list_changes`, `account_get_identity` and the
two connection checks. It takes the three iCloud modules as protocols and only reads.

The changes feed keeps nothing on the server. `ChangeCursor` holds each folder's UID counters and each
calendar's sync token, in the TypeScript server's format, so cursors go on working after the switch in
either direction. It is deflated with the system's zlib (`CZlib`), which the Swift and Ubuntu images
already have, and never inflates past 256 KB.

## Test-only targets

- `ToolTestSupport`: `ToolTester`, `FakeConfirmations` and `GoldenTools`, for the tool targets' tests.
- `TestSupport`: helpers for tests. `RepoPaths.fixtures` is `test/fixtures/` at the repository
  root, shared with the TypeScript tests.
- `DAVTestSupport`: `FakeICloud`, a fake at the DAV transport seam that records requests and answers
  from routes. The DAV, calendar and contacts tests share it. `FakeAddressBook` is an address book on
  top of it, holding the shared vCard fixtures (`Cards`). `FakeCalendarHome` is a calendar home: two
  calendars, a task list, an inbox and, when asked, a subscription, with events stored by id. Like
  the real transport, the fake refuses an answer over the request's size limit.
- `ParityRunner` (`parity-runner`) and `RecurParity` (`recur-parity`): executables the Node
  comparison runners start. They are separate products and are never in the server image.
- `RecurParityTests` runs the stored recurrence cases through `RecurParity`, so `swift test`
  needs no Node.

## ICalRecurrence

Dates, durations, time zones built from a VTIMEZONE, RRULE and the expansion of a repeating event
with its excluded dates, extra dates and overrides. It is a port of ical.js 2.2.1 and gives its
answers, right or wrong: `docs/recurrence-parity.md` lists the wrong ones and how the port is
checked against ical.js. It imports Foundation only and knows nothing of content lines: the
calendar module reads properties with `ContentLineKit` and builds `ICalEventTimes` from them.

- `ICalTime(icalendar:type:zone:)`, `ICalDuration(icalendar:)`, `ICalRecurrenceRule(icalendar:)`,
  `ICalPeriod(icalendar:zone:)` and `ICalObservance.offsetSeconds(icalendar:)` read values the way
  ical.js does, and throw where it throws.
- `ICalZone.resolve(tzid:definitions:)` picks the zone of a time as ical.js does. A TZID with no
  VTIMEZONE in the file is floating.
- `ICalSeries(master:)`, `relate(override:)`, `iterator()` and `details(for:)` stand for
  `ICAL.Event`, `relateException`, `iterator` and `getOccurrenceDetails`.
- `ICalRecurrenceRule.iterator(start:)` steps through one rule.

Every file in `Sources/ICalRecurrence`, and `Sources/RecurParity/MiniCalendar.swift`, is ported
from ical.js, carries its MPL-2.0 header and stays under that licence (`LICENSES/MPL-2.0.txt`).

## ICloudCalendar

The calendar module: the iCloud connection, subscribed feeds, plain functions over iCalendar text
that give what the TypeScript `events.ts`, `time.ts` and `freeSlots.ts` give, and event writes.

- A write is a plan and then a commit (`CalDAVCalendarWrites.swift`). Planning only reads: it finds
  the calendar, refuses one that is subscribed or read-only, reads the event with its ETag, builds
  the new `.ics` with `EventEdits` and returns a `PlannedEventWrite`. Planning the same write twice
  gives an equal plan, which is what the confirm token is bound to. Only `commit` writes: one `PUT`
  with `If-None-Match: *` for a new event, one `PUT` with `If-Match` for an update, a reply or one
  deleted occurrence, one `DELETE` with `If-Match` for a whole event. An event that changed since
  the plan is not written.
- An event with an organizer who is not the caller is an invitation: it can be answered, never
  updated or deleted. The caller's addresses are the ones iCloud gives for the principal plus
  `EventWriteOptions.myEmails`. When the caller organized an event with attendees, the plan lists
  them in `notifies`, because iCloud emails them. A new event never has attendees.
- The provider takes the product id, the clock and the maker of new UIDs, so tests fix them.

- `ICloudCalendarProvider` is what the server passes to `CalendarTools`. Each tool call gets a
  `CalDAVCalendar` with its own `DAVClient`. It sends only `PROPFIND` and `REPORT`, plus the `GET`
  of a managed attachment of one of the user's own events, which `DAVClient.download` holds to
  `*.icloud.com` (a redirect to `*.icloud-content.com` is followed without credentials). An
  attachment that is a link is never fetched, and nor is a subscribed event's stored file.
- A subscribed calendar's events come from its feed, never from iCloud. `FeedFetcher` sends no
  credentials, turns `webcal:` and `http:` into `https:`, and follows at most five redirects by
  hand. `PublicFeedTransport` resolves the host itself, refuses unless every address is public
  (`PublicAddress`, the block lists of `feed.ts`), and then connects to exactly the address it
  checked, so a second DNS answer can't swap in a private one. Answers are capped at 20 MB and 20
  seconds. The feed address holds a secret: it lives in `FeedURL`, which prints as redacted, and
  feed errors never quote it.
- A calendar that can't be read (a failing feed) is left out of a listing and named in
  `EventListing.unavailableCalendars`; the other calendars are still listed.
- `CalendarTime` reads the dates and times tools take, with the rules of `parseInstant`,
  including what JavaScript's `Date.parse` accepts.
- `EventEdits.apply` gives the `.ics` a write would save: a new event, an updated series or
  occurrence, a series without one occurrence, or a reply to an invitation. It is a port of
  `edit.ts` and touches nothing. `EventEditor` holds the calendar the way ical.js does while it
  edits (`EditComponent`: changed in place, dates read when asked for), because the result depends
  on it: a date the edit set keeps the zone it was given. `VTimeZoneBuilder` writes the VTIMEZONE
  for a zone from the system's zone data, as `vtimezone.ts` does from `Intl`.

- `EventReader.expand` lists the occurrences of one `.ics` resource in a range, with the titles of
  events it had to leave out; `expandFeed` does the same for a subscribed calendar's feed and works
  out whose feed it is. `find` and `findInFeed` describe one event or occurrence in full.
- `CalendarDocument` is the glue between `ContentLineKit` and `ICalRecurrence`: it reads each
  property the parser kept into the engine's date types, with the file's VTIMEZONEs as zones. A
  file the parser refuses is read again without the VEVENTs that broke it. That is for reading
  only: never write such a document back.
- `ZoneClock` does time zone arithmetic in milliseconds on the system's zone data, as the
  TypeScript code does on `Intl`. A TZID with no VTIMEZONE in the file is looked up there.
- `FreeSlotFinder.find` returns the free gaps inside working hours.

`Tests/ICloudCalendarTests/ParityCorpusTests.swift` holds it to the stored TypeScript answers
(`calendar.expand`, and `recur.series` through the real parser), `EventEditorTests.swift` holds the
edits to them (`calendar.edit`), and `parity-runner` answers `calendar.expand` and `calendar.edit`
for generated cases: `npm run parity -- --candidate "$BIN/parity-runner" --op calendar.edit --count
5000`.

`CalendarTools` has the six read tools (`calendar_list_calendars`, `calendar_list_events`,
`calendar_search_events`, `calendar_find_free_slots`, `calendar_get_event`,
`calendar_read_attachment`) and the four write tools (`calendar_create_event`,
`calendar_update_event`, `calendar_delete_event`, `calendar_respond_to_invitation`), which go
through `WriteContext.confirm` and nothing else. Its tests check what clients are told about them
against the TypeScript listing, and the black-box suite compares their answers, the `.ics` sent to
iCloud and the audit lines with the TypeScript server's. Known differences from TypeScript: a failing feed is not
logged, only reported in the answer, and events with the same start are ordered by Foundation's
English comparison of titles, which has not been compared with JavaScript's on unusual titles.

## DAVKit

The WebDAV client that calendar and contacts share. `DAVClient` is made per tool call with that
call's credentials and a service (`.calendar` or `.contacts`), which sets the start address, the
home-set property, the multiget report and the content type.

- Reads: `principalURL()`, `home()`, `propfind`, `report`, `multiget`, `resource(at:)` and
  `syncCollection`. A `DAVMultistatus` holds the URL that answered and, for each response, the
  properties of its `200 OK` propstats, found by local name.
- Writes: `put` and `delete`, always conditional (`DAVPrecondition`), only for a single resource
  inside the caller's own home (`DAVURL.requireResource`), and never following a redirect. The
  caller passes the words for a failed write (`DAVWriteMessages`).
- `download` is the one GET, for a managed attachment. A redirect to `*.icloud-content.com` is
  followed without credentials, and none are sent after it.
- Every request and every redirect hop is checked against `ICloudEndpoints.hostRule` before it is
  sent. The transport (`DAVTransport`) never follows a redirect; `HTTPClientTransport` is the real
  one, on AsyncHTTPClient, and tests pass a fake.
- Errors are `ICloudError` in our own words: 401 is `authenticationRejected`, 404 `notFound`, 412
  `changedSincePreview`, a write that timed out or got a 5xx `unconfirmedWrite`, anything else
  `unavailable` with a status or a code. Nothing the server or the socket said is passed on.

## ICloudContacts

`ICloudContactsProvider` makes a reader or writer for one tool call. `CardDAVContacts` is both: it
lists an address book, fetches the cards 100 at a time and matches them here (`ContactMatching`),
since iCloud ignores parts of CardDAV filters. Its one write is a conditional PUT in `commit`.

- `VCardReader` parses a card and `VCardEditor` changes one. Edits work on `ContentLine`, so every
  line an edit isn't about goes back as it was stored.
- Text is compared by its bytes (`ExactText`), because Swift's `==` calls two encodings of é equal.
- A plan to create has no id: the card's UID is chosen in `commit`, or no two plans would be equal.
- `ContactCoding.swift` is how contacts look as JSON, for the tools and the parity runner. It is why
  this module may import `JSONKit`: one shape, held to the TypeScript answers, instead of two.
- `ContactsTools` is held to the listings and answers recorded from the TypeScript server
  (`test/fixtures/mcp` and `test/fixtures/blackbox`).

## HTMLText

`PlainText` turns HTML into the text a model reads, for mail bodies and HTML attachments. It has its
own parser and layout instead of a library: they follow htmlparser2 and html-to-text, which the
TypeScript server uses, so both servers give the same text for the same mail, broken markup included.
`EntityTable.swift` is the HTML standard's list of character references.

It differs from the TypeScript server on purpose in these places:

- Elements nested more than 100 deep are read as plain text, and spans, padding and indents stop
  growing at a fixed budget. The TypeScript code runs out of stack or memory on such mail.
- A list with a `start` that isn't a number counts from 1, not `NaN`.
- A tag cut off by the end of the mail leaves nothing behind, where htmlparser2 sometimes leaves part of
  its name.

## Charsets

`TextDecoder.decode(_:charset:)` turns bytes into text by the charset label a sender gave, for mail
bodies and text attachments. It never fails: an unknown label is read as UTF-8 and bytes that mean
nothing become U+FFFD. On Linux glibc's `iconv` does the older encodings, from a fixed list of names,
because Foundation there lacks several. On a Mac it uses CoreFoundation, for development only.

## AttachmentContent

`AttachmentConverter` turns an attachment's bytes into an image or text, with the same types, limits and
messages as `src/tools/attachment/content.ts`. PDF text comes from `pdftotext`, run as a separate
program because PDFs come from strangers: it gets no environment and no open files, no arguments that
depend on the sender, 20 seconds, 512 MB of memory and 32 MB of output, and nothing is written to disk.
The tests run the real program, so install poppler (`apt install poppler-utils` or
`brew install poppler`). Line breaks in PDF text can differ from the TypeScript server, which uses pdf.js.

## ContentLineKit

Reads and writes iCalendar and vCard text. It has no date types: it hands out each value as text with
its resolved type, and `ICalRecurrence` gives dates and rules their meaning.

- `ICalComponent` is a tree of components and properties for calendar reads and edits, and for contact
  reads. It writes what ical.js writes, so an edit changes only what it sets.
- `ContentLine` is one unfolded line, for contact edits, where every line that isn't edited goes back
  exactly as it was stored.

Files ported from ical.js 2.2.1 carry its MPL-2.0 header and stay under that licence.

`Tests/Fixtures/ContentLineKit/documents.jsonl` holds what ical.js made of 300 documents, and the tests
hold the Swift code to it. `npx tsx swift/Tests/Fixtures/ContentLineKit/generate.mjs` rewrites it.

It copies ical.js's mistakes too, so that the two servers can be compared. These change what is
written when an event is edited, and are worth fixing after cutover:

- A bare date without `VALUE=DATE` (`EXDATE:20261116`) is written back as `2026-11-16T::`.
- An RRULE that ends in a semicolon gets `;=undefined` added.
- When the last parameter is a list of several quoted addresses (`MEMBER="mailto:a","mailto:b",...`) and
  the last address is short, the value is read from the colon inside it.

It differs from ical.js on purpose in three places: components nested more than 64 deep and lines with
more than 1,000 parameters are refused, because feeds come from strangers, and an escaped semicolon at
the end of a structured contact value no longer adds an empty part.
