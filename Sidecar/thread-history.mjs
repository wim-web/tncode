import { existsSync, readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { agentProviderKind } from "./agent-provider.mjs";
import { piWidget } from "./visualize-tools.mjs";

// A started thread may move between an agent's own program and Pi, as it moves between agents. Each side keeps the
// thread's history in its own form in the thread's folder: tncode's own for an agent (agent-transcript.mjs), Pi's
// session file for Pi. When the thread opens on one side, that side takes in what the other added since:
//
// - The agent's history saves Pi's messages as records of its own, marked `source: "pi"` (openAgentTranscript).
// - Pi's session keeps the agent's records in a custom entry, which Pi leaves out of the model's context
//   (worker.mjs).
//
// So the side the thread runs on holds the whole thread, for the transcript, forks and read_thread. The model learns
// what its own session has not seen from a context handoff ahead of the next message (context-handoff.mjs).

/** The marker /clear leaves at the root of a fresh context, naming the conversation before it. */
export const freshContextType = "tncode.freshContext";
export function freshContextPrevious(entry) {
  return entry?.type === "custom" && entry.customType === freshContextType && typeof entry.data?.previousLeaf === "string"
    ? entry.data.previousLeaf : undefined;
}

// A user message in Pi's session names the Pi account and model it went to (`workspaceModel`: { provider, model }).
// The one that carried the agent's part of the thread to the model says so (`workspaceHandoff`: the agent and model
// the thread came from as { fromProvider, fromModel }, or { none: true } when there was nothing to hand over).

/** The custom entry of a Pi session that holds the part of the thread an agent ran, as the agent's records. */
export const agentHistoryType = "tncode.agentHistory";

/** The agent records a Pi session entry holds, or undefined for any other entry. */
export function agentHistoryRecords(entry) {
  if (entry?.type !== "custom" || entry.customType !== agentHistoryType || !Array.isArray(entry.data?.records)) return;
  return entry.data.records.filter((record) => record && typeof record === "object" && typeof record.id === "string");
}

const piRoute = /^(?:local|openai|anthropic|pi(?:-key)?:[a-z0-9][a-z0-9-]{0,63})$/;
/** tncode's name for a Pi account: a saved sign-in, an API key, or the local endpoint. */
export const isPiRoute = (provider) => typeof provider === "string" && piRoute.test(provider);
/** A provider the app knows: an agent, a named Claude account, or a Pi account. */
export const isProvider = (provider) => Boolean(agentProviderKind(provider)) || isPiRoute(provider);

const maxAttachmentBytes = 4 * 1024 * 1024;
const imageMime = (mimeType) => mimeType === "image/png" || mimeType === "image/jpeg";

/** A Pi message's text, without its images and tool calls. */
export function piMessageText(message) {
  if (typeof message.content === "string") return message.content;
  return message.content?.filter((block) => block.type === "text").map((block) => block.text).join("") ?? "";
}

/** How a reply of Pi's ended, for a fork: only one that finished can start a fork. */
export function piReplyStatus(entry) {
  if (entry?.type !== "message" || entry.message.role !== "assistant") return;
  const text = piMessageText(entry.message);
  if (!text) return;
  switch (entry.message.stopReason) {
    case "stop":
      return text.trim() ? "replayable" : "blank";
    case "length":
      return "truncated";
    case "error":
    case "aborted":
      return "interrupted";
  }
}

/** The images a user message of Pi's was sent with, by attachment id. */
export function piSentImages(message) {
  const attachments = message.workspaceInput?.attachments?.filter(({ mimeType }) => imageMime(mimeType)) ?? [];
  const images = Array.isArray(message.content) ? message.content.filter(({ type }) => type === "image") : [];
  // Pi stores images in submission order. With missing blocks the remaining bytes cannot be identified.
  if (attachments.length !== images.length) return new Map();
  return new Map(attachments.flatMap(({ id }, index) => {
    const { data, mimeType } = images[index];
    return imageMime(mimeType) && typeof data === "string" && data.length > 0 &&
      data.length <= Math.ceil(maxAttachmentBytes / 3) * 4 ? [[id, { data, mimeType }]] : [];
  }));
}

/**
 * A Pi session's entries as the app shows them: the current branch, and before each /clear the conversation it left.
 * `manager` is a SessionManager.
 */
export function visibleSessionEntries(manager) {
  const segments = [];
  let branch = manager.getBranch();
  for (let guard = 0; guard < 1000 && branch.length; guard += 1) {
    segments.unshift(branch);
    const previous = freshContextPrevious(branch[0]);
    if (!previous || !manager.getEntry(previous)) break;
    branch = manager.getBranch(previous);
  }
  return segments.flat();
}

/** The text read_thread and a handoff give for a Pi message: what the user wrote, and a mark for each image. */
function shownText({ role, content, workspaceInput }) {
  if (role === "user" && typeof workspaceInput?.text === "string") return workspaceInput.text;
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((block) => block.type === "text" ? block.text : block.type === "image" ? "[Image]" : "").join("");
}

function sentAttachments(message) {
  const attachments = message.workspaceInput?.attachments;
  if (!Array.isArray(attachments) || !attachments.length) return;
  const images = piSentImages(message);
  return attachments.map(({ id, name, mimeType, textData }) => {
    const image = images.get(id);
    return image ? { id, name, mimeType: image.mimeType, imageData: image.data }
      : { id, name, mimeType, ...(typeof textData === "string" && { textData }) };
  });
}

/** The model a Pi turn ran on: the one its message names, or for an older message the one that answered it. */
function turnModel(entries, index) {
  const named = entries[index].message.workspaceModel;
  if (isPiRoute(named?.provider) && typeof named.model === "string" && named.model) {
    return { provider: named.provider, model: named.model };
  }
  for (const entry of entries.slice(index + 1)) {
    if (entry.type !== "message") continue;
    const { role, provider, model } = entry.message;
    if (role === "user") break;
    if (role !== "assistant" || typeof model !== "string" || !model) continue;
    // Pi names its own provider, not the account: the saved sign-in stands for it.
    const route = provider === "local" ? provider : `pi:${provider}`;
    return { model, ...(isPiRoute(route) && { provider: route }) };
  }
  return {};
}

/**
 * The entries of a Pi session, oldest first, as the records an agent's history keeps (agent-transcript.mjs): Pi's own
 * messages and widgets marked `source: "pi"`, and the agent records the session took in as they are. A message keeps
 * its entry's id, so both histories name it alike.
 */
export function piRecords(entries) {
  const records = [];
  // The latest user message, which a widget belongs to, and its model.
  let turn;
  let ran = {};
  // A /clear came before the next user message.
  let fresh = false;
  entries.forEach((entry, index) => {
    const held = agentHistoryRecords(entry);
    if (held) {
      records.push(...held);
      turn = held.findLast(({ role }) => role === "user")?.id ?? turn;
      return;
    }
    if (freshContextPrevious(entry)) fresh = true;
    if (entry.type !== "message" || typeof entry.id !== "string") return;
    const at = Date.parse(entry.timestamp);
    const base = { id: entry.id, ...(Number.isFinite(at) && { at }), source: "pi" };
    const widget = piWidget(entry.message);
    if (widget) {
      if (turn) records.push({ ...base, kind: "visualization", turn, widget: widget.id, title: widget.title });
      return;
    }
    const { role } = entry.message;
    if (role === "user") {
      const attachments = sentAttachments(entry.message);
      const text = shownText(entry.message);
      if (!text && !attachments) return;
      const { workspaceAutomationTaskID: automationTaskID, workspaceHandoff: handoff,
        workspaceQueuedID: queuedID, workspaceSubmissionID: submissionID, workspaceModel } = entry.message;
      const steered = typeof queuedID === "string" && !workspaceModel && typeof submissionID !== "string";
      ran = turnModel(entries, index);
      records.push({
        ...base, role, text, ...ran, ...(typeof automationTaskID === "string" && { automationTaskID }),
        ...(typeof submissionID === "string" && { submissionID }), ...(steered && { steered }),
        ...(attachments && { attachments }), ...(fresh && { freshContext: true }),
      });
      turn = entry.id;
      fresh = false;
      if (handoff && typeof handoff === "object" && handoff.none !== true && ran.provider && ran.model) {
        records.push({
          id: `${entry.id}:handoff`, ...(Number.isFinite(at) && { at }), source: "pi", kind: "handoff", turn: entry.id,
          provider: ran.provider, model: ran.model,
          ...(typeof handoff.fromModel === "string" && handoff.fromModel && { fromModel: handoff.fromModel }),
          ...(isProvider(handoff.fromProvider) && { fromProvider: handoff.fromProvider }),
        });
      }
    } else if (role === "assistant") {
      const text = shownText(entry.message);
      if (!text) return;
      const status = piReplyStatus(entry);
      records.push({
        ...base, role, text, provider: ran.provider ?? "pi",
        ...(["interrupted", "truncated"].includes(status) && { incompleteReply: status }),
        // What Pi said before a tool call is not the turn's answer.
        ...(status === undefined && { isProgress: true }),
      });
    }
  });
  return records;
}

/**
 * The Pi session in a thread's folder as records, or none when the folder has no session. `loadPi` loads Pi's SDK,
 * which only a folder with a session needs.
 */
export async function piSessionRecords(sessionDir, loadPi) {
  if (!existsSync(sessionDir)) return [];
  const files = readdirSync(sessionDir).filter((name) => name.endsWith(".jsonl"));
  if (!files.length) return [];
  if (files.length > 1) throw new Error("This conversation has more than one history file.");
  const { parseSessionEntries, SessionManager } = await loadPi();
  return sessionFileRecords(join(sessionDir, files[0]), { parseSessionEntries, SessionManager });
}

/** The records of one Pi session file. A file without a session's header holds nothing to show. */
export function sessionFileRecords(file, { parseSessionEntries, SessionManager }) {
  const entries = parseSessionEntries(readFileSync(file, "utf8"));
  if (entries[0]?.type !== "session") return [];
  return piRecords(visibleSessionEntries(SessionManager.inMemory(undefined, undefined, entries)));
}
