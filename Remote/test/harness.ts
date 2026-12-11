import { fromCrossJSON, toJSONAsync } from "seroval";
import { mkdtempSync, readFileSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { cookieName, createGate } from "../src/host/gate";
import { createHub } from "../src/host/hub";
import type { AppEvent, Device } from "../src/shared/protocol";

// The built page behind the gate, as the app runs it, without a socket: requests go straight to the gate.

export const host = "mac.example.ts.net";
export const origin = `https://${host}`;
export const threadID = "0F8FAD5B-D9CB-469F-A165-70867728950E";

const serverFile = resolve("dist/server/server.js");
const built = readFileSync(serverFile, "utf8");

/** The address the page calls a server function at: the build names each by a hash. */
function functionID(name: string) {
  const match = new RegExp(`"([0-9a-f]{64})": \\{\\s*functionName: "${name}_createServerFn_handler"`).exec(built);
  if (!match?.[1]) throw new Error(`The build has no server function ${name}.`);
  return match[1];
}

export async function startHost({ devices = [] as Device[], requestTimeoutMs = 200 } = {}) {
  const { default: entry } = (await import(pathToFileURL(serverFile).href)) as {
    default: { fetch: (request: Request) => Promise<Response> };
  };
  let time = 1_700_000_000_000;
  const events: AppEvent[] = [];
  const hub = createHub({ emit: (event) => events.push(event), now: () => time, unwatchDelayMs: 10, requestTimeoutMs });
  /** The folder the app would make for the files devices send. */
  const uploads = realpathSync(mkdtempSync(join(tmpdir(), "tncode-remote-test-")));
  hub.handle({ type: "configure", port: 4100, hosts: [host], origins: [origin], appName: "tncode", dev: false, devices, uploads });
  const respond = createGate({ hub, app: (request) => entry.fetch(request), clientDir: resolve("dist/client") });
  return {
    hub,
    events,
    respond,
    uploads,
    advance(milliseconds: number) {
      time += milliseconds;
    },
    browser: (login: string | null = "me@example.com") => new Browser(respond, login),
    /** The events of one kind the app has heard so far. */
    heard<T extends AppEvent["type"]>(type: T) {
      return events.filter((event): event is Extract<AppEvent, { type: T }> => event.type === type);
    },
  };
}

/** A device's browser: it keeps the cookie the server sets and names the Tailscale account, as `tailscale serve` does. */
export class Browser {
  cookie: string | undefined;
  language = "en";

  constructor(private respond: (request: Request) => Promise<Response>, private login: string | null) {}

  async request(path: string, init: { method?: string; headers?: HeadersInit; body?: string | Uint8Array<ArrayBuffer> } = {}) {
    const headers = new Headers(init.headers);
    headers.set("host", host);
    headers.set("accept-language", this.language);
    headers.set("user-agent", "Mozilla/5.0 (iPhone; CPU iPhone OS 26_2 like Mac OS X)");
    if (this.login) headers.set("tailscale-user-login", this.login);
    if (this.cookie) headers.set("cookie", `${cookieName}=${this.cookie}`);
    const response = await this.respond(new Request(`http://${host}${path}`, { ...init, headers }));
    for (const line of response.headers.getSetCookie()) {
      const [pair = ""] = line.split(";");
      if (!pair.startsWith(`${cookieName}=`)) continue;
      this.cookie = /Max-Age=0\b/.test(line) ? undefined : pair.slice(cookieName.length + 1);
    }
    return response;
  }

  /**
   * Calls a server function the way the page's own code does (TanStack Start's serverFnFetcher): the arguments in
   * seroval's JSON, in the body of a POST or the query of a GET. Rejects with the response when the server refuses.
   */
  async call<T>(name: string, method: "GET" | "POST", data?: unknown, headers: Record<string, string> = {}): Promise<T> {
    const payload = data === undefined ? undefined : JSON.stringify(await toJSONAsync({ data }));
    let url = `/_serverFn/${functionID(name)}`;
    if (method === "GET" && payload !== undefined) url += `?payload=${encodeURIComponent(payload)}`;
    const response = await this.request(url, {
      method,
      headers: { "x-tsr-serverfn": "true", accept: "application/json", origin, "sec-fetch-site": "same-origin",
        ...(method === "POST" && payload !== undefined ? { "content-type": "application/json" } : {}), ...headers },
      body: method === "POST" ? payload : undefined,
    });
    if (!response.ok) throw response;
    const answer = fromCrossJSON(await response.json(), { refs: new Map() }) as { result: T; error?: unknown };
    if (answer.error) throw answer.error;
    return answer.result;
  }

  /** Opens the event stream and reads it an event at a time. */
  async events(thread?: string) {
    const response = await this.request(thread ? `/api/events?thread=${thread}` : "/api/events", {
      headers: { "sec-fetch-site": "same-origin" },
    });
    if (!response.ok || !response.body) return { response, next: async () => null, close: async () => {} };
    const reader = response.body.getReader();
    const decoder = new TextDecoder();
    let buffered = "";
    return {
      response,
      /** The next named event, or null once the server ended the stream. */
      async next(): Promise<{ event: string; data: unknown } | null> {
        for (;;) {
          const end = buffered.indexOf("\n\n");
          if (end >= 0) {
            const block = buffered.slice(0, end);
            buffered = buffered.slice(end + 2);
            const event = /^event: (.*)$/m.exec(block)?.[1];
            const data = /^data: (.*)$/m.exec(block)?.[1];
            if (event) return { event, data: data ? JSON.parse(data) : undefined };
            continue;
          }
          const { done, value } = await reader.read().catch(() => ({ done: true, value: undefined }));
          if (done) return null;
          buffered += decoder.decode(value, { stream: true });
        }
      },
      close: () => reader.cancel(),
    };
  }

  /** Sends a file ahead of its message, as the composer does when one is chosen. */
  upload(bytes: Uint8Array<ArrayBuffer> | string, headers: Record<string, string> = {}) {
    return this.request("/api/upload", { method: "POST", body: typeof bytes === "string" ? new TextEncoder().encode(bytes) : bytes,
      headers: { origin, "sec-fetch-site": "same-origin", "content-type": "application/octet-stream", ...headers } });
  }
}

/** Pairs a browser through the page's own call and returns the device the app heard of. */
export async function pair(server: Awaited<ReturnType<typeof startHost>>, browser: Browser) {
  server.hub.handle({ type: "pairing", code: "12345678", expiresAt: 1_700_000_300_000 });
  await browser.call("pairDevice", "POST", { code: "1234 5678" });
  const device = server.heard("paired").at(-1)?.device;
  if (!device) throw new Error("Pairing did not reach the app.");
  return device;
}
