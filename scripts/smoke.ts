/**
 * Smoke test a running icloud-mcp server against a real iCloud account.
 *
 *   ICLOUD_APPLE_ID=you@icloud.com ICLOUD_APP_PASSWORD=xxxx-xxxx-xxxx-xxxx npm run smoke
 *   npm run smoke -- mail_search_messages '{"limit":3}'      # call one tool
 *
 * The default suite changes nothing: write tools are only ever called without a confirmToken.
 * MCP_URL defaults to http://127.0.0.1:3000/mcp. The credentials are read from the environment and
 * sent as HTTP Basic auth; this script never prints them. Output contains real mail and calendar
 * data, so don't paste it into commits, PRs or issues.
 */
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';

const out = (line = '') => process.stdout.write(`${line}\n`);
const fail = (message: string): never => {
  process.stderr.write(`smoke: ${message}\n`);
  process.exit(1);
};

const appleId = process.env.ICLOUD_APPLE_ID ?? '';
const appPassword = process.env.ICLOUD_APP_PASSWORD ?? '';
if (appleId === '' || appPassword === '') {
  fail('set ICLOUD_APPLE_ID and ICLOUD_APP_PASSWORD (an app-specific password)');
}
const url = new URL(process.env.MCP_URL ?? 'http://127.0.0.1:3000/mcp');
const authorization = `Basic ${Buffer.from(`${appleId}:${appPassword}`).toString('base64')}`;

type CallResult = Awaited<ReturnType<Client['callTool']>>;

const textOf = (result: CallResult) =>
  (result.content as { type: string; text?: string }[])
    .map((part) => part.text ?? `[${part.type}]`)
    .join('\n');

const clip = (text: string, max = 1500) =>
  text.length > max ? `${text.slice(0, max)}\n… (${text.length - max} more chars)` : text;

let failures = 0;

async function call(client: Client, name: string, args: Record<string, unknown> = {}) {
  const result = await client.callTool({ name, arguments: args });
  const ok = result.isError !== true;
  if (!ok) failures += 1;
  out(`\n## ${name} ${JSON.stringify(args)} -> ${ok ? 'ok' : 'ERROR'}`);
  out(clip(textOf(result)));
  return { ok, data: result.structuredContent as Record<string, unknown> | undefined };
}

function isoDay(offsetDays: number): string {
  return new Date(Date.now() + offsetDays * 86_400_000).toISOString().slice(0, 10);
}

interface Summary {
  uid: number;
  seen: boolean;
}

/**
 * Read an unread message and check it is still unread afterwards (reads must never set \Seen), then
 * check that a write tool's preview call doesn't change it either.
 */
async function checkReadDoesNotMarkSeen(client: Client) {
  const unread = await call(client, 'mail_search_messages', { unreadOnly: true, limit: 1 });
  if (!unread.ok) {
    out('\n(skipped read-only check: the unread search failed)');
    return;
  }
  const target = (unread.data?.messages as Summary[] | undefined)?.[0];
  if (target === undefined) {
    out('\n(skipped read-only check: no unread message in INBOX)');
    return;
  }
  await call(client, 'mail_read_message', { folder: 'INBOX', uid: target.uid, maxBodyChars: 300 });
  if (await isUnread(client, target.uid)) {
    out(`\nread-only check: UID ${target.uid} is still unread after mail_read_message ✓`);
  } else {
    failures += 1;
    out(`\nread-only check FAILED: UID ${target.uid} was marked as read by mail_read_message`);
    return;
  }

  // A write tool called without confirmToken must only preview. No token is sent here, ever.
  const preview = await call(client, 'mail_mark_read', { folder: 'INBOX', uid: target.uid });
  const status = preview.data?.status;
  if (status === 'preview' && (await isUnread(client, target.uid))) {
    out(`\npreview check: mail_mark_read without confirmToken left UID ${target.uid} unread ✓`);
  } else {
    failures += 1;
    out(
      `\npreview check FAILED: mail_mark_read without confirmToken returned status ` +
        `${String(status)} or marked UID ${target.uid} as read`,
    );
  }
}

async function isUnread(client: Client, uid: number): Promise<boolean> {
  const after = await call(client, 'mail_search_messages', { unreadOnly: true, limit: 100 });
  return (after.data?.messages as Summary[] | undefined)?.some((m) => m.uid === uid) === true;
}

async function main() {
  const client = new Client({ name: 'icloud-mcp-smoke', version: '0.0.0' });
  const transport = new StreamableHTTPClientTransport(url, {
    requestInit: { headers: { Authorization: authorization } },
  });
  await client.connect(transport);

  try {
    const [tool, rawArgs] = process.argv.slice(2);
    if (tool !== undefined) {
      let args: Record<string, unknown> = {};
      try {
        args = rawArgs === undefined ? {} : (JSON.parse(rawArgs) as Record<string, unknown>);
      } catch {
        fail(`arguments must be a JSON object, got: ${rawArgs}`);
      }
      await call(client, tool, args);
      return;
    }

    const { tools } = await client.listTools();
    out(`server at ${url.origin} exposes ${tools.length} tools:`);
    for (const t of tools) {
      // Every tool is a read, or a write that previews first (takes a confirmToken).
      const kind =
        t.annotations?.readOnlyHint === true
          ? 'read-only'
          : t.inputSchema.properties?.confirmToken !== undefined
            ? 'write, preview first'
            : 'WRITE WITHOUT confirmToken';
      if (kind === 'WRITE WITHOUT confirmToken') failures += 1;
      out(`  ${t.name} (${kind})`);
    }

    await call(client, 'mail_list_folders');
    await call(client, 'mail_search_messages', { limit: 3 });
    await call(client, 'mail_list_unread', { limit: 3 });
    await checkReadDoesNotMarkSeen(client);
    await call(client, 'calendar_list_calendars');
    await call(client, 'calendar_list_events', { start: isoDay(0), end: isoDay(7), limit: 10 });
    await call(client, 'calendar_search_events', {
      query: 'a',
      start: isoDay(0),
      end: isoDay(30),
      limit: 5,
    });
    await call(client, 'calendar_find_free_slots', {
      start: isoDay(0),
      end: isoDay(7),
      durationMinutes: 30,
      timeZone: Intl.DateTimeFormat().resolvedOptions().timeZone,
      limit: 10,
    });
    await call(client, 'contacts_search_contacts', { query: 'a', limit: 3 });
  } finally {
    await client.close();
  }

  out(failures === 0 ? '\nsmoke: all checks passed' : `\nsmoke: ${failures} check(s) failed`);
  if (failures > 0) process.exitCode = 1;
}

main().catch((error: unknown) => {
  fail(error instanceof Error ? error.message : String(error));
});
