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

The default suite lists the tools (fails if any isn't `readOnlyHint: true`), then calls
`mail_list_folders`, `mail_search_messages`, reads the newest unread INBOX message and checks it
is **still unread** afterwards, then `calendar_list_calendars` and `calendar_list_events` for the
next 7 days. It exits non-zero if any call returns `isError` or a check fails.

## Reading the results

- `iCloud rejected the Apple ID or app-specific password`: wrong or revoked app password. Repeated
  failures trip the per-IP rate limit (`429`), so restart the dev server to reset it rather than
  retrying in a loop.
- `403 This Apple ID is not allowed`: `ALLOWED_APPLE_IDS` is set and doesn't include it.
- `read-only check FAILED`: a regression in the read-only guarantee. Treat as a blocker; the
  message has been marked read in the real mailbox, so tell the person which UID.
- Also check the server log: it must not contain the password, the Authorization header or the
  Apple ID.

## Reporting

Output holds real mail and calendar content. Report pass/fail per tool and any errors, but don't
quote subjects, senders, bodies or event details in PRs, commits, issues or project memory.
