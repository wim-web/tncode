import { createHash, randomBytes, randomUUID, timingSafeEqual } from "node:crypto";
import { closeSync, createReadStream, fstatSync, openSync, rmSync } from "node:fs";
import { join } from "node:path";
import { Readable } from "node:stream";
import {
  threadIDPattern,
  type AccountLimits,
  type AppCommand,
  type AppEvent,
  type AppRequest,
  type Device,
  type ImageRequest,
  type Message,
  type Outcome,
  type PreviewRequest,
  type ThreadList,
  type ThreadState,
  type ThreadUpdate,
} from "../shared/protocol";
import { createUploads } from "./uploads";

// What the server keeps while it runs: the paired devices, the open pairing, the threads the app sent, and the
// pages listening. The app (RemoteAccess.swift) owns the devices and feeds the threads; nothing here outlives the
// process.

const maxClients = 32;
const maxClientsPerDevice = 8;
const maxPairingFailures = 5;
/** A named event, so the page can tell a stream that went quiet from one that is only idle. */
const keepAliveMs = 15_000;
/** A device that stopped reading has every later event kept in memory for it: it is dropped instead. */
const maxStallMs = 30_000;
const maxBufferedBytes = 32 * 1024 * 1024;
const streamHighWaterMark = 64 * 1024;
/** A page that reloads, or an event stream that reconnects, keeps its thread watched. */
const defaultUnwatchDelayMs = 5_000;
const seenIntervalMs = 60_000;
/** How long the app has to answer a send, a stop or an approval. */
const defaultRequestTimeoutMs = 15_000;
/** Reading the files of a message, or making a new thread's worktree, takes the app longer. */
export const slowRequestFactor = 8;
/**
 * A message is on its way on the Mac for as long as the Mac works on it, whether or not its page still waits: a
 * worktree that starts from the remote fetches first. After this long without an answer it is given up.
 */
export const patientRequestFactor = 40;
/** How long the answer to a message is kept for a page that asks again, and how many are. */
const deliveryMemoryMs = 10 * 60 * 1000;
const maxDeliveries = 200;
const maxFileRequests = 32;
const maxImageBytes = 68 * 1024 * 1024;
const maxPreviewBytes = 8 * 1024 * 1024;

export interface HubConfig {
  appName: string;
  dev: boolean;
  /** The addresses the page is opened at, as a browser names its origin. */
  origins: Set<string>;
  /** The Host values requests arrive with. */
  hosts: Set<string>;
  /** The folder files from devices are kept in until their message is sent. */
  uploads: string | null;
}

export type PairOutcome =
  | { ok: true; token: string; device: Device }
  | { ok: false; error: "closed" }
  | { ok: false; error: "code"; remaining: number };

export type StreamOutcome = { ok: true; body: ReadableStream<Uint8Array> } | { ok: false; error: "busy" | "thread" };

interface Client {
  device: Device;
  threadID: string | null;
  controller: ReadableStreamDefaultController<Uint8Array>;
  keepAlive: ReturnType<typeof setInterval>;
  stalledAt: number | null;
}

interface Watched {
  clients: Set<Client>;
  state: { messages: Message[]; partial: string; fields: ThreadState } | null;
  timer: ReturnType<typeof setTimeout> | null;
}

type FileRequest = ImageRequest | PreviewRequest;

type FileOutcome =
  | { ok: true; body: ReadableStream<Uint8Array>; length: number }
  | { ok: false; status: 401 | 404 | 429 | 503 | 504 };

export interface HubOptions {
  emit: (event: AppEvent) => void;
  now?: () => number;
  unwatchDelayMs?: number;
  requestTimeoutMs?: number;
}

export type Hub = ReturnType<typeof createHub>;

const sha256 = (text: string) => createHash("sha256").update(text).digest("hex");
const encoder = new TextEncoder();

/** The token a device keeps in its cookie, and the hash the app saves for it. */
export function newDeviceToken() {
  const token = randomBytes(32).toString("base64url");
  return { token, tokenHash: sha256(token) };
}

/** The name Settings lists the device under: what its browser says it is, and never text the device chose. */
export function deviceName(userAgent: string | null | undefined) {
  const names: [RegExp, string][] = [[/iPhone/, "iPhone"], [/iPad/, "iPad"], [/Android/, "Android"],
    [/Macintosh/, "Mac"], [/Windows/, "Windows"], [/Linux/, "Linux"]];
  for (const [pattern, name] of names) if (pattern.test(userAgent ?? "")) return name;
  return "Browser";
}

export function createHub({ emit, now = Date.now, unwatchDelayMs = defaultUnwatchDelayMs,
  requestTimeoutMs = defaultRequestTimeoutMs }: HubOptions) {
  let config: HubConfig | null = null;
  /** By token hash. */
  const devices = new Map<string, Device>();
  const lastSeen = new Map<string, number>();
  let pairing: { code: string; expiresAt: number; failures: number } | null = null;
  let threadList: ThreadList | null = null;
  let limits: AccountLimits[] | null = null;
  const uploads = createUploads({ directory: () => config?.uploads ?? null, now });
  const watched = new Map<string, Watched>();
  const clients = new Set<Client>();
  let reportedClients = 0;
  let activeFiles = 0;
  const requests = new Map<string, { settle: (outcome: Outcome) => void; timer: ReturnType<typeof setTimeout> }>();
  /** The messages asked for by key: still on their way, or delivered at `settledAt`. */
  const deliveries = new Map<string, { outcome: Promise<Outcome>; settledAt: number | null }>();

  // MARK: Devices and pairing

  /** The paired device a request comes from: its cookie's token, sent from the Tailscale account it paired from. */
  function authenticate(login: string, token: string | undefined): Device | undefined {
    const found = token ? devices.get(sha256(token)) : undefined;
    if (!found || found.login.toLowerCase() !== login.toLowerCase()) return undefined;
    const time = now();
    if (time - (lastSeen.get(found.id) ?? -Infinity) >= seenIntervalMs) {
      lastSeen.set(found.id, time);
      emit({ type: "seen", id: found.id });
    }
    return found;
  }

  function pairingOpen() {
    if (pairing && now() >= pairing.expiresAt) pairing = null;
    return pairing !== null;
  }

  function pair(login: string, code: string, userAgent: string | null): PairOutcome {
    if (!pairingOpen() || !pairing) return { ok: false, error: "closed" };
    const given = Buffer.from(code.replace(/\D/g, ""));
    const expected = Buffer.from(pairing.code);
    if (given.length !== expected.length || !timingSafeEqual(given, expected)) {
      pairing.failures += 1;
      const remaining = maxPairingFailures - pairing.failures;
      if (remaining <= 0) {
        pairing = null;
        emit({ type: "pairingEnded", reason: "attempts" });
      }
      return { ok: false, error: "code", remaining: Math.max(0, remaining) };
    }
    pairing = null;
    const { token, tokenHash } = newDeviceToken();
    const device: Device = { id: randomUUID(), tokenHash, login, name: deviceName(userAgent) };
    devices.set(tokenHash, device);
    emit({ type: "paired", device });
    emit({ type: "pairingEnded", reason: "used" });
    return { ok: true, token, device };
  }

  /** The device disconnected itself. */
  function unpair(device: Device) {
    forget(device.id);
    emit({ type: "unpaired", id: device.id });
  }

  function forget(id: string) {
    for (const [hash, device] of devices) if (device.id === id) devices.delete(hash);
    lastSeen.delete(id);
    uploads.forget(id);
    for (const client of [...clients]) {
      if (client.device.id !== id) continue;
      // What waits for a device that stopped reading is not sent to it after all.
      const behind = client.stalledAt !== null || (client.controller.desiredSize ?? 0) <= 0;
      if (!behind) write(client, "gone", {});
      drop(client);
      if (behind) client.controller.error(new Error("revoked"));
      else client.controller.close();
    }
  }

  // MARK: Event streams

  /** A page's event stream: the thread list, and one thread's conversation when the page shows one. */
  function openStream(device: Device, thread: string | null): StreamOutcome {
    let own = 0;
    for (const client of clients) if (client.device.id === device.id) own += 1;
    if (clients.size >= maxClients || own >= maxClientsPerDevice) return { ok: false, error: "busy" };
    if (thread !== null && !threadIDPattern.test(thread)) return { ok: false, error: "thread" };
    let client: Client | undefined;
    const body = new ReadableStream<Uint8Array>({
      start(controller) {
        const opened: Client = { device, threadID: thread?.toUpperCase() ?? null, controller, stalledAt: null,
          keepAlive: setInterval(() => write(opened, "ping", {}), keepAliveMs) };
        opened.keepAlive.unref?.();
        client = opened;
        clients.add(opened);
        writeText(opened, "retry: 2000\n\n");
        if (threadList) write(opened, "threads", threadList);
        if (limits) write(opened, "limits", limits);
        if (opened.threadID) watch(opened);
        reportClients();
      },
      cancel() {
        if (client) drop(client);
      },
    }, new ByteLengthQueuingStrategy({ highWaterMark: streamHighWaterMark }));
    return { ok: true, body };
  }

  /** Ends what the server keeps for a stream. The stream itself is closed by whoever calls this. */
  function drop(client: Client) {
    if (!clients.delete(client)) return;
    clearInterval(client.keepAlive);
    if (client.threadID) unwatch(client);
    reportClients();
  }

  function write(client: Client, event: string, data: unknown) {
    writeText(client, `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
  }

  function writeText(client: Client, text: string) {
    if (!clients.has(client)) return;
    const waiting = streamHighWaterMark - (client.controller.desiredSize ?? 0);
    if (waiting > maxBufferedBytes || (client.stalledAt !== null && now() - client.stalledAt > maxStallMs)) {
      drop(client);
      client.controller.error(new Error("stalled"));
      return;
    }
    client.controller.enqueue(encoder.encode(text));
    if ((client.controller.desiredSize ?? 0) > 0) client.stalledAt = null;
    else if (client.stalledAt === null) client.stalledAt = now();
  }

  function reportClients() {
    if (clients.size === reportedClients) return;
    reportedClients = clients.size;
    emit({ type: "clients", count: reportedClients });
  }

  function watch(client: Client) {
    const id = client.threadID;
    if (!id) return;
    let entry = watched.get(id);
    if (!entry) {
      entry = { clients: new Set(), state: null, timer: null };
      watched.set(id, entry);
      emit({ type: "watch", threadID: id });
    }
    if (entry.timer) clearTimeout(entry.timer);
    entry.timer = null;
    entry.clients.add(client);
    if (entry.state) {
      write(client, "thread", { ...entry.state.fields, from: 0, messages: entry.state.messages, partialFrom: 0,
        partial: entry.state.partial } satisfies ThreadUpdate);
    }
  }

  function unwatch(client: Client) {
    const id = client.threadID;
    const entry = id ? watched.get(id) : undefined;
    if (!id || !entry) return;
    entry.clients.delete(client);
    if (entry.clients.size > 0 || entry.timer) return;
    entry.timer = setTimeout(() => {
      watched.delete(id);
      emit({ type: "unwatch", threadID: id });
    }, unwatchDelayMs);
    entry.timer.unref?.();
  }

  /**
   * The app sends what changed since its last message: the messages from `from` on and the reply's text from
   * `partialFrom` on. Anything that does not continue what this server holds asks for the whole thread again.
   */
  function updateThread(command: { threadID: string } & Partial<ThreadUpdate>) {
    const { threadID, from = 0, messages = [], partialFrom = 0, partial = "", ...rest } = command;
    const entry = watched.get(threadID);
    if (!entry) return;
    const fields: ThreadState = { ...rest, phase: rest.phase ?? "ready" };
    delete (fields as { type?: string }).type;
    const state = entry.state ?? { messages: [], partial: "", fields };
    if ((!entry.state && (from !== 0 || partialFrom !== 0)) || from > state.messages.length || partialFrom > state.partial.length) {
      entry.state = null;
      emit({ type: "watch", threadID });
      return;
    }
    state.messages.splice(from, Infinity, ...messages);
    state.partial = state.partial.slice(0, partialFrom) + partial;
    state.fields = fields;
    entry.state = state;
    const update: ThreadUpdate = { ...fields, from, messages, partialFrom, partial };
    for (const client of entry.clients) write(client, "thread", update);
  }

  // MARK: Requests to the app

  /**
   * Asks the app to send, stop or answer in a thread, to start one, or for one of its pickers, and waits for how that
   * went. `patient` waits for as long as the app may take over a message (see `once`, which answers the page sooner).
   */
  function request(device: Device, wanted: AppRequest, { patient = false, id = randomUUID() } = {}): Promise<Outcome> {
    let asked: AppRequest;
    if (wanted.type === "create" || wanted.type === "draftModel" || wanted.type === "draftPermission") {
      if (wanted.projectID !== null && !threadIDPattern.test(wanted.projectID)) return Promise.resolve({ ok: false, error: "project" });
      asked = { ...wanted, projectID: wanted.projectID?.toUpperCase() ?? null };
    } else if (wanted.type === "draftWorkspace") {
      if (!threadIDPattern.test(wanted.projectID)) return Promise.resolve({ ok: false, error: "project" });
      asked = { ...wanted, projectID: wanted.projectID.toUpperCase() };
    } else if (wanted.type === "refreshLimits") {
      asked = wanted;
    } else {
      if (!threadIDPattern.test(wanted.threadID)) return Promise.resolve({ ok: false, error: "thread" });
      asked = { ...wanted, threadID: wanted.threadID.toUpperCase() };
    }
    return new Promise((resolve) => {
      const timer = setTimeout(() => settle(id, { ok: false, error: "timeout" }), requestTimeoutMs * (patient ? patientRequestFactor : 1));
      timer.unref?.();
      requests.set(id, { settle: resolve, timer });
      emit({ ...asked, id, device: device.id });
    });
  }

  function fileStatus(device: Device, wanted: FileRequest): 401 | 404 | null {
    if (devices.get(device.tokenHash)?.id !== device.id) return 401;
    const entry = watched.get(wanted.threadID.toUpperCase());
    if (!entry?.state || entry.state.fields.missing
        || ![...entry.clients].some((client) => client.device.id === device.id)) return 404;
    const message = entry.state.messages.find((message) => message.id === wanted.messageID);
    if (!message) return 404;
    if (wanted.type === "preview" && (message.role !== "assistant" || (wanted.kind === "widget"
      ? message.widget !== true : !message.visualizations?.some(({ line }) => line === wanted.line)))) return 404;
    return null;
  }

  async function requestFile(device: Device, wanted: FileRequest): Promise<FileOutcome> {
    const denied = fileStatus(device, wanted);
    if (denied) return { ok: false, status: denied };
    const folder = config?.uploads;
    if (!folder) return { ok: false, status: 503 };
    if (activeFiles >= maxFileRequests) return { ok: false, status: 429 };
    activeFiles += 1;

    const id = randomUUID();
    const image = wanted.type === "image";
    const path = join(folder, image ? `image-${id}.png` : `preview-${id}.html`);
    let streaming = false;
    let fd: number | undefined;
    try {
      // The Mac only opens this file if it exists. Unlinking on timeout also prevents late writes from leaving files.
      fd = openSync(path, "wx+", 0o600);
      const outcome = await request(device, wanted, { id });
      const denied = fileStatus(device, wanted);
      if (denied) return { ok: false, status: denied };
      if (!outcome.ok) return { ok: false, status: outcome.error === "timeout" ? 504 : 404 };

      const info = fstatSync(fd);
      if (!info.isFile() || info.size <= 0 || info.size > (image ? maxImageBytes : maxPreviewBytes))
        return { ok: false, status: 404 };

      // Stream from the open descriptor. The file name is removed even if the device stops reading.
      const stream = createReadStream(path, { fd, end: info.size - 1 });
      const deadline = setTimeout(() => stream.destroy(), maxStallMs);
      deadline.unref?.();
      stream.once("close", () => {
        clearTimeout(deadline);
        activeFiles -= 1;
      });
      streaming = true;
      const body = Readable.toWeb(stream, {
        strategy: { highWaterMark: 64 * 1024, size: (chunk: Uint8Array) => chunk.byteLength },
      }) as ReadableStream<Uint8Array>;
      return { ok: true, body, length: info.size };
    } catch {
      return { ok: false, status: 503 };
    } finally {
      if (!streaming) {
        activeFiles -= 1;
        if (fd !== undefined) closeSync(fd);
      }
      if (fd !== undefined) rmSync(path, { force: true });
    }
  }

  /**
   * Delivers a message once for the key its page made, and answers the page within the time a page waits (`slow`
   * for a message with files or a new thread). A page that lost the answer, or that stopped waiting while the Mac
   * still worked, asks again with the same key: it then gets the first delivery's answer and nothing is delivered
   * twice. A delivery that failed is forgotten, so asking again tries again. Without a key each ask stands alone.
   * "pending" tells the page that the Mac has the message and has not said yet how it went.
   */
  function once(device: Device, key: string | null, { slow = false }, deliver: () => Promise<Outcome>): Promise<Outcome> {
    const name = key === null ? null : `${device.id} ${key}`;
    let delivery = name === null ? undefined : deliveries.get(name);
    if (!delivery) {
      const made = { outcome: deliver().catch((): Outcome => ({ ok: false, error: "server" })), settledAt: null as number | null };
      delivery = made;
      if (name !== null) {
        for (const [other, earlier] of deliveries) {
          const stale = earlier.settledAt !== null && now() - earlier.settledAt > deliveryMemoryMs;
          if (stale || (earlier.settledAt !== null && deliveries.size >= maxDeliveries)) deliveries.delete(other);
        }
        deliveries.set(name, made);
        void made.outcome.then((outcome) => {
          if (outcome.ok) made.settledAt = now();
          else if (deliveries.get(name) === made) deliveries.delete(name);
        });
      }
    }
    const answer = delivery.outcome;
    return new Promise((resolve) => {
      const timer = setTimeout(() => resolve({ ok: false, error: "pending" }), requestTimeoutMs * (slow ? slowRequestFactor : 1));
      timer.unref?.();
      void answer.then((outcome) => {
        clearTimeout(timer);
        resolve(outcome);
      });
    });
  }

  function settle(id: string, outcome: Outcome) {
    const waiting = requests.get(id);
    if (!waiting) return;
    requests.delete(id);
    clearTimeout(waiting.timer);
    waiting.settle(outcome);
  }

  // MARK: Commands from the app

  function handle(command: AppCommand) {
    switch (command?.type) {
      case "configure": {
        const local = [`127.0.0.1:${command.port}`, `localhost:${command.port}`];
        config = { appName: command.appName ?? "tncode", dev: Boolean(command.dev), origins: new Set(command.origins ?? []),
          hosts: new Set([...(command.hosts ?? []), ...local].map((host) => host.toLowerCase())),
          // The app names the folder once, when it starts the server; a later configure leaves it.
          uploads: typeof command.uploads === "string" && command.uploads.startsWith("/") ? command.uploads : config?.uploads ?? null };
        if (Array.isArray(command.devices)) {
          devices.clear();
          for (const device of command.devices) devices.set(device.tokenHash, device);
        }
        return;
      }
      case "pairing":
        pairing = typeof command.code === "string" && /^\d{6,}$/.test(command.code)
          ? { code: command.code, expiresAt: Number(command.expiresAt) || 0, failures: 0 } : null;
        return;
      case "revoke":
        return forget(command.id);
      case "threads":
        threadList = { grouped: command.grouped, multiline: command.multiline, machine: command.machine,
          pinned: command.pinned, active: command.active, projects: command.projects ?? [],
          snoozed: command.snoozed ?? [], settled: command.settled ?? [], groups: command.groups, scratchModel: command.scratchModel };
        for (const client of clients) write(client, "threads", threadList);
        return;
      case "limits":
        limits = Array.isArray(command.accounts) ? command.accounts : [];
        for (const client of clients) write(client, "limits", limits);
        return;
      case "thread":
        return updateThread(command);
      case "result":
        return settle(command.id, command.error ? { ok: false, error: command.error }
          : { ok: true, ...(command.threadID ? { threadID: command.threadID } : {}), ...(command.picker ? { picker: command.picker } : {}),
              ...(command.workspace ? { workspace: command.workspace } : {}), ...(command.permission ? { permission: command.permission } : {}),
              ...(command.snoozes ? { snoozes: command.snoozes } : {}) });
    }
  }

  return {
    handle,
    authenticate,
    pairingOpen,
    pair,
    unpair,
    openStream,
    request,
    requestFile,
    once,
    uploads,
    get config() { return config; },
    /** Lets a port the server took by itself count as its own address. */
    addLocalPort(port: number) {
      for (const host of [`127.0.0.1:${port}`, `localhost:${port}`]) config?.hosts.add(host);
    },
    close() {
      for (const client of [...clients]) {
        drop(client);
        try {
          client.controller.close();
        } catch {
          // Already closed by its reader.
        }
      }
      uploads.close();
      for (const entry of watched.values()) if (entry.timer) clearTimeout(entry.timer);
      for (const id of [...requests.keys()]) settle(id, { ok: false, error: "closed" });
      deliveries.clear();
    },
  };
}
