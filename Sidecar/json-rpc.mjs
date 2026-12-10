import { createInterface } from "node:readline";
import { AgentError, spawnAgent } from "./agent-exec.mjs";

// JSON-RPC over stdio: Codex and ACP use lines. The Copilot SDK uses Content-Length headers.

function responseError(error, label) {
  const message = typeof error?.message === "string" && error.message ? error.message : `${label} rejected the request.`;
  return Object.assign(new AgentError("rpc_error", message), {
    rpcCode: Number.isSafeInteger(error?.code) ? error.code : undefined,
    data: error?.data,
  });
}

async function readFrames(stdout, onMessage) {
  let buffer = Buffer.alloc(0);
  for await (const chunk of stdout) {
    buffer = Buffer.concat([buffer, chunk]);
    while (buffer.length) {
      const end = buffer.indexOf("\r\n\r\n");
      if (end < 0 && buffer.length <= 8192) break;
      if (end < 0 || end > 8192) throw new Error("Invalid JSON-RPC header");
      const length = buffer.toString("ascii", 0, end).match(/^Content-Length: *(\d+)\r?$/im);
      const bytes = Number(length?.[1]);
      if (!Number.isSafeInteger(bytes) || bytes > 256 * 1024) throw new Error("Invalid JSON-RPC frame length");
      const start = end + 4;
      if (buffer.length < start + bytes) break;
      onMessage(buffer.toString("utf8", start, start + bytes));
      buffer = buffer.subarray(start + bytes);
    }
  }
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
  constructor({ path, args, cwd, env, label, jsonrpc = false, contentLength = false, onNotification, onRequest, onClose }) {
    this.#options = { path, args, cwd, env, label, jsonrpc, contentLength, onNotification, onRequest, onClose };
  }

  start() {
    const { path, args, cwd, env, label } = this.#options;
    this.#process = spawnAgent(path, args, { cwd, env });
    const { child } = this.#process;
    const disconnected = () => this.#stop(new AgentError("unavailable", `${label} disconnected.`));
    for (const stream of [child, child.stdin, child.stdout]) stream.on("error", disconnected);
    if (this.#options.contentLength) {
      void readFrames(child.stdout, (text) => this.#read(text)).then(disconnected, disconnected);
    } else {
      const lines = createInterface({ input: child.stdout, crlfDelay: Infinity });
      lines.on("line", (line) => this.#read(line));
      lines.on("error", disconnected);
      lines.on("close", disconnected);
    }
    void this.#process.exited.then(disconnected);
  }

  get stopped() { return this.#stopped; }

  call(method, params, { signal, timeoutMs, onResult } = {}) {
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
        resolve, reject, onResult,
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
    if (error) return pending.reject(error);
    try {
      // A response and the notifications that follow it may arrive in the same stdout chunk.
      pending.onResult?.(result);
      pending.resolve(result);
    } catch (error) {
      pending.reject(error);
    }
  }

  async #write(message) {
    if (this.#stopped) throw this.#stopped;
    const { label, jsonrpc } = this.#options;
    let line;
    try {
      const body = JSON.stringify(jsonrpc ? { jsonrpc: "2.0", ...message } : message);
      line = this.#options.contentLength ? `Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}` : body + "\n";
    }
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
