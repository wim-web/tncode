import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { dirname, isAbsolute, join } from "node:path";
import { createInterface } from "node:readline";
import { createAgentQuestions } from "./agent-questions.mjs";
import { agentHistory, readAgentRecords, sentAttachment } from "./agent-transcript.mjs";
import { chatInstructions } from "./chat-instructions.mjs";
import { hasOtherAgentProjectSkills, withOtherAgentSkills } from "./agent-skills.mjs";
import { commitPrompt, formatCommitMessage } from "./commit-message.mjs";
import { isSlashCommand, recoveryContext } from "./context-handoff.mjs";
import { prepareRewind, rewindBoundary, rewoundRecord } from "./conversation-rewind.mjs";
import { createContextUsageReporter, piCompaction, piContextUsage, piLiveContextUsage } from "./context-usage.mjs";
import { reviewGuidePrompt, reviewGuideReply } from "./review-guide.mjs";
import { formatPullRequestContent, pullRequestContentPrompt } from "./pull-request-content.mjs";
import { threadTitlePrompt, threadTitleReply } from "./thread-title.mjs";
import { createExtensionUI } from "./extension-ui.mjs";
import { applyExtensionFlags, piLaunchOptions, piMcpToolOptions, piToolSearchAllowed } from "./launch-args.mjs";
import { connectMcpTools } from "./mcp-bridge.mjs";
import { startThreadMcpServers } from "./thread-mcp-servers.mjs";
import { copyWidgets, createVisualizeTools, piWidget } from "./visualize-tools.mjs";
import { createAutomationTools } from "./automation-tools.mjs";
import { createPullRequestTools } from "./pull-request-tools.mjs";
import { createDelegationTools } from "./delegation-tools.mjs";
import { createSecretRequests } from "./secret-requests.mjs";
import {
  agentHistoryRecords, agentHistoryType, freshContextPrevious, freshContextType, isPiRoute, isProvider,
  piMessageText as messageText, piRecords,
  piReplyStatus as forkReplyStatus, piSentImages as sentImageBlocks, visibleSessionEntries,
} from "./thread-history.mjs";
import { createThreadReader, promptHandoff, threadContextNote, withInlineContext } from "./thread-reader.mjs";
import { createTncodeExtension, parseCompactCommand, sessionCommands } from "./tncode-extension.mjs";
import { fileChangeTools, installToolApproval, toolPermissions } from "./tool-approval.mjs";
import { createWorkerOutput } from "./worker-output.mjs";
import { offeredThinkingLevels } from "./pi-models.mjs";
const write = process.stdout.write.bind(process.stdout);
process.stdout.write = process.stderr.write.bind(process.stderr);

// Pi's own code and extensions (its MCP support, for one) look the Pi folder up themselves. Point them at the
// user's, as the pi command does; models and credentials still come from the app.
if (process.env.TNCODE_PI_HOME) process.env.PI_CODING_AGENT_DIR = process.env.TNCODE_PI_HOME;

const {
  createAgentSession,
  createExtensionRuntime,
  createToolSearchExtension,
  DefaultResourceLoader,
  formatDimensionNote,
  hasTrustRequiringProjectResources,
  loadSkillsFromDir,
  ModelRuntime,
  parseArgs,
  parseSessionEntries,
  ProjectTrustStore,
  resizeImage,
  SessionManager,
  SettingsManager,
} = await import("@earendil-works/pi-coding-agent");
// Pi's `DEFAULT_THINKING_LEVEL`, for a thread that has not chosen an effort. Pi moves it to the nearest level the model offers.
const defaultThinkingLevel = "medium";
// T3 Code's `DEFAULT_TEXT_GENERATION_REASONING_EFFORT`: commit messages run cheaper than conversations.
const defaultCommitThinkingLevel = "low";

const input = createInterface({ input: process.stdin, crlfDelay: Infinity });
const { emit, close: closeOutput, setResponseStreaming } = createWorkerOutput(write);
const contextReporter = createContextUsageReporter(emit);
// The count of the current turn's last compaction, which stands for Pi's own reading when it has none (T3 Code's
// latestCompactionAfterTokens).
let turnCompactionTokens;
const pendingCredentials = new Map();
const redacted = "[API key removed]";
// tncode's routes for Pi: "pi:<id>" is a Pi provider's saved sign-in, "pi-key:<id>" its API key in the Keychain
// ("openai" and "anthropic" from before every Pi provider could be added), and "local" a loopback endpoint.
const piProviderID = /^[a-z0-9][a-z0-9-]{0,63}$/;
function loginProviderFor(route) {
  const id = typeof route === "string" && route.startsWith("pi:") ? route.slice(3) : undefined;
  return id && piProviderID.test(id) ? id : undefined;
}
function apiKeyProviderFor(route) {
  if (route === "openai" || route === "anthropic") return route;
  const id = typeof route === "string" && route.startsWith("pi-key:") ? route.slice(7) : undefined;
  return id && piProviderID.test(id) ? id : undefined;
}
function piProviderFor(route) {
  return loginProviderFor(route) ?? apiKeyProviderFor(route) ?? route;
}
const savedLoginError = "Your saved sign-in is unavailable. Sign in again in Settings › Providers.";
const oauthSecrets = new Set();
let nextRequest = 0;
let credential;
let savedLogin;
let session;
let manager;
// The Pi account and model the thread is open on, which each message it sends keeps.
let route;
let inheritedCutoff;
let ready = false;
let initializing = false;
let connected = true;
let active;
let approvals;
let questions;
let secrets;
let extensionUI;
let threadReader;
let pullRequests;
let delegation;
let automations;
let mcpServers = [];
let mcpClients = [];
let textRequest;
const steeredMessages = new WeakMap();
const validID = (id) => typeof id === "string" && /^[a-f0-9-]{36}$/i.test(id);
const directMcpTools = new Set(["mcp__tncode_threads__read_thread", "mcp__tncode_secrets__request_secret"]);
const maxAttachments = 100;
// The app shrinks images under Pi's default resize budget, strictly below 4.5 MiB of base64. Text has its own limit.
const maxAttachmentBase64 = 4.5 * 1024 * 1024;
const maxTotalAttachmentBytes = 20 * 1024 * 1024;
const maxTextAttachmentBytes = 64 * 1024;

function requestCredential(operation) {
  if (!connected) return Promise.reject(new Error("Host disconnected"));
  const requestID = String(++nextRequest);
  return new Promise((resolve, reject) => {
    const timeout = setTimeout(() => {
      pendingCredentials.delete(requestID);
      reject(new Error("Keychain request timed out"));
    }, 15_000);
    pendingCredentials.set(requestID, { resolve, reject, timeout });
    emit({ type: "credential", requestID, operation });
  });
}

function redact(text) {
  if (typeof text !== "string") return text;
  if (credential) text = text.replaceAll(credential, redacted);
  for (const secret of oauthSecrets) text = text.replaceAll(secret, "[Pi login token removed]");
  return text;
}

function redactValue(value) {
  if (typeof value === "string") return redact(value);
  if (Array.isArray(value)) return value.map(redactValue);
  if (value && typeof value === "object") {
    return Object.fromEntries(Object.entries(value).map(([key, item]) =>
      value.type === "image" && key === "data" ? [key, item] : [redact(key), redactValue(item)]));
  }
  return value;
}

function guardModelStream(runtime) {
  const stream = runtime.streamSimple.bind(runtime);
  runtime.streamSimple = (...args) => {
    const incoming = stream(...args);
    return {
      async *[Symbol.asyncIterator]() {
        for await (const event of incoming) {
          yield event.type === "done" || event.type === "error" ? redactValue(event) : event;
        }
      },
      async result() {
        return redactValue(await incoming.result());
      },
    };
  };
}

function sentTextFile(attachment) {
  const { mimeType, textData: data } = attachment ?? {};
  if (mimeType !== "text/plain" || typeof data !== "string" ||
      data.length > 4 * Math.ceil(maxTextAttachmentBytes / 3)) return;
  const bytes = Buffer.from(data, "base64");
  if (!bytes.length || bytes.length > maxTextAttachmentBytes ||
      bytes.includes(0) || bytes.toString("base64") !== data) return;
  try { new TextDecoder("utf-8", { fatal: true }).decode(bytes); }
  catch { return; }
  return { mimeType, data };
}

// After /clear the conversation continues on a new root; the app still shows what came before it.
function visibleBranch() {
  const visible = visibleSessionEntries(manager);
  return inheritedCutoff ? visible.slice(visible.findIndex(({ id }) => id === inheritedCutoff) + 1) : visible;
}

/**
 * Takes in the part of the thread an agent's program ran since this session last saw it (thread-history.mjs):
 * `records` is the agent's history in the thread's folder, and the ones the session lacks go into an entry Pi keeps
 * out of the model's context. The next message hands them to the model (receivedHistory).
 */
function takeAgentHistory(records) {
  if (!records.length) return;
  const known = new Set(piRecords(manager.getEntries()).map(({ id }) => id));
  // What the agent's history took from this session names the entry it came from.
  const added = records.filter((record) => !known.has(record.id) && !(record.source === "pi" && known.has(record.turn)));
  if (added.some(({ role }) => role === "user" || role === "assistant")) {
    manager.appendCustomEntry(agentHistoryType, { records: added });
  }
}

/** The agent's part of the thread that Pi's session holds and the model has not been told. */
function owedHistory() {
  const branch = manager.getBranch();
  const told = branch.findLastIndex((entry) => entry.type === "message" && entry.message.role === "user" &&
    entry.message.workspaceHandoff);
  const first = branch.findIndex((entry, index) => index > told && agentHistoryRecords(entry)?.length);
  if (first < 0) return;
  const visible = visibleBranch();
  const at = visible.findIndex(({ id }) => id === branch[first].id);
  return {
    records: piRecords(visible),
    // The messages the session held before the agent's part came in.
    after: at > 0 ? piRecords(visible.slice(0, at)).at(-1)?.id : undefined,
    owed: branch.slice(first).flatMap((entry) => agentHistoryRecords(entry) ?? []),
  };
}

/**
 * T3 Code's provider switch for a thread that moved here from an agent's program: the context block that goes ahead
 * of the message, with what Pi's session has not seen (context-handoff.mjs), and the note the message keeps of it.
 * Undefined when nothing is owed. A fresh context asks for none, and a message that opens with a command leaves it
 * for the next one, since Pi expands a command only at the start of the text. Throws when the request leaves no room.
 */
function receivedHistory(text, prepared, command) {
  if (command.freshContext === true || isSlashCommand(text)) return;
  const history = owedHistory();
  if (!history) return;
  const window = session.model?.contextWindow;
  const context = recoveryContext({
    threadID: manager.getSessionId(), records: history.records, after: history.after, userText: text,
    attachments: prepared.input?.attachments,
    modelContextWindow: Number.isInteger(window) && window > 0 ? window : undefined,
  });
  if (!context) return { note: { none: true } };
  const previous = history.owed.findLast((record) => record.role === "user" && typeof record.model === "string");
  return {
    context: redact(context),
    note: {
      ...(previous?.model && { fromModel: previous.model }),
      ...(isProvider(previous?.provider) && { fromProvider: previous.provider }),
    },
  };
}

/** The handoff a user message of Pi's started with, as the transcript shows it (TranscriptHandoffRow). */
function sentHandoff({ workspaceModel: to, workspaceHandoff: from }) {
  if (!from || typeof from !== "object" || from.none === true || !isPiRoute(to?.provider) ||
      typeof to.model !== "string" || !to.model) return;
  return {
    provider: to.provider, model: to.model,
    ...(typeof from.fromModel === "string" && from.fromModel && { fromModel: from.fromModel }),
    ...(isProvider(from.fromProvider) && from.fromProvider !== to.provider && { fromProvider: from.fromProvider }),
  };
}

function startFreshContext() {
  const previousLeaf = manager.getLeafId();
  if (!previousLeaf) return;
  manager.resetLeaf();
  manager.appendCustomEntry(freshContextType, { previousLeaf });
  session.agent.state.messages = manager.buildSessionContext().messages;
  contextReporter.usage(undefined);
}

function readSentAttachment({ type, requestID, messageID, attachmentID }) {
  if (!session || !validID(requestID) || !validID(attachmentID) || typeof messageID !== "string") return;
  const visible = visibleBranch();
  const entry = visible.find(({ id }) => id === messageID);
  if (!entry) {
    // A message of the part of the thread an agent ran.
    const value = sentAttachment(visible.flatMap((held) => agentHistoryRecords(held) ?? []), type, messageID, attachmentID);
    emit(type === "readSentImage" ? { type: "sentImage", requestID, image: value } : { type: "sentFile", requestID, file: value });
    return;
  }
  const message = entry?.type === "message" && entry.message.role === "user" ? entry.message : undefined;
  if (type === "readSentImage") {
    emit({ type: "sentImage", requestID, image: message && sentImageBlocks(message).get(attachmentID) });
  } else {
    const file = sentTextFile(message?.workspaceInput?.attachments?.find(({ id }) => id === attachmentID));
    emit({ type: "sentFile", requestID, file });
  }
}

function history() {
  const current = new Set(manager.getBranch().map(({ id }) => id));
  return visibleBranch().flatMap((entry) => {
    // The part of the thread an agent ran shows as the agent's history shows it. Pi forks from its own replies.
    const held = agentHistoryRecords(entry);
    if (held) return agentHistory(held).map((message) => ({ ...message, text: redact(message.text), canFork: false }));
    if (entry.type !== "message") return [];
    // A widget shows where Pi called show_widget.
    const widget = piWidget(entry.message);
    if (widget) {
      const title = redact(widget.title);
      return [{ id: entry.id, role: "assistant", text: title, widget: { id: widget.id, title }, canFork: false }];
    }
    const { role } = entry.message;
    if (role !== "user" && role !== "assistant") return [];
    const { workspaceInput, workspaceQueuedID, workspaceSubmissionID, workspaceAutomationTaskID } = entry.message;
    const attachments = workspaceInput?.attachments;
    const text = redact(workspaceInput?.text ?? messageText(entry.message));
    const forkStatus = forkReplyStatus(entry);
    const images = sentImageBlocks(entry.message);
    const handoff = role === "user" ? sentHandoff(entry.message) : undefined;
    return text || attachments?.length ? [{
      id: entry.id, role, text, queuedID: workspaceQueuedID, submissionID: workspaceSubmissionID,
      automationTaskID: workspaceAutomationTaskID,
      attachments: attachments?.map(({ id, name, mimeType, textData }) => ({
        id, name, mimeType, hasImage: images.has(id),
        hasText: mimeType === "text/plain" ? Boolean(sentTextFile({ mimeType, textData })) : undefined,
      })),
      canFork: forkStatus === "replayable" && current.has(entry.id),
      incompleteReply: ["interrupted", "truncated"].includes(forkStatus) ? forkStatus : undefined,
      ...(handoff && { handoffs: [handoff] }),
    }] : [];
  });
}

function savedBranchPrefix(sourceFile, sourceID, cutoff) {
  const [header, ...saved] = parseSessionEntries(readFileSync(sourceFile, "utf8"));
  if (header?.type !== "session" || header.id !== sourceID) throw new Error();
  const byID = new Map(saved.map((entry) => [entry.id, entry]));
  const prefix = [];
  const visited = new Set();
  for (let id = cutoff; id !== null;) {
    const entry = byID.get(id);
    if (!entry || visited.has(id)) throw new Error();
    visited.add(id);
    if (entry.type === "message") {
      const { workspaceQueuedID, workspaceSubmissionID, ...message } = entry.message;
      prefix.push({ ...entry, message });
    } else {
      prefix.push(entry);
    }
    id = entry.parentId;
  }
  if (forkReplyStatus(prefix[0]) !== "replayable") throw new Error();
  return prefix.reverse();
}

function writeBranchedSession({ cwd, sourceFile, threadID, destination, prefix }) {
  // Pi's createBranchedSession switches the active manager and chooses its own session ID.
  const header = SessionManager.inMemory(cwd, { id: threadID, parentSession: sourceFile }).getHeader();
  const contents = [header, ...prefix].map((entry) => JSON.stringify(entry) + "\n").join("");
  writeFileSync(destination, contents, { flag: "wx", mode: 0o600, flush: true });
  // The widgets the copied history shows.
  copyWidgets(dirname(sourceFile), dirname(destination),
    prefix.map((entry) => entry.type === "message" && piWidget(entry.message)?.id).filter(Boolean));
}

// A running turn does not hold the fork, as T3 Code forks from a finished run while a later one runs: the fork ends at a
// reply that has finished, and Pi writes each entry to the session file as it ends, so the saved branch through that
// reply is whole while the turn adds to it.
function forkConversation({ threadID, messageID }) {
  if (!validID(threadID) || typeof messageID !== "string") return;
  const finish = (error) => emit({ type: "forked", threadID, error });
  if (!session) return finish("Wait for the conversation to open before forking.");
  if (threadID === manager.getSessionId()) return finish("Choose a new conversation for the fork.");
  const branch = manager.getBranch();
  const cutoff = branch.findIndex((entry) => entry.id === messageID);
  if (forkReplyStatus(branch[cutoff]) !== "replayable") return finish("Choose a completed text response on the active conversation branch.");

  const sourceFile = manager.getSessionFile();
  let prefix;
  try {
    prefix = savedBranchPrefix(sourceFile, manager.getSessionId(), messageID);
    if (prefix.length !== cutoff + 1 || prefix.some(({ id }, index) => branch[index].id !== id)) throw new Error();
  } catch {
    return finish("The source history is missing or incomplete. Reconnect before trying again.");
  }

  try {
    const destination = join(dirname(manager.getSessionDir()), threadID, threadID + ".jsonl");
    writeBranchedSession({ cwd: manager.getCwd(), sourceFile, threadID, destination, prefix });
    finish();
  } catch {
    finish("Could not save the fork history. Try again.");
  }
}

/** Save the retained entries exactly as Pi saw them, including the earlier roots linked by /clear. */
function preparePiRewind(messageID) {
  // The visible history of a side chat omits its inherited context.
  if (inheritedCutoff) return;
  const boundary = rewindBoundary(history(), messageID);
  if (boundary === undefined) return;
  const visible = visibleBranch();
  const index = visible.findIndex(({ id }) => id === messageID);
  const message = visible[index]?.message;
  if (message?.workspaceQueuedID && !message.workspaceModel && !message.workspaceSubmissionID) return;
  if (boundary === 0 && index < 0) return () => {};
  if (message?.role !== "user") return;

  const [header, ...saved] = parseSessionEntries(readFileSync(manager.getSessionFile(), "utf8"));
  if (header?.type !== "session" || header.id !== manager.getSessionId()) throw new Error("Invalid session header.");
  const byID = new Map(saved.map((entry) => [entry.id, entry]));
  if (byID.size !== saved.length) throw new Error("Duplicate session entry IDs.");
  let previous = null;
  const visited = new Set();
  for (const entry of visible.slice(0, index + 1)) {
    if (visited.has(entry.id) || JSON.stringify(entry) !== JSON.stringify(byID.get(entry.id)) ||
        (entry.parentId !== previous && !(entry.parentId === null && freshContextPrevious(entry) === previous))) {
      throw new Error("Conversation branch changed.");
    }
    visited.add(entry.id);
    previous = entry.id;
  }
  if (boundary === 0) return () => {};
  const prefix = visible.slice(0, index).map((entry) => {
    const records = agentHistoryRecords(entry);
    return records ? { ...entry, data: { ...entry.data, records: records.map(rewoundRecord) } } : entry;
  });
  const lines = [header, ...prefix].map((entry) => JSON.stringify(entry) + "\n").join("");
  return (destination) => writeFileSync(join(destination, header.id + ".jsonl"), lines,
    { flag: "wx", mode: 0o600, flush: true });
}

function supportsImages() {
  return session.model?.input.includes("image") === true;
}

function prepareInput(text, attachments = []) {
  if (typeof text !== "string" || !Array.isArray(attachments) || attachments.length > maxAttachments ||
      (!text.trim() && !attachments.length)) {
    throw new Error(`Enter a message or attach up to ${maxAttachments} files.`);
  }
  const parts = [redact(text)];
  const images = [];
  const metadata = [];
  const ids = new Set();
  let bytes = 0;
  for (const attachment of attachments) {
    const { id, name, payload } = attachment ?? {};
    const { mimeType, data } = payload ?? {};
    if (!validID(id) || ids.has(id) || typeof name !== "string" || !name ||
        typeof data !== "string" || data.length >= maxAttachmentBase64) {
      throw new Error("Attach the unavailable files again or remove them to send.");
    }
    const decoded = Buffer.from(data, "base64");
    if (!decoded.length || decoded.toString("base64") !== data) {
      throw new Error("Attach the unavailable files again or remove them to send.");
    }
    bytes += decoded.length;
    if (bytes > maxTotalAttachmentBytes) throw new Error("Attachments must total 20 MB or less.");
    const safeName = redact(name);
    let textData;
    if (mimeType === "text/plain") {
      if (decoded.length > maxTextAttachmentBytes || decoded.includes(0)) {
        throw new Error("Choose a UTF-8 text file of 64 KB or smaller.");
      }
      let content;
      try { content = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(decoded); }
      catch { throw new Error("Choose a UTF-8 text file."); }
      const safeText = redact(content);
      parts.push(`Attached text file ${JSON.stringify(safeName)}:\n${safeText}`);
      textData = Buffer.from(safeText, "utf8").toString("base64");
    } else if (
      (mimeType === "image/png" && decoded.subarray(0, 8).toString("hex") === "89504e470d0a1a0a") ||
      (mimeType === "image/jpeg" && decoded.subarray(0, 3).toString("hex") === "ffd8ff")
    ) {
      if (!supportsImages()) throw new Error("This model does not support image input.");
      const limits = session.model?.inputLimits?.images;
      if (limits?.maxPerMessage && images.length >= limits.maxPerMessage) {
        throw new Error(`This model accepts up to ${limits.maxPerMessage} images per message.`);
      }
      images.push({ name: safeName, decoded, mimeType });
    } else {
      throw new Error("Choose a PNG, JPEG, or UTF-8 text file.");
    }
    ids.add(id);
    metadata.push({ id, name: safeName, mimeType, textData });
  }
  return {
    prompt: parts.filter(Boolean).join("\n\n"),
    images,
    input: metadata.length ? { text: redact(text), attachments: metadata } : undefined,
  };
}

async function prepareImages(prepared) {
  const images = [];
  const parts = [prepared.prompt];
  for (const { name, decoded, mimeType } of prepared.images) {
    const resized = await resizeImage(decoded, mimeType, session.model?.inputLimits?.images?.resize);
    if (!resized) throw new Error(`Could not prepare image ${JSON.stringify(name)}.`);
    images.push({ type: "image", mimeType: resized.mimeType, data: resized.data });
    parts.push(formatDimensionNote(resized));
  }
  return { ...prepared, images, prompt: parts.filter(Boolean).join("\n\n") };
}

function localModel(runtime, config) {
  const url = new URL(config.endpoint);
  if (!["http:", "https:"].includes(url.protocol) ||
      !["127.0.0.1", "localhost", "[::1]"].includes(url.hostname) ||
      url.username || url.password || url.search || url.hash) {
    throw new Error("Enter a loopback URL such as http://127.0.0.1:11434/v1.");
  }
  runtime.registerProvider("local", {
    api: "openai-completions",
    baseUrl: url.href.replace(/\/$/, ""),
    models: [{
      id: config.model,
      name: config.model,
      input: config.localImages === true ? ["text", "image"] : ["text"],
      reasoning: false,
      contextWindow: config.contextWindow,
      maxTokens: Math.min(2048, config.contextWindow - 4096),
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      compat: { maxTokensField: "max_tokens", supportsStore: false },
    }],
  });
}

function hasForkHistory(manager, cutoffID) {
  const visited = new Set();
  let id = manager.getLeafId();
  let found = false;
  while (id) {
    const entry = manager.getEntry(id);
    if (!entry || visited.has(id)) return false;
    visited.add(id);
    // Older forks can end at an interrupted or whitespace-only reply.
    if (id === cutoffID && forkReplyStatus(entry)) found = true;
    if (entry.parentId === null) return found;
    id = entry.parentId;
  }
  return false;
}

async function savedLoginStore(provider, profile) {
  const loginDir = process.env.TNCODE_LOGIN_DIR;
  const authPath = loginDir && isAbsolute(loginDir) ? join(loginDir, "auth.json") : undefined;
  // The pinned SDK does not export its file backend through the package entry point.
  const sdk = import.meta.resolve("@earendil-works/pi-coding-agent");
  const { FileAuthStorageBackend } = await import(new URL("./core/auth-storage.js", sdk));
  const backend = authPath && new FileAuthStorageBackend(authPath);
  function parse(contents) {
    try {
      const data = JSON.parse(contents?.replace(/^\uFEFF/, "") || "{}");
      if (data && typeof data === "object" && !Array.isArray(data)) return data;
    } catch {}
    throw new Error(savedLoginError);
  }
  function matchingLogin(current) {
    if (current?.type !== "oauth" ||
        typeof current.access !== "string" || !current.access ||
        typeof current.refresh !== "string" || !current.refresh ||
        !Number.isFinite(current.expires) ||
        (current.accountId != null && typeof current.accountId !== "string")) return;
    const fingerprint = createHash("sha256").update(loginDir + "\0" + (current.accountId ?? "")).digest("hex");
    if (profile !== fingerprint) return;
    oauthSecrets.add(current.access);
    oauthSecrets.add(current.refresh);
    return current;
  }
  return {
    provider,
    async read(id, options) {
      if (id !== provider || !authPath || !existsSync(authPath)) return;
      return backend.withLockAsync(async (contents) => ({ result: matchingLogin(parse(contents)[id]) }), options);
    },
    async list(options) {
      return await this.read(provider, options) ? [{ providerId: provider, type: "oauth" }] : [];
    },
    async modify(id, refresh, options) {
      if (id !== provider || !authPath || !existsSync(authPath)) return;
      return backend.withLockAsync(async (contents) => {
        const data = parse(contents);
        const current = matchingLogin(data[id]);
        if (!current) return { result: undefined };
        // OAuth errors can contain the token response body.
        const updated = await refresh(current).catch(() => { throw new Error(savedLoginError); });
        if (updated === undefined) return { result: current };
        const next = matchingLogin(updated);
        if (!next) throw new Error(savedLoginError);
        return { result: next, next: JSON.stringify({ ...data, [id]: next }, null, 2) };
      }, options);
    },
    async delete() { throw new Error("Sign out of the saved login in Pi."); },
  };
}

// The Keychain holds a plain key, or for providers whose Pi entry asks more (Amazon Bedrock, Cloudflare and others)
// the JSON of Pi's API-key credential: an optional key and the provider's settings.
function storedCredential(value) {
  if (typeof value !== "string" || !value) return;
  if (!value.startsWith("{")) return { key: value };
  try {
    const { key, env } = JSON.parse(value);
    if (key !== undefined && (typeof key !== "string" || !key)) return;
    if (env !== undefined && (!env || typeof env !== "object" || Array.isArray(env) ||
        Object.values(env).some((item) => typeof item !== "string"))) return;
    return { key, env };
  } catch {}
}

async function prepareCredential() {
  if (savedLogin) return Boolean(await savedLogin.read(savedLogin.provider));
  const stored = storedCredential(await requestCredential("read"));
  credential = stored?.key;
  return Boolean(stored);
}

async function modelRuntime(config) {
  const loginProvider = loginProviderFor(config.provider);
  if ((!loginProvider && !apiKeyProviderFor(config.provider) && config.provider !== "local") ||
      typeof config.model !== "string" || !config.model.trim() ||
      !Number.isInteger(config.contextWindow) || config.contextWindow < 8192) {
    throw new Error("Choose a provider and enter a model ID in Settings.");
  }
  const credentials = {
    async read(provider) {
      if (provider !== piProviderFor(config.provider)) return undefined;
      const stored = storedCredential(await requestCredential("read"));
      if (!stored) return undefined;
      credential = stored.key;
      return { type: "api_key", ...stored };
    },
    async list() {
      return await requestCredential("exists") ? [{ providerId: piProviderFor(config.provider), type: "api_key" }] : [];
    },
    async modify() { throw new Error("Credential updates belong to the macOS app"); },
    async delete() { throw new Error("Credential removal belongs to the macOS app"); },
  };
  if (loginProvider) savedLogin = await savedLoginStore(loginProvider, config.piLoginProfile);
  const runtime = await ModelRuntime.create({
    credentials: savedLogin ?? credentials,
    modelsPath: null,
    allowModelNetwork: false,
    refreshOnCreate: false,
  });
  if (loginProvider) {
    const provider = runtime.getProvider(loginProvider);
    if (!provider?.auth?.oauth) throw new Error("This Pi provider has no sign-in.");
    runtime.registerNativeProvider({ ...provider, auth: { oauth: provider.auth.oauth } });
  } else if (config.provider !== "local" && !runtime.getProvider(piProviderFor(config.provider))?.auth?.apiKey) {
    throw new Error("This Pi provider has no API key entry.");
  }
  if (config.provider === "local") localModel(runtime, config);
  guardModelStream(runtime);
  return runtime;
}

function configuredModel(runtime, config) {
  const model = runtime.getModel(piProviderFor(config.provider), config.model);
  if (!model) throw new Error("This model is unavailable for the selected provider in the bundled Pi catalog.");
  return model;
}

async function generateTextResponse(command) {
  const { config, patch, style } = command;
  const guide = command.type === "generateReviewGuide";
  const pullRequest = command.type === "generatePullRequestContent";
  const title = command.type === "generateThreadTitle";
  textRequest = new AbortController();
  const runtime = await modelRuntime(config);
  const model = configuredModel(runtime, config);
  if (!await prepareCredential()) throw new Error(savedLogin ? savedLoginError : "Save an API key for this model in Settings.");
  const prompt = title ? threadTitlePrompt(command, redact)
    : guide ? reviewGuidePrompt(command) : pullRequest ? pullRequestContentPrompt(command) : commitPrompt(command);
  if (pullRequest) {
    if (redact(prompt.content) !== prompt.content) throw new Error(savedLogin
      ? "The pull request changes contain a saved Pi login token." : "The pull request changes contain the configured API key.");
  } else if (guide) {
    if (redact(command.context) !== command.context || redact(prompt.systemPrompt) !== prompt.systemPrompt) {
      throw new Error("The review guide input contains a configured credential.");
    }
  } else if (!title) {
    if (redact(patch) !== patch) throw new Error(savedLogin
      ? "The selected changes contain a saved Pi login token." : "The selected changes contain the configured API key.");
    if ((style === "custom" && redact(prompt.guidance) !== prompt.guidance) || redact(prompt.examples) !== prompt.examples) {
      throw new Error(savedLogin ? "The commit writing instructions or examples contain a saved Pi login token."
        : "The commit writing instructions or examples contain the configured API key.");
    }
  }
  const reply = await runtime.completeSimple(model, {
    systemPrompt: prompt.systemPrompt,
    messages: [{ role: "user", content: prompt.content, timestamp: Date.now() }],
  }, {
    apiKey: credential,
    reasoning: config.thinkingLevel ?? (guide ? "medium" : defaultCommitThinkingLevel),
    maxTokens: guide ? Math.min(8_192, model.maxTokens) : pullRequest ? Math.min(4_096, model.maxTokens) : 512,
    signal: AbortSignal.any([textRequest.signal, AbortSignal.timeout(guide || pullRequest ? 180_000 : 60_000)]),
  });
  if (guide) {
    if (reply.stopReason !== "stop") {
      throw new Error(reply.errorMessage || "Review guide generation did not finish. Try again.");
    }
    emit({ type: "reviewGuide", text: reviewGuideReply(messageText(reply)) });
    return;
  }
  if (pullRequest) {
    if (reply.stopReason === "aborted") throw new Error("Pull request description generation was interrupted or timed out.");
    if (reply.stopReason !== "stop") throw new Error(reply.errorMessage || "Pull request description generation did not finish. Try again.");
    emit({ type: "pullRequestContent", ...formatPullRequestContent(messageText(reply)) });
    return;
  }
  if (title) {
    if (reply.stopReason !== "stop") throw new Error("Thread title generation did not finish.");
    const text = threadTitleReply(messageText(reply));
    if (redact(text) !== text) throw new Error("The thread title contains a configured credential.");
    emit({ type: "threadTitle", text });
    return;
  }
  if (reply.stopReason === "aborted") throw new Error("Commit message generation was interrupted or timed out.");
  if (reply.stopReason === "error") throw new Error(reply.errorMessage || "Commit message generation failed.");
  if (reply.stopReason !== "stop") throw new Error("Commit message generation did not finish. Try again or enter a message.");
  emit({ type: "commitMessage", text: formatCommitMessage(messageText(reply), style) });
}

async function open(command) {
  const { cwd, sessionDir, threadID, config, toolPermission, forkMessageID, sideChatSource } = command;
  if (!validID(threadID)) throw new Error("This conversation has an invalid ID.");
  if (!toolPermissions.includes(toolPermission)) throw new Error("This thread has unknown permissions.");
  const launch = piLaunchOptions(command.launchArgs, cwd, parseArgs);
  const requireHistory = command.requireHistory || forkMessageID || !config;
  const missingHistory = !config ? "The imported Pi transcript is missing."
    : sideChatSource ? "The side chat history is missing."
    : forkMessageID ? "The fork history is missing." : "The linked thread’s history is missing.";
  if (requireHistory) {
    if (!existsSync(sessionDir)) throw new Error(missingHistory);
  } else {
    mkdirSync(sessionDir, { recursive: true, mode: 0o700 });
  }
  const files = readdirSync(sessionDir).filter((name) => name.endsWith(".jsonl"));
  if (files.length > 1) throw new Error("This conversation has more than one history file.");
  let historyFile = files[0] && join(sessionDir, files[0]);
  // The part of the thread an agent's program ran, for a thread that moved here (thread-history.mjs).
  const agentRecords = config ? readAgentRecords(sessionDir) : [];
  if (requireHistory && (!historyFile || statSync(historyFile).size === 0) && !agentRecords.length) {
    throw new Error(missingHistory);
  }
  if (!config) {
    const entries = parseSessionEntries(readFileSync(historyFile, "utf8"));
    if (entries[0]?.type !== "session" || entries[0].id !== threadID) {
      throw new Error("The imported Pi transcript is invalid.");
    }
    const reader = SessionManager.inMemory(cwd, undefined, entries);
    const messages = reader.getBranch().flatMap(entry => {
      if (entry.type !== "message") return [];
      const { role, content } = entry.message;
      if (role !== "user" && role !== "assistant") return [];
      const text = typeof content === "string" ? content : content.map(block => {
        if (block.type === "image") return "[Image]";
        return block.type === "text" ? block.text : "";
      }).join("");
      return text ? [{ id: entry.id, role, text }] : [];
    });
    if (!messages.length) throw new Error("The imported Pi transcript has no messages to display.");
    emit({ type: "ready", messages });
    return;
  }

  const runtime = await modelRuntime(config);
  // The open thread's route; the app has every Pi provider's models from pi-catalog.mjs.
  const routes = config.provider === "local" ? [] : [[config.provider, piProviderFor(config.provider)]];
  emit({
    type: "modelCatalog",
    models: Object.fromEntries(routes.map(([route, provider]) => [
      route, Object.fromEntries(runtime.getModels(provider).map(({ id, name }) => [id, name])),
    ])),
    // The effort levels each model offers, so the pickers list only those.
    thinkingLevels: Object.fromEntries(routes.map(([route, provider]) => [
      route, Object.fromEntries(runtime.getModels(provider).map((model) => [model.id, offeredThinkingLevels(model)])),
    ])),
  });
  const model = configuredModel(runtime, config);
  inheritedCutoff = sideChatSource?.cutoff;
  if (inheritedCutoff && !historyFile) {
    try {
      const sources = readdirSync(sideChatSource.sessionDir).filter((name) => name.endsWith(".jsonl"));
      if (sources.length !== 1) throw new Error();
      const sourceFile = join(sideChatSource.sessionDir, sources[0]);
      const prefix = savedBranchPrefix(sourceFile, sideChatSource.threadID, inheritedCutoff);
      historyFile = join(sessionDir, threadID + ".jsonl");
      writeBranchedSession({ cwd, sourceFile, threadID, destination: historyFile, prefix });
    } catch {
      throw new Error("Could not branch from the parent’s saved history.");
    }
  }
  manager = historyFile
    ? SessionManager.open(historyFile, sessionDir, cwd)
    : SessionManager.create(cwd, sessionDir, { id: threadID });
  if (manager.getSessionId() !== threadID) throw new Error("Conversation history does not match its ID.");
  route = { provider: config.provider, model: config.model };
  takeAgentHistory(agentRecords);
  const held = manager.getBranch().flatMap((entry) => agentHistoryRecords(entry) ?? []);
  // A fork made on an agent ends at a reply of the agent's.
  if (forkMessageID && !hasForkHistory(manager, forkMessageID) && !held.some(({ id }) => id === forkMessageID)) {
    throw new Error("The fork history is incomplete.");
  }
  if (command.requireHistory && !sideChatSource && !held.length &&
      !manager.getBranch().some((entry) => entry.type === "message")) {
    throw new Error(missingHistory);
  }
  if (inheritedCutoff && !hasForkHistory(manager, inheritedCutoff)) {
    throw new Error("The side chat’s starting history is incomplete.");
  }
  // The saved history shows while tncode's tools, Pi's resources and the agent session start; `ready` follows.
  const saved = history();
  if (saved.length) emit({ type: "history", messages: saved });
  const appendMessage = manager.appendMessage.bind(manager);
  manager.appendMessage = (message) => {
    const safeMessage = redactValue(message);
    if (message.role === "user") {
      const receipt = steeredMessages.get(message) ?? active?.receipt;
      if (receipt) {
        safeMessage.workspaceQueuedID = receipt.queuedID;
        safeMessage.workspaceSubmissionID = receipt.submissionID;
        if (receipt.automationTaskID) safeMessage.workspaceAutomationTaskID = receipt.automationTaskID;
        if (receipt.model) safeMessage.workspaceModel = receipt.model;
        if (receipt.handoff) safeMessage.workspaceHandoff = receipt.handoff;
        safeMessage.workspaceInput = redactValue(receipt.input);
        if (active?.receipt === receipt) active.receipt = undefined;
      }
    }
    return appendMessage(safeMessage);
  };

  // The question tool is an SDK tool with no filesystem or shell operations.
  // Only local models with tools explicitly enabled can ask through this bridge.
  if (config.provider === "local" && config.localTools === true) {
    questions = createAgentQuestions({ threadID, currentTurn, emit, redact, stopTurn: stopActive });
  }
  const noTools = config.provider === "local" && !config.localTools;
  if (!noTools) {
    threadReader = createThreadReader({ loadPi: () => ({ parseSessionEntries, SessionManager }), redact });
    threadReader.remember(command.readableThreads);
    // A secret card hands the agent a file for its commands.
    secrets = createSecretRequests({ threadID, currentTurn, emit, redact });
    try {
      pullRequests = createPullRequestTools({ enabled: command.pullRequestTools === true, threadID, currentTurn, emit, redact });
      delegation = createDelegationTools({ enabled: command.delegationTools === true, threadID, currentTurn, emit, redact });
      automations = createAutomationTools({ enabled: command.automationTools === true, context: command.automationContext,
        threadID, currentTurn, emit, redact });
      const visualize = createVisualizeTools({ cwd, toolPermission, sessionDir, currentTurn });
      mcpServers = await startThreadMcpServers({ threadReader, secrets, pullRequests, delegation, automations, visualize });
      if (!connected) return closeMcp();
      const connections = await Promise.allSettled(mcpServers.map(({ config }) => connectMcpTools({ server: config.name, config })));
      mcpClients = connections.flatMap((result) => result.status === "fulfilled" ? [result.value] : []);
      if (!connected) return closeMcp();
      const failed = connections.find(({ status }) => status === "rejected");
      if (failed) throw failed.reason;
    } catch {
      closeMcp();
      if (connected) throw new Error("tncode's tools could not start.");
      return;
    }
  }
  extensionUI = createExtensionUI({ threadID, currentTurn, emit, redact });
  const { settingsManager, resourceLoader } = await piResources(cwd, launch);
  const mcpTools = mcpClients.flatMap(({ tools }) => tools);
  const toolOptions = noTools ? { tools: [] } : piMcpToolOptions(launch.tools, mcpTools);
  const extensionHasSearch = resourceLoader.getExtensions().extensions.some(({ tools }) => tools.has("tool_search"));
  // Keep tncode tools directly selectable when search is off or belongs to a user extension.
  const canDefer = piToolSearchAllowed(toolOptions) && !extensionHasSearch;
  const customTools = [
    ...(questions ? [questions.tool] : []),
    ...mcpTools.map((tool) =>
      !canDefer || directMcpTools.has(tool.name) ? tool : { ...tool, exposure: "deferred" }),
  ];
  const deferred = new Set(customTools.filter(({ exposure }) => exposure === "deferred").map(({ name }) => name));
  if (deferred.size > 0) addTncodeToolSearch(customTools, deferred);
  const result = await createAgentSession({
    cwd,
    agentDir: piHome(),
    model,
    thinkingLevel: config.thinkingLevel ?? defaultThinkingLevel,
    modelRuntime: runtime,
    ...toolOptions,
    customTools,
    settingsManager,
    sessionManager: manager,
    resourceLoader,
  });
  if (!connected) {
    result.session.dispose();
    return;
  }
  session = result.session;
  await session.bindExtensions({
    uiContext: extensionUI.uiContext,
    mode: "rpc",
    onError: () => {},
  });
  if (!connected) return;
  if (toolPermission !== "fullAccess") {
    approvals = installToolApproval(session.agent, {
      threadID,
      currentTurn,
      exemptTools: [
        ...customTools.map(({ name }) => name),
        ...(toolPermission === "autoAcceptEdits" ? fileChangeTools : []),
      ],
      requestApproval: (request, args) => emit({
        type: "toolApproval",
        ...request,
        details: JSON.stringify(redactValue(args), null, 2),
      }),
    });
  }
  session.subscribe((event) => {
    if (active) {
      if (event.type === "agent_start") {
        active.started = true;
        if (active.cancelled) void session.abort().catch(() => {});
        else setInputMode("steer");
      }
      if (event.type === "agent_end" || event.type === "compaction_end") setInputMode("waiting");
      if (event.type === "compaction_start" && active.started && !active.cancelled) setInputMode("compacting");
    }
    if (event.type === "message_update" && event.assistantMessageEvent.type === "text_delta") {
      emit({ type: "partial", text: redact(messageText(event.message)) });
    }
    if (event.type === "message_end") setImmediate(() => emit({ type: "history", messages: history() }));
    // T3 Code's Pi context window: the streamed reply's usage as it grows, and each finished compaction with the count
    // it left. The reading at the end of a turn follows in prompt().
    const live = piLiveContextUsage(event, session);
    if (live) contextReporter.usage(live);
    const compaction = piCompaction(event);
    if (compaction) {
      turnCompactionTokens = compaction.afterTokens;
      contextReporter.compaction(compaction.afterTokens);
    }
    if (event.type === "tool_execution_start") emit({ type: "activity", text: event.toolName });
  });
  ready = true;
  emit({ type: "ready", messages: history(), supportsImages: supportsImages(), commands: sessionCommands(session) });
  // The session as it opens, such as a fork's copy of its parent up to the fork point. An empty one has no reading.
  const opened = piContextUsage(session, { minimum: 1 });
  if (opened) contextReporter.usage(opened);
}

/** Pi's reading when a turn ends, as T3 Code's Pi adapter reads get_session_stats then. */
function reportTurnContextUsage() {
  const usage = session && piContextUsage(session, { fallbackUsedTokens: turnCompactionTokens });
  if (usage) contextReporter.usage(usage);
}

// The user's Pi folder, where Pi keeps its extensions, skills, prompt templates, settings and folder trust.
// Models and credentials come from modelRuntime, as before.
function piHome() {
  return process.env.TNCODE_PI_HOME || undefined;
}

function addTncodeToolSearch(customTools, deferred) {
  createToolSearchExtension()({
    getActiveTools: () => session.getActiveToolNames(),
    getAllTools: () => session.getAllTools(),
    setActiveTools: (names) => session.setActiveToolsByName(names),
    registerTool(definition) {
      customTools.push({
        ...definition,
        defaultActive: true,
        prepareLoadout({ registered }) {
          const visible = new Set(registered.filter(({ name }) => deferred.has(name)).map(({ name }) => name));
          const catalog = mcpClients.flatMap(({ server, instructions, tools }) => {
            const prefix = `mcp__${server}__`;
            const names = tools.filter(({ name }) => visible.has(name)).map(({ name }) => name.slice(prefix.length));
            if (!names.length) return [];
            const usage = names.length === tools.length && instructions ? instructions + " " : "";
            return [`${usage}${prefix}: ${names.join(", ")}`];
          });
          if (!catalog.length) return;
          return { descriptions: { [definition.name]:
            `${definition.description}\n\nSearch for tncode tools by name.\n${catalog.join("\n")}` } };
        },
      });
    },
  });
}

// Like the pi command: --approve or --no-approve decides first, a folder without project resources is trusted, and
// one with them needs a decision saved by Pi's /trust. Without a terminal to ask, an undecided folder stays
// untrusted, as in T3 Code. Claude Code's and Codex's project skill folders count as project resources too.
function projectTrusted(cwd, home, override) {
  if (override !== undefined) return override;
  const saved = new ProjectTrustStore(home).get(cwd);
  if (saved !== null) return saved;
  if (!hasTrustRequiringProjectResources(cwd) && !hasOtherAgentProjectSkills(cwd)) return true;
  return SettingsManager.create(cwd, home, { projectTrusted: false }).getDefaultProjectTrust() === "always";
}

async function piResources(cwd, launch) {
  // The app retries failed turns itself and sends images at the size the user chose.
  const overrides = {
    retry: { enabled: false, provider: { maxRetries: 0 } },
    cacheWarming: "off",
    images: { autoResize: false },
  };
  const home = piHome();
  if (!home) {
    return {
      settingsManager: SettingsManager.inMemory(overrides),
      resourceLoader: {
        getExtensions: () => ({ extensions: [], errors: [], runtime: createExtensionRuntime() }),
        getSkills: () => ({ skills: [], diagnostics: [] }),
        getPrompts: () => ({ prompts: [], diagnostics: [] }),
        getThemes: () => ({ themes: [], diagnostics: [] }),
        getAgentsFiles: () => ({ agentsFiles: [] }),
        getSystemPrompt: () => undefined,
        getSystemPromptSource: () => undefined,
        getAppendSystemPrompt: () => [chatInstructions],
        getAppendSystemPromptSources: () => [],
        extendResources: () => {},
        reload: async () => {},
      },
    };
  }
  const settingsManager = SettingsManager.create(cwd, home, {
    projectTrusted: projectTrusted(cwd, home, launch.projectTrustOverride),
  });
  settingsManager.applyOverrides(overrides);
  const resourceLoader = new DefaultResourceLoader({
    cwd,
    agentDir: home,
    settingsManager,
    packageCommandOutput: "capture",
    ...launch.resources,
    // The skills the user made for Claude Code and Codex, beside Pi's own, unless --no-skills turns discovery off.
    skillsOverride: (result) => launch.resources.noSkills ? result : withOtherAgentSkills(result, {
      cwd, projectTrusted: settingsManager.isProjectTrusted(), loadSkillsFromDir,
    }),
    // After the --append-system-prompt launch arguments or Pi's APPEND_SYSTEM.md, what tncode adds.
    appendSystemPromptOverride: (base) => [...base, chatInstructions],
    extensionFactories: [createTncodeExtension({
      emit, skills: () => resourceLoader.getSkills().skills, quietUntrusted: launch.projectTrustOverride === false,
    })],
  });
  await resourceLoader.reload();
  applyExtensionFlags(resourceLoader.getExtensions(), launch.extensionFlags);
  return { settingsManager, resourceLoader };
}

async function prompt(command) {
  const { turnID, text, queuedID, skipCompaction, submissionID, attachments, sideChatContext } = command;
  if (!session || active || !validID(turnID) || (queuedID !== undefined && !validID(queuedID)) ||
      (submissionID !== undefined && !validID(submissionID))) return;
  // The scheduled task that sent the message stays on it, for the transcript's Open automation link.
  const automationTaskID = validID(command.automationTaskID) ? command.automationTaskID : undefined;
  const run = { id: turnID, mode: "waiting", cancelled: false, started: false };
  active = run;
  setResponseStreaming(command.responseStreaming);
  turnCompactionTokens = undefined;
  let error;
  let handled = false;
  const restoreCompaction = skipCompaction === true && session.autoCompactionEnabled;
  const compact = attachments?.length ? null : parseCompactCommand(text);
  if (compact) {
    try {
      const authorized = await prepareCredential();
      if (run.cancelled) return;
      if (!authorized) {
        error = savedLogin ? savedLoginError : "Save an API key for this provider in Settings.";
        return;
      }
      setInputMode("compacting");
      await session.compact(compact.customInstructions);
      handled = true;
      emit({ type: "notice", level: "info", code: "compacted" });
    } catch (compactError) {
      if (!run.cancelled) error = redact(compactError?.message ?? "") || "Pi could not compact the conversation.";
    } finally {
      active = undefined;
      reportTurnContextUsage();
      emit({ type: "finished", turnID, messages: history(), error, handled });
      credential = undefined;
    }
    return;
  }
  try {
    const authorized = await prepareCredential();
    if (run.cancelled) {
      return;
    } else if (!authorized) {
      error = savedLogin ? savedLoginError : "Save an API key for this provider in Settings.";
    }
    let prepared;
    if (!error) {
      try {
        const input = prepareInput(text, attachments);
        prepared = input.images.length ? await prepareImages(input) : input;
      } catch (inputError) {
        error = inputError.message;
      }
    }
    let received;
    if (prepared && !run.cancelled) {
      try {
        received = receivedHistory(text, prepared, command);
      } catch (budgetError) {
        error = budgetError.message;
        prepared = undefined;
      }
    }
    if (prepared && !run.cancelled) {
      if (sideChatContext && typeof sideChatContext === "string" && sideChatContext.length <= 8000) {
        prepared.prompt = redact(sideChatContext) + "\n\n" + prepared.prompt;
        prepared.input ??= { text: redact(text) };
      }
      const contexts = [];
      if (received?.context) {
        // Its omitted messages stay readable with read_thread.
        threadReader?.remember([{ threadID: manager.getSessionId(), title: "", sessionDir: manager.getSessionDir() }]);
        contexts.push(received.context);
      }
      // A fork merged back into this thread: its conversation leads the prompt after any history handed over, and the
      // transcript keeps the text.
      const handoff = promptHandoff(command.contextHandoff);
      if (handoff) {
        threadReader?.remember(handoff.threads);
        contexts.push(redact(handoff.context));
      }
      if (contexts.length) {
        prepared.prompt = withInlineContext(contexts.join("\n\n"), prepared.prompt);
        prepared.input ??= { text: redact(text) };
      }
      // Threads mentioned with `@` go along as T3 Code's thread context: a note the agent follows with tncode's read_thread.
      const threads = Array.isArray(command.threadContexts) ? command.threadContexts.slice(0, 20) : [];
      if (threadReader && threads.length) {
        threadReader.remember(threads);
        const notes = threads.filter(({ threadID, title }) => validID(threadID) && typeof title === "string")
          .map(({ threadID, title }) => threadContextNote({ threadID, title: redact(title) }));
        if (notes.length) {
          prepared.prompt += "\n\n" + notes.join("\n");
          prepared.input ??= { text: redact(text) };
        }
      }
      if (command.freshContext === true) startFreshContext();
      // Pi may expand the text (skills, prompt templates); the transcript shows what the user wrote.
      prepared.input ??= { text: redact(text) };
      run.receipt = {
        queuedID, submissionID, automationTaskID, input: prepared.input, model: route,
        ...(received && { handoff: received.note }),
      };
      if (restoreCompaction) session.setAutoCompactionEnabled(false);
      await session.prompt(prepared.prompt, {
        images: prepared.images,
        preflightResult: (disposition) => {
          if (disposition === "handled") handled = true;
          if (restoreCompaction) session.setAutoCompactionEnabled(true);
        },
      });
      const assistant = session.messages.findLast((message) => message.role === "assistant");
      if (assistant?.stopReason === "error") {
        error = redact(assistant.errorMessage) || "The model request failed.";
      }
    }
  } catch {
    error = savedLogin ? savedLoginError : "Pi could not complete the request. Check the provider, model, and Keychain access.";
  } finally {
    if (restoreCompaction) session.setAutoCompactionEnabled(true);
    session.clearQueue();
    active = undefined;
    questions?.cancel();
    secrets?.cancel();
    pullRequests?.cancelAll();
    delegation?.cancelAll();
    automations?.cancelAll();
    approvals?.cancel();
    extensionUI?.cancel();
    reportTurnContextUsage();
    emit({ type: "finished", turnID, messages: history(), error, handled });
    credential = undefined;
  }
}

function setInputMode(mode) {
  if (active.mode === mode) return;
  active.mode = mode;
  emit({ type: "inputMode", turnID: active.id, mode });
}

function handleQueuedInput({ type, turnID, queuedID, text, attachments }) {
  if (!validID(turnID) || !validID(queuedID)) return;
  const reject = (error) => emit({ type: "queueRejected", turnID, queuedID, error });
  if (active?.id !== turnID || active.cancelled) return reject();
  if (type === "skipCompaction") {
    if (active.mode !== "compacting" || !session.isCompacting) return reject();
    session.abortCompaction();
    setInputMode("waiting");
    emit({ type: "compactionSkipped", turnID, queuedID });
    return;
  }
  if (active.mode !== "steer" || !session.agent.state.isStreaming) return reject();
  const run = active;
  let prepared;
  try { prepared = prepareInput(text, attachments); }
  catch (error) { return reject(error.message); }
  const deliver = ({ prompt, images, input }) => {
    if (active !== run || run.cancelled || run.mode !== "steer" || !session.agent.state.isStreaming) return reject();
    const content = prompt ? [{ type: "text", text: prompt }, ...images] : images;
    const message = { role: "user", content, timestamp: Date.now() };
    steeredMessages.set(message, { queuedID, input });
    session.agent.steer(message);
  };
  if (!run.steering && !prepared.images.length) {
    deliver(prepared);
    return;
  }
  const pending = (run.steering ?? Promise.resolve())
    .then(() => run === active && !run.cancelled && run.mode === "steer"
      ? (prepared.images.length ? prepareImages(prepared) : prepared) : undefined)
    .then((input) => input ? deliver(input) : reject())
    .catch((error) => reject(error.message))
    .finally(() => { if (run.steering === pending) run.steering = undefined; });
  run.steering = pending;
}

function closeMcp() {
  for (const client of mcpClients) void client.close().catch(() => {});
  for (const server of mcpServers) server.close();
  mcpClients = [];
  mcpServers = [];
}

function currentTurn() {
  return active?.cancelled ? undefined : active?.id;
}

function cancelActive() {
  if (active) active.cancelled = true;
  session?.clearQueue();
  questions?.cancel();
  secrets?.cancel();
  pullRequests?.cancelAll();
  delegation?.cancelAll();
  automations?.cancelAll();
  approvals?.cancel();
  extensionUI?.cancel();
}

function stopActive() {
  cancelActive();
  if (session?.isCompacting) session.abortCompaction();
  void session?.abort().catch(() => {});
}

input.on("line", (line) => {
  if (!connected) return;
  let command;
  try { command = JSON.parse(line); } catch { return; }
  if (!command || typeof command !== "object") return;
  if (command.type === "credentialResult") {
    const pending = pendingCredentials.get(command.requestID);
    if (pending) {
      clearTimeout(pending.timeout);
      pendingCredentials.delete(command.requestID);
      if (command.error) pending.reject(new Error("Keychain is unavailable"));
      else pending.resolve(command.key ?? command.exists);
    }
  } else if (["open", "generateCommitMessage", "generateReviewGuide", "generatePullRequestContent", "generateThreadTitle"].includes(command.type)
             && !initializing) {
    initializing = true;
    const run = command.type === "open" ? open : generateTextResponse;
    void run(command).catch((error) => {
      emit({ type: "fatal", error: redact(error.message) });
      process.exitCode = 1;
      input.close();
    });
  } else if (command.type === "prompt") {
    void prompt(command);
  } else if (command.type === "fork") {
    forkConversation(command);
  } else if (command.type === "prepareRewind") {
    prepareRewind(command, {
      emit, threadID: manager?.getSessionId(), sessionDir: manager?.getSessionDir(),
      idle: ready && !active && !session.isCompacting && !session.agent.state.isStreaming,
      prepare: preparePiRewind,
    });
  } else if (command.type === "readSentImage" || command.type === "readSentFile") {
    readSentAttachment(command);
  } else if (command.type === "steer" || command.type === "skipCompaction") {
    handleQueuedInput(command);
  } else if (command.type === "delegationToolResult") {
    delegation?.respond(command);
  } else if (command.type === "automationToolResult") {
    automations?.respond(command);
  } else if (command.type === "pullRequestToolResult") {
    pullRequests?.respond(command);
  } else if (command.type === "toolApprovalResult") {
    if (!extensionUI?.respondApproval(command)) approvals?.respond(command);
  } else if (command.type === "agentQuestionResult") {
    if (!extensionUI?.respondQuestion(command)) {
      questions?.respond(command);
      secrets?.respond(command);
    }
  } else if (command.type === "cancel" && active && active.id === command.turnID) {
    stopActive();
  }
});
input.on("error", () => input.close());
process.stdout.on("error", () => input.close());
input.on("close", () => {
  connected = false;
  closeOutput();
  textRequest?.abort();
  cancelActive();
  closeMcp();
  for (const pending of pendingCredentials.values()) {
    clearTimeout(pending.timeout);
    pending.reject(new Error("Host disconnected"));
  }
  pendingCredentials.clear();
  if (session) void session.abort().catch(() => {}).finally(() => session.dispose());
});
