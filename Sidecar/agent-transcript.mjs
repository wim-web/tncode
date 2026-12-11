import { randomUUID } from "node:crypto";
import { appendFileSync, existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { basename, dirname, join } from "node:path";
import { agentProviderKind } from "./agent-provider.mjs";
import { rewindBoundary, rewoundRecord } from "./conversation-rewind.mjs";
import { isProvider } from "./thread-history.mjs";
import { copyWidgets } from "./visualize-tools.mjs";

// tncode's own history for a thread that runs on an agent's program (Codex, Claude, GitHub Copilot), as T3 Code keeps
// its own: what the user sent and the agent's replies, beside the id of the agent's session that continues it.
// Pi threads keep Pi's session file instead.
//
// Besides the messages, a `compaction` record notes a compaction the agent finished during a turn (T3 Code's
// compaction turn item): the turn's user message (`turn`), the tokens before and after when the agent counted them,
// and how long the thread sat idle when the compaction answered Claude's resume prompt (`idleAge`). A `handoff`
// record notes a turn that carried the thread's history into a fresh session of the agent, because the agent no
// longer held the conversation (T3 Code's "Recovered context" handoff turn item): the turn's user message, the model
// it went to, and the model of the turn before it when the transcript knows it (`fromModel`). A user message keeps
// the model it went to (`model`) and that model's agent (`provider`). A `visualization` record notes a widget the
// agent showed with show_widget during a turn: the turn's user message, the widget's id (`widget`, its HTML in the
// folder's `visualizations`) and its title; the history shows it above the turn's reply.
//
// A turn's reply keeps where the agent holds the turn: the agent it ran on (`provider`), the agent's session it ran in
// (`session`) and the agent's own mark for its end (`cursor`, what the adapter's turn() returned). A fork copies its
// source's messages up to a reply (T3 Code's fork from a run); each copied message names the thread it came from
// (`thread`), and the fork's thread file names the reply it ends with until the fork's first turn (`fork`: that reply,
// the thread that ran its turn and the agent's session that holds it). That turn makes the fork's own session from it:
// a copy the agent cuts after the reply, or else a new session that gets the copied history as context
// (agent-worker.mjs).
//
// A thread may move to another agent, as T3 Code switches providers through a context handoff: the folder's
// agent-thread.json names the agent the thread runs on now and its session (`agent`, `session`), keeps each agent it
// ran on before with its session and the last message that session saw (`others`), and, until the handoff has gone
// out, what the current agent's session has yet to be told (`catchUp`): the messages after `after`, or the whole
// thread for null, and the agent the thread came from (`from`). A `handoff` record of such a turn names that agent
// (`fromProvider`). Only the agent that ran a reply's turn can copy its session, so a fork that opens on another agent
// starts from the copied history.
//
// A thread may also move to Pi and back (thread-history.mjs). Pi keeps its own session file in the folder, and when
// the thread opens on an agent again, what Pi added is saved here as records marked `source: "pi"`: its messages
// under their ids in Pi's session, each user message with the Pi account and model it went to, and the handoffs
// and widgets of its turns. The agent's session is then owed those messages, as after a move between agents.

export const agentThreadFile = "agent-thread.json";
export const agentMessagesFile = "messages.ndjson";

const maxImageBase64 = Math.ceil((4 * 1024 * 1024) / 3) * 4;
// Why T3 Code sent a `/compact` on its own (OrchestrationV2IdleCompaction).
const idleCompactions = ["beforeCacheExpires", "onReturn"];

const validID = (id) => typeof id === "string" && /^[a-f0-9-]{36}$/i.test(id);
const filled = (value) => (typeof value === "string" && value ? value : undefined);

const isMessage = (record) => (record?.role === "user" || record?.role === "assistant") && typeof record.id === "string" &&
  typeof record.text === "string";
/** A reply a fork can end with: a turn's whole answer, as T3 Code forks from a run that completed. */
const isForkPoint = (record) => record?.role === "assistant" && record.isProgress !== true && !record.incompleteReply &&
  typeof record.text === "string" && record.text.trim() !== "";
const isCompaction = (record) => record?.kind === "compaction" && typeof record.turn === "string" && record.turn !== "";
const isHandoff = (record) => record?.kind === "handoff" && typeof record.turn === "string" && record.turn !== "" &&
  isProvider(record.provider) && typeof record.model === "string" && record.model !== "";
const isWidget = (record) => record?.kind === "visualization" && typeof record.id === "string" && validID(record.widget) &&
  typeof record.title === "string";

/**
 * The agent a thread folder runs on and its session, the agents it ran on before (`others`) and the handoff its
 * current agent is owed (`catchUp`), or undefined when the folder has no agent thread.
 */
export function readAgentThread(sessionDir) {
  const path = join(sessionDir, agentThreadFile);
  if (!existsSync(path)) return;
  try {
    const value = JSON.parse(readFileSync(path, "utf8"));
    if (!agentProviderKind(value?.agent)) return;
    const agent = value.agent.toLowerCase();
    const fork = validID(value.fork?.thread) && filled(value.fork.message)
      ? { thread: value.fork.thread, message: value.fork.message, ...(filled(value.fork.session) && { session: value.fork.session }) }
      : undefined;
    const others = {};
    if (value.others && typeof value.others === "object" && !Array.isArray(value.others)) {
      for (const [name, entry] of Object.entries(value.others)) {
        const other = name.toLowerCase();
        if (!agentProviderKind(other) || other === agent || !entry || typeof entry !== "object") continue;
        others[other] = { session: filled(entry.session), seen: filled(entry.seen) };
      }
    }
    const owed = value.catchUp && typeof value.catchUp === "object" ? value.catchUp : undefined;
    const from = filled(owed?.from)?.toLowerCase();
    return {
      agent, session: filled(value.session), ...(Object.keys(others).length && { others }), ...(fork && { fork }),
      ...(owed && { catchUp: { after: filled(owed.after), ...(agentProviderKind(from) && { from }) } }),
    };
  } catch {
    return;
  }
}

/** The saved messages, compactions, handoffs and widgets, oldest first. Lines a crash cut short are skipped. */
export function readAgentRecords(sessionDir) {
  const path = join(sessionDir, agentMessagesFile);
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8").split("\n").flatMap((line) => {
    if (!line.trim()) return [];
    try {
      const record = JSON.parse(line);
      return isMessage(record) || isCompaction(record) || isHandoff(record) || isWidget(record) ? [record] : [];
    } catch {
      return [];
    }
  });
}

/** The saved messages, oldest first. */
export function readAgentMessages(sessionDir) {
  return readAgentRecords(sessionDir).filter(isMessage);
}

function sentText(attachment) {
  const { mimeType, textData } = attachment ?? {};
  return mimeType === "text/plain" && typeof textData === "string" && textData ? { mimeType, data: textData } : undefined;
}

function sentImage(attachment) {
  const { mimeType, imageData } = attachment ?? {};
  return (mimeType === "image/png" || mimeType === "image/jpeg") && typeof imageData === "string" && imageData &&
    imageData.length <= maxImageBase64 ? { mimeType, data: imageData } : undefined;
}

const count = (value) => (Number.isInteger(value) && value >= 0 ? value : undefined);

/**
 * A thread's history in the form the app shows, like worker.mjs's history(). A user message carries the handoff its
 * turn started with and the compactions its turn finished, and a `/compact` T3 Code sent on its own says why
 * (`idleCompaction`).
 */
export function agentHistory(records) {
  const compactions = new Map();
  const handoffs = new Map();
  for (const record of records) {
    if (isHandoff(record)) {
      const fromModel = typeof record.fromModel === "string" && record.fromModel ? record.fromModel : undefined;
      const fromProvider = isProvider(record.fromProvider) && record.fromProvider !== record.provider
        ? record.fromProvider : undefined;
      handoffs.set(record.turn, [...(handoffs.get(record.turn) ?? []),
        { provider: record.provider, model: record.model, ...(fromModel && { fromModel }), ...(fromProvider && { fromProvider }) }]);
      continue;
    }
    if (!isCompaction(record)) continue;
    const idleAge = typeof record.idleAge === "string" && record.idleAge ? record.idleAge.slice(0, 40) : undefined;
    const compaction = {
      ...(count(record.beforeTokens) !== undefined && { beforeTokens: record.beforeTokens }),
      ...(count(record.afterTokens) !== undefined && { afterTokens: record.afterTokens }),
      ...(idleAge && { idleAge }),
    };
    compactions.set(record.turn, [...(compactions.get(record.turn) ?? []), compaction]);
  }
  const message = ({ id, role, text, queuedID, submissionID, automationTaskID, attachments,
    incompleteReply, isProgress, idleCompaction }) => ({
    id, role, text, queuedID, submissionID, automationTaskID,
    attachments: attachments?.map((attachment) => ({
      id: attachment.id, name: attachment.name, mimeType: attachment.mimeType,
      hasImage: Boolean(sentImage(attachment)),
      hasText: attachment.mimeType === "text/plain" ? Boolean(sentText(attachment)) : undefined,
    })),
    canFork: isForkPoint({ role, text, incompleteReply, isProgress }),
    incompleteReply, ...(isProgress === true && { isProgress }),
    ...(role === "user" && idleCompactions.includes(idleCompaction) && { idleCompaction }),
    ...(role === "user" && handoffs.has(id) && { handoffs: handoffs.get(id) }),
    ...(role === "user" && compactions.has(id) && { compactions: compactions.get(id) }),
  });
  // A turn's widgets show above its reply, after what it said along the way, as T3 Code shows an html_render page.
  const history = [];
  let widgets = [];
  const showWidgets = () => {
    history.push(...widgets.map(({ id, widget, title }) =>
      ({ id, role: "assistant", text: title, widget: { id: widget.toUpperCase(), title }, canFork: false })));
    widgets = [];
  };
  for (const record of records) {
    if (isWidget(record)) widgets.push(record);
    if (!isMessage(record)) continue;
    if (record.role === "user" || record.isProgress !== true) showWidgets();
    history.push(message(record));
  }
  showWidgets();
  return history;
}

/**
 * Opens the thread folder's history for `agent`.
 *
 * An unsent draft may move to another agent or to Pi, so the folder names its agent only once it has a message. A
 * thread with messages that opens on another agent moves to it, as T3 Code switches providers: the agent it leaves
 * keeps its session and the last message it saw, and the one it moves to takes its own session back when it has one
 * and is owed the messages since (`catchUp`), which the worker hands over with the next message.
 *
 * `foreign` is the folder's Pi session as records (thread-history.mjs's piSessionRecords). The ones this history
 * lacks are what the thread did on Pi since it last ran here: they are saved, and the agent's session is owed them.
 */
export function openAgentTranscript(sessionDir, { agent, foreign = [] }) {
  // The app's model picker reads the same file for a started thread (WorkspaceStore.hasSavedHistory).
  let claimed = existsSync(join(sessionDir, agentMessagesFile));
  const saved = claimed ? readAgentThread(sessionDir) : undefined;
  let session = saved?.session;
  let fork = saved?.fork;
  let catchUp = saved?.catchUp;
  const others = { ...saved?.others };
  let records = readAgentRecords(sessionDir);
  const isRewindFork = () => fork && records.some(({ id, rewound }) => id === fork.message && rewound);
  const writeThread = () => writeFileSync(join(sessionDir, agentThreadFile), JSON.stringify({
    version: 1, agent, session: session ?? null, ...(fork && { fork }),
    ...(catchUp && { catchUp: { after: catchUp.after ?? null, ...(catchUp.from && { from: catchUp.from }) } }),
    ...(Object.keys(others).length && { others: Object.fromEntries(Object.entries(others).map(([name, entry]) =>
      [name, { session: entry.session ?? null, seen: entry.seen ?? null }])) }),
  }) + "\n", { mode: 0o600, flush: true });
  // Earlier versions named the agent when the draft opened; with no message yet, the draft is still unclaimed.
  if (!claimed) rmSync(join(sessionDir, agentThreadFile), { force: true });
  else if (!saved) writeThread();
  else if (saved.agent !== agent) {
    const last = records.findLast(isMessage)?.id;
    // An agent that never took its handoff has seen only what it had seen before.
    others[saved.agent] = { session: saved.session, seen: saved.catchUp ? saved.catchUp.after : last };
    const own = others[agent];
    delete others[agent];
    session = own?.session;
    const after = session ? own.seen : undefined;
    const from = saved.catchUp ? saved.catchUp.from : saved.agent;
    catchUp = after === last ? undefined : { after, ...(from && from !== agent && { from }) };
    // The session a pending fork would copy is the other agent's.
    if (fork) fork = { thread: fork.thread, message: fork.message };
    writeThread();
  }
  const known = new Set(records.map(({ id }) => id));
  const added = foreign.filter((record) => typeof record?.id === "string" && !known.has(record.id) &&
    (isMessage(record) || isCompaction(record) || isHandoff(record) || isWidget(record)));
  if (added.some(isMessage)) {
    if (isRewindFork()) {
      // The exact native copy would miss turns added on Pi while this rewind was pending.
      fork = undefined;
      session = undefined;
      catchUp = { after: undefined };
    }
    const last = records.findLast(isMessage)?.id;
    // An agent's own record that reaches this folder through Pi's session came with a fork of another thread, whose
    // session this thread cannot continue.
    const lines = added.map(({ session: _, cursor: __, ...record }) => record);
    if (!claimed) writeThread();
    appendFileSync(join(sessionDir, agentMessagesFile), lines.map((record) => JSON.stringify(record) + "\n").join(""),
      { mode: 0o600, flush: true });
    claimed = true;
    records = [...records, ...lines];
    // The whole thread for a session that holds none of it.
    catchUp ??= { after: session ? last : undefined };
    writeThread();
  }

  return {
    get session() { return session; },
    saveSession(id) {
      if (typeof id !== "string" || !id || id === session) return;
      session = id;
      if (claimed) writeThread();
    },
    /** The reply this fork ends with, until its first turn made the fork's own session. */
    get fork() { return fork; },
    settleFork({ copied = false } = {}) {
      if (!fork) return;
      if (copied && isRewindFork()) catchUp = undefined;
      fork = undefined;
      if (claimed) writeThread();
    },
    /** Whether the thread has run on another agent, so an older message's session may be that agent's. */
    get moved() { return Object.keys(others).length > 0 || Boolean(catchUp); },
    /** What the agent's session has yet to be told after a move from another agent, or undefined. */
    get catchUp() { return catchUp; },
    /** The handoff went out, or the agent starts over without one. */
    settleCatchUp() {
      if (!catchUp) return;
      catchUp = undefined;
      if (claimed) writeThread();
    },
    records: () => records,
    history: () => agentHistory(records),
    /** Saves a record and returns it. */
    append(record) {
      const saved = { id: randomUUID(), at: Date.now(), ...record };
      if (!claimed) writeThread();
      appendFileSync(join(sessionDir, agentMessagesFile), JSON.stringify(saved) + "\n", { mode: 0o600, flush: true });
      claimed = true;
      records = [...records, saved];
      return saved;
    },
    sentAttachment: (type, messageID, attachmentID) => sentAttachment(records, type, messageID, attachmentID),
  };
}

/** The image or text file a saved user message was sent with, as readSentImage and readSentFile answer. */
export function sentAttachment(records, type, messageID, attachmentID) {
  const record = records.find(({ id, role }) => id === messageID && role === "user");
  const attachment = record?.attachments?.find(({ id }) => id === attachmentID);
  return type === "readSentImage" ? sentImage(attachment) : sentText(attachment);
}

/** Whether `record` starts a turn in another session of the agent: a fresh context, or a history handed over. */
function startsSession(record, handedOver) {
  return record.role === "user" && (record.freshContext === true || handedOver.has(record.id));
}

/**
 * The reply a new fork ends with (T3 Code's fork source point), or undefined when `messageID` is not a reply a fork
 * can end with. `session` is the agent's session that holds the reply's turn: the one the reply names, or for a reply
 * saved before replies named theirs, the thread's own while that reply is still its latest message. `holdsHistory`
 * says whether the thread's session holds its conversation at all; `pending` is the thread's own unsettled fork,
 * which a fork from the same reply shares. `agent` is the agent the thread runs on and `moved` whether it has run on
 * another: a reply another agent ran, or may have run, names a session this agent cannot copy. `running` says a turn
 * is under way: it goes on in the thread's session past the latest reply, also before it records its message.
 */
export function forkPoint({
  records, messageID, thread, session, holdsHistory = true, running = false, pending, agent, moved = false,
}) {
  const messages = records.filter(isMessage);
  const reply = messages.find(({ id }) => id === messageID);
  if (!isForkPoint(reply)) return;
  const owner = validID(reply.thread) ? reply.thread : thread;
  const point = (held) => ({ thread: owner, message: messageID, ...(filled(held) && { session: held }) });
  const ranHere = filled(reply.provider) ? reply.provider === agent : !moved;
  if (reply.rewound) return point(ranHere && filled(reply.cursor) ? reply.session : undefined);
  if (filled(reply.session)) return point(ranHere ? reply.session : undefined);
  if (pending?.message === messageID) return { ...pending };
  const own = !running && !validID(reply.thread) && !pending && messages.at(-1) === reply;
  return point(own && holdsHistory ? session : undefined);
}

/**
 * Copies the thread's history through the reply `point` names into the new thread folder `destination`, which the app
 * made empty, with the HTML of the widgets it shows from the source's folder `source`. The copies keep their ids, so
 * the app finds the fork's reply in both threads; they lose the ids that tie a message to the source's composer and
 * queue, and name the thread they came from.
 */
export function writeFork({ records, point, thread, source, destination, agent }) {
  const end = records.findIndex((record) => isMessage(record) && record.id === point.message);
  if (end < 0) throw new Error("The fork's reply is missing.");
  const copied = records.slice(0, end + 1);
  copyWidgets(source, destination, copied.filter(isWidget).map(({ widget }) => widget));
  const lines = copied.map(({ queuedID, submissionID, ...record }) =>
    JSON.stringify(isMessage(record) && !validID(record.thread) ? { ...record, thread } : record) + "\n");
  writeFileSync(join(destination, agentThreadFile),
    JSON.stringify({ version: 1, agent, session: null, fork: point }) + "\n", { flag: "wx", mode: 0o600, flush: true });
  writeFileSync(join(destination, agentMessagesFile), lines.join(""), { flag: "wx", mode: 0o600, flush: true });
}

/** An in-place rewind keeps message IDs and receipts and starts its next turn in a fresh native session. */
export function prepareAgentRewind({ transcript, sessionDir, agent, messageID }) {
  const history = transcript.history();
  const boundary = rewindBoundary(history, messageID);
  if (boundary === undefined) return;
  const records = transcript.records();
  const index = records.findIndex(({ id, role }) => role === "user" && id === messageID);
  const message = records[index];
  if (!message || message.steered || (message.queuedID && !message.model && !message.submissionID)) return;
  // A sidecar must still own the history it opened before the app can replace it.
  const saved = readAgentRecords(sessionDir);
  if (JSON.stringify(saved) !== JSON.stringify(records)) throw new Error("Conversation history changed.");
  if (boundary === 0) return () => {};
  const prefix = saved.slice(0, index);
  const reply = prefix.find(({ id }) => id === history[boundary - 1].id);
  const exact = ["codex", "claude"].includes(agentProviderKind(agent)) && reply?.provider === agent &&
    filled(reply.session) && filled(reply.cursor);
  const fork = exact ? { thread: basename(sessionDir), message: reply.id, session: reply.session } : undefined;
  const lines = prefix.map((record) =>
    JSON.stringify(exact && record === reply ? { ...record, rewound: true } : rewoundRecord(record)) + "\n");
  return (destination) => {
    const options = { flag: "wx", mode: 0o600, flush: true };
    writeFileSync(join(destination, agentMessagesFile), lines.join(""), options);
    writeFileSync(join(destination, agentThreadFile),
      JSON.stringify({ version: 1, agent, session: null, fork, catchUp: { after: null } }) + "\n", options);
  };
}

/**
 * Where the agent cuts its session for the fork `fork` of the thread folder `sessionDir` (T3 Code's fork boundary):
 * the session to copy, the mark of the turn the fork ends with (`cursor`), whether that turn is still the session's
 * latest (`latest`), and otherwise the mark of the turn after it (`next`) when the source's history shows it. Read when
 * the fork's first turn starts, from the source as it is then, since the source may have gone on. Undefined when no
 * session of the agent holds the reply.
 */
export function forkBoundary(sessionDir, fork, records) {
  if (!fork?.session) return;
  const reply = records.find((record) => isMessage(record) && record.id === fork.message);
  const cursor = reply?.session === fork.session ? filled(reply.cursor) : undefined;
  // A rewind can remove the reply or sever it from a session that still holds the discarded turns.
  // A saved exact cursor still names the boundary, but the latest turn is unknown.
  const exact = cursor ? { session: fork.session, cursor, latest: false } : undefined;
  if (reply?.rewound) return exact;
  let source;
  try {
    source = readAgentRecords(join(dirname(sessionDir), fork.thread));
  } catch {
    return exact;
  }
  const at = source.findIndex((record) => isMessage(record) && record.id === fork.message);
  if (at < 0 || source[at].rewound) return exact;
  const later = laterTurns(source.slice(at + 1), fork.session);
  const next = later.findIndex(isReply);
  const starts = later.slice(0, Math.max(next, 0)).filter((record) => record.role === "user" && typeof record.model === "string");
  return {
    session: fork.session, cursor, latest: later.length === 0,
    // Only the turn right after the reply cuts the session there; a steer names no model.
    ...(next >= 0 && starts.length === 1 && filled(later[next].cursor) && { next: later[next].cursor }),
  };
}

const isReply = (record) => record.role === "assistant" && record.isProgress !== true;

/** The source's messages after the fork's reply that its session `session` still took. */
function laterTurns(records, session) {
  const handedOver = new Set(records.filter(isHandoff).map(({ turn }) => turn));
  const later = [];
  for (const record of records.filter(isMessage)) {
    // A turn on Pi left the agent's session where it was.
    if (startsSession(record, handedOver) || record.source === "pi") break;
    if (filled(record.session) && record.session !== session) {
      // The turn ran in another session: so did what it started with.
      const start = later.findLastIndex((earlier) => earlier.role === "user" && typeof earlier.model === "string");
      return later.slice(0, Math.max(start, 0));
    }
    later.push(record);
  }
  return later;
}
