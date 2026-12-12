import { Link, useRouter } from "@tanstack/react-router";
import { useServerFn } from "@tanstack/react-start";
import { memo, useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore } from "react";
import { answerApproval, sendMessage, stopTurn, threadModel, threadPermission } from "../api";
import type { Message, ThreadList, ThreadState } from "../shared/protocol";
import { attempt, Composer, problem } from "./Composer";
import { Icon } from "./icons";
import { emptyLive, live, type ThreadView } from "./live";
import { Markdown } from "./Markdown";
import { ModelSheet, useModelSheet } from "./ModelSheet";
import { useText, type Text } from "./text";
import { ThreadImage } from "./ThreadImage";
import { ThreadPreview } from "./ThreadPreview";
import { ContextStrip, PermissionSheet, usePermissionSheet } from "./ThreadOptions";
import { elapsed, useNow } from "./time";

// One thread, as the Mac app's chat shows it: the user's messages in bubbles at the right, the agent's replies as
// prose, its updates on the way folded under "Progress updates", a working row while a turn runs, then the composer.

const runningPhases = new Set(["running", "stopping", "stopTimedOut", "connecting"]);

export function ThreadScreen({ threadID }: { threadID: string }) {
  const { thread, list, online } = useSyncExternalStore(live.subscribe, live.snapshot, () => emptyLive);
  useEffect(() => live.connect(threadID), [threadID]);
  return <ThreadScreenView threadID={threadID} thread={thread} list={list} online={online} />;
}

/** The thread as it looks for what the Mac sent. */
export function ThreadScreenView({ threadID, thread, list, online, now }: {
  threadID: string; thread: ThreadView | null; list: ThreadList | null; online: boolean;
  /** A fixed time for the working row, where no clock ticks: a preview or a test. */
  now?: number;
}) {
  const t = useText();
  const router = useRouter();
  const view = thread?.id === threadID.toUpperCase() ? thread : null;
  const state = view?.state;

  // Until the thread arrives, the list already names it.
  let title = state?.title;
  let project = state?.project;
  let monogram = state?.monogram;
  if (title === undefined && list) {
    for (const folder of list.projects) {
      const row = folder.threads.find((candidate) => candidate.id.toUpperCase() === threadID.toUpperCase());
      if (row) [title, project, monogram] = [row.title, folder.title, folder.monogram];
    }
  }

  return (
    <div className="screen">
      <header className="bar thread-bar">
        <Link to="/" replace className="icon-button" aria-label={t("Threads", "スレッド")} onClick={(event) => {
          // Back to where the list was left, when the thread was opened from it.
          if (!router.history.canGoBack()) return;
          event.preventDefault();
          router.history.back();
        }}><Icon name="back" size={20} /></Link>
        {monogram ? <span className="monogram" aria-hidden="true">{monogram}</span> : null}
        {project ? <span className="bar-project">{project}</span> : null}
        {project ? <span className="bar-slash">/</span> : null}
        <span className="bar-title">{title ?? ""}</span>
      </header>
      {online ? null : <div className="banner" role="status">{t("Reconnecting…", "再接続中…")}</div>}
      {view ? <Conversation key={view.id} view={view} t={t} now={now} /> : <main className="transcript" />}
      {view && state && view.loaded && !state.missing ? <Dock threadID={view.id} state={state} t={t} /> : null}
    </div>
  );
}

function Conversation({ view, t, now }: { view: ThreadView; t: Text; now?: number }) {
  const { messages, partial, state } = view;
  const scroller = useRef<HTMLElement>(null);
  const lane = useRef<HTMLDivElement>(null);
  /** Whether the newest message is in view, so the next one keeps it there. */
  const follows = useRef(true);
  useLayoutEffect(() => {
    const element = scroller.current;
    if (element && follows.current) element.scrollTop = element.scrollHeight;
  }, [messages, partial, state, view.loaded]);
  useLayoutEffect(() => {
    const element = scroller.current;
    const content = lane.current;
    if (!element || !content) return;
    const observer = new ResizeObserver(() => {
      if (follows.current) element.scrollTop = element.scrollHeight;
    });
    observer.observe(content);
    observer.observe(element);
    return () => observer.disconnect();
  }, []);

  const running = runningPhases.has(state.phase);
  const quiet = view.loaded && !state.missing && messages.length === 0 && partial === "" && !running;
  return (
    <main className="transcript" ref={scroller} onScroll={(event) => {
      const element = event.currentTarget;
      follows.current = element.scrollHeight - element.scrollTop - element.clientHeight < 160;
    }}>
      <div className="lane" ref={lane}>
        {view.loaded ? null : <p className="notice">{t("Loading…", "読み込み中…")}</p>}
        {state.missing ? <p className="notice">{t("This thread is no longer available.", "このスレッドは利用できなくなりました。")}</p> : null}
        {quiet ? <p className="notice">{t("No messages yet.", "メッセージはまだありません。")}</p> : null}
        {messages.map((message, index) => (
          <MessageRow key={`${message.id}:${index}`} threadID={view.id} message={message}
            endsTurn={message.role === "user" || messages[index + 1]?.role === "user" || (index === messages.length - 1 && !running)} />
        ))}
        {partial ? <div className="reply"><Markdown text={partial} /></div> : null}
        {running ? <WorkingRow state={state} t={t} fixed={now} /> : null}
        {(state.queued ?? []).map((item) => (
          <div key={item.id} className="queued">
            {(item.attachments ?? []).map((name, index) => <span key={index} className="attachment">{name}</span>)}
            {item.text}
          </div>
        ))}
      </div>
    </main>
  );
}

const MessageRow = memo(function MessageRow({ threadID, message, endsTurn }: { threadID: string; message: Message; endsTurn: boolean }) {
  const t = useText();
  const spacing = endsTurn ? "row-gap-wide" : "row-gap";
  const imageMessage = { threadID, messageID: message.id };
  if (message.role === "user") {
    return (
      <div className={`sent ${spacing}`}>
        {(message.attachments ?? []).map((name, index) => {
          const image = message.imageAttachments?.find((attachment) => attachment.index === index);
          return image ? <ThreadImage key={index} message={imageMessage} source={{ attachmentID: image.id }} alt={name} />
            : <span key={index} className="attachment">{name}</span>;
        })}
        {message.text ? <UserBubble text={message.text} t={t} /> : null}
      </div>
    );
  }
  const content = message.widget
    ? <ThreadPreview {...imageMessage} source={{ kind: "widget" }} title={message.text} />
    : <Markdown text={message.text} imageMessage={imageMessage} visualizations={message.visualizations} />;
  if (message.progress) {
    return (
      <details className={`progress ${spacing}`}>
        <summary><Icon name="right" size={11} />{t("Progress updates", "作業の経過")}</summary>
        {content}
      </details>
    );
  }
  return (
    <div className={`reply ${spacing}`}>
      {content}
      {message.incomplete ? (
        <span className="capsule">{message.incomplete === "interrupted" ? t("interrupted", "中断") : t("truncated", "切り詰め")}</span>
      ) : null}
    </div>
  );
});

/** A long message shows its start, with a way to read all of it, as on the Mac. */
function UserBubble({ text, t }: { text: string; t: Text }) {
  const bubble = useRef<HTMLDivElement>(null);
  const [long, setLong] = useState(false);
  const [open, setOpen] = useState(false);
  useLayoutEffect(() => {
    if (bubble.current) setLong(bubble.current.scrollHeight > 352);
  }, [text]);
  return (
    <>
      <div ref={bubble} className={long && !open ? "bubble folded" : "bubble"}>{text}</div>
      {long ? (
        <button type="button" className="link" onClick={() => setOpen(!open)}>
          {open ? t("Show less", "表示を減らす") : t("Show full message", "メッセージ全体を表示")}
        </button>
      ) : null}
    </>
  );
}

function WorkingRow({ state, t, fixed }: { state: ThreadState; t: Text; fixed?: number }) {
  const ticking = useNow(1000);
  const now = fixed ?? ticking;
  let label: string;
  if (state.approval) label = t("Waiting for approval…", "承認を待っています…");
  else if (state.question) label = t("Waiting for answers…", "回答を待っています…");
  else if (state.workingSince !== undefined && now !== null) {
    const time = elapsed(now - state.workingSince, t);
    label = t(`Working for ${time}`, `作業中 ${time}`);
  } else label = t("Working...", "作業中...");
  const waiting = Boolean(state.approval || state.question);
  return (
    <div className="working-row" role="status">
      <span>{label}</span>
      {state.activity && !waiting ? <span className="activity">{state.activity}</span> : null}
    </div>
  );
}

/** What sits under the conversation: a request waiting for the user, what went wrong, and the composer. */
function Dock({ threadID, state, t }: { threadID: string; state: ThreadState; t: Text }) {
  const [failure, setFailure] = useState("");
  useEffect(() => setFailure(""), [threadID]);
  return (
    <div className="dock">
      {state.approval ? <ApprovalCard threadID={threadID} approval={state.approval} t={t} fail={setFailure} /> : null}
      {state.question ? (
        <section className="card">
          <h2>{t("The agent is asking you", "エージェントからの質問")}</h2>
          {state.question.questions.map((question, index) => <p key={index}>{question}</p>)}
          <p className="muted">{t("Answer on your Mac.", "Mac で回答してください。")}</p>
        </section>
      ) : null}
      {state.error || failure ? <p className="error" role="alert">{failure || state.error}</p> : null}
      {state.readOnly
        ? <div className="read-only">{state.readOnly}</div>
        : <ThreadComposer threadID={threadID} state={state} t={t} fail={setFailure} />}
    </div>
  );
}

function ApprovalCard({ threadID, approval, t, fail }: {
  threadID: string; approval: NonNullable<ThreadState["approval"]>; t: Text; fail: (message: string) => void;
}) {
  const answer = useServerFn(answerApproval);
  const [busy, setBusy] = useState(false);
  useEffect(() => setBusy(false), [approval.id]);
  const decide = async (approve: boolean) => {
    setBusy(true);
    fail("");
    const outcome = await attempt(() => answer({ data: { threadID, approvalID: approval.id, approve } }));
    if (!outcome.ok) {
      setBusy(false);
      fail(problem(outcome.error, t));
    }
  };
  return (
    <section className="card approval">
      <h2><Icon name="shieldCheck" size={13} />{approval.title}</h2>
      {approval.directory ? <p className="directory">{approval.directory}</p> : null}
      <pre>{approval.details}</pre>
      <div className="card-actions">
        <button type="button" disabled={busy} onClick={() => void decide(false)}>{t("Decline", "拒否")}</button>
        <button type="button" className="primary" disabled={busy} onClick={() => void decide(true)}>{t("Approve", "承認")}</button>
      </div>
    </section>
  );
}

function ThreadComposer({ threadID, state, t, fail }: { threadID: string; state: ThreadState; t: Text; fail: (message: string) => void }) {
  const send = useServerFn(sendMessage);
  const stop = useServerFn(stopTurn);
  const model = useServerFn(threadModel);
  // The Mac saves each pick for the thread, and the thread's news then names the model it runs on.
  const sheet = useModelSheet(threadID, (change) => model({ data: { threadID, change } }), t);
  // Whether the Mac takes a pick depends on what the thread is doing, an agent that opens for a message takes
  // none: an open sheet asks again when that changes.
  const { refresh } = sheet;
  useEffect(() => refresh(), [state.phase]);
  const permission = useServerFn(threadPermission);
  // The Mac saves a pick in the setting the thread's mode comes from, and the thread's news then names the mode.
  const modes = usePermissionSheet(threadID, (change) => permission({ data: { threadID, change } }), t);
  return (
    <>
      <Composer draft={threadID} running={runningPhases.has(state.phase)}
        stopping={state.phase === "stopping"} send={(text, attachments, key) => send({ data: { threadID, text, attachments, key } })}
        stop={() => stop({ data: { threadID } })} fail={fail} t={t} />
      <ContextStrip model={state.model} chooseModel={sheet.show} permission={state.permission} choosePermission={modes.show} t={t} />
      {sheet.open ? (
        <ModelSheet picker={sheet.picker} failure={sheet.failure} busy={sheet.busy} change={sheet.change} close={sheet.close} t={t} />
      ) : null}
      {modes.open ? (
        <PermissionSheet picker={modes.picker} failure={modes.failure} busy={modes.busy} change={modes.change} close={modes.close} t={t} />
      ) : null}
    </>
  );
}
