import { randomUUID } from "node:crypto";
import { mkdirSync } from "node:fs";
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";
import { createAgentQuestions } from "./agent-questions.mjs";
import { generateText } from "./agent-text.mjs";
import { agentProviders, openAgentTranscript } from "./agent-transcript.mjs";
import { commitMessageSchema, commitPrompt, formatCommitMessage } from "./commit-message.mjs";
import { reviewGuidePrompt, reviewGuideReply, reviewGuideSchema } from "./review-guide.mjs";
import { mcpServerName, startMcpServer } from "./mcp-server.mjs";
import { createAutomationTools } from "./automation-tools.mjs";
import { createPullRequestTools } from "./pull-request-tools.mjs";
import { createDelegationTools } from "./delegation-tools.mjs";
import { createSecretRequests } from "./secret-requests.mjs";
import { createThreadReader, threadContextNote } from "./thread-reader.mjs";
import { toolPermissions } from "./tool-approval.mjs";
import { createWorkerOutput } from "./worker-output.mjs";

// One thread on an agent's own program (Codex app-server, Claude Code, GitHub Copilot over ACP), as T3 Code runs each
// provider. It speaks the same lines with the app as worker.mjs does for Pi, keeps tncode's own history of the thread
// (agent-transcript.mjs) and hands the agent tncode's MCP server.
//
// An adapter module exports `open(options)` returning an AgentSession:
//   options.cwd         the thread's folder
//   options.model       the agent's model id; options.effort is a reasoning effort it listed, in tncode's names
//                       (off, minimal, low, medium, high, xhigh, max, ultra), or undefined for the model's default;
//                       options.modelOptions holds the model options the user chose by id, such as Codex's
//                       { serviceTier: "priority" } or Claude's { fastMode: true }: the ids the status check listed
//   options.permission  "supervised" | "autoAcceptEdits" | "auto" | "fullAccess" (T3 Code's runtime modes)
//   options.session     the agent's own session id saved for this thread, or undefined for a new thread
//   options.mcp         tncode's MCP server entry: { name: "tncode", type: "http", url, headers: { Authorization } }
//   options.runtime     { binaryPath?, launchArgs?, home?, env } from Settings › Providers; env is the agent's environment
//   options.host        { saveSession(id), approve({ tool, details, title? }) → Promise<boolean>,
//                         ask(questions, signal) → Promise<{ status, answers? }>, notice(level, text) }
// AgentSession:
//   supportsImages      whether turns accept PNG and JPEG images
//   skills?             the agent's skills for the folder: [{ name, path?, description?, shortDescription?, scope?,
//                       enabled?, userInvocable? }], for the composer's `$` and `/` menus
//   turn({ text, images, mentions, onText, onActivity, signal }) → Promise<{ text, progress?, error? }>
//                       images are [{ mimeType, data (base64) }]; mentions is { from, to }, the part of `text` the
//                       user typed, where `$name` names a skill; onText(reply so far); onActivity(short label).
//                       Resolves when the turn ends, also after `signal` aborts; `text` is the reply to save.
//   steer?({ text, images, mentions }) → Promise<boolean>   adds input to the running turn; false when the agent refused it
//   close() → Promise<void>
const adapters = {
  codex: "./codex-agent.mjs",
  claude: "./claude-agent.mjs",
  copilot: "./copilot-agent.mjs",
};

const write = process.stdout.write.bind(process.stdout);
process.stdout.write = process.stderr.write.bind(process.stderr);
// Pi's SDK takes about a third of a second to load and only read_thread needs it, so it loads on the first read.
const loadPi = () => import("@earendil-works/pi-coding-agent");

const input = createInterface({ input: process.stdin, crlfDelay: Infinity });
const { emit, close: closeOutput } = createWorkerOutput(write);
// Agents sign in on their own; nothing of the app's needs removing from what they say.
const redact = (text) => text;
const validID = (id) => typeof id === "string" && /^[a-f0-9-]{36}$/i.test(id);
const maxAttachments = 100;
const maxAttachmentBytes = 4 * 1024 * 1024;
const maxTotalAttachmentBytes = 20 * 1024 * 1024;
const maxTextAttachmentBytes = 64 * 1024;

let connected = true;
let initializing = false;
let threadID;
let transcript;
let agent;
let active;
let approval;
let questions;
let secrets;
let threadReader;
let mcpServer;
let pullRequests;
let delegation;
let automations;
let commitRequest;

function currentTurn() {
  return active?.cancelled ? undefined : active?.id;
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
        typeof data !== "string" || data.length > 4 * Math.ceil(maxAttachmentBytes / 3)) {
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
  const { cwd, sessionDir, config, toolPermission, runtime } = command;
  threadID = command.threadID;
  if (!validID(threadID)) throw new Error("This conversation has an invalid ID.");
  if (!toolPermissions.includes(toolPermission)) throw new Error("This thread has unknown permissions.");
  if (!agentProviders.includes(config?.provider) || typeof config.model !== "string" || !config.model.trim()) {
    throw new Error("Choose a provider and a model in Settings.");
  }
  if (typeof sessionDir !== "string" || !sessionDir) throw new Error("The thread’s history folder is missing.");
  mkdirSync(sessionDir, { recursive: true, mode: 0o700 });
  transcript = openAgentTranscript(sessionDir, { agent: config.provider });
  if (command.requireHistory && !transcript.records().length) throw new Error("The linked thread’s history is missing.");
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
    mcpServer = await startMcpServer({ tools: [threadReader.tool, secrets.tool, ...pullRequests.tools, ...delegation.tools, ...automations.tools] });
  } catch {
    throw new Error("tncode's tools could not start.");
  }
  if (!connected) return;

  const openAgent = await loadAdapter(config.provider);
  const session = await openAgent({
    cwd,
    model: config.model.trim(),
    effort: typeof config.thinkingLevel === "string" ? config.thinkingLevel : undefined,
    modelOptions: chosenModelOptions(config),
    interactionMode: command.interactionMode,
    permission: toolPermission,
    session: transcript.session,
    mcp: { name: mcpServerName, ...mcpServer.config },
    runtime: {
      binaryPath: typeof runtime?.binaryPath === "string" && runtime.binaryPath.trim() ? runtime.binaryPath.trim() : undefined,
      launchArgs: typeof runtime?.launchArgs === "string" ? runtime.launchArgs : undefined,
      home: typeof runtime?.home === "string" && runtime.home.trim() ? runtime.home.trim() : undefined,
      env: process.env,
    },
    host: {
      saveSession: (id) => transcript.saveSession(id),
      approve,
      ask: (list, signal) => questions.ask(list, signal),
      notice: (level, text) => {
        if (["info", "warning", "error"].includes(level) && typeof text === "string" && text) {
          emit({ type: "notice", level, text });
        }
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
    commands: skillCommands(agent.skills),
  });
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

/** The model options in the thread's settings: string and boolean values by option id. */
function chosenModelOptions(config) {
  const options = config?.options;
  if (!options || typeof options !== "object" || Array.isArray(options)) return {};
  return Object.fromEntries(Object.entries(options).filter(([, value]) => ["string", "boolean"].includes(typeof value)));
}

// T3 Code's `DEFAULT_TEXT_GENERATION_REASONING_EFFORT`: commit messages run cheaper than conversations.
const defaultCommitEffort = "low";

/** A commit message from the agent's own CLI, without a session or tools (agent-text.mjs). */
async function generateTextResponse(command) {
  const { config, style, runtime } = command;
  const guide = command.type === "generateReviewGuide";
  if (!agentProviders.includes(config?.provider) || typeof config.model !== "string" || !config.model.trim()) {
    throw new Error("Choose a provider and a model in Settings.");
  }
  commitRequest = new AbortController();
  const { systemPrompt, content } = guide ? reviewGuidePrompt(command) : commitPrompt(command);
  const text = await generateText({
    provider: config.provider,
    model: config.model.trim(),
    effort: typeof config.thinkingLevel === "string" ? config.thinkingLevel : (guide ? "medium" : defaultCommitEffort),
    modelOptions: chosenModelOptions(config),
    interactionMode: command.interactionMode,
    runtime: {
      binaryPath: typeof runtime?.binaryPath === "string" && runtime.binaryPath.trim() ? runtime.binaryPath.trim() : undefined,
      home: typeof runtime?.home === "string" && runtime.home.trim() ? runtime.home.trim() : undefined,
      env: process.env,
    },
    cwd: process.cwd(),
    systemPrompt,
    prompt: content,
    schema: guide ? reviewGuideSchema : commitMessageSchema,
    promptOnly: guide,
    signal: commitRequest.signal,
  });
  emit(guide ? { type: "reviewGuide", text: reviewGuideReply(text) }
    : { type: "commitMessage", text: formatCommitMessage(text, style) });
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
  const controller = new AbortController();
  const run = { id: turnID, mode: "waiting", cancelled: false, controller };
  active = run;
  let error;
  let reply = "";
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
    // Threads mentioned with `@` go along as T3 Code's thread context, read with tncode's read_thread.
    const threads = Array.isArray(command.threadContexts) ? command.threadContexts.slice(0, 20) : [];
    if (threads.length) {
      threadReader.remember(threads);
      const notes = threads.filter(({ threadID: id, title }) => validID(id) && typeof title === "string")
        .map(({ threadID: id, title }) => threadContextNote({ threadID: id, title }));
      if (notes.length) prepared.prompt += "\n\n" + notes.join("\n");
    }
    transcript.append({ role: "user", text, queuedID, submissionID, attachments: prepared.attachments });
    emit({ type: "history", messages: transcript.history() });
    if (run.cancelled) return;
    setInputMode(agent.steer ? "steer" : "waiting");
    const result = await agent.turn({
      text: prepared.prompt,
      images: prepared.images,
      mentions,
      signal: controller.signal,
      onText: (value) => {
        if (active !== run || typeof value !== "string") return;
        reply = value;
        emit({ type: "partial", text: value });
      },
      onActivity: (label) => {
        if (active === run && typeof label === "string" && label) emit({ type: "activity", text: label });
      },
    });
    if (typeof result?.text === "string") reply = result.text;
    if (typeof result?.progress === "string" && result.progress.trim()) {
      transcript.append({ role: "assistant", text: result.progress, isProgress: true });
    }
    if (!run.cancelled && typeof result?.error === "string" && result.error) error = result.error;
  } catch (turnError) {
    if (!run.cancelled) error = turnError?.message || "The agent could not complete the request.";
  } finally {
    setInputMode("waiting");
    if (reply.trim()) {
      transcript.append({ role: "assistant", text: reply, incompleteReply: run.cancelled || error ? "interrupted" : undefined });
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

function steer({ turnID, queuedID, text, attachments }) {
  if (!validID(turnID) || !validID(queuedID)) return;
  const reject = (error) => emit({ type: "queueRejected", turnID, queuedID, error });
  const run = active;
  if (!run || run.id !== turnID || run.cancelled || run.mode !== "steer" || !agent.steer) return reject();
  let prepared;
  try { prepared = prepareInput(text, attachments); }
  catch (error) { return reject(error.message); }
  const mentions = { from: 0, to: text.length };
  void agent.steer({ text: prepared.prompt, images: prepared.images, mentions }).then((accepted) => {
    if (!accepted || active !== run || run.cancelled) return reject();
    transcript.append({ role: "user", text, queuedID, attachments: prepared.attachments });
    emit({ type: "history", messages: transcript.history() });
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
      emit({ type: "queueRejected", turnID: command.turnID, queuedID: command.queuedID });
      return;
    case "fork":
      emit({ type: "forked", threadID: command.threadID, error: "Forking is not available for this agent." });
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
    case "cancel":
      if (active && active.id === command.turnID) stopActive();
  }
});
input.on("error", () => input.close());
process.stdout.on("error", () => input.close());
input.on("close", () => {
  connected = false;
  closeOutput();
  commitRequest?.abort();
  stopActive();
  mcpServer?.close();
  void agent?.close().catch(() => {}).finally(() => process.exit());
  if (!agent) setTimeout(() => process.exit(), 100);
});
