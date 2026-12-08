import { randomUUID } from "node:crypto";
import { appendFileSync, existsSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { agentProviderKind } from "./agent-provider.mjs";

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
// the model it went to (`model`).
//
// A turn's reply keeps where the agent holds the turn: the agent's session it ran in (`session`) and the agent's own
// mark for its end (`cursor`, what the adapter's turn() returned). A fork copies its source's messages up to a reply
// (T3 Code's fork from a run); each copied message names the thread it came from (`thread`), and the fork's thread
// file names the reply it ends with until the fork's first turn (`fork`: that reply, the thread that ran its turn and
// the agent's session that holds it). That turn makes the fork's own session from it: a copy the agent cuts after the
// reply, or else a new session that gets the copied history as context (agent-worker.mjs).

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
  agentProviderKind(record.provider) && typeof record.model === "string" && record.model !== "";

/** The agent and its session for a thread folder, or undefined when the folder has no agent thread. */
export function readAgentThread(sessionDir) {
  const path = join(sessionDir, agentThreadFile);
  if (!existsSync(path)) return;
  try {
    const value = JSON.parse(readFileSync(path, "utf8"));
    if (!agentProviderKind(value?.agent)) return;
    const fork = validID(value.fork?.thread) && filled(value.fork.message)
      ? { thread: value.fork.thread, message: value.fork.message, ...(filled(value.fork.session) && { session: value.fork.session }) }
      : undefined;
    return { agent: value.agent.toLowerCase(), session: filled(value.session), ...(fork && { fork }) };
  } catch {
    return;
  }
}

/** The saved messages, compactions and handoffs, oldest first. Lines a crash cut short are skipped. */
export function readAgentRecords(sessionDir) {
  const path = join(sessionDir, agentMessagesFile);
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8").split("\n").flatMap((line) => {
    if (!line.trim()) return [];
    try {
      const record = JSON.parse(line);
      return isMessage(record) || isCompaction(record) || isHandoff(record) ? [record] : [];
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
      handoffs.set(record.turn, [...(handoffs.get(record.turn) ?? []),
        { provider: record.provider, model: record.model, ...(fromModel && { fromModel }) }]);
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
  return records.filter(isMessage).map(({ id, role, text, queuedID, submissionID, automationTaskID, attachments,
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
  }));
}

/**
 * Opens the thread folder's history for `agent`. Throws when the folder holds Pi's history or another agent's.
 *
 * The thread belongs to its agent from its first message, as the app locks the model picker then: an unsent draft
 * may move to another agent or to Pi, so the folder names its agent only once it has a message.
 */
export function openAgentTranscript(sessionDir, { agent }) {
  // The app's model picker locks on the same file (WorkspaceStore.hasSavedHistory).
  let claimed = existsSync(join(sessionDir, agentMessagesFile));
  const saved = claimed ? readAgentThread(sessionDir) : undefined;
  if (saved && saved.agent !== agent) throw new Error("This conversation was made with another agent.");
  if (readdirSync(sessionDir).some((name) => name.endsWith(".jsonl"))) {
    throw new Error("This conversation was made with Pi.");
  }
  let session = saved?.session;
  let fork = saved?.fork;
  const writeThread = () => writeFileSync(join(sessionDir, agentThreadFile),
    JSON.stringify({ version: 1, agent, session: session ?? null, ...(fork && { fork }) }) + "\n", { mode: 0o600, flush: true });
  // Earlier versions named the agent when the draft opened; with no message yet, the draft is still unclaimed.
  if (!claimed) rmSync(join(sessionDir, agentThreadFile), { force: true });
  else if (!saved) writeThread();
  let records = readAgentRecords(sessionDir);

  return {
    get session() { return session; },
    saveSession(id) {
      if (typeof id !== "string" || !id || id === session) return;
      session = id;
      if (claimed) writeThread();
    },
    /** The reply this fork ends with, until its first turn made the fork's own session. */
    get fork() { return fork; },
    settleFork() {
      if (!fork) return;
      fork = undefined;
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
    sentAttachment(type, messageID, attachmentID) {
      const record = records.find(({ id, role }) => id === messageID && role === "user");
      const attachment = record?.attachments?.find(({ id }) => id === attachmentID);
      return type === "readSentImage" ? sentImage(attachment) : sentText(attachment);
    },
  };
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
 * which a fork from the same reply shares.
 */
export function forkPoint({ records, messageID, thread, session, holdsHistory = true, pending }) {
  const messages = records.filter(isMessage);
  const reply = messages.find(({ id }) => id === messageID);
  if (!isForkPoint(reply)) return;
  const owner = validID(reply.thread) ? reply.thread : thread;
  const point = (held) => ({ thread: owner, message: messageID, ...(filled(held) && { session: held }) });
  if (filled(reply.session)) return point(reply.session);
  if (pending?.message === messageID) return { ...pending };
  const own = !validID(reply.thread) && !pending && messages.at(-1) === reply;
  return point(own && holdsHistory ? session : undefined);
}

/**
 * Copies the thread's history through the reply `point` names into the new thread folder `destination`, which the app
 * made empty. The copies keep their ids, so the app finds the fork's reply in both threads; they lose the ids that
 * tie a message to the source's composer and queue, and name the thread they came from.
 */
export function writeFork({ records, point, thread, destination, agent }) {
  const end = records.findIndex((record) => isMessage(record) && record.id === point.message);
  if (end < 0) throw new Error("The fork's reply is missing.");
  const lines = records.slice(0, end + 1).map(({ queuedID, submissionID, ...record }) =>
    JSON.stringify(isMessage(record) && !validID(record.thread) ? { ...record, thread } : record) + "\n");
  writeFileSync(join(destination, agentThreadFile),
    JSON.stringify({ version: 1, agent, session: null, fork: point }) + "\n", { flag: "wx", mode: 0o600, flush: true });
  writeFileSync(join(destination, agentMessagesFile), lines.join(""), { flag: "wx", mode: 0o600, flush: true });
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
  let later;
  try {
    const source = readAgentRecords(join(dirname(sessionDir), fork.thread));
    const at = source.findIndex((record) => isMessage(record) && record.id === fork.message);
    if (at >= 0) later = laterTurns(source.slice(at + 1), fork.session);
  } catch {
    later = undefined;
  }
  // A source that cannot be read may have gone on.
  if (!later) return { session: fork.session, cursor, latest: false };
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
    if (startsSession(record, handedOver)) break;
    if (filled(record.session) && record.session !== session) {
      // The turn ran in another session: so did what it started with.
      const start = later.findLastIndex((earlier) => earlier.role === "user" && typeof earlier.model === "string");
      return later.slice(0, Math.max(start, 0));
    }
    later.push(record);
  }
  return later;
}
