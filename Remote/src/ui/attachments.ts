import { maxFilesPerMessage, maxUploadBytes, type Upload } from "../shared/protocol";
import type { Text } from "./text";

// The files chosen for a message that is still being written. Each goes to the Mac's server as soon as it is chosen
// and waits there for its message; the composer shows it meanwhile, as the Mac's composer shows what was attached.
// Kept apart from the screen, so a file keeps arriving while the list is shown, and a draft finds its files again.

export interface Attachment {
  key: string;
  name: string;
  size: number;
  image: boolean;
  /** The picture itself, for its tile. */
  preview?: string;
  state: "sending" | "ready" | "failed";
  /** The name the server keeps it under, once it arrived. */
  id?: string;
  /** Why it cannot go with the message. */
  error?: string;
}

export type UploadOutcome = { ok: true; id: string } | { ok: false; error: string };

/** The Mac composer's limit for a text file. */
export const maxTextBytes = 64 * 1024;
const imageTypes = new Set(["image/png", "image/jpeg", "image/tiff"]);
const none: Attachment[] = [];

/** Sends a file to the server, which answers with the name it keeps it under. */
async function post(file: Blob): Promise<UploadOutcome> {
  try {
    const response = await fetch("/api/upload", { method: "POST", body: file, headers: { "content-type": "application/octet-stream" } });
    const answer = (await response.json().catch(() => ({}))) as { id?: string; error?: string };
    if (response.ok && answer.id) return { ok: true, id: answer.id };
    return { ok: false, error: answer.error ?? "failed" };
  } catch {
    return { ok: false, error: "network" };
  }
}

/** What the Mac composer would say of a file it does not take, before the file is sent anywhere. */
export async function refusal(file: { type: string; size: number; arrayBuffer: () => Promise<ArrayBuffer> }, t: Text): Promise<string | null> {
  if (file.size === 0) return t("The file is empty.", "ファイルが空です。");
  if (imageTypes.has(file.type)) {
    return file.size > maxUploadBytes ? t("Image sources must be 50 MB or smaller.", "画像のソースは 50 MB 以下にしてください。") : null;
  }
  const unsupported = t("Choose a PNG, JPEG, or UTF-8 text file.", "PNG、JPEG、または UTF-8 のテキストファイルを選択してください。");
  if (file.type.startsWith("image/") || file.type.startsWith("video/") || file.type.startsWith("audio/")) return unsupported;
  if (file.size > maxTextBytes) return t("Text files must be 64 KB or smaller.", "テキストファイルは 64 KB 以下にしてください。");
  try {
    const bytes = new Uint8Array(await file.arrayBuffer());
    if (bytes.includes(0)) return unsupported;
    new TextDecoder("utf-8", { fatal: true }).decode(bytes);
    return null;
  } catch {
    return unsupported;
  }
}

function uploadProblem(error: string, t: Text) {
  switch (error) {
    case "size": return t("Image sources must be 50 MB or smaller.", "画像のソースは 50 MB 以下にしてください。");
    case "busy": return t("Too many files are waiting to be sent. Send or remove some first.", "送信待ちのファイルが多すぎます。先に送信するか、いくつか外してください。");
    case "unpaired": return t("This device is no longer paired.", "このデバイスはペアリングされていません。");
    case "network": return t("Can’t reach your Mac.", "Mac に接続できません。");
    default: return t("The file didn’t reach your Mac. Remove it and try again.", "ファイルを Mac に送れませんでした。外してからもう一度試してください。");
  }
}

/** Where a page notes the files it has waiting on the server, for the page that follows it in the same tab. */
const waitingKey = "tncode.remote.uploads";
type Notes = Pick<Storage, "getItem" | "setItem">;

function tabNotes(): Notes | null {
  try {
    return typeof sessionStorage === "undefined" ? null : sessionStorage;
  } catch {
    return null;
  }
}

export class Attachments {
  private drafts = new Map<string, Attachment[]>();
  private listeners = new Set<() => void>();
  private next = 0;
  /** The files the page before this one left waiting: a reload forgets the drafts they were for. */
  private left: string[] = [];

  constructor(private notes: Notes | null = tabNotes()) {
    try {
      const noted: unknown = JSON.parse(this.notes?.getItem(waitingKey) ?? "[]");
      if (Array.isArray(noted)) this.left = noted.filter((id): id is string => typeof id === "string").slice(0, 100);
    } catch {
      // Nothing was noted, or not by this page.
    }
  }

  /** Notes what waits on the server now, so the next page in this tab can give it back. */
  private note() {
    const waiting = [...this.drafts.values()].flatMap((items) => items.flatMap((item) => (item.id ? [item.id] : [])));
    try {
      this.notes?.setItem(waitingKey, JSON.stringify([...this.left, ...waiting]));
    } catch {
      // Without the note the files wait out their time on the server.
    }
  }

  /** Gives back the files the page before this one left waiting. Asked once the page can reach the server. */
  reclaim() {
    const left = this.left;
    this.left = [];
    for (const id of left) this.discard(id);
    this.note();
  }

  /** Sends a file to the server; a test or a preview puts its own in place. */
  upload: (file: Blob) => Promise<UploadOutcome> = post;
  /** The address a picture's tile shows it from. */
  picture: (file: Blob) => string = (file) => URL.createObjectURL(file);

  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };

  /** The files of a draft: the same array until one of them changes. */
  list(draft: string): Attachment[] {
    return this.drafts.get(draft) ?? none;
  }

  private set(draft: string, items: Attachment[]) {
    if (items.length > 0) this.drafts.set(draft, items);
    else this.drafts.delete(draft);
    this.note();
    for (const listener of this.listeners) listener();
  }

  private change(draft: string, key: string, change: Partial<Attachment>) {
    const items = this.list(draft);
    if (!items.some((item) => item.key === key)) return false;
    this.set(draft, items.map((item) => (item.key === key ? { ...item, ...change } : item)));
    return true;
  }

  /** Adds the chosen files to a draft and sends each to the server. Returns why some were left out, if any were. */
  add(draft: string, files: File[], t: Text): string | null {
    const room = maxFilesPerMessage - this.list(draft).length;
    const taken = files.slice(0, Math.max(0, room));
    const added = taken.map((file): Attachment => {
      const image = imageTypes.has(file.type);
      return { key: `a${(this.next += 1)}`, name: file.name || "Attachment", size: file.size, image, state: "sending",
        // Safari draws PNG and JPEG; a TIFF shows its icon.
        preview: image && file.type !== "image/tiff" ? this.picture(file) : undefined };
    });
    if (added.length > 0) this.set(draft, [...this.list(draft), ...added]);
    taken.forEach((file, index) => {
      const key = added[index]?.key ?? "";
      void this.send(draft, key, file, t);
    });
    return taken.length < files.length
      ? t(`Attach up to ${maxFilesPerMessage} files per message.`, `1 つのメッセージに添付できるファイルは最大 ${maxFilesPerMessage} 個です。`) : null;
  }

  private async send(draft: string, key: string, file: File, t: Text) {
    const refused = await refusal(file, t);
    if (refused) {
      this.change(draft, key, { state: "failed", error: refused });
      return;
    }
    const outcome = await this.upload(file);
    if (!outcome.ok) {
      this.change(draft, key, { state: "failed", error: uploadProblem(outcome.error, t) });
      return;
    }
    // Taken back while it was on its way: the server need not keep it.
    if (!this.change(draft, key, { state: "ready", id: outcome.id })) this.discard(outcome.id);
  }

  /** Tells the server a file is not wanted after all. */
  discard: (id: string) => void = () => {};

  remove(draft: string, key: string) {
    const item = this.list(draft).find((candidate) => candidate.key === key);
    if (!item) return;
    if (item.preview) URL.revokeObjectURL(item.preview);
    if (item.id) this.discard(item.id);
    this.set(draft, this.list(draft).filter((candidate) => candidate.key !== key));
  }

  /** The files that go with the message, or null while one is still on its way or cannot go. */
  ready(draft: string): Upload[] | null {
    const items = this.list(draft);
    if (items.some((item) => item.state !== "ready" || !item.id)) return null;
    return items.map((item) => ({ id: item.id ?? "", name: item.name }));
  }

  /** The message went out with them. */
  sent(draft: string) {
    for (const item of this.list(draft)) if (item.preview) URL.revokeObjectURL(item.preview);
    this.set(draft, []);
  }

}

export const attachments = new Attachments();

/** "12 KB", "1.2 MB", as the Mac composer writes a file's size. */
export function sizeLabel(bytes: number) {
  const kilobytes = Math.max(1, Math.ceil(bytes / 1024));
  return kilobytes >= 1024 ? `${(bytes / (1024 * 1024)).toFixed(1)} MB` : `${kilobytes} KB`;
}
