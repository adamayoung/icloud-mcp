---
name: icloud-smoke-test
description: Run icloud-mcp locally and smoke-test its tools against a real iCloud account (npm run smoke), including the check that reading mail never marks it as read.
---

# Smoke test against real iCloud

Unit tests use fakes only. This runs the real server against real iCloud to catch what fakes
can't: iCloud's IMAP/CalDAV quirks, redirects, auth, and the guarantee that reading mail never
marks it as read.

## Where it can run

It needs outbound access to `imap.mail.me.com:993` and `*.icloud.com:443`. Cloud sessions usually
can't resolve those, so run it on the developer's own machine (a Remote Control session or a local terminal). If
DNS fails (`ENOTFOUND imap.mail.me.com`), that's the network, not the code: say so and stop.

## Credentials

- Use an **app-specific password** from account.apple.com, never the Apple ID password.
- The person supplies them as `ICLOUD_APPLE_ID` and `ICLOUD_APP_PASSWORD` in their own shell.
  Never ask them to paste the password into chat, and never write it to a file, a commit, memory
  or a log. Don't echo the env vars or the Basic header.

## Steps

```sh
npm ci
PORT=3000 LOG_LEVEL=info npm run dev        # terminal 1 (or: npm run build && npm start)
curl -s localhost:3000/healthz              # {"status":"ok",...}

# terminal 2, with ICLOUD_APPLE_ID / ICLOUD_APP_PASSWORD exported
npm run smoke                                # default suite
npm run smoke -- mail_read_message '{"folder":"INBOX","uid":123,"maxBodyChars":500}'
MCP_URL=https://host.example/mcp npm run smoke   # a deployed server instead of localhost
```

The default suite changes nothing in the account. It:

1. Lists the tools and checks their annotations: every tool must be either read-only
   (`readOnlyHint: true`) or a write tool with a `confirmToken` input. Anything else fails.
2. Calls the mail read tools, reads the newest unread INBOX message and checks it is **still
   unread** afterwards.
3. Calls `mail_mark_read` on that message **without** a confirmToken and checks the result is a
   `preview` and the message is still unread (the preview step must never write).
4. Calls the calendar read tools (calendars, next 7 days of events, search, free slots) and
   `contacts_search_contacts`.

It exits non-zero if any call returns `isError` or a check fails.

### Testing a write for real

Only with the account owner's go-ahead, and on a harmless item (a test event, your own draft):

```sh
npm run smoke -- calendar_create_event '{"calendarId":"…","title":"smoke test",…}'
# check the preview, then repeat with the same JSON plus "confirmToken":"<token from preview>"
```

Undo it afterwards with the matching write tool (delete the test event, delete the draft), again
through preview then commit. Never smoke-test sending, bulk changes or anything irreversible:
the server can't do them, and a test that tries is a bug report.

## Reading the results

- `iCloud rejected the Apple ID or app-specific password`: wrong or revoked app password. Repeated
  failures trip the per-IP rate limit (`429`), so restart the dev server to reset it rather than
  retrying in a loop.
- `403 This Apple ID is not allowed`: `ALLOWED_APPLE_IDS` is set and doesn't include it.
- `preview check FAILED`: a write tool changed something without a confirmToken. Blocker, same
  as below.
- `read-only check FAILED`: a regression in the read-only guarantee. Treat as a blocker; the
  message has been marked read in the real mailbox, so tell the person which UID.
- Also check the server log: it must not contain the password, the Authorization header or the
  Apple ID.

## Reporting

Output holds real mail and calendar content. Report pass/fail per tool and any errors, but don't
quote subjects, senders, bodies or event details in PRs, commits, issues or project memory.
