import { randomUUID } from "node:crypto";
import { appendFileSync, existsSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";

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

export const agentThreadFile = "agent-thread.json";
export const agentMessagesFile = "messages.ndjson";
export const agentProviders = ["codex", "claude", "copilot", "opencode"];

const maxImageBase64 = Math.ceil((4 * 1024 * 1024) / 3) * 4;
// Why T3 Code sent a `/compact` on its own (OrchestrationV2IdleCompaction).
const idleCompactions = ["beforeCacheExpires", "onReturn"];

const isMessage = (record) => (record?.role === "user" || record?.role === "assistant") && typeof record.id === "string" &&
  typeof record.text === "string";
const isCompaction = (record) => record?.kind === "compaction" && typeof record.turn === "string" && record.turn !== "";
const isHandoff = (record) => record?.kind === "handoff" && typeof record.turn === "string" && record.turn !== "" &&
  agentProviders.includes(record.provider) && typeof record.model === "string" && record.model !== "";

/** The agent and its session for a thread folder, or undefined when the folder has no agent thread. */
export function readAgentThread(sessionDir) {
  const path = join(sessionDir, agentThreadFile);
  if (!existsSync(path)) return;
  try {
    const value = JSON.parse(readFileSync(path, "utf8"));
    if (!agentProviders.includes(value?.agent)) return;
    return { agent: value.agent, session: typeof value.session === "string" && value.session ? value.session : undefined };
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
    // Forks copy Pi's session file; an agent's session cannot be cut at a message yet.
    canFork: false,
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
  const writeThread = () => writeFileSync(join(sessionDir, agentThreadFile),
    JSON.stringify({ version: 1, agent, session: session ?? null }) + "\n", { mode: 0o600, flush: true });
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
