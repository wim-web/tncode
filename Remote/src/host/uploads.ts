import { randomUUID } from "node:crypto";
import { createWriteStream, mkdirSync, rmSync } from "node:fs";
import { join } from "node:path";
import { maxFilesPerMessage, maxUploadBytes, type Device, type Upload } from "../shared/protocol";

// The files a device attaches to a message. Each is sent ahead of the message and kept in a folder the app made for
// this server, under a name made up here; the message then names the ones that go with it, and the app reads them
// from the folder. A file is removed once its message was sent, when its device takes it back, or when it was left
// waiting too long.

export { maxUploadBytes };
/** What one device may hold at a time: the files that wait for their message and the ones still arriving. */
const maxWaitingFiles = 20;
const maxWaitingBytes = 120 * 1024 * 1024;
/** How long a file waits for its message. */
const maxWaitMs = 30 * 60 * 1000;
/** How often the files that waited too long are looked for, whether or not a device asks for anything. */
const sweepMs = 60 * 1000;
const idPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

export type SaveOutcome = { ok: true; id: string } | { ok: false; error: "unavailable" | "busy" | "size" | "empty" | "failed" };

interface Waiting {
  device: string;
  size: number;
  at: number;
}

/** What a device holds. Bytes are counted as they arrive, so files sent side by side cannot pass the limit together. */
interface Held {
  files: number;
  bytes: number;
}

export type Uploads = ReturnType<typeof createUploads>;

export function createUploads({ directory, now = Date.now, maxFiles = maxWaitingFiles, maxBytes = maxWaitingBytes }: {
  directory: () => string | null; now?: () => number;
  /** What one device may hold, for a test that cannot send as much as the real limits take. */
  maxFiles?: number; maxBytes?: number;
}) {
  const waiting = new Map<string, Waiting>();
  /** A device that was removed has no entry: a file of its that is still arriving then is not kept. */
  const held = new Map<string, Held>();

  function give(device: string, usage: Held, bytes: number) {
    usage.files -= 1;
    usage.bytes -= bytes;
    if (usage.files <= 0 && held.get(device) === usage) held.delete(device);
  }

  function remove(id: string) {
    const file = waiting.get(id);
    if (file) {
      waiting.delete(id);
      const usage = held.get(file.device);
      if (usage) give(file.device, usage, file.size);
    }
    const folder = directory();
    if (folder) rmSync(join(folder, id), { force: true });
  }

  /** Removes the files that waited too long for their message. */
  function sweep() {
    for (const [id, file] of waiting) if (now() - file.at > maxWaitMs) remove(id);
  }
  const sweeping = setInterval(sweep, sweepMs);
  sweeping.unref?.();

  /** Writes a file a device sent into the folder and returns the name it waits under. */
  async function save(device: Device, body: ReadableStream<Uint8Array> | null): Promise<SaveOutcome> {
    const folder = directory();
    if (!folder || !body) return { ok: false, error: folder ? "empty" : "unavailable" };
    sweep();
    const usage = held.get(device.id) ?? { files: 0, bytes: 0 };
    if (usage.files >= maxFiles || usage.bytes >= maxBytes) return { ok: false, error: "busy" };
    held.set(device.id, usage);
    usage.files += 1;

    const id = randomUUID();
    const path = join(folder, id);
    let size = 0;
    let failure: SaveOutcome | null = null;
    try {
      mkdirSync(folder, { recursive: true, mode: 0o700 });
      // Only this user reads it, and a name already taken is never written over.
      const file = createWriteStream(path, { flags: "wx", mode: 0o600 });
      // A disk that fills or fails says so whenever it does, whatever this is waiting for then.
      let broken = false;
      file.on("error", () => {
        broken = true;
      });
      const closed = new Promise<void>((resolve) => file.once("close", () => resolve()));
      const reader = body.getReader();
      try {
        for (;;) {
          const { done, value } = await reader.read();
          if (broken) {
            failure = { ok: false, error: "failed" };
          } else if (done) {
            break;
          } else {
            size += value.length;
            usage.bytes += value.length;
            if (size > maxUploadBytes) failure = { ok: false, error: "size" };
            else if (usage.bytes > maxBytes) failure = { ok: false, error: "busy" };
            // A full buffer drains, or the file closes on an error: either way this goes on.
            else if (!file.write(value)) await Promise.race([new Promise<void>((resolve) => file.once("drain", () => resolve())), closed]);
          }
          if (failure) {
            // Its bytes stop counting at once: the files arriving beside it are not refused for them.
            usage.bytes -= size;
            size = 0;
            await reader.cancel().catch(() => {});
            break;
          }
        }
      } finally {
        file.end();
        await closed;
      }
      if (broken) failure = { ok: false, error: "failed" };
      else if (!failure && size === 0) failure = { ok: false, error: "empty" };
    } catch {
      failure = { ok: false, error: "failed" };
    }
    // The device was removed, or the server closed, while the file arrived.
    if (!failure && held.get(device.id) !== usage) failure = { ok: false, error: "failed" };
    if (failure) {
      give(device.id, usage, size);
      rmSync(path, { force: true });
      return failure;
    }
    waiting.set(id, { device: device.id, size, at: now() });
    return { ok: true, id };
  }

  /** The files a message names, when each is one this device sent and that still waits; else null. */
  function owned(device: Device, files: Upload[]): Upload[] | null {
    sweep();
    if (files.length > maxFilesPerMessage) return null;
    const seen = new Set<string>();
    for (const file of files) {
      if (!idPattern.test(file.id) || seen.has(file.id) || waiting.get(file.id)?.device !== device.id) return null;
      seen.add(file.id);
    }
    return files;
  }

  /** The message went out, or the device took the file back. */
  function release(device: Device, ids: string[]) {
    for (const id of ids) if (waiting.get(id)?.device === device.id) remove(id);
  }

  return {
    save,
    owned,
    release,
    sweep,
    /** The device was removed: what it sent goes with it, and so does what it is still sending. */
    forget(deviceID: string) {
      held.delete(deviceID);
      for (const [id, file] of waiting) if (file.device === deviceID) remove(id);
    },
    close() {
      clearInterval(sweeping);
      held.clear();
      for (const id of [...waiting.keys()]) remove(id);
    },
    get count() { return waiting.size; },
  };
}
