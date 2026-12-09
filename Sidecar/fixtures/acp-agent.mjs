#!/usr/bin/env node
// A stand-in for `copilot --acp` in copilot-agent.test.mjs, shaped like GitHub Copilot CLI 1.0.117: newline JSON-RPC
// on stdio, config options for mode, model and reasoning effort, and Copilot's sessionEvent extension feed. It answers
// each prompt by its first word. FAKE_ACP_LOG names a file that gets every message it receives and its argv and pid;
// FAKE_ACP_AUTH=missing, FAKE_ACP_LOAD=fail, FAKE_ACP_IMAGES=0 and FAKE_ACP_DELETE=1 change how it starts.
import { appendFileSync } from "node:fs";
import { createInterface } from "node:readline";

if (process.argv.includes("--version")) {
  process.stdout.write("GitHub Copilot CLI 1.0.117.\nRun 'copilot update' to check for updates.\n");
  process.exit(0);
}
const log = (entry) => process.env.FAKE_ACP_LOG && appendFileSync(process.env.FAKE_ACP_LOG, JSON.stringify(entry) + "\n");
log({ argv: process.argv.slice(2), pid: process.pid, cwd: process.cwd(), home: process.env.COPILOT_HOME });

if (process.argv.includes("--headless") && process.argv.includes("--stdio")) {
  // The SDK client sends one Content-Length frame at a time and waits for the matching reply.
  let input = Buffer.alloc(0);
  for await (const chunk of process.stdin) {
    input = Buffer.concat([input, chunk]);
    const end = input.indexOf("\r\n\r\n");
    if (end === -1) continue;
    const length = Number(/^Content-Length: (\d+)$/.exec(input.toString("ascii", 0, end))?.[1]);
    if (input.length < end + 4 + length) continue;
    const request = JSON.parse(input.subarray(end + 4).toString());
    log(request);
    input = Buffer.alloc(0);
    let reply;
    if (request.method === "connect") {
      reply = { result: { ok: true, protocolVersion: 4, version: "1.0.117" } };
    } else if (request.method === "account.getQuota") {
      if (process.env.FAKE_SDK_HANG) continue;
      reply = process.env.FAKE_SDK_QUOTA ? JSON.parse(process.env.FAKE_SDK_QUOTA) : {
        result: { quotaSnapshots: {
          premium_interactions: { entitlementRequests: 100, isUnlimitedEntitlement: false, remainingPercentage: 75.5,
            resetDate: "2099-01-01T00:00:00Z" },
          chat: { entitlementRequests: -1, isUnlimitedEntitlement: true, remainingPercentage: 100 },
        } },
      };
    } else {
      reply = { error: { code: -32601, message: "Method not found" } };
    }
    const json = JSON.stringify({ jsonrpc: "2.0", id: request.id, ...reply });
    process.stdout.write(`Content-Length: ${Buffer.byteLength(json)}\r\n\r\n`);
    process.stdout.write(json);
  }
  process.exit(0);
}
if (!process.argv.includes("--acp")) process.exit(2);

const send = (message) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...message }) + "\n");
const notify = (method, params) => send({ method, params });
const update = (sessionId, value) => notify("session/update", { sessionId, update: value });
const event = (sessionId, type, data = {}, agentId) =>
  notify("github.com/copilot/sessionEvent", { sessionId, type, data, ...(agentId && { agentId }) });

const modeURL = (name) => `https://agentclientprotocol.com/protocol/session-modes#${name}`;
const allEfforts = ["low", "medium", "high", "xhigh", "max"];
const models = {
  auto: { name: "Auto" },
  "claude-sonnet-5.5": { name: "Claude Sonnet 5.5", efforts: allEfforts },
  "gpt-5.3-codex": { name: "GPT-5.3-Codex", efforts: ["low", "medium", "high", "xhigh"] },
};
const sessions = new Map();
const permissionChoices = process.env.FAKE_ACP_PERMISSIONS === "legacy" ? ["off", "on"] : ["off", "auto", "on"];
let nextSession = 0;
let nextRequest = 0;
const waiting = new Map();
// The running prompt's Stop: whether it came and what waits for it.
let stop = {};

function configOptions(state) {
  const efforts = models[state.model].efforts;
  return [
    {
      type: "select", id: "mode", name: "Mode", category: "mode", currentValue: state.mode ?? modeURL("agent"),
      options: ["agent", "plan", "autopilot"].map((name) => ({ value: modeURL(name), name })),
    },
    {
      type: "select", id: "model", name: "Model", category: "model", currentValue: state.model,
      options: [
        { value: "auto", name: "Auto", description: "Let Copilot pick the best model" },
        { group: "featured", name: "Featured", options: [{ value: "auto", name: "Auto" }] },
        ...Object.entries(models).filter(([id]) => id !== "auto").map(([value, { name }]) => ({ value, name })),
      ],
    },
    ...(efforts ? [{
      type: "select", id: "reasoning_effort", name: "Reasoning Effort", category: "thought_level",
      currentValue: state.effort, options: efforts.map((value) => ({ value, name: value })),
    }] : []),
    {
      type: "select", id: "agent", name: "Agent", category: "_agent", currentValue: state.agent ?? "",
      options: [{ value: "", name: "Default" }, { value: "reviewer", name: "Reviewer", description: "Reviews diffs" }],
    },
    ...(process.env.FAKE_ACP_PERMISSIONS === "missing" ? [] : [{
      type: "select", id: "allow_all", name: "Allow all", category: "permissions", currentValue: state.allowAll ?? "off",
      options: permissionChoices.map((value) => ({ value, name: value })),
    }]),
  ];
}

function setup(sessionId) {
  const state = sessions.get(sessionId);
  return {
    sessionId,
    configOptions: configOptions(state),
    models: {
      currentModelId: state.model,
      availableModels: Object.entries(models).map(([modelId, { name }]) => ({ modelId, name })),
    },
    modes: { currentModeId: modeURL("agent"), availableModes: [{ id: modeURL("agent"), name: "Agent" }] },
  };
}

function ask(sessionId, toolCall, options = [
  { optionId: "allow-once", kind: "allow_once", name: "Allow" },
  { optionId: "allow-always", kind: "allow_always", name: "Always allow" },
  { optionId: "reject-once", kind: "reject_once", name: "Deny" },
]) {
  const id = `perm-${++nextRequest}`;
  send({ id, method: "session/request_permission", params: { sessionId, toolCall, options } });
  return new Promise((resolve) => waiting.set(id, resolve));
}

const describe = (answer) => answer?.outcome?.outcome === "selected" ? answer.outcome.optionId : answer?.outcome?.outcome;

async function prompt(id, { sessionId, prompt: blocks }) {
  const state = sessions.get(sessionId);
  const text = blocks.find((block) => block.type === "text")?.text ?? "";
  const images = blocks.filter((block) => block.type === "image");
  const word = text.split(/\s/, 1)[0];
  const answer = (stopReason = "end_turn") => send({ id, result: { stopReason } });
  const say = (chunk) => update(sessionId, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: chunk } });
  stop = {};
  event(sessionId, "assistant.turn_start", { turnId: "1" });

  if (word === "hello") {
    update(sessionId, { sessionUpdate: "tool_call", toolCallId: "t1", title: "Read README.md", kind: "read", status: "pending" });
    update(sessionId, { sessionUpdate: "tool_call_update", toolCallId: "t1", status: "completed" });
    for (const chunk of ["Hel", "lo"]) {
      event(sessionId, "assistant.message_delta", { deltaContent: chunk });
      say(chunk);
    }
    // A subagent's text and tools stream on the same session.
    event(sessionId, "subagent.started", { toolCallId: "task-1" }, "agent-1");
    event(sessionId, "assistant.message_delta", { deltaContent: " from a subagent" }, "agent-1");
    say(" from a subagent");
    update(sessionId, {
      sessionUpdate: "tool_call", toolCallId: "t2", kind: "execute", status: "pending", rawInput: { command: "ls -la" },
      _meta: { "github.com/copilot": { agentId: "agent-1" } },
    });
    event(sessionId, "assistant.message_delta", { deltaContent: "!", parentToolCallId: "task-1" });
    say("!");
    say(` [${state.model} ${state.effort ?? "none"} images=${images.map((image) => image.mimeType).join(",")}]`);
    event(sessionId, "assistant.idle", {});
    return answer();
  }
  if (["run", "edit", "read", "always", "fetch"].includes(word)) {
    const calls = {
      run: { toolCallId: "c1", title: "List files", kind: "execute", rawInput: { command: "ls -la", description: "List files" } },
      edit: { toolCallId: "c1", title: "Edit notes.txt", kind: "edit", locations: [{ path: "/tmp/notes.txt" }] },
      read: { toolCallId: "c1", title: "Read notes.txt", kind: "read" },
      always: { toolCallId: "c1", title: "Run make", kind: "execute", rawInput: { command: "make" } },
      fetch: { toolCallId: "c1", title: "Fetch example.com", kind: "fetch", rawInput: { url: "https://example.com" } },
    };
    // The tool call arrives first; the permission request names only its id and kind, as Copilot's often do.
    const call = calls[word];
    update(sessionId, { sessionUpdate: "tool_call", status: "pending", ...call });
    if (state.allowAll === "on" || (state.allowAll === "auto" && word === "edit")) {
      say("outcome=provider-approved");
      return answer();
    }
    const options = word === "always"
      ? [{ optionId: "allow-always", kind: "allow_always", name: "Always" }, { optionId: "reject-always", kind: "reject_always", name: "Never" }]
      : undefined;
    const result = await ask(sessionId, { toolCallId: call.toolCallId, ...(word === "read" ? {} : { kind: call.kind }) }, options);
    say(`outcome=${describe(result)}`);
    return answer(stop.requested ? "cancelled" : "end_turn");
  }
  if (word === "two") {
    const results = await Promise.all([
      ask(sessionId, { toolCallId: "a", title: "Run a", kind: "execute", rawInput: { command: "echo a" } }),
      ask(sessionId, { toolCallId: "b", title: "Run b", kind: "execute", rawInput: { command: "echo b" } }),
    ]);
    say(results.map(describe).join(","));
    return answer();
  }
  if (word === "wait") {
    say("partial");
    await new Promise((resolve) => { stop.resolve = resolve; });
    return answer("cancelled");
  }
  if (word === "async") {
    say("Waiting for the build.");
    event(sessionId, "assistant.idle", {});
    event(sessionId, "assistant.turn_start", { turnId: "2" });
    const result = await ask(sessionId, { toolCallId: "background-result", title: "Read build result", kind: "execute" });
    say(describe(result) === "allow-once" ? "\nBuild completed." : "\nCould not read the build result.");
    return answer();
  }
  if (word === "lost") {
    return send({ id, error: { code: -32603, message: "Internal error", data: { details: "session event delivery failed: session not found: " + sessionId } } });
  }
  if (word === "refuse") return answer("refusal");
  if (word === "compacted") {
    // Copilot compacted the session on its own; a subagent's compaction is its own.
    event(sessionId, "session.compaction_complete", {}, "agent-1");
    event(sessionId, "session.compaction_complete");
    say("compacted");
    return answer();
  }
  if (word === "usage") {
    // Copilot turns its session.usage_info into ACP's usage_update; another session's is not this thread's.
    update("other-session", { sessionUpdate: "usage_update", used: 1, size: 2 });
    update(sessionId, { sessionUpdate: "usage_update", used: 84_213, size: 200_000 });
    update(sessionId, { sessionUpdate: "usage_update", used: 90_000, size: 0 });
    say("counted");
    return answer();
  }
  say("ok");
  answer();
}

function handle(message) {
  const { id, method, params } = message;
  log(message);
  if (method === undefined && waiting.has(id)) {
    const resolve = waiting.get(id);
    waiting.delete(id);
    return resolve(message.result);
  }
  switch (method) {
    case "initialize":
      return send({
        id,
        result: {
          protocolVersion: 1,
          agentCapabilities: {
            loadSession: true,
            mcpCapabilities: { http: true, sse: true },
            promptCapabilities: { image: process.env.FAKE_ACP_IMAGES !== "0", audio: false, embeddedContext: true },
            sessionCapabilities: { close: {}, list: {}, ...(process.env.FAKE_ACP_DELETE === "1" && { delete: {} }) },
          },
          agentInfo: { name: "Copilot", title: "Copilot", version: "1.0.117" },
          authMethods: [{ id: "copilot-login", name: "Log in with Copilot CLI" }],
        },
      });
    case "session/new": {
      if (process.env.FAKE_ACP_AUTH === "missing") return send({ id, error: { code: -32000, message: "Authentication required" } });
      const sessionId = `fake-session-${++nextSession}`;
      // Like Copilot's #5363: a new session reports its built-in default model at the user's effort.
      sessions.set(sessionId, { model: "claude-sonnet-5.5", effort: "max", allowAll: process.env.FAKE_ACP_ALLOW_ALL });
      update(sessionId, { sessionUpdate: "config_option_update", configOptions: configOptions(sessions.get(sessionId)) });
      update(sessionId, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Warning: before any turn." } });
      return send({ id, result: setup(sessionId) });
    }
    case "session/load": {
      if (process.env.FAKE_ACP_AUTH === "missing") return send({ id, error: { code: -32000, message: "Authentication required" } });
      if (process.env.FAKE_ACP_LOAD === "fail") return send({ id, error: { code: -32603, message: "Session not found" } });
      sessions.set(params.sessionId, { model: "claude-sonnet-5.5", effort: "max", allowAll: process.env.FAKE_ACP_ALLOW_ALL });
      update(params.sessionId, { sessionUpdate: "user_message_chunk", content: { type: "text", text: "earlier question" } });
      update(params.sessionId, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "earlier reply" } });
      return send({ id, result: { ...setup(params.sessionId), sessionId: undefined } });
    }
    case "session/set_config_option": {
      const state = sessions.get(params.sessionId);
      if (params.configId === "model") {
        if (!models[params.value]) return send({ id, error: { code: -32602, message: "Unknown model" } });
        // Switching to another model starts at that model's default effort.
        if (state.model !== params.value) state.effort = models[params.value].efforts ? "medium" : undefined;
        state.model = params.value;
      } else if (params.configId === "reasoning_effort") {
        if (!models[state.model].efforts?.includes(params.value)) return send({ id, error: { code: -32602, message: "Unknown effort" } });
        state.effort = params.value;
      } else if (params.configId === "mode" || params.configId === "agent") {
        state[params.configId] = params.value;
      } else if (params.configId === "allow_all") {
        const rejects = process.env.FAKE_ACP_REJECT_PERMISSION;
        if (!permissionChoices.includes(params.value) || rejects === params.value) {
          return send({ id, error: { code: -32602, message: "Unknown permission mode" } });
        }
        state.allowAll = params.value;
      }
      update(params.sessionId, { sessionUpdate: "config_option_update", configOptions: configOptions(state) });
      return send({ id, result: { configOptions: configOptions(state) } });
    }
    case "session/delete":
      if (process.env.FAKE_ACP_DELETE !== "1") return send({ id, error: { code: -32601, message: "Method not found" } });
      sessions.delete(params.sessionId);
      return send({ id, result: {} });
    case "session/prompt":
      return void prompt(id, params);
    case "session/cancel":
      stop.requested = true;
      stop.resolve?.();
      return;
    default:
      if (id !== undefined) send({ id, error: { code: -32601, message: "Method not found" } });
  }
}

createInterface({ input: process.stdin }).on("line", (line) => handle(JSON.parse(line)));
