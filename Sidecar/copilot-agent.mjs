import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { AgentError, agentEnvironment, findAgent, launchArguments, programVersion } from "./agent-exec.mjs";
import { chatInstructions } from "./chat-instructions.mjs";
import { tokenCount } from "./context-usage.mjs";
import { JsonRpcProcess } from "./json-rpc.mjs";
import { createCopilotSubagents } from "./provider-subagents.mjs";

// GitHub Copilot through the Copilot CLI's ACP server (`copilot --acp`), as T3 Code runs its ACP Registry agent
// "github-copilot-cli". Copilot reads, edits and runs commands itself; tncode answers its permission requests by the
// thread's permission mode, streams its reply and hands it tncode's MCP server over HTTP.

const programLabel = "GitHub Copilot CLI";
const label = "GitHub Copilot";
const metaKey = "github.com/copilot";
// Copilot's raw session feed identifies subagents and their text on the shared session.
const sessionEvents = [
  "subagent.started", "subagent.completed", "subagent.failed", "assistant.message_delta",
  "assistant.reasoning_delta", "session.compaction_complete", "tool.execution_start",
];
const sessionEventMethods = [`${metaKey}/sessionEvent`, `_${metaKey}/sessionEvent`];
// Copilot keeps failing every prompt with these until its process is replaced.
const lostSessionMarkers = [
  "session event delivery failed: session not found: ",
  "session lock unavailable during is_session_generation_current: acquisition timed out",
];
const signInPattern = /\b(?:authenticat(?:e|ed|es|ing|ion)|credentials?|log(?:[\s-]+)?in)\b/i;
const efforts = ["off", "minimal", "low", "medium", "high", "xhigh", "max"];
const readKinds = ["read", "search", "think"];
const editKinds = ["edit", "delete", "move"];
const permissionConfigId = "allow_all";
const startupTimeoutMs = 60_000;
const loadTimeoutMs = 120_000;
const configTimeoutMs = 30_000;
const cancelWaitMs = 15_000;
const statusBudgetMs = 25_000;
const quotaTimeoutMs = 10_000;

export const signInMessage = "Sign in to GitHub Copilot: run `copilot` in a terminal and use /login.";
const lostSessionMessage = "GitHub Copilot lost this session. Send the message again to restart it.";

const record = (value) => value && typeof value === "object" && !Array.isArray(value) ? value : undefined;

function clip(text, length) {
  return text.length > length ? text.slice(0, length - 1) + "…" : text;
}

function firstLine(value) {
  if (typeof value !== "string") return;
  const line = value.split("\n").map((part) => part.trim()).find(Boolean);
  return line && clip(line, 120);
}

function commandText(input) {
  const command = record(input)?.command;
  if (typeof command === "string" && command.trim()) return command.trim();
  if (Array.isArray(command) && command.length && command.every((part) => typeof part === "string")) {
    return command.join(" ");
  }
}

function isAuthError(error) {
  return error?.rpcCode === -32000 || (error?.code === "rpc_error" && signInPattern.test(error.message ?? ""));
}

function isLostSession(error) {
  return error?.rpcCode === -32603 && [error.message, record(error.data)?.details].some((text) =>
    typeof text === "string" && lostSessionMarkers.some((marker) => text.includes(marker)));
}

/** ACP's stop reasons for a turn the agent ended without finishing, in T3 Code's words. */
function unfinishedMessage(stopReason) {
  switch (stopReason) {
    case "refusal": return "GitHub Copilot refused this request.";
    case "max_tokens": return "GitHub Copilot stopped because its reply reached the output token limit.";
    case "max_turn_requests": return "GitHub Copilot stopped because it reached its request limit for this turn.";
  }
}

export function permissionDisposition(permission, kind) {
  if (permission === "auto") return "ask";
  if (permission === "fullAccess" || readKinds.includes(kind)) return "allow";
  if (permission === "autoAcceptEdits" && editKinds.includes(kind)) return "allow";
  return "ask";
}

const selected = (optionId) => optionId === undefined
  ? { outcome: { outcome: "cancelled" } }
  : { outcome: { outcome: "selected", optionId } };

function permissionOption(options, ...kinds) {
  for (const kind of kinds) {
    const option = options.find((entry) => entry?.kind === kind && typeof entry.optionId === "string");
    if (option) return option.optionId;
  }
}

function approvalTool(kind) {
  if (kind === "execute") return "bash";
  if (editKinds.includes(kind)) return "edit";
  return typeof kind === "string" && kind && kind !== "other" ? kind : "tool";
}

function approvalDetails(toolCall) {
  const title = typeof toolCall.title === "string" ? toolCall.title.trim() : "";
  let detail = commandText(toolCall.rawInput);
  if (detail === undefined && toolCall.rawInput !== undefined) {
    try { detail = JSON.stringify(toolCall.rawInput, null, 2); } catch { /* shown by its title */ }
  }
  if (detail === undefined && Array.isArray(toolCall.locations)) {
    detail = toolCall.locations.map((location) => location?.path).filter((path) => typeof path === "string").join("\n");
  }
  const parts = [...new Set([title, detail?.trim()].filter(Boolean))];
  return clip(parts.join("\n"), 4000);
}

function activityLabel(update) {
  return firstLine(update.title) ?? firstLine(commandText(update.rawInput));
}

// A tool call's fields as they arrive over tool_call and tool_call_update; a permission request may name only its id.
function mergeToolCall(known = {}, update = {}) {
  const next = { ...known };
  for (const key of ["toolCallId", "title", "kind", "rawInput", "locations"]) {
    if (update[key] !== undefined && update[key] !== null) next[key] = update[key];
  }
  return next;
}

const choices = (option) => (Array.isArray(option?.options) ? option.options : [])
  .flatMap((entry) => Array.isArray(entry?.options) ? entry.options : [entry])
  .filter((entry) => typeof entry?.value === "string");

const modelOption = (options) => (Array.isArray(options) ? options : []).find((option) =>
  option?.type === "select" && option.category === "model" && typeof option.id === "string" && option.id.trim());

// Copilot names its reasoning option reasoning_effort, in the thought_level category.
const effortOption = (options) => (Array.isArray(options) ? options : []).find((option) =>
  option?.type === "select" && (option.category === "thought_level" || option.category === "thinking"));

// T3 Code's ACP_EMPTY_OPTION_VALUE: the id an option's empty value takes, mapped back before it is set.
const emptyChoice = "_t3/empty";
const choiceID = (value) => value === "" ? emptyChoice : value;
const trimmed = (value, fallback) => typeof value === "string" && value.trim() ? value.trim() : fallback;

/**
 * An ACP usage_update as T3 Code's ACP adapters read it: `used` tokens in the context, and `size`, the window, when
 * the agent gives one.
 */
export function copilotContextUsage(update) {
  const usedTokens = tokenCount(update?.used);
  if (usedTokens === undefined) return undefined;
  const maxTokens = tokenCount(update.size);
  return { usedTokens, ...(maxTokens > 0 && { maxTokens }) };
}

/**
 * Copilot's model picker options. The thread's Permissions control owns the ACP permissions option.
 */
export function sessionOptions(configOptions) {
  const seen = new Set();
  return (Array.isArray(configOptions) ? configOptions : []).flatMap((option) => {
    const id = typeof option?.id === "string" && option.id === option.id.trim() ? option.id : "";
    if (!id || id === permissionConfigId || seen.has(id) ||
        ["model", "collaboration_mode"].includes(option.category) || effortOption([option])) return [];
    const description = trimmed(option.description);
    const base = { id, label: trimmed(option.name, id), ...(description && { description }) };
    if (option.type === "boolean") {
      seen.add(id);
      return [{ ...base, type: "boolean", ...(typeof option.currentValue === "boolean" && { currentValue: option.currentValue }) }];
    }
    if (option.type !== "select") return [];
    const listed = [];
    for (const { value, name, description: detail } of choices(option)) {
      const choice = choiceID(value);
      if (listed.some((entry) => entry.id === choice)) continue;
      listed.push({ id: choice, label: trimmed(name, choice), ...(trimmed(detail) && { description: trimmed(detail) }) });
    }
    if (!listed.length) return [];
    seen.add(id);
    const current = typeof option.currentValue === "string" ? choiceID(option.currentValue) : undefined;
    return [{ ...base, type: "select", options: listed, ...(listed.some((entry) => entry.id === current) && { currentValue: current }) }];
  });
}

function describeEfforts(option) {
  const offered = choices(option).map(({ value }) => value);
  const list = efforts.filter((effort) => offered.includes(effort));
  if (!list.length) return;
  return { efforts: list, ...(list.includes(option.currentValue) && { defaultEffort: option.currentValue }) };
}

// Copilot CLI refuses stdio MCP servers from a client, so tncode's servers go over HTTP, as T3 Code's mcpOverHttp.
function mcpServers(init, mcp) {
  if (init?.agentCapabilities?.mcpCapabilities?.http !== true) return [];
  return (mcp ?? []).filter((server) => typeof server?.url === "string").map((server) => {
    const headers = Object.entries(record(server.headers) ?? {}).filter(([, value]) => typeof value === "string")
      .map(([name, value]) => ({ name, value }));
    return { type: "http", name: server.name || "tncode", url: server.url, headers };
  });
}

function locate(runtime, project) {
  const env = runtime.env ?? process.env;
  const { binaryPath } = runtime;
  const { path, folders } = findAgent("copilot", { binaryPath, cwd: project, env, label: programLabel });
  const extra = runtime.home ? { COPILOT_HOME: runtime.home } : {};
  return { path, env: agentEnvironment({ env, folders, extra }), args: launchArguments(runtime.launchArgs) };
}

function startCopilot({ path, env, args }, cwd, { onNotification, onRequest }) {
  const rpc = new JsonRpcProcess({ path, args: ["--acp", ...args], cwd, env, label, jsonrpc: true, onNotification, onRequest });
  rpc.start();
  return rpc;
}

async function initialize(rpc, timeoutMs) {
  const init = await rpc.call("initialize", {
    protocolVersion: 1,
    // No file system or terminal: Copilot reads, edits and runs commands itself.
    clientCapabilities: {
      fs: { readTextFile: false, writeTextFile: false },
      terminal: false,
      _meta: { [metaKey]: { events: sessionEvents } },
    },
    clientInfo: { name: "tncode", version: "1.0.0" },
  }, { timeoutMs });
  if (init?.protocolVersion !== 1) {
    throw new AgentError("protocol_error", "This GitHub Copilot CLI speaks an ACP version tncode does not support.");
  }
  return init;
}

/** Runs one thread on GitHub Copilot. */
export async function open(options) {
  const { cwd, model, effort, modelOptions = {}, permission, mcp, runtime = {}, host } = options;
  let sessionId = typeof options.session === "string" && options.session ? options.session : undefined;
  let conn;
  let restart = false;
  let closed = false;
  let run;
  let approvals = Promise.resolve();
  let warnedModel = false;
  let warnedManual = false;
  // T3 Code's resume fallback: Copilot could not load the saved session, so the new one gets the thread's history
  // from the worker with its first prompt.
  let lost = false;
  // A start that failed while the worker prepared the turn, which the turn then reports.
  let startFailure;

  const session = {
    supportsImages: false, turn, freshSession, close, prepare,
    get lostSession() { return lost; },
  };
  // Copilot's own subagents (its task tool), each a child thread in tncode, as T3 Code's copilotAcp.ts routes them.
  const subagents = createCopilotSubagents(host, { activityLabel });

  async function connect() {
    const previous = conn;
    conn = undefined;
    await previous?.rpc.close();
    const located = locate(runtime, cwd);
    const next = { configOptions: [], loading: false };
    next.rpc = startCopilot(located, cwd, {
      onNotification: (method, params) => notified(next, method, params),
      onRequest: (method, params) => method === "session/request_permission" ? requestPermission(next, params) : undefined,
    });
    try {
      next.init = await initialize(next.rpc, startupTimeoutMs);
      session.supportsImages = next.init.agentCapabilities?.promptCapabilities?.image === true;
      const servers = mcpServers(next.init, mcp);
      const setup = (sessionId && await load(next, servers)) || await create(next, servers);
      if (Array.isArray(setup.configOptions)) next.configOptions = setup.configOptions;
      next.models = record(setup.models);
      await configure(next);
      await configurePermissions(next);
    } catch (error) {
      await next.rpc.close();
      throw isAuthError(error) ? new AgentError("unauthenticated", signInMessage) : error;
    }
    if (closed) {
      await next.rpc.close();
      return;
    }
    conn = next;
    restart = false;
  }

  async function load(next, servers) {
    if (next.init.agentCapabilities?.loadSession !== true) return reopenFailed();
    // Copilot replays the session's history while it loads; tncode keeps its own.
    next.loading = true;
    next.sessionId = sessionId;
    try {
      const params = { sessionId, cwd, mcpServers: servers };
      const loaded = await next.rpc.call("session/load", params, { timeoutMs: loadTimeoutMs });
      return record(loaded) ?? {};
    } catch (error) {
      if (next.rpc.stopped || isAuthError(error)) throw error;
      next.sessionId = undefined;
      return reopenFailed();
    } finally {
      next.loading = false;
    }
  }

  function reopenFailed() {
    lost = true;
  }

  async function create(next, servers) {
    const params = { cwd, mcpServers: servers };
    const created = record(await next.rpc.call("session/new", params, { timeoutMs: startupTimeoutMs }));
    if (typeof created?.sessionId !== "string" || !created.sessionId) {
      throw new AgentError("protocol_error", "GitHub Copilot did not start a session.");
    }
    next.sessionId = sessionId = created.sessionId;
    host.saveSession(sessionId);
    return created;
  }

  async function setOption(next, configId, value) {
    const result = await next.rpc.call("session/set_config_option", { sessionId: next.sessionId, configId, value },
      { timeoutMs: configTimeoutMs });
    if (Array.isArray(result?.configOptions)) next.configOptions = result.configOptions;
  }

  const permissionConfig = (next) => next.configOptions.find((option) => option?.id === permissionConfigId);

  async function setPermissionConfig(next, value) {
    try {
      await setOption(next, permissionConfigId, value);
    } catch (error) {
      if (error?.rpcCode !== -32601 && error?.rpcCode !== -32602) throw error;
    }
    return permissionConfig(next)?.currentValue === value;
  }

  async function configurePermissions(next) {
    const option = permissionConfig(next);
    if (permission === "auto" && choices(option).some(({ value }) => value === "auto") &&
        (option.currentValue === "auto" || await setPermissionConfig(next, "auto"))) return;
    if (option && permissionConfig(next)?.currentValue !== "off" && !await setPermissionConfig(next, "off")) {
      throw new AgentError("permission_mode_unavailable", "GitHub Copilot could not switch this session to Manual permissions.");
    }
    if (permission === "auto" && !warnedManual) {
      warnedManual = true;
      host.notice?.("warning", "GitHub Copilot could not enable Assisted approval and is using Manual permissions.");
    }
  }

  // The model is set even when it looks current: session/new reports a built-in default, not the model Copilot runs
  // (github/copilot-cli#5363). Copilot's own mode stays at its default, Agent.
  async function configure(next) {
    const option = modelOption(next.configOptions);
    if (option) {
      if (choices(option).some(({ value }) => value === model)) await setOption(next, option.id, model);
      else warnModel();
    } else if (Array.isArray(next.models?.availableModels)) {
      if (next.models.availableModels.some((entry) => entry?.modelId === model)) {
        const params = { sessionId: next.sessionId, modelId: model };
        await next.rpc.call("session/set_model", params, { timeoutMs: configTimeoutMs });
      } else {
        warnModel();
      }
    }
    // Efforts differ by model; one the model does not list keeps Copilot's default.
    const level = effortOption(next.configOptions);
    if (effort && choices(level).some(({ value }) => value === effort)) {
      try {
        await setOption(next, level.id, effort);
      } catch (error) {
        if (error?.rpcCode !== -32602) throw error;
      }
    }
    // The other options chosen in the picker; one the session no longer offers keeps Copilot's value.
    for (const offered of sessionOptions(next.configOptions)) {
      const value = modelOptions[offered.id];
      const known = offered.type === "boolean" ? typeof value === "boolean"
        : offered.options.some((entry) => entry.id === value);
      if (!known || value === offered.currentValue) continue;
      try {
        await setOption(next, offered.id, value === emptyChoice ? "" : value);
      } catch (error) {
        if (error?.rpcCode !== -32602) throw error;
      }
    }
  }

  function warnModel() {
    if (warnedModel) return;
    warnedModel = true;
    host.notice?.("warning", `GitHub Copilot does not offer ${model}, so it uses its default model.`);
  }

  function notified(next, method, params) {
    if (sessionEventMethods.includes(method)) return sessionEvent(next, record(params));
    if (method !== "session/update" || !next.sessionId || params?.sessionId !== next.sessionId) return;
    const update = record(params.update);
    if (!update) return;
    if (update.sessionUpdate === "config_option_update" && Array.isArray(update.configOptions)) {
      next.configOptions = update.configOptions;
      return;
    }
    // ACP's usage_update: Copilot sends its session's current tokens and token limit, also while a session loads.
    if (update.sessionUpdate === "usage_update") {
      const usage = copilotContextUsage(update);
      if (conn === next && usage) host.contextUsage?.(usage);
      return;
    }
    const current = conn === next && !next.loading;
    const turn = current ? run : undefined;
    const agentId = record(record(update._meta)?.[metaKey])?.agentId;
    if (update.sessionUpdate === "agent_message_chunk") {
      const delta = next.delta;
      next.delta = undefined;
      const content = record(update.content);
      if (content?.type !== "text" || typeof content.text !== "string") return;
      // A subagent's text streams on the same session; it goes to its child thread, not into the reply.
      const named = delta?.text === content.text;
      if (agentId != null || (delta?.subagent && named)) {
        const task = subagents.taskOf(agentId) ?? (named ? delta.task : undefined);
        if (current && task) subagents.childText(task, content.text);
        return;
      }
      if (!turn) return;
      turn.reply += content.text;
      turn.onText?.(turn.reply);
    } else if (update.sessionUpdate === "tool_call" || update.sessionUpdate === "tool_call_update") {
      if (typeof update.toolCallId !== "string") return;
      // A subagent's own tool call shows in its child thread.
      if (agentId != null) {
        const task = subagents.taskOf(agentId);
        if (current && task) subagents.childToolCall(task, update);
        return;
      }
      if (!turn) return;
      const tool = mergeToolCall(turn.tools.get(update.toolCallId), update);
      turn.tools.set(update.toolCallId, tool);
      subagents.toolCall({ ...tool, status: update.status, rawOutput: update.rawOutput });
      const activity = activityLabel(update);
      if (activity) turn.onActivity?.(activity);
    }
  }

  function sessionEvent(next, event) {
    if (!event || !next.sessionId || event.sessionId !== next.sessionId) return;
    const data = record(event.data) ?? {};
    const subagent = event.agentId != null;
    // Each chunk follows the delta that names its sender.
    if (event.type === "assistant.message_delta") {
      if (typeof data.deltaContent === "string") {
        const parent = typeof data.parentToolCallId === "string" ? data.parentToolCallId : undefined;
        next.delta = { text: data.deltaContent, subagent: subagent || parent !== undefined,
          task: parent ?? subagents.taskOf(event.agentId) };
      }
      return;
    }
    if (event.type === "session.compaction_complete" && !subagent) next.instructed = false;
    if (conn === next) subagents.sessionEvent(event);
  }

  async function requestPermission(next, params) {
    const turn = conn === next ? run : undefined;
    const options = Array.isArray(params?.options) ? params.options : [];
    const request = record(params?.toolCall) ?? {};
    if (params?.sessionId !== next.sessionId) return selected(undefined);
    const toolCall = mergeToolCall(turn?.tools.get(request.toolCallId), request);
    const disposition = permissionDisposition(permission, typeof toolCall.kind === "string" ? toolCall.kind : "other");
    if (disposition === "allow") return selected(permissionOption(options, "allow_once", "allow_always"));
    if (!turn || turn.signal.aborted) return selected(undefined);
    const card = { tool: approvalTool(toolCall.kind), details: approvalDetails(toolCall) };
    // tncode shows one card at a time; Copilot may ask for parallel tools together.
    const asked = approvals.then(() => turn.signal.aborted || run !== turn ? false : host.approve(card));
    approvals = asked.then(() => {}, () => {});
    const approved = await asked.catch(() => false);
    if (turn.signal.aborted || run !== turn) return selected(undefined);
    return selected(approved
      ? permissionOption(options, "allow_once", "allow_always")
      : permissionOption(options, "reject_once"));
  }

  // Starts Copilot again before the worker puts the prompt together, so a session it could not load is known then.
  // Returns nothing when Copilot is already up.
  function prepare() {
    if (run || closed || (conn && !conn.rpc.stopped && !restart)) return undefined;
    return connect().catch((error) => { startFailure = error; });
  }

  async function turn({ text, images = [], onText, onActivity, signal }) {
    if (run) return { text: "", error: "GitHub Copilot is still answering." };
    const state = {
      reply: "", tools: new Map(), onText, onActivity, signal: signal ?? new AbortController().signal,
    };
    if (startFailure) {
      const error = startFailure;
      startFailure = undefined;
      return { text: "", error: error?.message || "GitHub Copilot could not start." };
    }
    if (!conn || conn.rpc.stopped || restart) {
      try {
        await connect();
      } catch (error) {
        return { text: "", error: error?.message || "GitHub Copilot could not start." };
      }
    }
    if (state.signal.aborted || !conn) return { text: "" };
    const active = conn;
    const ended = new Promise((resolve) => { state.end = resolve; });
    const prompt = [{ type: "text", text }];
    if (session.supportsImages) {
      for (const image of images ?? []) prompt.push({ type: "image", data: image.data, mimeType: image.mimeType });
    }
    // ACP has no system prompt for a client to add to, so what tncode adds goes with the first prompt Copilot gets on
    // this connection and the first after a compaction, as T3 Code's ACP adapter sends its runtime instructions. A
    // slash command stays as Copilot reads it.
    if (!active.instructed && !text.trimStart().startsWith("/")) {
      prompt.push({ type: "text", text: chatInstructions });
      active.instructed = true;
    }
    run = state;
    // Foreground idle can precede a shell's completion and Copilot's follow-up (github/copilot-cli#5293).
    const answered = active.rpc.call("session/prompt", { sessionId: active.sessionId, prompt })
      .then((result) => ({ result }), (error) => ({ error }));
    lost = false;
    let cancelTimer;
    const cancel = () => {
      void active.rpc.notify("session/cancel", { sessionId: active.sessionId }).catch(() => {});
      // Copilot ends the prompt as "cancelled"; T3 Code stops waiting for it after 15 seconds.
      cancelTimer = setTimeout(() => state.end({ cancelled: true }), cancelWaitMs);
    };
    state.signal.addEventListener("abort", cancel, { once: true });
    let outcome;
    try {
      outcome = await Promise.race([answered, ended]);
    } finally {
      state.signal.removeEventListener("abort", cancel);
      clearTimeout(cancelTimer);
      run = undefined;
    }

    const reply = state.reply;
    // Stopping or closing the turn keeps what Copilot said.
    if (state.signal.aborted || !("result" in outcome || "error" in outcome)) return { text: reply };
    if (outcome.error) {
      if (isLostSession(outcome.error)) {
        restart = true;
        return { text: reply, error: lostSessionMessage };
      }
      if (isAuthError(outcome.error)) {
        restart = true;
        return { text: reply, error: signInMessage };
      }
      return { text: reply, error: outcome.error.message || "GitHub Copilot could not complete the request." };
    }
    const unfinished = unfinishedMessage(record(outcome.result)?.stopReason);
    if (unfinished) return { text: reply, error: unfinished };
    // T3 Code's ACP adapter after a /compact that completed: the session's usage is gone until Copilot reports it
    // again, and a compaction stands in its place.
    if (text.trim() === "/compact" && !images?.length) {
      active.instructed = false;
      host.contextCompaction?.();
    }
    return { text: reply };
  }

  // A fresh session (/clear, and scheduled tasks that run in one): the next turn reconnects on a new Copilot session
  // instead of loading this one.
  async function freshSession() {
    if (run || closed) return;
    sessionId = undefined;
    restart = true;
    lost = false;
    startFailure = undefined;
    host.contextUsage?.(undefined);
  }

  async function close() {
    closed = true;
    subagents.settleWorking("cancelled");
    run?.end({ closed: true });
    const current = conn;
    conn = undefined;
    await current?.rpc.close();
  }

  try {
    await connect();
  } catch (error) {
    // Signing in happens outside tncode; each turn starts Copilot again and says so until then.
    if (error?.code !== "unauthenticated") throw error;
  }
  return session;
}

function quotaWindows(result) {
  if (!record(result?.quotaSnapshots)) return { error: "unavailable" };
  const windows = [];
  for (const [key, id] of [["premium_interactions", "premium"], ["chat", "chat"]]) {
    const snapshot = result?.quotaSnapshots?.[key];
    const remaining = snapshot?.remainingPercentage;
    if (!snapshot || snapshot.isUnlimitedEntitlement === true || snapshot.entitlementRequests === -1 ||
        !Number.isFinite(remaining) || remaining < 0 || remaining > 100) continue;
    const reset = typeof snapshot.resetDate === "string" && Date.parse(snapshot.resetDate);
    windows.push({
      id, kind: "monthly", usedPercent: 100 - remaining,
      ...(reset > Date.now() && { resetsAt: new Date(reset).toISOString() }),
    });
  }
  return { windows };
}

function canReadQuota({ env, args }) {
  const customProvider = env.COPILOT_PROVIDER_BASE_URL && !env.COPILOT_PROVIDERS_CONFIG;
  return !customProvider && !args.some((arg) => /^(?:--(?:prompt|interactive)(?:=|$)|-[pi])/.test(arg));
}

async function probeQuota({ path, env, args }, cwd, timeoutMs) {
  const rpc = new JsonRpcProcess({
    path, args: [...args, "--headless", "--no-auto-update", "--stdio"], env, cwd: cwd || env.HOME || tmpdir(),
    label: programLabel, jsonrpc: true, contentLength: true,
  });
  const deadline = Date.now() + timeoutMs;
  const options = () => ({ timeoutMs: Math.max(1, deadline - Date.now()) });
  rpc.start();
  try {
    const connected = await rpc.call("connect", {}, options());
    if (connected?.ok !== true) return { error: "unavailable" };
    return quotaWindows(await rpc.call("account.getQuota", {}, options()));
  } catch (error) {
    if (/\bnot authenticated\b/i.test(error.message)) return { error: "signed_out" };
    if (/\bbad credentials\b|\b(?:token|credentials?) (?:has |have )?expired\b/i.test(error.message)) {
      return { error: "sign_in_again" };
    }
    return { error: "unavailable" };
  } finally {
    await rpc.close();
  }
}

export async function readLimits({ runtime = {}, cwd } = {}) {
  try {
    const located = locate(runtime, cwd);
    if (!canReadQuota(located)) return { error: "unavailable" };
    return await probeQuota(located, cwd, quotaTimeoutMs);
  } catch {
    return { error: "unavailable" };
  }
}

/**
 * Whether Copilot is installed and signed in, and the models it offers with each model's efforts. Starts a session in
 * a fresh folder without sending a prompt, so it uses no quota.
 */
export async function status({ runtime = {}, cwd } = {}) {
  const deadline = Date.now() + statusBudgetMs;
  const remaining = (cap) => Math.max(1, Math.min(cap, deadline - Date.now()));
  let located;
  try {
    located = locate(runtime, cwd);
  } catch (error) {
    const missing = error?.code === "not_installed" || error?.code === "invalid_executable";
    return { installed: !missing, auth: "unknown", models: [], error: error?.message || `${programLabel} was not found.` };
  }
  const version = programVersion(located.path, { env: located.env });
  const folder = mkdtempSync(join(tmpdir(), "tncode-copilot-"));
  const probe = { configOptions: [] };
  let rpc;
  let init;
  try {
    rpc = startCopilot(located, folder, {
      onNotification(method, params) {
        const update = record(params?.update);
        if (method === "session/update" && probe.sessionId && params.sessionId === probe.sessionId &&
            update?.sessionUpdate === "config_option_update" && Array.isArray(update.configOptions)) {
          probe.configOptions = update.configOptions;
        }
      },
      onRequest: (method) => method === "session/request_permission" ? selected(undefined) : undefined,
    });
    init = await initialize(rpc, remaining(startupTimeoutMs));
    let created;
    try {
      const params = { cwd: folder, mcpServers: [] };
      created = record(await rpc.call("session/new", params, { timeoutMs: remaining(startupTimeoutMs) }));
    } catch (error) {
      if (!isAuthError(error)) throw error;
      return { installed: true, version, auth: "unauthenticated", models: [], error: signInMessage };
    }
    if (typeof created?.sessionId !== "string") {
      throw new AgentError("protocol_error", "GitHub Copilot did not start a session.");
    }
    probe.sessionId = created.sessionId;
    if (Array.isArray(created.configOptions)) probe.configOptions = created.configOptions;
    const models = await probeModels(rpc, probe, record(created.models), deadline);
    return {
      installed: true, version: version ?? init.agentInfo?.version, auth: "authenticated",
      supportsLimits: canReadQuota(located), models,
    };
  } catch (error) {
    return { installed: true, version, auth: "unknown", models: [], error: statusError(error) };
  } finally {
    if (probe.sessionId && init?.agentCapabilities?.sessionCapabilities?.delete != null && !rpc.stopped) {
      await rpc.call("session/delete", { sessionId: probe.sessionId }, { timeoutMs: 5000 }).catch(() => {});
    }
    await rpc?.close();
    rmSync(folder, { recursive: true, force: true });
  }
}

function statusError(error) {
  if (error?.code === "timeout") return "GitHub Copilot did not answer in time.";
  if (error?.code === "rpc_error") return `GitHub Copilot could not start a session: ${clip(error.message, 200)}`;
  return error?.message || "GitHub Copilot could not start.";
}

async function probeModels(rpc, probe, models, deadline) {
  const option = modelOption(probe.configOptions);
  const listed = option
    ? choices(option).map(({ value, name }) => ({ id: value, name }))
    : (Array.isArray(models?.availableModels) ? models.availableModels : [])
      .map((entry) => ({ id: entry?.modelId, name: entry?.name }));
  const current = option ? option.currentValue : models?.currentModelId;
  // Every model offers the session's options, as T3 Code lists them for each of an ACP agent's models.
  const shared = sessionOptions(probe.configOptions);
  const result = [];
  for (const { id, name } of listed) {
    // Copilot lists Auto twice.
    if (typeof id !== "string" || !id || result.some((entry) => entry.id === id)) continue;
    const shown = typeof name === "string" && name.trim() ? name.trim() : id;
    result.push({ id, name: shown, ...(id === current && { isDefault: true }), ...(shared.length && { options: shared }) });
  }
  if (!option) {
    const level = describeEfforts(effortOption(probe.configOptions));
    const entry = result.find(({ isDefault }) => isDefault);
    if (entry && level) Object.assign(entry, level);
    return result;
  }
  // Copilot lists efforts only for the session's current model, so the probe switches to each model, the current one
  // first, as a thread sets its model on a session that starts there.
  const order = [...result].sort((a, b) => (b.isDefault === true) - (a.isDefault === true));
  let switched = false;
  try {
    for (const entry of order) {
      if (deadline - Date.now() < 1000) break;
      try {
        const params = { sessionId: probe.sessionId, configId: option.id, value: entry.id };
        const timeoutMs = Math.min(5000, deadline - Date.now());
        const answer = await rpc.call("session/set_config_option", params, { timeoutMs });
        if (entry.id !== current) switched = true;
        const options = Array.isArray(answer?.configOptions) ? answer.configOptions : probe.configOptions;
        const level = describeEfforts(effortOption(options));
        if (level) Object.assign(entry, level);
        const own = sessionOptions(options);
        if (own.length) entry.options = own;
      } catch (error) {
        // A model Copilot refuses keeps no efforts; a Copilot that stopped answering ends the probe.
        if (rpc.stopped || error?.code === "timeout") break;
      }
    }
  } finally {
    // Some agents save the chosen model as the user's default, so the probe puts it back, as T3 Code's does.
    if (switched && typeof current === "string" && !rpc.stopped) {
      await rpc.call("session/set_config_option", { sessionId: probe.sessionId, configId: option.id, value: current },
        { timeoutMs: 5000 }).catch(() => {});
    }
  }
  return result;
}
