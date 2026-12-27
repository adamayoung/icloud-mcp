# Swift port

The Swift port of the server, built beside the TypeScript code in `src/`. The TypeScript server is
the one in production until cutover; nothing in this folder is deployed, and a merge that only
touches `swift/` does not run the deploy.

```sh
cd swift
scripts/check.sh     # format lint, build with warnings as errors, tests. THE gate for swift/
swift build
swift test
swift format --in-place --recursive --configuration .swift-format Package.swift Sources Tests
```

Swift 6.4.4, language mode 6. CI (`.github/workflows/swift.yml`) runs `scripts/check.sh` in the
`swift:6.4.4-noble` image. `Package.swift` opens in Xcode as it is.

## Modules

A target may import from any layer below it and never from its own layer or above. The exception
is inside the MCP layer, where the tool targets use `MCPToolKit`.

| Layer            | Targets                                                                                    | Rule                                                                  |
| ---------------- | ------------------------------------------------------------------------------------------ | --------------------------------------------------------------------- |
| HTTP edge        | `App`                                                                                      | The only target that imports the HTTP framework                       |
| MCP and sign-in  | `MailTools`, `CalendarTools`, `ContactsTools`, `AccountTools`, `MCPToolKit`, `OAuthServer` | No HTTP framework. `OAuthServer` sees no iCloud module and no MCP SDK |
| iCloud modules   | `ICloudMail`, `ICloudCalendar`, `ICloudContacts`, `AttachmentContent`                      | No MCP, no HTTP server, no knowledge of each other                    |
| Shared libraries | `ICloudCore`, `DAVKit`, `ContentLineKit`, `ICalRecurrence`, `ServerSupport`                | `ICalRecurrence` imports Foundation only                              |

Every target has its own test target, `<Target>Tests`.

The boundaries are held twice: by the dependencies in `Package.swift`, and by
`Tests/BoundaryTests`, which reads the imports of every source file and fails when a target
imports something its row does not allow. SwiftPM alone lets an undeclared import through when the
module happens to be built, so the test is the one to trust. It also fails on `print(` in server
code. To change a boundary, change `Package.swift` and the table in the test together, and say why
in the PR.

## Test-only targets

- `TestSupport`: helpers for tests. `RepoPaths.fixtures` is `test/fixtures/` at the repository
  root, shared with the TypeScript tests.
- `ParityRunner` (`parity-runner`) and `RecurParity` (`recur-parity`): executables the Node
  comparison runners start. They are separate products and are never in the server image.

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
