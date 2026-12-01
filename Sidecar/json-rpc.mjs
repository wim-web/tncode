import { createInterface } from "node:readline";
import { AgentError, spawnAgent } from "./agent-exec.mjs";

// Newline-delimited JSON-RPC with an agent's program over stdio: Codex app-server (which leaves out the "jsonrpc"
// field) and ACP agents such as GitHub Copilot (which send it).

function responseError(error, label) {
  const message = typeof error?.message === "string" && error.message ? error.message : `${label} rejected the request.`;
  return Object.assign(new AgentError("rpc_error", message), {
    rpcCode: Number.isSafeInteger(error?.code) ? error.code : undefined,
    data: error?.data,
  });
}

export class JsonRpcProcess {
  #options;
  #process;
  #stopped;
  #nextID = 0;
  #pending = new Map();
  #answered = new Map();

  /**
   * `onNotification(method, params)` and `onRequest(method, params)` handle what the agent sends; `onRequest` returns
   * the result, or undefined for "method not found". `onClose(error)` runs once when the connection ends.
   */
  constructor({ path, args, cwd, env, label, jsonrpc = false, onNotification, onRequest, onClose }) {
    this.#options = { path, args, cwd, env, label, jsonrpc, onNotification, onRequest, onClose };
  }

  start() {
    const { path, args, cwd, env, label } = this.#options;
    this.#process = spawnAgent(path, args, { cwd, env });
    const { child } = this.#process;
    const lines = createInterface({ input: child.stdout, crlfDelay: Infinity });
    lines.on("line", (line) => this.#read(line));
    const disconnected = () => this.#stop(new AgentError("unavailable", `${label} disconnected.`));
    for (const stream of [child, child.stdin, child.stdout, lines]) stream.on("error", disconnected);
    lines.on("close", disconnected);
    void this.#process.exited.then(disconnected);
  }

  get stopped() { return this.#stopped; }

  call(method, params, { signal, timeoutMs } = {}) {
    if (this.#stopped) return Promise.reject(this.#stopped);
    const { label } = this.#options;
    if (signal?.aborted) return Promise.reject(new AgentError("cancelled", `The ${label} request was cancelled.`));
    const id = ++this.#nextID;
    return new Promise((resolve, reject) => {
      const abort = () => this.#settle(id, new AgentError("cancelled", `The ${label} request was cancelled.`));
      const timer = timeoutMs && setTimeout(() =>
        this.#settle(id, new AgentError("timeout", `${label} did not answer ${method} in time.`)), timeoutMs);
      signal?.addEventListener("abort", abort, { once: true });
      this.#pending.set(id, {
        resolve, reject,
        cleanup() {
          clearTimeout(timer);
          signal?.removeEventListener("abort", abort);
        },
      });
      this.#write({ id, method, ...(params !== undefined && { params }) }).catch((error) => this.#settle(id, error));
    });
  }

  notify(method, params) {
    return this.#write({ method, ...(params !== undefined && { params }) });
  }

  #settle(id, error, result) {
    const pending = this.#pending.get(id);
    if (!pending) return;
    this.#pending.delete(id);
    pending.cleanup();
    if (error) pending.reject(error);
    else pending.resolve(result);
  }

  async #write(message) {
    if (this.#stopped) throw this.#stopped;
    const { label, jsonrpc } = this.#options;
    let line;
    try { line = JSON.stringify(jsonrpc ? { jsonrpc: "2.0", ...message } : message) + "\n"; }
    catch { throw new AgentError("protocol_error", `Could not encode the ${label} request.`); }
    await new Promise((resolve, reject) => this.#process.child.stdin.write(line, (error) => {
      if (error) reject(new AgentError("unavailable", `Could not write to ${label}.`));
      else resolve();
    }));
  }

  #read(line) {
    if (this.#stopped || !line.trim()) return;
    let message;
    try { message = JSON.parse(line); } catch { /* handled below */ }
    // Some agents print a banner before the protocol starts.
    if (!message || typeof message !== "object" || Array.isArray(message)) return;
    const { id, method, params, error, result } = message;
    if (typeof method === "string") {
      if (typeof id === "string" || Number.isSafeInteger(id)) {
        void this.#answer(id, method, params);
      } else {
        try { this.#options.onNotification?.(method, params); }
        catch { /* one bad notification does not end the session */ }
      }
    } else if (Object.hasOwn(message, "error") || Object.hasOwn(message, "result")) {
      this.#settle(id, error ? responseError(error, this.#options.label) : undefined, result);
    }
  }

  async #answer(id, method, params) {
    const token = {};
    this.#answered.set(id, token);
    let reply;
    try {
      const result = await this.#options.onRequest?.(method, params);
      reply = result === undefined ? { error: { code: -32601, message: "Unsupported request." } } : { result };
    } catch {
      reply = { error: { code: -32603, message: "Could not handle the request." } };
    }
    if (this.#answered.get(id) !== token) return;
    this.#answered.delete(id);
    await this.#write({ id, ...reply }).catch(() => {});
  }

  #stop(error) {
    if (this.#stopped) return;
    this.#stopped = error ?? new AgentError("closed", `The ${this.#options.label} connection was closed.`);
    this.#answered.clear();
    for (const id of [...this.#pending.keys()]) this.#settle(id, this.#stopped);
    void this.#process?.kill();
    try { this.#options.onClose?.(error); } catch { /* teardown is complete */ }
  }

  async close() {
    this.#stop();
    await this.#process?.exited;
  }
}
