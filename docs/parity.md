# Comparing the Swift and TypeScript servers

While both exist, the TypeScript code is the reference and these tools show where the Swift code
answers differently. Everything here is test code: none of it is in either server.

## Running it

```sh
swift build --package-path swift && BIN=$(swift build --package-path swift --show-bin-path)
npm run parity -- --candidate "$BIN/recur-parity" --op recur.rule --count 5000
npm run parity -- --candidate "$BIN/recur-parity" --case recur.rule/1/42
npm run parity -- --help
```

`recur-parity` answers the recurrence operations and `parity-runner` everything else.

A run puts the stored corpus and then `--count` generated cases to both sides and prints the cases
they answer differently. The same `--seed` always makes the same cases, and a case's id
(`<operation>/<seed>/<index>`) is enough to make it again. It exits 1 if anything differs.

`test/fixtures/parity/<operation>.jsonl` holds a smaller set with the TypeScript answers, one JSON
object per line: `{ id, op, input, tags?, expected }`. The Swift tests read it directly, so they
need no Node. `test/parity/parity.test.ts` checks the TypeScript code still gives those answers;
after a deliberate change, rebuild them with `npm run parity -- --write-corpus`.

## Line protocol

The candidate is started once, reads one JSON request per line on stdin and writes one JSON reply
per line on stdout, in order. Anything else it wants to say goes to stderr.

```
→ {"id":"x","op":"recur.rule","input":{"start":"2026-03-27","rule":"FREQ=DAILY;COUNT=2","limit":40}}
← {"id":"x","output":{"times":["2026-03-27","2026-03-28"],"end":"complete"}}
```

- An operation it doesn't have: `{"id":"x","unsupported":true}`. The run starts by asking for one
  that doesn't exist, to know the program is up.
- Answers are compared as JSON values. Key order doesn't matter, `null` and a missing key differ.
- A crash or no answer within `--timeout` counts as a difference, and the program is started again.
- ical.js on its own never finishes a rule that can't happen, such as
  `FREQ=DAILY;BYMONTH=2;BYMONTHDAY=30`. `src/tools/calendar/recurrenceLimit.ts` ends the rule after
  trying 50,000 dates for one occurrence, or 250,000 in all, and the candidate must do the same.
  A case the TypeScript side still doesn't finish is counted and not compared.

## Operations

`end` says how a list finished: `complete`; `limit`, when it reached the input's `limit` (nothing
after that was asked for); or `error`, when anything threw, while parsing or later. Whatever came
before the error is still listed. Error text is never compared.

`calendar.edit` runs as uid `NEW-1` for a create, and as `me@example.com` for a reply. `zone` is both
the zone floating times are read in and the one used when nothing else names one.

Times in `recur.*` are the wall clock in their own zone, with no zone name: `2026-03-27`, `2026-03-27T09:00:00`,
or `2026-03-27T09:00:00Z` for UTC.

| Operation         | Input                                                                                                         | Output                                                                                                                                                             |
| ----------------- | ------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `recur.rule`      | `start` (a time as above), `rule`, `limit`                                                                    | `times`, `end`. The RRULE iterator alone                                                                                                                           |
| `recur.series`    | `ics` (one master and its overrides), `limit`                                                                 | `occurrences` (`recurrenceId`, `start`, `end`, `title`), `end`                                                                                                     |
| `calendar.expand` | `ics`, `start`, `end`, `rangeTimeZone`, `displayTimeZone?`                                                    | `events`, `unreadable`: what `expandEvents` returns                                                                                                                |
| `calendar.edit`   | `change` (`create`, `update`, `cancel` or `reply`), `ics`, `fields`, `recurrenceId?`, `reply?`, `zone`, `now` | The `.ics` that would be saved, with `keptOccurrences` for an update; `refused` with the message the model sees; `missing` when there is no such event; or `error` |
| `contacts.read`   | `vcard`                                                                                                       | `contact` and `isGroup`, or `null` when it isn't a readable vCard                                                                                                  |
| `contacts.write`  | `vcard?` (none creates a card), `fields`                                                                      | `vcard`, before REV and UID are set; `refused` with the message; or `error`                                                                                        |
| `mail.html`       | `html`                                                                                                        | `text`, what the model reads, and `stripped`, the HTML without its hidden parts                                                                                    |
| `mail.tidy`       | `text`                                                                                                        | `text`                                                                                                                                                             |

## Shared fixtures

Both test suites read `test/fixtures`, byte for byte (git leaves line endings alone there).

- `ical/`, `vcard/`, `attachment/`: calendar objects, contacts and small files, as iCloud sends them.
- `mcp/`: what a client is told in each protocol: `initialize`, `server/discover` and `tools/list`,
  with the version number replaced by `<version>`. A deliberate change to a tool is stored with
  `npx vitest run test/golden.test.ts -u`.
- `tokens/`: tokens sealed with a made-up key (`sealed.json`, `confirm.json`), the hashes they are
  bound to (`hashes.json`) and changes-feed cursors (`cursors.json`), each with what must open and
  what must be refused. They stand for the tokens people already hold, so don't mint new ones to
  make a test pass. `test/tokens/mint.ts` made them.

## The whole server, over HTTP

`test/blackbox` starts a server as a process of its own and talks to it the way Claude does: both
protocols, the sign-in endpoints, tokens, limits, restarts, and every calendar and contacts tool. It is
part of `npm test`, against the TypeScript server. To run it against another one:

```sh
BLACKBOX_SERVER="$BIN/icloud-mcp" npm run blackbox
```

- iCloud is `test/blackbox/icloud.ts`, a CalDAV and CardDAV server on this machine that keeps what is
  written to it. `npx tsx test/blackbox/icloud.ts` runs it on its own, for trying a server by hand.
- The server gets the usual environment variables plus `ICLOUD_DAV_URL`, the fake's address. Only a
  debug build of the Swift server may read it. Nothing in `src/` does: `tsServer.ts` starts the
  TypeScript server with its connections redirected.
- Answers are stored in `test/fixtures/blackbox`, with new ids, current times, tokens and timings
  replaced (`normalise.ts`), including the `.ics` or `.vcf` sent to iCloud and the audit line.
  After a deliberate change, `npm run blackbox -- -u` stores the TypeScript server's new answers.
  Never use `-u` together with `BLACKBOX_SERVER`.
- `swift/scripts/blackbox.sh` runs it against the debug build of the Swift server, and so does the
  Swift workflow. The Swift server has every area. For a server that doesn't, `BLACKBOX_PENDING`
  names the missing areas or tool-name prefixes (`calendar,account`), whose tests are skipped;
  switching one on fails the suite until its name is taken out.
- There is no fake IMAP server, so mail tools and checking a password at sign-in aren't covered.
  Sign-in is tested from the authorization code on, with codes sealed by the test.

## Adding an operation

1. Write a function from input to JSON output that calls the code in `src/`, and list it in
   `test/parity/operations.ts`.
2. Write a generator in `test/parity/` and list it in `generate.ts`; add cases worth keeping
   forever to `handwritten.ts`.
3. Run `npm run parity -- --write-corpus` and add a row to the table above.
4. When the Swift code can answer it, add it to `swift/Sources/ParityRunner/Operations.swift`. An
   error thrown there comes back as `{"unexpectedError": ...}`, which counts as a difference.
