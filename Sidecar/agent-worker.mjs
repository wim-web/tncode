import { randomUUID } from "node:crypto";
import { mkdirSync } from "node:fs";
import { basename, dirname, isAbsolute, join } from "node:path";
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";
import { createAgentQuestions } from "./agent-questions.mjs";
import { isSlashCommand, recoveryContext } from "./context-handoff.mjs";
import { createContextUsageReporter } from "./context-usage.mjs";
import { generateText } from "./agent-text.mjs";
import { agentProviderKind, isNamedClaude, requireAccountHome } from "./agent-provider.mjs";
import { forkBoundary, forkPoint, openAgentTranscript, prepareAgentRewind, writeFork } from "./agent-transcript.mjs";
import { prepareRewind } from "./conversation-rewind.mjs";
import { commitMessageSchema, commitPrompt, formatCommitMessage } from "./commit-message.mjs";
import { reviewGuidePrompt, reviewGuideReply, reviewGuideSchema } from "./review-guide.mjs";
import { formatPullRequestContent, pullRequestContentPrompt, pullRequestContentSchema } from "./pull-request-content.mjs";
import { threadTitlePrompt, threadTitleReply, threadTitleSchema } from "./thread-title.mjs";
import { startThreadMcpServers } from "./thread-mcp-servers.mjs";
import { createVisualizeTools } from "./visualize-tools.mjs";
import { createAutomationTools } from "./automation-tools.mjs";
import { createPullRequestTools } from "./pull-request-tools.mjs";
import { createDelegationTools } from "./delegation-tools.mjs";
import { createSecretRequests } from "./secret-requests.mjs";
import { piSessionRecords } from "./thread-history.mjs";
import { createThreadReader, promptHandoff, threadContextNote, withInlineContext } from "./thread-reader.mjs";
import { toolPermissions } from "./tool-approval.mjs";
import { createWorkerOutput } from "./worker-output.mjs";

// One thread on an agent's own program (Codex app-server, Claude Code, GitHub Copilot over ACP, OpenCode's server), as
// T3 Code runs each provider. It speaks the same lines with the app as worker.mjs does for Pi, keeps tncode's own
// history of the thread (agent-transcript.mjs) and hands the agent the thread's MCP servers. A thread that ran on Pi opens
// here with what Pi added (thread-history.mjs).
//
// An adapter module exports `open(options)` returning an AgentSession:
//   options.cwd         the thread's folder
//   options.model       the agent's model id
//   options.effort      a level listed in the model's efforts, or undefined for the model's default
//   options.modelOptions holds the model options the user chose by id, such as Codex's
//                       { serviceTier: "priority" } or Claude's { fastMode: true }: the ids the status check listed
//   options.permission  "supervised" | "autoAcceptEdits" | "auto" | "fullAccess" (T3 Code's runtime modes)
//   options.session     the agent's own session id saved for this thread, or undefined for a new thread and for a
//                       fork that has not made its own session yet
//   options.mcp         the thread's MCP server entries, each { name, type: "http", url, headers: { Authorization } }
//   options.runtime     { binaryPath?, launchArgs?, home?, autoCompactWindow?, idleCompaction?, serverUrl?,
//                       serverPassword?, env } from Settings › Providers; env is the agent's environment,
//                       autoCompactWindow is Claude's "Auto-compact after", idleCompaction is Claude's "Compact idle
//                       threads" resolved against the default (onReturn, beforeCacheExpires or off), and serverUrl and
//                       serverPassword are OpenCode's server to attach to instead of starting one
//   options.contextWindows  { [model]: tokens }: the windows this agent reported for models earlier in the app's run,
//                       which Claude reads for a model outside its catalog until it reports one again
//   options.host        { saveSession(id), approve({ tool, details, title? }) → Promise<boolean>,
//                         ask(questions, signal) → Promise<{ status, answers? }>, notice(level, text),
//                         contextUsage({ usedTokens, maxTokens?, autoCompactThreshold?, promptCacheTtlMs?,
//                         promptCacheExpiresAt? } | undefined), contextCompaction(afterTokens?, { beforeTokens?,
//                         idleAge? }?), contextWindow(model, tokens), resumeCompactionDismissed(),
//                         subagent(state), subagentMessage({ nativeId, id, role, text }), subagentActivity({ nativeId,
//                         text }), backgroundTasks([{ id, kind: "command" | "monitor", label, startedAt, command?,
//                         outputFile? }]) }
//                       contextUsage reports how full the thread's context is whenever the agent says, also between
//                       turns; undefined means the agent's session started over without its context.
//                       contextCompaction reports a finished compaction and the tokens it left, when counted
//                       (context-usage.mjs); during a turn the transcript keeps it on the turn's message, with the
//                       tokens before and the idle age when it answered Claude's resume prompt. contextWindow reports
//                       a model's window the agent read, for later threads. resumeCompactionDismissed says the user
//                       chose Don't ask again at Claude's resume prompt.
//                       The subagent calls report the agent's own subagents, each a child thread in the app
//                       (provider-subagents.mjs). backgroundTasks reports every background shell of the agent that
//                       runs now, also between turns; startedAt is in milliseconds since 1970, command is the shell
//                       command and outputFile the absolute path of the file the agent writes its output to
// AgentSession:
//   supportsImages      whether turns accept PNG and JPEG images
//   skills?             the agent's skills for the folder: [{ name, path?, description?, shortDescription?, scope?,
//                       enabled?, userInvocable? }], for the composer's `$` and `/` menus
//   commands?           the agent's own slash commands: [{ name, description?, builtin? }], for the `/` menu
//   turn({ text, images, mentions, onText, onActivity, signal }) → Promise<{ text, progress?, error?, cursor? }>
//                       images are [{ mimeType, data (base64) }]; mentions is { from, to }, the part of `text` the
//                       user typed, where `$name` names a skill; onText(reply so far); onActivity(short label).
//                       Resolves when the turn ends, also after `signal` aborts; `text` is the reply to save.
//                       `cursor` is the agent's own mark for the turn in its session, which fork() reads: Claude's
//                       last message id, Codex's turn id, the id of OpenCode's prompt
//   fork?({ session, cursor?, latest, next? }) → Promise<boolean>   before the first turn of a thread that is a fork,
//                       makes the thread's session a copy of the agent's session `session` cut after the turn whose
//                       turn() returned `cursor` (T3 Code's native fork), and names it with saveSession. `latest`
//                       says that turn is still the session's last, and `next` is the cursor of the turn after it
//                       when tncode's history has it. False, or a rejection, when the agent cannot cut the session
//                       there; the thread then starts a new session, which the worker gives the thread's history
//   steer?({ text, images, mentions, onAccepted }) → Promise<boolean>   adds input to the running turn; false when
//                       the agent refused it. Codex calls onAccepted(precedingText) at its acknowledgement, before
//                       streaming the rest of the turn. A true callback result means the worker recorded the steer.
//                       Other agents only return whether they accepted the input.
//   compacts?(text) → boolean   whether the message is the agent's own compaction command, whose turn only compacts:
//                       the turn reads as compacting, takes no steer, and Skip compaction stops it
//   stopSubagent?(nativeId) → Promise<boolean>   stops one of the agent's own subagents, where the agent can
//   stopBackgroundWork?() → Promise<boolean>   ends the agent's background shells, monitors and subagents
//                       (T3 Code's Stop on background work), between turns or while a turn runs; false when
//                       it could not
//   freshSession?() → Promise<void>   the next turn starts a new session of the agent's own, without the earlier
//                       context (/clear, and scheduled tasks that run in a fresh session); tncode's history keeps
//                       the earlier messages, and saveSession names the new session once it exists
//   lostSession?        true once the agent found that its session no longer holds the thread's conversation, so
//                       the next turn starts a fresh one (T3 Code's resume fallback); the worker then puts the
//                       thread's history ahead of that turn's message (context-handoff.mjs). It turns false once the
//                       fresh session took a prompt
//   prepare?() → Promise<void> | undefined   opens or reopens the agent's session before a turn's prompt is put
//                       together, so lostSession is known for it; undefined when there is nothing to open. A failure
//                       waits for turn() to report it
//   contextWindow?      the model's context window in tokens, when the agent knows it
//   close() → Promise<void>
const adapters = {
  codex: "./codex-agent.mjs",
  claude: "./claude-agent.mjs",
  copilot: "./copilot-agent.mjs",
  opencode: "./opencode-agent.mjs",
};

const write = process.stdout.write.bind(process.stdout);
process.stdout.write = process.stderr.write.bind(process.stderr);
// Pi's SDK takes about a third of a second to load. Only read_thread and a thread that ran on Pi need it, so it loads
// on the first read or when the thread's folder holds a Pi session.
const loadPi = () => import("@earendil-works/pi-coding-agent");

const input = createInterface({ input: process.stdin, crlfDelay: Infinity });
const { emit, close: closeOutput, setResponseStreaming, resetReply } = createWorkerOutput(write, { keepsReplyAcrossHistory: true });
const contextReporter = createContextUsageReporter(emit);
// Agents sign in on their own; nothing of the app's needs removing from what they say.
const redact = (text) => text;
const validID = (id) => typeof id === "string" && /^[a-f0-9-]{36}$/i.test(id);
const maxAttachments = 100;
// The app shrinks images under Pi's default resize budget, strictly below 4.5 MiB of base64. Text has its own limit.
const maxAttachmentBase64 = 4.5 * 1024 * 1024;
const maxTotalAttachmentBytes = 20 * 1024 * 1024;
const maxTextAttachmentBytes = 64 * 1024;

let connected = true;
let initializing = false;
let threadID;
let sessionDir;
let agentConfig;
let transcript;
let agent;
// T3 Code's pending recovery handoff: the agent lost the thread's conversation, and the thread's history has not
// reached its fresh session yet. A message that opens with a native command leaves it for the next one.
let recoveryOwed = false;
// A fork's first turn asks the agent once to copy the session that holds the fork's reply.
let forkTried = false;
let active;
let approval;
let questions;
let secrets;
let threadReader;
let mcpServers = [];
let pullRequests;
let delegation;
let automations;
let textRequest;

function closeMcpServers() {
  const servers = mcpServers;
  mcpServers = [];
  for (const server of servers) server.close();
}

function currentTurn() {
  return active?.cancelled ? undefined : active?.id;
}

/** A widget show_widget saved during the turn: the transcript keeps it with the turn and shows it now. */
function showWidget({ id, title }) {
  const run = active;
  if (!run?.userRecord || !connected) return;
  transcript.append({ kind: "visualization", turn: run.userRecord, widget: id, title });
  emit({ type: "history", messages: transcript.history() });
}

/** tncode's approval card, for an agent that asks before a command or change. */
function approve({ tool, details, title }) {
  const turnID = currentTurn();
  if (!turnID || approval) return Promise.resolve(false);
  const request = { requestID: randomUUID(), threadID, turnID, tool: String(tool || "tool"), details: String(details ?? "") };
  if (typeof title === "string" && title.trim()) request.title = title;
  return new Promise((resolve) => {
    approval = { request, resolve };
    emit({ type: "toolApproval", ...request });
  });
}

function settleApproval(decision) {
  const pending = approval;
  approval = undefined;
  pending?.resolve(decision === "approve" && currentTurn() === pending.request.turnID);
}

function prepareInput(text, attachments = []) {
  if (typeof text !== "string" || !Array.isArray(attachments) || attachments.length > maxAttachments ||
      (!text.trim() && !attachments.length)) {
    throw new Error(`Enter a message or attach up to ${maxAttachments} files.`);
  }
  const parts = [text];
  const images = [];
  const saved = [];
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
    if (mimeType === "text/plain") {
      if (decoded.length > maxTextAttachmentBytes || decoded.includes(0)) {
        throw new Error("Choose a UTF-8 text file of 64 KB or smaller.");
      }
      let content;
      try { content = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(decoded); }
      catch { throw new Error("Choose a UTF-8 text file."); }
      parts.push(`Attached text file ${JSON.stringify(name)}:\n${content}`);
      saved.push({ id, name, mimeType, textData: Buffer.from(content, "utf8").toString("base64") });
    } else if (
      (mimeType === "image/png" && decoded.subarray(0, 8).toString("hex") === "89504e470d0a1a0a") ||
      (mimeType === "image/jpeg" && decoded.subarray(0, 3).toString("hex") === "ffd8ff")
    ) {
      if (!agent.supportsImages) throw new Error("This model does not support image input.");
      images.push({ mimeType, data });
      saved.push({ id, name, mimeType, imageData: data });
    } else {
      throw new Error("Choose a PNG, JPEG, or UTF-8 text file.");
    }
    ids.add(id);
  }
  return { prompt: parts.filter(Boolean).join("\n\n"), images, attachments: saved.length ? saved : undefined };
}

async function loadAdapter(provider) {
  // Tests run the worker against a fake agent.
  const override = process.env.TNCODE_TEST_AGENT_ADAPTER;
  const module = await import(override ? pathToFileURL(override).href : adapters[provider]);
  return module.open;
}

async function open(command) {
  const { cwd, config, toolPermission, runtime, sideChatSource } = command;
  threadID = command.threadID;
  sessionDir = command.sessionDir;
  if (!validID(threadID)) throw new Error("This conversation has an invalid ID.");
  if (!toolPermissions.includes(toolPermission)) throw new Error("This thread has unknown permissions.");
  const providerKind = agentProviderKind(config?.provider);
  if (!providerKind || typeof config.model !== "string" || !config.model.trim()) {
    throw new Error("Choose a provider and a model in Settings.");
  }
  requireAccountHome(config.provider, runtime?.home);
  if (typeof sessionDir !== "string" || !sessionDir) throw new Error("The thread’s history folder is missing.");
  mkdirSync(sessionDir, { recursive: true, mode: 0o700 });
  agentConfig = { provider: config.provider.toLowerCase(), model: config.model.trim() };
  let foreign = await piSessionRecords(sessionDir, loadPi);
  const inheritedCutoff = sideChatSource?.cutoff;
  if (inheritedCutoff && foreign.length) {
    const cutoffIndex = foreign.findIndex(({ id }) => id === inheritedCutoff);
    if (cutoffIndex < 0) throw new Error("The side chat’s starting history is incomplete.");
    foreign = foreign.slice(cutoffIndex + 1);
  }
  transcript = openAgentTranscript(sessionDir, { agent: agentConfig.provider, foreign });
  if (command.requireHistory && !transcript.records().length) throw new Error("The linked thread’s history is missing.");
  if (typeof command.forkMessageID === "string" && !transcript.records().some(({ id }) => id === command.forkMessageID)) {
    throw new Error("The fork history is missing.");
  }
  // The saved history shows while tncode's tools and the agent's program start; `ready` follows with the same.
  const saved = transcript.history();
  if (saved.length) emit({ type: "history", messages: saved });

  threadReader = createThreadReader({ loadPi, redact });
  threadReader.remember(command.readableThreads);
  secrets = createSecretRequests({ threadID, currentTurn, emit, redact });
  questions = createAgentQuestions({ threadID, currentTurn, emit, redact, stopTurn: stopActive });
  try {
    pullRequests = createPullRequestTools({ enabled: command.pullRequestTools === true, threadID, currentTurn, emit, redact });
    delegation = createDelegationTools({ enabled: command.delegationTools === true, threadID, currentTurn, emit, redact });
    automations = createAutomationTools({ enabled: command.automationTools === true, context: command.automationContext,
      threadID, currentTurn, emit, redact });
    const visualize = createVisualizeTools({ cwd, toolPermission, sessionDir, currentTurn, onShown: showWidget });
    mcpServers = await startThreadMcpServers({ threadReader, secrets, pullRequests, delegation, automations, visualize });
  } catch {
    throw new Error("tncode's tools could not start.");
  }
  if (!connected) {
    closeMcpServers();
    return;
  }

  const openAgent = await loadAdapter(providerKind);
  const session = await openAgent({
    cwd,
    model: config.model.trim(),
    effort: typeof config.thinkingLevel === "string" ? config.thinkingLevel : undefined,
    modelOptions: chosenModelOptions(config),
    interactionMode: command.interactionMode,
    permission: toolPermission,
    // A fork has no session of its own until its first turn made one.
    session: transcript.fork ? undefined : transcript.session,
    mcp: mcpServers.map(({ config }) => config),
    runtime: {
      namedClaude: isNamedClaude(config.provider),
      binaryPath: typeof runtime?.binaryPath === "string" && runtime.binaryPath.trim() ? runtime.binaryPath.trim() : undefined,
      launchArgs: typeof runtime?.launchArgs === "string" ? runtime.launchArgs : undefined,
      home: typeof runtime?.home === "string" && runtime.home.trim() ? runtime.home.trim() : undefined,
      autoCompactWindow: typeof runtime?.autoCompactWindow === "string" && runtime.autoCompactWindow.trim()
        ? runtime.autoCompactWindow.trim() : undefined,
      idleCompaction: idleCompactionModes.includes(runtime?.idleCompaction) ? runtime.idleCompaction : undefined,
      ...serverSettings(runtime),
      env: process.env,
    },
    contextWindows: reportedContextWindows(command.contextWindows),
    host: {
      saveSession: (id) => transcript.saveSession(id),
      approve,
      ask: (list, signal) => questions.ask(list, signal),
      notice: (level, text) => {
        if (["info", "warning", "error"].includes(level) && typeof text === "string" && text) {
          emit({ type: "notice", level, text });
        }
      },
      contextUsage: (usage) => {
        if (connected) contextReporter.usage(usage);
      },
      contextCompaction: (afterTokens, details) => {
        if (!connected) return;
        contextReporter.compaction(afterTokens);
        recordCompaction(afterTokens, details);
      },
      resumeCompactionDismissed: () => {
        if (connected) emit({ type: "resumeCompactionDismissed" });
      },
      contextWindow: (model, tokens) => {
        const window = reportedContextWindows({ [model]: tokens });
        if (connected && Object.keys(window).length) emit({ type: "contextWindow", model, tokens: window[model] });
      },
      subagent: (state) => {
        const update = subagentUpdate(state);
        if (connected && update) emit({ type: "subagent", ...update });
      },
      subagentMessage: ({ nativeId, id, role, text } = {}) => {
        if (connected && validNativeID(nativeId) && typeof id === "string" && id && id.length <= 512 &&
            ["user", "assistant"].includes(role) && typeof text === "string" && text.trim()) {
          emit({ type: "subagentMessage", nativeId, id, role, text: text.slice(0, subagentTextLimit) });
        }
      },
      subagentActivity: ({ nativeId, text } = {}) => {
        if (connected && validNativeID(nativeId) && typeof text === "string" && text.trim()) {
          emit({ type: "subagentActivity", nativeId, text: text.slice(0, 280) });
        }
      },
      backgroundTasks: (tasks) => {
        if (connected && Array.isArray(tasks)) emit({ type: "backgroundTasks", tasks: backgroundTaskList(tasks) });
      },
    },
  });
  if (!connected) {
    await session.close().catch(() => {});
    return;
  }
  agent = session;
  emit({
    type: "ready", messages: transcript.history(), supportsImages: agent.supportsImages === true,
    commands: [...agentCommands(agent.commands), ...skillCommands(agent.skills)],
  });
}

/**
 * Keeps a compaction the agent finished during the running turn on the turn's message, as T3 Code keeps its
 * compaction turn item, and shows it at once.
 */
function recordCompaction(afterTokens, details) {
  const run = active;
  if (!run?.userRecord || run.cancelled) return;
  const count = (value) => (typeof value === "number" && Number.isFinite(value) && value > 0 ? Math.round(value) : undefined);
  const after = count(afterTokens);
  const before = count(details?.beforeTokens);
  const idleAge = typeof details?.idleAge === "string" && details.idleAge.trim() ? details.idleAge.trim().slice(0, 40) : undefined;
  transcript.append({
    kind: "compaction", turn: run.userRecord,
    ...(before !== undefined && { beforeTokens: before }), ...(after !== undefined && { afterTokens: after }),
    ...(idleAge && { idleAge }),
  });
  emit({ type: "history", messages: transcript.history() });
}

/** The model windows the app remembers for this agent, each a model id of up to 256 characters and a positive count. */
function reportedContextWindows(value) {
  if (!value || typeof value !== "object" || Array.isArray(value)) return {};
  return Object.fromEntries(Object.entries(value).filter(([model, tokens]) =>
    model.length > 0 && model.length <= 256 && Number.isInteger(tokens) && tokens > 0).slice(0, 256));
}

/**
 * The agent's skills as the composer's commands, as T3 Code lists them: the ones that are on and that the user may
 * call, once per name, described by their short description.
 */
function skillCommands(skills) {
  const text = (value) => typeof value === "string" && value.trim() ? value.trim() : undefined;
  const seen = new Set();
  return (Array.isArray(skills) ? skills : []).flatMap((skill) => {
    const name = text(skill?.name);
    if (!name || skill.enabled === false || skill.userInvocable === false || seen.has(name.toLowerCase())) return [];
    seen.add(name.toLowerCase());
    const description = text(skill.shortDescription) ?? text(skill.description);
    return [{
      name: `skill:${name}`, source: "skill",
      ...(description && { description }), ...(text(skill.scope) && { scope: text(skill.scope) }),
      ...(text(skill.path) && { path: skill.path }),
    }];
  });
}

/**
 * The agent's own slash commands for the composer's `/` menu, such as OpenCode's (T3 Code's provider slash commands):
 * /compact as the built-in, the rest as provider commands sent as typed.
 */
function agentCommands(commands) {
  const seen = new Set();
  return (Array.isArray(commands) ? commands : []).flatMap((command) => {
    const name = typeof command?.name === "string" ? command.name.trim() : "";
    if (!name || /\s/.test(name) || seen.has(name.toLowerCase())) return [];
    seen.add(name.toLowerCase());
    const description = typeof command.description === "string" && command.description.trim()
      ? command.description.trim() : undefined;
    return [{ name, source: command.builtin === true ? "builtin" : "prompt", ...(description && { description }) }];
  });
}

const subagentTextLimit = 100_000;
// T3 Code's IDLE_COMPACTION_MODES, and why it sends a `/compact` on its own (OrchestrationV2IdleCompaction).
const idleCompactionModes = ["onReturn", "beforeCacheExpires", "off"];
const idleCompactionReasons = ["beforeCacheExpires", "onReturn"];
const subagentStatuses = ["pending", "running", "waiting", "idle", "completed", "failed", "cancelled", "interrupted"];
const validNativeID = (id) => typeof id === "string" && id.length > 0 && id.length <= 512;

/** An agent's report of one of its subagents, with only the fields the app reads. */
function subagentUpdate(state) {
  if (!state || !validNativeID(state.nativeId) || !subagentStatuses.includes(state.status)) return;
  const update = { nativeId: state.nativeId, status: state.status, stoppable: state.stoppable === true };
  for (const key of ["title", "model", "effort", "progress"]) {
    if (typeof state[key] === "string" && state[key].trim()) update[key] = state[key].slice(0, 280);
  }
  for (const key of ["prompt", "result"]) {
    if (typeof state[key] === "string" && state[key].trim()) update[key] = state[key].slice(0, subagentTextLimit);
  }
  for (const key of ["startedAt", "completedAt"]) {
    if (Number.isFinite(state[key]) && state[key] > 0) update[key] = state[key];
  }
  return update;
}

/** An agent's background shells, with only the fields the app reads. */
function backgroundTaskList(tasks) {
  return tasks.slice(0, 50).flatMap((task) => {
    if (!validNativeID(task?.id) || !["command", "monitor"].includes(task.kind)) return [];
    const label = typeof task.label === "string" ? task.label.trim().slice(0, 500) : "";
    const command = typeof task.command === "string" ? task.command.trim().slice(0, 4000) : "";
    const outputFile = typeof task.outputFile === "string" && task.outputFile.length <= 4096 && isAbsolute(task.outputFile) &&
      task.outputFile.endsWith(".output") && !task.outputFile.includes("\0") ? task.outputFile : undefined;
    return [{
      id: task.id, kind: task.kind, label, ...(Number.isFinite(task.startedAt) && task.startedAt > 0 && { startedAt: task.startedAt }),
      ...(command && { command }), ...(outputFile && { outputFile }),
    }];
  });
}

// T3 Code's Stop on background work: the agent ends its background shells, monitors and subagents, between
// turns by ending them with its process and while a turn runs by ending each alone where it can.
async function stopBackgroundWork() {
  let stopped = false;
  try {
    stopped = await agent?.stopBackgroundWork?.() === true;
  } catch {
    stopped = false;
  }
  if (!stopped && connected) emit({ type: "backgroundWorkStopFailed" });
}

/** OpenCode's Server URL and Server password, for a server the agent attaches to instead of starting one. */
function serverSettings(runtime) {
  const serverUrl = typeof runtime?.serverUrl === "string" && runtime.serverUrl.trim()
    ? runtime.serverUrl.trim() : undefined;
  const serverPassword = typeof runtime?.serverPassword === "string" && runtime.serverPassword
    ? runtime.serverPassword : undefined;
  return { ...(serverUrl && { serverUrl }), ...(serverPassword && { serverPassword }) };
}

/** The model options in the thread's settings: string and boolean values by option id. */
function chosenModelOptions(config) {
  const options = config?.options;
  if (!options || typeof options !== "object" || Array.isArray(options)) return {};
  return Object.fromEntries(Object.entries(options).filter(([, value]) => ["string", "boolean"].includes(typeof value)));
}

const textGenerators = {
  generateCommitMessage: {
    prompt: commitPrompt, schema: commitMessageSchema,
    result: (text, { style }) => ({ type: "commitMessage", text: formatCommitMessage(text, style) }),
  },
  generateReviewGuide: {
    prompt: reviewGuidePrompt, schema: reviewGuideSchema, effort: "medium", promptOnly: true,
    result: (text) => ({ type: "reviewGuide", text: reviewGuideReply(text) }),
  },
  generatePullRequestContent: {
    prompt: pullRequestContentPrompt, schema: pullRequestContentSchema,
    result: (text) => ({ type: "pullRequestContent", ...formatPullRequestContent(text) }),
  },
  generateThreadTitle: {
    prompt: threadTitlePrompt, schema: threadTitleSchema, promptOnly: true,
    result: (text) => ({ type: "threadTitle", text: threadTitleReply(text) }),
  },
};

async function generateTextResponse(command) {
  const { config, runtime } = command;
  if (!agentProviderKind(config?.provider) || typeof config.model !== "string" || !config.model.trim()) {
    throw new Error("Choose a provider and a model in Settings.");
  }
  if (command.type === "generateThreadTitle" && config.provider === "copilot") {
    throw new Error("GitHub Copilot cannot generate a thread title.");
  }
  const generator = textGenerators[command.type];
  textRequest = new AbortController();
  const { systemPrompt, content } = generator.prompt(command);
  const text = await generateText({
    provider: config.provider,
    model: config.model.trim(),
    effort: typeof config.thinkingLevel === "string" ? config.thinkingLevel : (generator.effort ?? "low"),
    modelOptions: chosenModelOptions(config),
    interactionMode: command.interactionMode,
    runtime: {
      binaryPath: typeof runtime?.binaryPath === "string" && runtime.binaryPath.trim() ? runtime.binaryPath.trim() : undefined,
      home: typeof runtime?.home === "string" && runtime.home.trim() ? runtime.home.trim() : undefined,
      ...serverSettings(runtime),
      env: process.env,
    },
    cwd: process.cwd(),
    systemPrompt,
    prompt: content,
    schema: generator.schema,
    promptOnly: generator.promptOnly,
    signal: textRequest.signal,
  });
  emit(generator.result(text, command));
}

/**
 * T3 Code's fork from a run: a new thread that starts with this thread's history through one of its replies. The app
 * made the new thread's folder beside this one's. The agent's session is copied when the fork takes its first turn.
 * A running turn does not hold it, as T3 Code forks from a finished run while a later one runs
 * (canForkWhileSourceRunning): the fork ends at a reply that has finished.
 */
function forkConversation({ threadID: forkID, messageID }) {
  if (!validID(forkID) || typeof messageID !== "string") return;
  const finish = (error) => emit({ type: "forked", threadID: forkID, error });
  if (!agent) return finish("Wait for the conversation to open before forking.");
  if (forkID.toLowerCase() === threadID.toLowerCase()) return finish("Choose a new conversation for the fork.");
  const records = transcript.records();
  const thread = basename(sessionDir);
  const point = forkPoint({
    records, messageID, thread, session: transcript.session, pending: transcript.fork,
    holdsHistory: !recoveryOwed && !transcript.catchUp && agent.lostSession !== true, running: Boolean(active),
    agent: agentConfig.provider, moved: transcript.moved,
  });
  if (!point) return finish("Choose a completed response to fork from.");
  try {
    writeFork({ records, point, thread, source: sessionDir, destination: join(dirname(sessionDir), forkID),
      agent: agentConfig.provider });
    finish();
  } catch {
    finish("Could not save the fork history. Try again.");
  }
}

/**
 * A fork's first turn makes the fork's own session, as T3 Code's does: the agent copies the session that holds the
 * fork's reply and cuts it there, and when it cannot, the turn starts a new session that gets the copied history
 * (T3 Code's portable fork). Returns whether the turn has to carry that history.
 */
async function takeFork() {
  if (!forkTried) {
    forkTried = true;
    const boundary = forkBoundary(sessionDir, transcript.fork, transcript.records());
    let copied = false;
    if (boundary && agent.fork) {
      try { copied = await agent.fork(boundary) === true; } catch { copied = false; }
    }
    if (copied) {
      transcript.settleFork({ copied: true });
      return false;
    }
  }
  return true;
}

function setInputMode(mode) {
  if (!active || active.mode === mode) return;
  active.mode = mode;
  emit({ type: "inputMode", turnID: active.id, mode });
}

async function prompt(command) {
  const { turnID, text, queuedID, submissionID, attachments, sideChatContext } = command;
  if (!agent || active || !validID(turnID) || (queuedID !== undefined && !validID(queuedID)) ||
      (submissionID !== undefined && !validID(submissionID))) return;
  // The scheduled task that sent the message stays on it, for the transcript's Open automation link.
  const automationTaskID = validID(command.automationTaskID) ? command.automationTaskID : undefined;
  const controller = new AbortController();
  const run = { id: turnID, mode: "waiting", cancelled: false, controller, reply: "" };
  active = run;
  setResponseStreaming(command.responseStreaming);
  let error;
  try {
    let prepared;
    try {
      prepared = prepareInput(text, attachments);
    } catch (inputError) {
      error = inputError.message;
      return;
    }
    // prepareInput puts the user's text first; skills count only there.
    const mentions = { from: 0, to: text.length };
    if (typeof sideChatContext === "string" && sideChatContext.length <= 8000) {
      prepared.prompt = sideChatContext + "\n\n" + prepared.prompt;
      mentions.from += sideChatContext.length + 2;
      mentions.to += sideChatContext.length + 2;
    }
    const contexts = [];
    // T3 Code's resume fallback: the agent no longer holds this thread's conversation, so the fresh session it starts
    // gets the thread's history ahead of the message. A fresh context asks for none, and a message that opens with a
    // native command leaves it for the next one.
    if (command.freshContext === true) {
      recoveryOwed = false;
      // A fork that starts over takes nothing from its source.
      transcript.settleFork();
      transcript.settleCatchUp();
    } else {
      if (transcript.fork && await takeFork()) recoveryOwed = true;
      // Only a start that has work to do waits, so a turn reaches its input mode as soon as before.
      const preparing = agent.prepare?.();
      if (preparing) await preparing;
      if (agent.lostSession === true) recoveryOwed = true;
    }
    let recovery;
    const earlier = transcript.records();
    // T3 Code's provider switch: a thread that moved here from another agent hands this agent's session what it has
    // not seen, which is the whole thread for a session that starts with it and the messages since for one resumed.
    const catchUp = transcript.catchUp;
    if ((recoveryOwed || catchUp) && !isSlashCommand(text)) {
      try {
        recovery = { context: recoveryContext({
          threadID, records: earlier, after: recoveryOwed ? undefined : catchUp.after,
          userText: text, attachments: prepared.attachments,
          modelContextWindow: Number.isInteger(agent.contextWindow) && agent.contextWindow > 0 ? agent.contextWindow : undefined,
        }) };
      } catch (budgetError) {
        recovery = { error: budgetError.message };
      }
      if (recovery.context) {
        // Its omitted messages stay readable with read_thread, as T3 Code's thread reading reads the thread itself.
        threadReader.remember([{ threadID, title: "", sessionDir }]);
        contexts.push(recovery.context);
      }
    }
    // A fork merged back into this thread: its conversation leads the prompt after any recovered history, and the
    // transcript keeps the text.
    const handoff = promptHandoff(command.contextHandoff);
    if (handoff) {
      threadReader.remember(handoff.threads);
      contexts.push(handoff.context);
    }
    if (contexts.length) {
      const length = prepared.prompt.length;
      prepared.prompt = withInlineContext(contexts.join("\n\n"), prepared.prompt);
      mentions.from += prepared.prompt.length - length;
      mentions.to += prepared.prompt.length - length;
    }
    // Threads mentioned with `@` go along as T3 Code's thread context, read with tncode's read_thread.
    const threads = Array.isArray(command.threadContexts) ? command.threadContexts.slice(0, 20) : [];
    if (threads.length) {
      threadReader.remember(threads);
      const notes = threads.filter(({ threadID: id, title }) => validID(id) && typeof title === "string")
        .map(({ threadID: id, title }) => threadContextNote({ threadID: id, title }));
      if (notes.length) prepared.prompt += "\n\n" + notes.join("\n");
    }
    // Only the agent's compaction command keeps why the app sent it unasked: T3 Code shows it as the compaction.
    const compacts = !attachments?.length && agent.compacts?.(text) === true;
    const idleCompaction = compacts && idleCompactionReasons.includes(command.idleCompaction)
      ? command.idleCompaction : undefined;
    run.userRecord = transcript.append({
      role: "user", text, model: agentConfig.model, provider: agentConfig.provider, queuedID, submissionID, automationTaskID,
      attachments: prepared.attachments, idleCompaction,
      // Where T3 Code's context boundary falls: the history a recovery hands over starts at the latest one.
      ...(command.freshContext === true && { freshContext: true }),
    }).id;
    // T3 Code's "Recovered context" turn item, shown with the message as the context handoff from the model of the
    // turn before it.
    if (recovery?.context) {
      // The turn the thread came from: after a move, the last one on another agent or on Pi, which a native command
      // sent here since does not hide. Messages name their agent; an older one without it ran on the agent the move
      // left.
      const previous = earlier.findLast((record) => record.role === "user" && typeof record.model === "string" &&
        !(catchUp && record.provider === agentConfig.provider));
      const fromModel = previous?.model;
      const fromProvider = typeof previous?.provider === "string" ? previous.provider : catchUp?.from;
      transcript.append({
        kind: "handoff", turn: run.userRecord, ...agentConfig, ...(fromModel && { fromModel }),
        ...(fromProvider && fromProvider !== agentConfig.provider && { fromProvider }),
      });
    }
    emit({ type: "history", messages: transcript.history() });
    if (recovery?.error) {
      error = recovery.error;
      return;
    }
    if (recovery) {
      recoveryOwed = false;
      transcript.settleCatchUp();
    }
    // The history a fork starts with reaches its session with this turn.
    run.carriesFork = Boolean(recovery && transcript.fork);
    if (run.cancelled) return;
    if (command.freshContext === true) await agent.freshSession?.();
    if (run.cancelled) return;
    setInputMode(compacts ? "compacting" : agent.steer ? "steer" : "waiting");
    const result = await agent.turn({
      text: prepared.prompt,
      images: prepared.images,
      mentions,
      signal: controller.signal,
      onText: (value) => {
        if (active !== run || typeof value !== "string") return;
        run.reply = value;
        emit({ type: "partial", text: value });
      },
      onActivity: (label) => {
        if (active === run && typeof label === "string" && label) emit({ type: "activity", text: label });
      },
    });
    if (typeof result?.text === "string") run.reply = result.text;
    if (typeof result?.cursor === "string" && result.cursor) run.cursor = result.cursor;
    if (typeof result?.progress === "string" && result.progress.trim()) {
      transcript.append({ role: "assistant", text: result.progress, isProgress: true });
    }
    if (!run.cancelled && typeof result?.error === "string" && result.error) error = result.error;
  } catch (turnError) {
    if (!run.cancelled) error = turnError?.message || "The agent could not complete the request.";
  } finally {
    setInputMode("waiting");
    const reply = run.reply;
    if (reply.trim()) {
      transcript.append({
        role: "assistant", text: reply, incompleteReply: run.cancelled || error ? "interrupted" : undefined,
        // Where the agent holds the turn, for a fork from this reply.
        provider: agentConfig.provider, session: transcript.session, cursor: run.cursor,
      });
    }
    // A turn the agent never took leaves the fork's history owed to the next one.
    if (run.carriesFork) {
      if (reply.trim() || (!error && !run.cancelled)) transcript.settleFork();
      else recoveryOwed = true;
    }
    active = undefined;
    questions?.cancel();
    secrets?.cancel();
    pullRequests?.cancelAll();
    delegation?.cancelAll();
    automations?.cancelAll();
    settleApproval();
    emit({ type: "finished", turnID, messages: transcript.history(), error, handled: false });
  }
}

/**
 * Skip compaction and send a queued message (T3 Code's promote over a compaction run): the compacting turn stops, and
 * the app sends the message as the next turn.
 */
function skipCompaction({ turnID, queuedID }) {
  if (!validID(turnID) || !validID(queuedID)) return;
  const run = active;
  if (!run || run.id !== turnID || run.cancelled || run.mode !== "compacting") {
    return emit({ type: "queueRejected", turnID, queuedID });
  }
  emit({ type: "compactionSkipped", turnID, queuedID });
  stopActive();
}

function steer({ turnID, queuedID, text, attachments }) {
  if (!validID(turnID) || !validID(queuedID)) return;
  const reject = (error) => emit({ type: "queueRejected", turnID, queuedID, error });
  const run = active;
  if (!run || run.id !== turnID || run.cancelled || run.mode !== "steer" || !agent.steer) return reject();
  let prepared;
  try { prepared = prepareInput(text, attachments); }
  catch (error) { return reject(error.message); }
  const mentions = { from: 0, to: text.length };
  let recorded = false;
  const record = (precedingText) => {
    if (active !== run || run.cancelled) return false;
    if (typeof precedingText === "string") {
      if (precedingText.trim()) transcript.append({ role: "assistant", text: precedingText, isProgress: true });
      run.reply = "";
      resetReply();
    }
    transcript.append({ role: "user", text, queuedID, attachments: prepared.attachments });
    emit({ type: "history", messages: transcript.history() });
    recorded = true;
    return true;
  };
  void agent.steer({ text: prepared.prompt, images: prepared.images, mentions, onAccepted: record }).then((accepted) => {
    if (recorded) return;
    if (!accepted || !record()) reject();
  }, (error) => reject(error?.message));
}

function stopActive() {
  if (!active) return;
  active.cancelled = true;
  questions?.cancel();
  secrets?.cancel();
  pullRequests?.cancelAll();
  delegation?.cancelAll();
  automations?.cancelAll();
  settleApproval();
  active.controller.abort();
}

function readSentAttachment({ type, requestID, messageID, attachmentID }) {
  if (!transcript || !validID(requestID) || !validID(attachmentID) || typeof messageID !== "string") return;
  const value = transcript.sentAttachment(type, messageID, attachmentID);
  emit(type === "readSentImage" ? { type: "sentImage", requestID, image: value } : { type: "sentFile", requestID, file: value });
}

input.on("line", (line) => {
  if (!connected) return;
  let command;
  try { command = JSON.parse(line); } catch { return; }
  if (!command || typeof command !== "object") return;
  switch (command.type) {
    case "open":
    case "generateCommitMessage":
    case "generateReviewGuide":
    case "generatePullRequestContent":
    case "generateThreadTitle":
      if (initializing) return;
      initializing = true;
      void (command.type === "open" ? open : generateTextResponse)(command).catch((error) => {
        emit({ type: "fatal", error: error?.message || "The agent could not start." });
        process.exitCode = 1;
        input.close();
      });
      return;
    case "prompt":
      void prompt(command);
      return;
    case "steer":
      steer(command);
      return;
    case "skipCompaction":
      skipCompaction(command);
      return;
    case "fork":
      forkConversation(command);
      return;
    case "prepareRewind":
      prepareRewind(command, {
        emit, threadID, sessionDir, idle: Boolean(agent) && !active,
        prepare: (messageID) => prepareAgentRewind({ transcript, sessionDir, agent: agentConfig.provider, messageID }),
      });
      return;
    case "readSentImage":
    case "readSentFile":
      readSentAttachment(command);
      return;
    case "delegationToolResult":
      delegation?.respond(command);
      return;
    case "automationToolResult":
      automations?.respond(command);
      return;
    case "pullRequestToolResult":
      pullRequests?.respond(command);
      return;
    case "toolApprovalResult":
      if (approval && command.requestID === approval.request.requestID && command.threadID === threadID &&
          command.turnID === approval.request.turnID) {
        settleApproval(command.decision);
      }
      return;
    case "agentQuestionResult":
      questions?.respond(command);
      secrets?.respond(command);
      return;
    case "stopSubagent":
      if (validNativeID(command.nativeId)) void agent?.stopSubagent?.(command.nativeId).catch(() => {});
      return;
    case "stopBackgroundWork":
      void stopBackgroundWork();
      return;
    case "cancel":
      if (active && active.id === command.turnID) stopActive();
  }
});
input.on("error", () => input.close());
process.stdout.on("error", () => input.close());
input.on("close", () => {
  connected = false;
  closeOutput();
  textRequest?.abort();
  stopActive();
  closeMcpServers();
  void agent?.close().catch(() => {}).finally(() => process.exit());
  if (!agent) setTimeout(() => process.exit(), 100);
});
