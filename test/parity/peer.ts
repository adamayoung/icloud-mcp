import { spawn, type ChildProcess } from 'node:child_process';
import { createInterface } from 'node:readline';
import type { ParityCase, ParityReply } from './protocol.js';

/** A reply, or why there isn't one. */
export type Outcome =
  | { kind: 'output'; output: unknown }
  | { kind: 'unsupported' }
  /** No answer in time, e.g. a rule that loops forever. */
  | { kind: 'timeout' }
  /** The process ended or wrote something that isn't a reply. */
  | { kind: 'crash'; detail: string };

/**
 * One side of a differential run: a child process answering one case at a time. After a timeout or
 * a crash it is started again for the next case.
 */
export class Peer {
  readonly #command: string;
  readonly #args: readonly string[];
  readonly #timeoutMs: number;
  #child: ChildProcess | undefined;
  #settle: ((outcome: Outcome, id?: string) => void) | undefined;

  constructor(command: readonly [string, ...string[]], timeoutMs: number) {
    [this.#command, ...this.#args] = command;
    this.#timeoutMs = timeoutMs;
  }

  /** Start the process and wait until it answers, so start-up time isn't charged to a case. */
  async warmUp(): Promise<void> {
    const outcome = await this.#ask({ id: 'warm-up', op: 'warm-up', input: {} }, 60_000);
    if (outcome.kind !== 'unsupported') {
      throw new Error(
        `${this.#command} must answer an unknown operation with "unsupported", got ${JSON.stringify(outcome)}`,
      );
    }
  }

  async ask(request: ParityCase): Promise<Outcome> {
    if (this.#child === undefined) await this.warmUp();
    return this.#ask(request, this.#timeoutMs);
  }

  stop(): void {
    this.#child?.kill('SIGKILL');
    this.#child = undefined;
  }

  #ask({ id, op, input }: ParityCase, timeoutMs: number): Promise<Outcome> {
    const child = (this.#child ??= this.#start());
    return new Promise((resolve) => {
      const finish = (outcome: Outcome) => {
        clearTimeout(timer);
        this.#settle = undefined;
        if (outcome.kind === 'timeout' || outcome.kind === 'crash') this.stop();
        resolve(outcome);
      };
      const timer = setTimeout(() => finish({ kind: 'timeout' }), timeoutMs);
      this.#settle = (outcome, replyId) =>
        finish(
          replyId === undefined || replyId === id
            ? outcome
            : { kind: 'crash', detail: `replied to ${replyId} instead of ${id}` },
        );
      child.stdin?.write(`${JSON.stringify({ id, op, input })}\n`);
    });
  }

  #start(): ChildProcess {
    const child = spawn(this.#command, this.#args, { stdio: ['pipe', 'pipe', 'inherit'] });
    // A process that has been replaced must not settle the case its successor is answering.
    const settle = (outcome: Outcome, id?: string) => {
      if (this.#child === child) this.#settle?.(outcome, id);
    };
    child.on('error', (error) => settle({ kind: 'crash', detail: error.message }));
    child.on('exit', (code, signal) =>
      settle({ kind: 'crash', detail: `exited with ${signal ?? code}` }),
    );
    // A write to a process that has just died; its exit is what gets reported.
    child.stdin.on('error', () => undefined);
    createInterface({ input: child.stdout }).on('line', (line) => {
      let reply: ParityReply;
      try {
        reply = JSON.parse(line) as ParityReply;
      } catch {
        settle({ kind: 'crash', detail: `not JSON: ${line.slice(0, 200)}` });
        return;
      }
      if ('output' in reply) settle({ kind: 'output', output: reply.output }, reply.id);
      else if ('unsupported' in reply) settle({ kind: 'unsupported' }, reply.id);
      else settle({ kind: 'crash', detail: `not a reply: ${line.slice(0, 200)}` });
    });
    return child;
  }
}
