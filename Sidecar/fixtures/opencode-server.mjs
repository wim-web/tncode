#!/usr/bin/env node
// A fake `opencode` for opencode-agent.test.mjs: `--version`, and `serve` with the part of OpenCode 2's HTTP API and
// event stream the adapter uses. Prompts pick a scripted turn by their text. Requests go to FAKE_OPENCODE_LOG.
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";

const env = process.env;
const version = env.FAKE_OPENCODE_VERSION ?? "2.4.5";
const log = (entry) => {
  if (env.FAKE_OPENCODE_LOG) appendFileSync(env.FAKE_OPENCODE_LOG, JSON.stringify(entry) + "\n");
};

if (process.argv[2] === "--version") {
  process.stdout.write(`${version}\n`);
  process.exit(0);
}
if (process.argv[2] !== "serve") process.exit(2);
log({ pid: process.pid, args: process.argv.slice(2), env: {
  OPENCODE_PASSWORD: Boolean(env.OPENCODE_PASSWORD), OPENCODE_SERVER_PASSWORD: env.OPENCODE_SERVER_PASSWORD === env.OPENCODE_PASSWORD,
  OPENCODE_CONFIG_CONTENT: env.OPENCODE_CONFIG_CONTENT, cwd: process.cwd(),
} });
if (env.FAKE_OPENCODE_LOCKED && !existsSync(env.FAKE_OPENCODE_LOCKED)) {
  writeFileSync(env.FAKE_OPENCODE_LOCKED, "");
  process.stderr.write("Error: SQLITE_BUSY: database is locked\n");
  process.exit(1);
}
if (env.FAKE_OPENCODE_FAIL_START) {
  process.stderr.write("Error: the fake server could not start\n");
  process.exit(3);
}

const password = env.FAKE_OPENCODE_PASSWORD ?? env.OPENCODE_PASSWORD;
const variants = (...ids) => ids.map((id) => ({ id, settings: {} }));
const model = (providerID, id, name, ids = [], input = ["text"]) => ({
  id, modelID: id, providerID, type: "chat", family: id, name, capabilities: { tools: true, input, output: ["text"] },
  variants: variants(...ids), time: { released: 0 }, cost: [], status: "active", enabled: true,
  limit: { context: 200_000, input: 160_000, output: 32_000 },
});
const models = [
  model("opencode", "big-pickle", "Big Pickle"),
  model("opencode", "hy4-flash-free", "Hy4 flash Free", ["none", "high"], ["text", "image"]),
  model("opencode", "seaglass-alpha-free", "Seaglass Alpha Free", ["minimal", "low", "medium", "high", "xhigh", "max"]),
  model("openai", "gpt-5.5", "GPT-5.5", ["none", "low", "medium", "high", "xhigh"], ["text", "image"]),
  model("xai", "grok-5", "Grok 5", ["low", "high"]),
  model("custom", "thinker", "Thinker", ["fast", "deep"]),
  { ...model("openai", "old", "Old"), enabled: false },
];
const providers = [
  { id: "opencode", name: "OpenCode" }, { id: "openai", name: "OpenAI" }, { id: "xai", name: "xAI" }, { id: "custom", name: "Custom" },
];
const agents = [
  { id: "build", name: "Build", mode: "primary", permissions: [{ action: "read", resource: "*.env", effect: "ask" }] },
  { id: "plan", name: "Plan", mode: "primary", permissions: [{ action: "edit", resource: "/plans/*", effect: "allow" }] },
];
const skills = [
  { id: "opencode", name: "OpenCode", description: "About OpenCode", path: "skill://opencode/SKILL.md", content: "" },
  { id: "review-code", name: "Review code", description: "Reviews code", path: "/skills/review-code/SKILL.md", content: "" },
];
const commands = [{ name: "init", description: "guided AGENTS.md setup" }, { name: "goal", description: "keep working" }];

const sessions = new Map();
const booted = new Set();
const clients = new Set();
const waits = new Map();
let counter = 0;

function emit(type, data) {
  const line = `data: ${JSON.stringify({ id: `evt_${++counter}`, created: Date.now(), type, data })}\n\n`;
  for (const response of clients) response.write(line);
}

const tick = () => new Promise((resolve) => setTimeout(resolve, 15));
const waitFor = (key) => new Promise((resolve) => waits.set(key, resolve));
// An interrupt that arrives before the scripted turn waits for it still counts.
const interrupted = (session) => session.interrupt ?? waitFor(`interrupt:${session.id}`);
const settle = (key, value) => {
  const resolve = waits.get(key);
  waits.delete(key);
  resolve?.(value);
  return Boolean(resolve);
};

function send(response, status, body) {
  if (body === undefined) {
    response.writeHead(status).end();
    return;
  }
  response.writeHead(status, { "content-type": "application/json" }).end(JSON.stringify(body));
}

function sessionInfo(session) {
  return {
    id: session.id, projectID: "prj", agent: session.agent, model: session.model, cost: 0,
    tokens: { input: 0, output: 0, reasoning: 0, cache: { read: 0, write: 0 } }, time: { created: 0, updated: 0 },
    permissions: session.permissions, location: session.location, ...(session.parentID && { parentID: session.parentID }),
  };
}

async function reply(session, message, textValue, ordinal = 0) {
  const base = { sessionID: session.id, assistantMessageID: message, ordinal };
  emit("session.text.started", base);
  const half = Math.ceil(textValue.length / 2);
  emit("session.text.delta", { ...base, delta: textValue.slice(0, half) });
  await tick();
  emit("session.text.delta", { ...base, delta: textValue.slice(half) });
  emit("session.text.ended", { ...base, text: textValue });
}

function stepEnded(session, message) {
  emit("session.step.ended", {
    sessionID: session.id, assistantMessageID: message, finish: "stop", cost: 0,
    tokens: { input: 1000, output: 200, reasoning: 0, cache: { read: 300, write: 0 } },
  });
}

/** One scripted execution: the prompt's text picks what OpenCode does. */
async function execute(session, inboxID, textValue) {
  const sessionID = session.id;
  session.running = true;
  session.interrupt = undefined;
  emit("session.execution.started", { sessionID });
  emit("session.inbox.delivered", { sessionID, inboxID });
  const message = `msg_assistant_${++counter}`;
  emit("session.step.started", { sessionID, assistantMessageID: message, model: session.model, agent: session.agent });
  const end = (type, data = {}) => {
    session.running = false;
    emit(type, { sessionID, ...data });
  };
  if (textValue.includes("PERMISSION")) {
    emit("session.tool.input.started", { sessionID, assistantMessageID: message, id: "tool_shell", name: "shell" });
    emit("session.tool.called", { sessionID, assistantMessageID: message, id: "tool_shell", input: { command: "ls -la" }, executed: false });
    emit("permission.asked", { id: "per_1", sessionID, action: "shell", resources: ["ls -la"], source: { type: "tool", messageID: message, id: "tool_shell" } });
    const decision = await waitFor(`permission:per_1`);
    await reply(session, message, decision === "once" ? "Ran ls." : "Skipped ls.");
  } else if (textValue.includes("LINKFORM")) {
    emit("form.created", { form: { id: "frm_link", sessionID, title: "Sign in", fields: [{ key: "link", type: "external", url: "https://example.com" }] } });
    await Promise.race([interrupted(session), waitFor("form:frm_link")]);
    return end("session.execution.interrupted", { reason: "user" });
  } else if (textValue.includes("FORM")) {
    emit("form.created", { form: { id: "frm_1", sessionID, title: "Preferences", fields: [
      { key: "color", type: "string", title: "Color", description: "Pick a color", options: [{ value: "red", label: "Red" }, { value: "blue", label: "Blue" }] },
      { key: "extras", type: "multiselect", title: "Extras", options: [{ value: "a", label: "Alpha" }, { value: "b", label: "Beta" }] },
    ] } });
    const answer = await waitFor("form:frm_1");
    await reply(session, message, answer === "cancel" ? "No answer." : `Answer: ${JSON.stringify(answer)}`);
  } else if (textValue.includes("FAIL")) {
    return end("session.execution.failed", { error: {
      type: "provider.http", message: "<none>", status: 502, response: { body: "<html><head><title>Bad Gateway</title></head></html>" },
    } });
  } else if (textValue.includes("SLOW")) {
    await reply(session, message, "Working on it");
    await interrupted(session);
    return end("session.execution.interrupted", { reason: "user" });
  } else if (textValue.includes("STUCK")) {
    await reply(session, message, "Stuck");
    await waitFor("never");
  } else if (textValue.includes("STEER")) {
    await reply(session, message, "First part.");
    const steered = await waitFor(`steer:${sessionID}`);
    await reply(session, message, `Steered: ${steered}`, 1);
  } else if (textValue.includes("SUBAGENT")) {
    const child = `ses_child_${++counter}`;
    const background = textValue.includes("BACKGROUND");
    emit("session.tool.input.started", { sessionID, assistantMessageID: message, id: "tool_sub", name: "subagent" });
    emit("session.tool.called", { sessionID, assistantMessageID: message, id: "tool_sub", executed: false,
      input: { prompt: "Look around the project", description: "Explore files", agent: "explore", background } });
    sessions.set(child, { id: child, parentID: sessionID, agent: "explore", model: session.model, permissions: [], location: session.location });
    emit("session.created", { sessionID: child, parentID: sessionID, projectID: "prj", slug: "child", version: "2" });
    emit("session.tool.progress", { sessionID, assistantMessageID: message, id: "tool_sub", metadata: { sessionID: child } });
    emit("session.tool.input.started", { sessionID: child, assistantMessageID: "msg_child", id: "tool_read", name: "read" });
    emit("session.tool.called", { sessionID: child, assistantMessageID: "msg_child", id: "tool_read", input: { filePath: "/project/a.txt" }, executed: false });
    if (textValue.includes("CHILDPERMISSION")) {
      emit("permission.asked", { id: "per_child", sessionID: child, action: "edit", resources: ["/project/a.txt"] });
      await waitFor("permission:per_child");
    }
    emit("session.text.ended", { sessionID: child, assistantMessageID: "msg_child", ordinal: 0, text: "Child says hi" });
    if (background) {
      emit("session.tool.success", { sessionID, assistantMessageID: message, id: "tool_sub", executed: true,
        content: [{ type: "text", text: "Started in the background" }], metadata: { sessionID: child, status: "running" } });
      await reply(session, message, "Started a subagent.");
      stepEnded(session, message);
      end("session.execution.succeeded");
      await new Promise((resolve) => setTimeout(resolve, 150));
      const report = `inbox_report_${++counter}`;
      emit("session.inbox.enqueued", { sessionID, inboxID: report, item: { type: "synthetic", delivery: "queue", payload: {
        text: "<subagent id=\"x\">\nBackground result\n</subagent>", metadata: { source: "subagent", childID: child, state: "completed" },
      } } });
      return execute(session, report, "REPORTED-CHILD");
    }
    emit("session.tool.success", { sessionID, assistantMessageID: message, id: "tool_sub", executed: true,
      content: [{ type: "text", text: "<subagent id=\"x\">\nFound it\n</subagent>" }], metadata: { sessionID: child } });
    await reply(session, message, "The subagent finished.");
  } else if (textValue.includes("REPORTED-CHILD")) {
    await reply(session, message, "The subagent reported.");
  } else if (textValue.includes("SHELLBG")) {
    emit("session.tool.input.started", { sessionID, assistantMessageID: message, id: "tool_bg", name: "shell" });
    emit("session.tool.called", { sessionID, assistantMessageID: message, id: "tool_bg", input: { command: "npm test" }, executed: false });
    emit("session.tool.success", { sessionID, assistantMessageID: message, id: "tool_bg", executed: true,
      content: [{ type: "text", text: "started" }], metadata: { shellID: "sh_1" } });
    await reply(session, message, "Started the tests.");
    stepEnded(session, message);
    end("session.execution.succeeded");
    await new Promise((resolve) => setTimeout(resolve, 150));
    emit("shell.exited", { id: "sh_1", exit: 0, status: "exited" });
    const report = `inbox_report_${++counter}`;
    emit("session.inbox.enqueued", { sessionID, inboxID: report, item: { type: "synthetic", delivery: "queue", payload: {
      text: "The shell finished.", metadata: { source: "shell", shellID: "sh_1", state: "exited" },
    } } });
    return execute(session, report, "AFTER-SHELL");
  } else if (textValue.includes("AFTER-SHELL")) {
    await reply(session, message, "The tests passed.");
  } else if (textValue.includes("LEAVE")) {
    // A permission and a form left open, as when tncode stopped while OpenCode asked.
    session.leftover = true;
    await reply(session, message, "Left them open.");
  } else if (textValue.includes("RETRY")) {
    emit("session.retry.scheduled", { sessionID, assistantMessageID: message, attempt: 2, at: Date.now() + 10,
      error: { type: "provider.rate-limit", message: "Rate limited" } });
    await reply(session, message, "Recovered.");
  } else {
    await reply(session, message, `Echo: ${textValue}`);
  }
  stepEnded(session, message);
  end("session.execution.succeeded");
}

async function body(request) {
  const chunks = [];
  for await (const chunk of request) chunks.push(chunk);
  const value = Buffer.concat(chunks).toString("utf8");
  return value ? JSON.parse(value) : undefined;
}

const notFound = (response, message = "Not found") => send(response, 404, { _tag: "SessionNotFoundError", message });

const server = createServer(async (request, response) => {
  const url = new URL(request.url, "http://127.0.0.1");
  const query = Object.fromEntries(url.searchParams);
  const input = await body(request);
  const path = url.pathname;
  log({ method: request.method, path, query, body: input });
  const expected = `Basic ${Buffer.from(`opencode:${password ?? ""}`).toString("base64")}`;
  if (request.headers.authorization !== expected) return send(response, 401, { _tag: "UnauthorizedError", message: "Unauthorized" });
  const directory = query["location[directory]"];
  const listed = (data) => send(response, 200, { location: { directory: directory ?? "/" }, data });
  if (request.method === "GET" && path === "/api/info") return send(response, 200, { version, pid: process.pid, urls: [], paths: {}, capabilities: {} });
  if (request.method === "GET" && path === "/api/event") {
    response.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache" });
    response.write(`data: ${JSON.stringify({ id: "evt_0", type: "server.connected", data: {} })}\n\n`);
    clients.add(response);
    request.on("close", () => clients.delete(response));
    return;
  }
  if (request.method === "GET" && path === "/api/model") {
    // A location lists no models until it has booted.
    const key = directory ?? "";
    if (!booted.has(key)) {
      booted.add(key);
      return listed([]);
    }
    return listed(models);
  }
  if (request.method === "GET" && path === "/api/model/default") return listed(models[1]);
  if (request.method === "GET" && path === "/api/provider") return listed(providers);
  if (request.method === "GET" && path === "/api/agent") return listed(agents);
  if (request.method === "GET" && path === "/api/skill") return listed(skills);
  if (request.method === "GET" && path === "/api/command") return listed(commands);
  if (request.method === "GET" && path === "/api/experimental/usage/limits") {
    if (env.FAKE_OPENCODE_LIMITS === "404") return send(response, 404, { _tag: "NotFound", message: "Not found" });
    return listed(env.FAKE_OPENCODE_LIMITS ? JSON.parse(env.FAKE_OPENCODE_LIMITS) : null);
  }
  if (request.method === "PUT" && path.startsWith("/api/experimental/mcp/")) return send(response, 204);
  if (request.method === "DELETE" && path.startsWith("/api/experimental/mcp/")) return send(response, 204);
  if (request.method === "POST" && path === "/api/rpc/opencode.goal/get") {
    const session = sessions.get(input?.input?.sessionID);
    return send(response, 200, { output: session?.goal ?? null });
  }
  if (request.method === "GET" && path === "/api/session/active") {
    return send(response, 200, { data: Object.fromEntries([...sessions.values()].filter((session) => session.running)
      .map((session) => [session.id, { type: "running" }])) });
  }
  if (request.method === "POST" && path === "/api/session") {
    const id = `ses_fake_${++counter}`;
    const session = { id, agent: input.agent ?? "build", model: { ...input.model, variant: input.model?.variant ?? "default" },
      permissions: input.permissions ?? [], location: input.location };
    sessions.set(id, session);
    return send(response, 200, { data: sessionInfo(session) });
  }
  // A session's instruction entries, which an older OpenCode lacks.
  const entry = /^\/api\/experimental\/session\/([^/]+)\/instructions\/entries\/[^/]+$/.exec(path);
  if (request.method === "PUT" && entry && !env.FAKE_OPENCODE_NO_INSTRUCTIONS) {
    return sessions.has(decodeURIComponent(entry[1])) ? send(response, 204) : notFound(response, "Session not found");
  }
  const match = /^\/api\/session\/([^/]+)(?:\/(.*))?$/.exec(path);
  if (!match) return send(response, 404, { _tag: "NotFound", message: "Not found" });
  const session = sessions.get(decodeURIComponent(match[1]));
  const rest = match[2] ?? "";
  if (!session) return notFound(response, "Session not found");
  if (request.method === "GET" && rest === "") return send(response, 200, { data: sessionInfo(session) });
  if (request.method === "DELETE" && rest === "") {
    sessions.delete(session.id);
    return send(response, 204);
  }
  if (request.method === "PATCH" && rest === "") {
    if (input.permissions) session.permissions = input.permissions;
    return send(response, 204);
  }
  // A copy of the session's history: all of it, or what came before one of its prompts.
  if (request.method === "POST" && rest === "fork") {
    if (input?.before && !session.prompts?.includes(input.before)) {
      return send(response, 404, { _tag: "MessageNotFoundError", message: "Message not found" });
    }
    const id = `ses_fake_${++counter}`;
    const copy = { id, agent: session.agent, model: session.model, permissions: session.permissions, location: session.location };
    sessions.set(id, copy);
    return send(response, 200, { data: sessionInfo(copy) });
  }
  if (request.method === "POST" && rest === "move") {
    session.location = { directory: input.directory };
    return send(response, 204);
  }
  if (request.method === "POST" && rest === "agent") {
    session.agent = input.agent;
    return send(response, 204);
  }
  if (request.method === "POST" && rest === "model") {
    session.model = { ...input.model, variant: input.model?.variant ?? "default" };
    return send(response, 204);
  }
  if (request.method === "GET" && rest === "permission") return send(response, 200, { data: session.leftover ? [{ id: "per_old" }] : [] });
  if (request.method === "GET" && rest === "form") return send(response, 200, { data: session.leftover ? [{ id: "frm_old" }] : [] });
  const permission = /^permission\/([^/]+)\/reply$/.exec(rest);
  if (request.method === "POST" && permission) {
    settle(`permission:${permission[1]}`, input.decision);
    return send(response, 204);
  }
  const form = /^form\/([^/]+)(\/reply)?$/.exec(rest);
  if (form && request.method === "POST" && form[2]) {
    settle(`form:${form[1]}`, input.answer);
    return send(response, 204);
  }
  if (form && request.method === "DELETE") {
    settle(`form:${form[1]}`, "cancel");
    return send(response, 204);
  }
  if (request.method === "POST" && rest === "interrupt") {
    if (!session.running) return send(response, 200, { interrupted: false });
    session.interrupt = Promise.resolve(true);
    settle(`interrupt:${session.id}`, true);
    return send(response, 200, { interrupted: true });
  }
  if (request.method === "POST" && rest === "synthetic") {
    const inboxID = input.id ?? `inbox_${++counter}`;
    emit("session.inbox.enqueued", { sessionID: session.id, inboxID, item: { type: "synthetic", delivery: input.delivery, payload: { text: input.text } } });
    return send(response, 200, { data: { id: inboxID } });
  }
  if (request.method === "POST" && rest === "compact") {
    send(response, 200, { data: { id: input.id } });
    emit("session.inbox.enqueued", { sessionID: session.id, inboxID: input.id, item: { type: "compaction", delivery: "queue", payload: {} } });
    session.running = true;
    emit("session.execution.started", { sessionID: session.id });
    emit("session.inbox.delivered", { sessionID: session.id, inboxID: input.id });
    emit("session.compaction.started", { sessionID: session.id, reason: "manual" });
    await tick();
    emit("session.compaction.ended", { sessionID: session.id, reason: "manual", text: "Summary" });
    session.running = false;
    emit("session.execution.succeeded", { sessionID: session.id });
    return;
  }
  if (request.method === "POST" && rest === "command") {
    if (input.name === "goal" && /^(pause|clear)\b/.test(input.text)) {
      return send(response, 500, { _tag: "CommandExecutionError", message: "No goal is set." });
    }
    if (input.name === "goal") {
      session.goal = { id: "goal_1", objective: input.text, status: "active", rounds: 0, maxRounds: 10, boot: "b", updatedAt: 0 };
      emit("rpc.opencode.goal.changed", { sessionID: session.id, goal: session.goal });
      send(response, 204);
      const inboxID = `inbox_goal_${++counter}`;
      emit("session.inbox.enqueued", { sessionID: session.id, inboxID, item: { type: "user", delivery: "queue", payload: { text: input.text } } });
      await execute(session, inboxID, "Working on the goal");
      await tick();
      session.goal = { ...session.goal, status: "complete", rounds: 1, reason: "Done" };
      emit("rpc.opencode.goal.changed", { sessionID: session.id, goal: session.goal });
      return;
    }
    send(response, 204);
    const inboxID = `inbox_cmd_${++counter}`;
    emit("session.inbox.enqueued", { sessionID: session.id, inboxID, item: { type: "user", delivery: "queue", payload: { text: `/${input.name}` } } });
    return execute(session, inboxID, `Ran /${input.name} ${input.text}`.trim());
  }
  if (request.method === "POST" && rest === "prompt") {
    const inboxID = input.id;
    (session.prompts ??= []).push(inboxID);
    send(response, 200, { data: { id: inboxID } });
    emit("session.inbox.enqueued", { sessionID: session.id, inboxID, item: { type: "user", delivery: input.delivery ?? "queue",
      payload: { text: input.text } } });
    if (input.delivery === "steer") {
      await tick();
      emit("session.inbox.delivered", { sessionID: session.id, inboxID });
      settle(`steer:${session.id}`, input.text);
      return;
    }
    return execute(session, inboxID, input.text);
  }
  send(response, 404, { _tag: "NotFound", message: "Not found" });
});

const port = Number(/^--port=(\d+)$/.exec(process.argv.find((arg) => arg.startsWith("--port=")) ?? "")?.[1] ?? 0);
server.listen(port, "127.0.0.1", () => {
  process.stdout.write(`opencode server listening on http://127.0.0.1:${server.address().port}\n`);
});
const shutdown = () => {
  for (const response of clients) response.end();
  server.close();
  process.exit(0);
};
process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);
