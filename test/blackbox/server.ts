import { type ChildProcess, spawn } from 'node:child_process';
import { once } from 'node:events';
import { createServer } from 'node:net';
import type { AddressInfo } from 'node:net';
import { fileURLToPath } from 'node:url';
import { fixture } from '../fixtures.js';
import type { SealedVectors } from '../tokens/vectors.js';
import type { FakeICloud } from './icloud.js';

/** The key every server under test seals its tokens with, so tokens can be made here too. */
export const TOKEN_KEY = (JSON.parse(fixture('tokens/sealed.json')) as SealedVectors).key;

/**
 * The server under test, as a process of its own. By default that is the TypeScript server; set
 * BLACKBOX_SERVER to the path of another program, such as the Swift server, to test that instead.
 * Only environment variables tell it what to do, so both are started the same way.
 */
export class ServerUnderTest {
  readonly url: string;
  readonly #child: ChildProcess;
  #output = '';

  private constructor(url: string, child: ChildProcess) {
    this.url = url;
    this.#child = child;
    child.stdout?.setEncoding('utf8').on('data', (text: string) => (this.#output += text));
    child.stderr?.setEncoding('utf8').on('data', (text: string) => (this.#output += text));
  }

  static async start(icloud: FakeICloud, env: Record<string, string> = {}) {
    const port = await freePort();
    const url = `http://127.0.0.1:${port}`;
    const program = process.env.BLACKBOX_SERVER;
    const command = program ?? process.execPath;
    const args =
      program === undefined
        ? ['--import', 'tsx', fileURLToPath(new URL('tsServer.ts', import.meta.url))]
        : [];
    const child = spawn(command, args, {
      stdio: ['ignore', 'pipe', 'pipe'],
      env: {
        PATH: process.env.PATH,
        HOME: process.env.HOME,
        HOST: '127.0.0.1',
        PORT: String(port),
        LOG_LEVEL: 'debug',
        PUBLIC_URL: url,
        OAUTH_TOKEN_KEY: TOKEN_KEY,
        ICLOUD_DAV_URL: icloud.url,
        ...env,
      },
    });
    const server = new ServerUnderTest(url, child);
    await server.#ready();
    return server;
  }

  /** Everything it has logged. */
  get output(): string {
    return this.#output;
  }

  /** The JSON log lines with this message. */
  logged(msg: string): Record<string, unknown>[] {
    return this.#output
      .split('\n')
      .filter((line) => line.startsWith('{'))
      .map((line) => JSON.parse(line) as Record<string, unknown>)
      .filter((line) => line.msg === msg);
  }

  /** Ask it to stop the way App Service does. Resolves with its exit code. */
  async stop(): Promise<number | null> {
    if (this.#child.exitCode !== null) return this.#child.exitCode;
    const exited = once(this.#child, 'exit') as Promise<[number | null]>;
    this.#child.kill('SIGTERM');
    return (await exited)[0];
  }

  async #ready(): Promise<void> {
    let failure: Error | undefined;
    this.#child.on('error', (error) => (failure = error));
    const deadline = Date.now() + 30_000;
    while (Date.now() < deadline) {
      if (failure !== undefined) throw failure;
      if (this.#child.exitCode !== null) break;
      try {
        if ((await fetch(`${this.url}/healthz`)).ok) return;
      } catch {
        // Not listening yet.
      }
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
    this.#child.kill('SIGKILL');
    throw new Error(`The server under test did not start:\n${this.#output}`);
  }
}

async function freePort(): Promise<number> {
  const probe = createServer().listen(0, '127.0.0.1');
  await once(probe, 'listening');
  const { port } = probe.address() as AddressInfo;
  await new Promise((resolve) => probe.close(resolve));
  return port;
}
