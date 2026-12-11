import { useServerFn } from "@tanstack/react-start";
import { useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore } from "react";
import { discardUpload } from "../api";
import type { ModelName, Outcome, Upload } from "../shared/protocol";
import { attachments, sizeLabel, type Attachment } from "./attachments";
import { Icon, SpeedMark } from "./icons";
import type { Text } from "./text";

// The Mac composer on a phone: the files chosen for the message, the text, then the paperclip, the model the thread
// runs on, which opens its picker, and Send. While a turn runs and nothing is typed, Send is Stop; with something
// typed it queues the message.

/** What was typed in each thread, kept while the page is open, so going back to the list does not lose it. */
const drafts = new Map<string, string>();
const maxComposerLines = 7;

/** Says why something the page asked for did not happen. Anything the Mac app said is shown as it said it. */
export function problem(error: string, t: Text) {
  switch (error) {
    case "timeout": return t("Your Mac didn’t answer. Check that tncode is open.", "Mac から応答がありません。tncode が開いているか確かめてください。");
    case "pending": return t("Your Mac is still working on this. Send again to see how it went; it won’t be sent twice.",
      "Mac がまだ処理しています。もう一度送信すると結果を確かめられます。二重には送られません。");
    case "unpaired": return t("This device is no longer paired.", "このデバイスはペアリングされていません。");
    case "network": return t("Can’t reach your Mac.", "Mac に接続できません。");
    case "attachment": return t("A file is no longer on your Mac. Remove it and attach it again.", "ファイルが Mac に残っていません。外してから、もう一度添付してください。");
    case "closed": case "thread": case "project": case "empty": case "server": return t("That didn’t go through. Try again.", "送れませんでした。もう一度試してください。");
    default: return error;
  }
}

/** A key for one message, which the server knows it by when the page asks for it again. */
export function messageKey() {
  if (typeof crypto.randomUUID === "function") return crypto.randomUUID();
  const hex = [...crypto.getRandomValues(new Uint8Array(16))].map((byte) => byte.toString(16).padStart(2, "0")).join("");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

/** The key to ask for `message` with: the one it was last asked with, while it is the same message. */
export function keyFor(asked: { key: string; message: string } | null, message: string) {
  return asked?.message === message ? asked : { key: messageKey(), message };
}

export async function attempt(work: () => Promise<Outcome>): Promise<Outcome> {
  try {
    return await work();
  } catch {
    return { ok: false, error: "network" };
  }
}

export interface ComposerProps {
  /** What the text and the files are kept under: the thread, or the new thread being written. */
  draft: string;
  /** Where the message goes beyond that, when the draft does not say: a new thread's project. */
  target?: string;
  model?: ModelName;
  /** Opens the model picker. Without it the model is only named. */
  chooseModel?: () => void;
  /** A turn runs: Send queues, and Stop shows while nothing is typed. */
  running?: boolean;
  stopping?: boolean;
  /**
   * Sends the message with its files; the composer empties once it went. `key` names this message: sent again
   * unchanged after an answer that never came, it has the same key, and the Mac does not take it twice.
   */
  send: (text: string, files: Upload[], key: string) => Promise<Outcome>;
  stop?: () => Promise<Outcome>;
  fail: (message: string) => void;
  t: Text;
}

export function Composer({ draft, target = "", model, chooseModel, running = false, stopping = false, send, stop, fail, t }: ComposerProps) {
  const discard = useServerFn(discardUpload);
  const [text, setText] = useState(() => drafts.get(draft) ?? "");
  const [busy, setBusy] = useState(false);
  const field = useRef<HTMLTextAreaElement>(null);
  const picker = useRef<HTMLInputElement>(null);
  const asked = useRef<{ key: string; message: string } | null>(null);
  const files = useSyncExternalStore(attachments.subscribe, () => attachments.list(draft), () => attachments.list(draft));
  useEffect(() => setText(drafts.get(draft) ?? ""), [draft]);
  useEffect(() => {
    attachments.discard = (id) => void discard({ data: { id } }).catch(() => {});
  }, [discard]);
  useLayoutEffect(() => {
    const element = field.current;
    if (!element) return;
    // Grows with what is typed, up to seven lines, as the Mac's composer does.
    element.style.height = "auto";
    const line = parseFloat(getComputedStyle(element).lineHeight) || 22.75;
    element.style.height = `${Math.min(element.scrollHeight, line * maxComposerLines)}px`;
  }, [text]);

  const typed = text.trim() !== "" || files.length > 0;
  const ready = attachments.ready(draft);
  const change = (value: string) => {
    setText(value);
    if (value) drafts.set(draft, value);
    else drafts.delete(draft);
  };
  const submit = async () => {
    if (!typed || busy || !ready) return;
    setBusy(true);
    fail("");
    // The same text and files for the same place are the same message, however often Send is tapped for it.
    asked.current = keyFor(asked.current, JSON.stringify([draft, target, text, ready.map((file) => file.id)]));
    const key = asked.current.key;
    const outcome = await attempt(() => send(text, ready, key));
    setBusy(false);
    if (outcome.ok) {
      asked.current = null;
      change("");
      attachments.sent(draft);
    } else {
      fail(problem(outcome.error, t));
    }
  };
  const halt = async () => {
    if (!stop) return;
    setBusy(true);
    fail("");
    const outcome = await attempt(stop);
    setBusy(false);
    if (!outcome.ok) fail(problem(outcome.error, t));
  };
  const choose = (chosen: FileList | null) => {
    const refused = chosen && chosen.length > 0 ? attachments.add(draft, [...chosen], t) : null;
    fail(refused ?? "");
    // The same file can be chosen again after it was removed.
    if (picker.current) picker.current.value = "";
  };

  return (
    <form className="composer" onSubmit={(event) => {
      event.preventDefault();
      void submit();
    }}>
      {files.length > 0 ? <AttachmentList files={files} remove={(key) => attachments.remove(draft, key)} t={t} /> : null}
      <textarea ref={field} rows={1} value={text} placeholder={t("Ask anything...", "何でも聞いてください...")}
        aria-label={t("Message", "メッセージ")} onChange={(event) => change(event.target.value)} />
      <div className="composer-row">
        <input ref={picker} className="file-input" type="file" multiple tabIndex={-1} aria-hidden="true"
          onChange={(event) => choose(event.target.files)} />
        <button type="button" className="ghost attach" aria-label={t("Attach files", "ファイルを添付")} disabled={busy}
          onClick={() => picker.current?.click()}>
          <Icon name="paperclip" size={16} />
        </button>
        <span className="spacer" />
        {model && chooseModel ? (
          <button type="button" className="chip" aria-haspopup="dialog" onClick={chooseModel}
            aria-label={t(`Model: ${modelLabel(model)}`, `モデル: ${modelLabel(model)}`)}>
            <ModelChip model={model} />
          </button>
        ) : model ? <span className="chip"><ModelChip model={model} /></span> : null}
        {running && !typed && stop ? (
          <button type="button" className="primary-round stop" aria-label={t("Stop", "停止")}
            disabled={busy || stopping} onClick={() => void halt()}>
            <span />
          </button>
        ) : (
          <button type="submit" className="primary-round" disabled={!typed || busy || !ready}
            aria-label={running ? t("Queue", "キュー") : t("Send", "送信")}>
            <Icon name={running ? "queue" : "up"} size={14} />
          </button>
        )}
      </div>
    </form>
  );
}

/**
 * The Mac composer's model button: the short name and the level, then a lightning bolt for a faster speed,
 * Ultracode's mark while it is on, and the context window.
 */
function ModelChip({ model }: { model: ModelName }) {
  return (
    <>
      <b>{model.name}</b>
      {model.effort ? <span>{model.effort}</span> : null}
      {model.speed ? <SpeedMark mark={model.speed} /> : null}
      {model.ultracode ? <Icon name="workflow" size={12} /> : null}
      {model.context ? <span className="chip-context">{model.context}</span> : null}
    </>
  );
}

/** The model button read aloud: what its marks stand for is said in words, as the Mac's button says it. */
function modelLabel(model: ModelName) {
  const speed = model.speed === "ultrafast" ? "Ultrafast mode on" : model.speed === "fast" ? "Fast mode on" : undefined;
  return [model.name, model.effort, speed, model.ultracode ? "Ultracode" : undefined, model.context].filter(Boolean).join(" ");
}

/** The Mac composer's attachments: pictures as tiles that wrap, then the other files a row each. */
export function AttachmentList({ files, remove, t }: { files: Attachment[]; remove: (key: string) => void; t: Text }) {
  const pictures = files.filter((file) => file.image);
  const others = files.filter((file) => !file.image);
  const removeLabel = (file: Attachment) => t(`Remove ${file.name}`, `${file.name} を削除`);
  return (
    <div className="attachments">
      {pictures.length > 0 ? (
        <div className="tiles">
          {pictures.map((file) => (
            <div key={file.key} className={`tile ${file.state}`} title={file.name}>
              {file.preview ? <img src={file.preview} alt={file.name} /> : <Icon name="image" size={16} />}
              <button type="button" className="tile-close" aria-label={removeLabel(file)} onClick={() => remove(file.key)}>
                <Icon name="x" size={14} />
              </button>
            </div>
          ))}
        </div>
      ) : null}
      {others.map((file) => (
        <div key={file.key} className={`file-row ${file.state}`}>
          <Icon name="fileText" size={16} />
          <span className="file-name">{file.name}</span>
          <span className="file-size">{file.state === "sending" ? t("Sending…", "送信中…") : sizeLabel(file.size)}</span>
          <button type="button" className="ghost" aria-label={removeLabel(file)} onClick={() => remove(file.key)}>
            <Icon name="x" size={14} />
          </button>
        </div>
      ))}
      {files.filter((file) => file.error).map((file) => (
        <p key={file.key} className="error" role="alert">{file.name}: {file.error}</p>
      ))}
    </div>
  );
}
