import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { chatInstructions, visualizationInstructions } from "./chat-instructions.mjs";

const edit = { name: "edit", args: { path: "edit.txt", edits: [{ oldText: "before", newText: "after" }] } };
const write = (path) => ({ name: "write", args: { path, content: "approved\n" } });
const search = (query, limit = 1) => ({ name: "tool_search", args: { query, limit } });
const showWidget = { name: "mcp__tncode_visualize__show_widget", args: { title: "launch_states", widget_code: "<p>Preparing</p>" } };
const showWidgetFile = { name: showWidget.name, args: { title: "preview", path: "preview.html" } };
const workspaceCalls = [
  { server: "tncode_pull_requests", name: "pull_request_read", args: { number: 42 }, event: "pullRequestTool" },
  { server: "tncode_issues", name: "read_issue", args: { key: "#42" }, event: "pullRequestTool" },
  { server: "tncode_ci", name: "ci_logs", args: { number: 42, check: "Build" }, event: "pullRequestTool" },
  { server: "tncode_delegation", name: "orchestrator_capabilities", args: {}, event: "delegationTool" },
  { server: "tncode_automations", name: "list_scheduled_tasks", args: {}, event: "automationTool" },
];
const workspaceToolName = ({ server, name }) => `mcp__${server}__${name}`;
const readAutomationEvent = "mcp__tncode_automations__read_automation_event";
const calls = {
  "deny edit": [edit],
  "approve edit": [edit],
  "approve one command": [
    { name: "bash", args: { command: "printf '%s\\n' once >> shell.txt" } },
    { name: "bash", args: { command: "printf '%s\\n' twice >> shell.txt" } },
  ],
  "stop write": [write("stopped.txt")],
  "disconnect write": [write("disconnected.txt")],
  "auto edit": [edit, write("written.txt")],
  "auto command": [{ name: "bash", args: { command: "printf '%s\\n' ran >> shell.txt" } }],
  "tncode tools": [
    { name: "mcp__tncode_secrets__request_secret", args: { label: "Deploy token", reason: "Push the release" } },
    { name: "mcp__tncode_threads__read_thread", args: { threadId: "00000000-0000-4000-8000-000000000000" } },
  ],
  "widget": [search("mcp__tncode_visualize__read_me mcp__tncode_visualize__show_widget", 2)],
  "widget path fullAccess": [showWidgetFile],
  "widget path supervised": [showWidgetFile],
  "workspace tools": workspaceCalls.map((tool) => search(workspaceToolName(tool))),
  "automation event": [search(readAutomationEvent)],
  "filtered search": [search("mcp__tncode_visualize__show_widget", 8)],
  "legacy excluded search": [search("mcp__tncode_ci__ci_logs mcp__tncode_visualize__show_widget", 8)],
  "extension search": [search("extension")],
  "inactive extension search": [showWidget],
  "extension MCP": [search("mcp__fixture__ping")],
};
const followUpCalls = {
  widget: [
    { name: "mcp__tncode_visualize__read_me", args: { modules: ["mockup"] } },
    showWidget,
  ],
  "workspace tools": workspaceCalls.map((tool) => ({ name: workspaceToolName(tool), args: tool.args })),
  "automation event": [{ name: readAutomationEvent, args: {} }],
  "extension search": [showWidget],
  "extension MCP": [{ name: "mcp__fixture__ping", args: {} }],
};

function chunk(delta, finish_reason = null) {
  return "data: " + JSON.stringify({
    id: "fixture",
    object: "chat.completion.chunk",
    created: 1,
    model: "approval-fixture",
    choices: [{ index: 0, delta, finish_reason }],
  }) + "\n\n";
}

async function fixture() {
  const requests = new Map();
  const server = createServer(async (request, response) => {
    const body = await new Response(request).json();
    const user = body.messages.findLast(({ role }) => role === "user");
    const prompt = typeof user.content === "string" ? user.content : user.content[0].text;
    const bodies = requests.get(prompt) ?? [];
    bodies.push(body);
    requests.set(prompt, bodies);
    const toolCalls = bodies.length === 1 ? calls[prompt] : bodies.length === 2 ? followUpCalls[prompt] : undefined;
    const delta = toolCalls ? {
      tool_calls: toolCalls.map(({ name, args }, index) => ({
        index,
        id: `call_fixture_${bodies.length}_${index}`,
        type: "function",
        function: { name, arguments: JSON.stringify(args) },
      })),
    } : { content: "Fixture complete." };
    response.writeHead(200, { "Content-Type": "text/event-stream" }).end(
      chunk({ role: "assistant", ...delta }) + chunk({}, toolCalls ? "tool_calls" : "stop") + "data: [DONE]\n\n",
    );
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  return { server, requests, endpoint: "http://127.0.0.1:" + server.address().port + "/v1" };
}

async function openWorker(t, directory, endpoint, toolPermission, localTools = true, { env = {}, ...options } = {}) {
  mkdirSync(directory);
  const agentDir = join(directory, "agent");
  mkdirSync(agentDir);
  const threadID = randomUUID().toUpperCase();
  const child = spawn(process.execPath, [join(import.meta.dirname, "worker.mjs")], {
    cwd: directory,
    env: {
      HOME: directory,
      PATH: "/usr/bin:/bin",
      PI_CODING_AGENT_DIR: agentDir,
      PI_OFFLINE: "1",
      PI_TELEMETRY: "0",
      SHELL: "/bin/sh",
      ...env,
    },
    stdio: ["pipe", "pipe", "inherit"],
  });
  t.after(() => child.kill());
  const exit = once(child, "close");
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const send = (...messages) => child.stdin.write(messages.map((message) => JSON.stringify(message) + "\n").join(""));
  async function receive(type) {
    for (;;) {
      const { value, done } = await lines.next();
      assert(!done, "Worker closed while waiting for " + type);
      const event = JSON.parse(value);
      switch (event.type) {
        case "credential":
          send({ type: "credentialResult", requestID: event.requestID, key: "fixture-key", exists: true });
          break;
        case "fatal":
          assert.fail(event.error);
          break;
        case "finished":
          assert.equal(event.error, undefined);
          assert.equal(type, event.type);
          return event;
        case "toolApproval":
          assert.equal(type, event.type);
          assert.equal(event.threadID, threadID);
          return event;
        default:
          if (event.type === type) return event;
      }
    }
  }
  send({
    type: "open",
    cwd: directory,
    sessionDir: join(directory, "session"),
    threadID,
    toolPermission,
    ...options,
    config: { provider: "local", endpoint, model: "approval-fixture", contextWindow: 64_000, localTools },
  });
  await receive("ready");
  return {
    child, exit, send, receive,
    prompt(text) {
      const turnID = randomUUID().toUpperCase();
      send({ type: "prompt", turnID, text });
      return turnID;
    },
  };
}

function reply({ threadID, turnID, requestID }, decision) {
  return { type: "toolApprovalResult", threadID, turnID, requestID, decision };
}

function declaredTools(body) {
  return new Map((body.tools ?? []).map(({ function: tool }) => [tool.name, tool]));
}

function toolResults(body) {
  return body.messages.filter(({ role }) => role === "tool")
    .map(({ content }) => typeof content === "string" ? content : content[0].text);
}

test("Supervised waits for each tool decision and drops pending work on stop or disconnect", { timeout: 20_000 }, async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "pi-approval-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { server, requests, endpoint } = await fixture();
  t.after(() => { server.closeAllConnections(); server.close(); });
  const project = join(directory, "project");
  const worker = await openWorker(t, project, endpoint, "supervised");
  const file = join(project, "edit.txt");
  writeFileSync(file, "before\n");

  const denyTurn = worker.prompt("deny edit");
  const denied = await worker.receive("toolApproval");
  assert.equal(denied.turnID, denyTurn);
  assert.equal(denied.tool, "edit");
  assert.deepEqual(JSON.parse(denied.details), edit.args);
  assert.equal(readFileSync(file, "utf8"), "before\n");
  worker.send(reply(denied, "decline"), reply(denied, "approve"));
  await worker.receive("finished");
  assert.equal(readFileSync(file, "utf8"), "before\n");
  const deniedResult = requests.get("deny edit").at(-1).messages.at(-1);
  assert.equal(deniedResult.role, "tool");
  assert.match(deniedResult.content, /declined this tool call/);

  worker.prompt("approve edit");
  const approved = await worker.receive("toolApproval");
  assert.notEqual(approved.requestID, denied.requestID);
  assert.equal(readFileSync(file, "utf8"), "before\n");
  worker.send(reply(approved, "approve"), reply(approved, "approve"));
  await worker.receive("finished");
  assert.equal(readFileSync(file, "utf8"), "after\n");

  const shellPath = join(project, "shell.txt");
  worker.prompt("approve one command");
  const first = await worker.receive("toolApproval");
  assert.equal(first.tool, "bash");
  assert.equal(existsSync(shellPath), false);
  worker.send(reply(first, "approve"), reply(first, "approve"));
  const second = await worker.receive("toolApproval");
  assert.equal(readFileSync(shellPath, "utf8"), "once\n");
  worker.send(
    reply(first, "approve"),
    reply(approved, "approve"),
    reply({ ...second, turnID: approved.turnID }, "approve"),
    reply({ ...second, threadID: randomUUID() }, "approve"),
    reply(second, "yes"),
    reply(second, "decline"),
  );
  await worker.receive("finished");
  assert.equal(readFileSync(shellPath, "utf8"), "once\n");

  const stopTurn = worker.prompt("stop write");
  const stopped = await worker.receive("toolApproval");
  assert.equal(stopped.tool, "write");
  assert.equal(existsSync(join(project, "stopped.txt")), false);
  worker.send({ type: "cancel", turnID: stopTurn }, reply(stopped, "approve"));
  await worker.receive("finished");
  assert.equal(existsSync(join(project, "stopped.txt")), false);

  worker.prompt("disconnect write");
  const disconnected = await worker.receive("toolApproval");
  assert.deepEqual(JSON.parse(disconnected.details), write("disconnected.txt").args);
  assert.equal(existsSync(join(project, "disconnected.txt")), false);
  worker.child.stdin.end();
  assert.deepEqual(await worker.exit, [0, null]);
  assert.equal(existsSync(join(project, "disconnected.txt")), false);
  const session = join(project, "session");
  const history = readFileSync(join(session, readdirSync(session).find((name) => name.endsWith(".jsonl"))), "utf8");
  const result = history.trimEnd().split("\n").map((line) => JSON.parse(line).message)
    .findLast((message) => message?.role === "toolResult");
  assert.equal(result?.toolName, "write");
  assert.equal(result?.isError, true);
  assert.match(result.content[0].text, /aborted/i);
});

test("Auto-accept edits changes files without asking and asks before commands", { timeout: 20_000 }, async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "pi-auto-edits-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { server, endpoint } = await fixture();
  t.after(() => { server.closeAllConnections(); server.close(); });
  const project = join(directory, "project");
  const worker = await openWorker(t, project, endpoint, "autoAcceptEdits");
  writeFileSync(join(project, "edit.txt"), "before\n");

  worker.prompt("auto edit");
  await worker.receive("finished");
  assert.equal(readFileSync(join(project, "edit.txt"), "utf8"), "after\n");
  assert.equal(readFileSync(join(project, "written.txt"), "utf8"), "approved\n");

  worker.prompt("auto command");
  const command = await worker.receive("toolApproval");
  assert.equal(command.tool, "bash");
  worker.send(reply(command, "decline"));
  await worker.receive("finished");
  assert.equal(existsSync(join(project, "shell.txt")), false);
  worker.child.stdin.end();
  assert.deepEqual(await worker.exit, [0, null]);
});

test("Every mode gets Pi's own tools, local tools stay opt-in, and unknown modes do not open", { timeout: 20_000 }, async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "pi-tool-modes-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { server, requests, endpoint } = await fixture();
  t.after(() => { server.closeAllConnections(); server.close(); });
  // request_secret hands its value over as a file for commands, so it comes with bash.
  const piTools = ["ask_user_questions", "bash", "edit", "mcp__tncode_secrets__request_secret", "mcp__tncode_threads__read_thread",
    "read", "tool_search", "write"];
  const modes = [
    ["fullAccess", true, piTools],
    ["autoAcceptEdits", true, piTools],
    ["supervised", true, piTools],
    ["fullAccess", false, []],
  ];
  for (const [index, [permission, localTools, expected]] of modes.entries()) {
    const name = permission + index;
    const worker = await openWorker(t, join(directory, name), endpoint, permission, localTools);
    worker.prompt(name);
    await worker.receive("finished");
    assert.deepEqual([...declaredTools(requests.get(name)[0]).keys()].sort(), expected);
    if (!localTools) {
      const system = requests.get(name)[0].messages.find(({ role }) => role === "system").content;
      assert.match(system, /If show_widget is available, use it/);
    }
    worker.child.stdin.end();
    assert.deepEqual(await worker.exit, [0, null]);
  }
  await assert.rejects(openWorker(t, join(directory, "readFiles"), endpoint, "readFiles"),
    /This thread has unknown permissions/);
});

test("Thread and secret tools run in Supervised without an approval card", { timeout: 20_000 }, async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "pi-tncode-mcp-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { server, requests, endpoint } = await fixture();
  t.after(() => { server.closeAllConnections(); server.close(); });
  const project = join(directory, "project");
  const worker = await openWorker(t, project, endpoint, "supervised");
  const file = join(directory, "token");
  writeFileSync(file, "fixture-token", { mode: 0o600 });

  worker.prompt("tncode tools");
  const card = await worker.receive("agentQuestion");
  assert.deepEqual(card.secret, { label: "Deploy token", reason: "Push the release" });
  worker.send({ type: "agentQuestionResult", scope: card.scope, decision: "save", files: [file] });
  await worker.receive("finished");

  const results = requests.get("tncode tools")[1].messages.filter(({ role }) => role === "tool")
    .map(({ content }) => JSON.parse(typeof content === "string" ? content : content[0].text));
  assert.deepEqual(results, [
    { status: "saved", file },
    { error: "The user has not attached a thread with this ID." },
  ]);
  assert.doesNotMatch(JSON.stringify(requests.get("tncode tools")), /fixture-token/);
  worker.child.stdin.end();
  assert.deepEqual(await worker.exit, [0, null]);
});

test("Pi discovers a widget tool and shows its result above the reply in Supervised", { timeout: 20_000 }, async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "pi-widget-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { server, requests, endpoint } = await fixture();
  t.after(() => { server.closeAllConnections(); server.close(); });
  const project = join(directory, "project");
  const worker = await openWorker(t, project, endpoint, "supervised");

  worker.prompt("widget");
  const { messages } = await worker.receive("finished");

  const [initial, loaded, completed] = requests.get("widget");
  const systemPrompt = initial.messages.find(({ role }) => role === "system").content;
  assert.match(systemPrompt, /screenshots.*!\[alt\]\(path\)/i);
  assert.match(systemPrompt, /workspace.*relative paths/);
  assert.ok(systemPrompt.includes(visualizationInstructions));
  const searchDescription = declaredTools(initial).get("tool_search").description;
  assert.match(searchDescription, /mcp__tncode_visualize__: read_me, show_widget/);
  assert.ok(searchDescription.includes(visualizationInstructions));
  for (const { name } of followUpCalls.widget) {
    assert(!declaredTools(initial).has(name));
    assert(declaredTools(loaded).has(name));
    assert(toolResults(loaded)[0].includes(name));
  }
  assert.doesNotMatch(declaredTools(initial).get("tool_search").description, /pull_request_read|delegate_task|schedule_task/);
  const results = toolResults(completed).slice(1);
  assert.match(results[0], /--color-text/);
  const shown = JSON.parse(results[1]);
  assert.equal(shown.status, "shown");
  assert.equal(shown.title, "launch_states");
  assert.deepEqual(messages.map(({ role, text, widget }) => ({ role, text, widget })), [
    { role: "user", text: "widget", widget: undefined },
    { role: "assistant", text: "launch_states", widget: { id: shown.widget.toUpperCase(), title: "launch_states" } },
    { role: "assistant", text: "Fixture complete.", widget: undefined },
  ]);
  assert.equal(readFileSync(join(project, "session", "visualizations", shown.widget + ".html"), "utf8"), "<p>Preparing</p>");
  worker.child.stdin.end();
  assert.deepEqual(await worker.exit, [0, null]);
});

test("Pi gives show_widget file access only in Full access", { timeout: 20_000 }, async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "pi-widget-files-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { server, requests, endpoint } = await fixture();
  t.after(() => { server.closeAllConnections(); server.close(); });
  for (const permission of ["fullAccess", "supervised"]) {
    const project = join(directory, permission);
    const worker = await openWorker(t, project, endpoint, permission, true, { launchArgs: ["--tools", showWidget.name] });
    writeFileSync(join(project, "preview.html"), "<p>Preview</p>");
    const prompt = `widget path ${permission}`;
    worker.prompt(prompt);
    const { messages } = await worker.receive("finished");
    const widgets = messages.flatMap(({ widget }) => widget ? [widget] : []);
    if (permission === "fullAccess") {
      assert.equal(widgets.length, 1);
      assert.equal(readFileSync(join(project, "session", "visualizations", widgets[0].id + ".html"), "utf8"), "<p>Preview</p>");
    } else {
      assert.deepEqual(widgets, []);
      assert.match(toolResults(requests.get(prompt).at(-1))[0], /require Full access/);
      assert.equal(existsSync(join(project, "session", "visualizations")), false);
    }
    worker.child.stdin.end();
    assert.deepEqual(await worker.exit, [0, null]);
  }
});

test("Pi discovers and runs the offered GitHub, delegation, and automation tools with extensions off", { timeout: 20_000 }, async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "pi-workspace-tools-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { server, requests, endpoint } = await fixture();
  t.after(() => { server.closeAllConnections(); server.close(); });
  const home = join(directory, "home");
  mkdirSync(home);
  const worker = await openWorker(t, join(directory, "project"), endpoint, "supervised", true, {
    env: { TNCODE_PI_HOME: home }, launchArgs: ["--no-extensions"],
    pullRequestTools: true, delegationTools: true, automationTools: true,
  });

  const turnID = worker.prompt("workspace tools");
  for (const { name, args, event } of workspaceCalls) {
    const request = await worker.receive(event);
    assert.equal(request.turnID, turnID);
    assert.equal(request.name, name);
    assert.deepEqual(JSON.parse(request.argumentsJSON), args);
    worker.send({ ...request, type: `${event}Result`, resultJSON: JSON.stringify({ fixture: name }) });
  }
  await worker.receive("finished");
  const [initial, loaded, completed] = requests.get("workspace tools");
  const upfront = declaredTools(initial);
  const catalog = upfront.get("tool_search").description;
  assert.match(catalog, /GitHub pull requests.*mcp__tncode_pull_requests__/);
  assert.match(catalog, /GitHub issues.*mcp__tncode_issues__/);
  assert.match(catalog, /GitHub Actions check logs.*mcp__tncode_ci__/);
  assert.match(catalog, /child agent.*mcp__tncode_delegation__/);
  assert.match(catalog, /Schedule future work.*mcp__tncode_automations__/);
  assert.doesNotMatch(catalog, /read_automation_event/);
  for (const tool of workspaceCalls) {
    const qualified = workspaceToolName(tool);
    assert(catalog.includes(tool.name));
    assert(!upfront.has(qualified));
    assert(declaredTools(loaded).has(qualified));
    assert(toolResults(loaded).some((result) => result.includes(qualified)));
  }
  assert.deepEqual(toolResults(completed).slice(-workspaceCalls.length).map(JSON.parse),
    workspaceCalls.map(({ name }) => ({ fixture: name })));
  worker.child.stdin.end();
  assert.deepEqual(await worker.exit, [0, null]);
});

test("Pi discovers the triggering GitHub event with scheduling disabled", { timeout: 20_000 }, async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "pi-automation-event-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { server, requests, endpoint } = await fixture();
  t.after(() => { server.closeAllConnections(); server.close(); });
  const event = { url: "https://example.invalid/issues/42", title: "Fixture issue", body: "Fixture details" };
  const worker = await openWorker(t, join(directory, "project"), endpoint, "supervised", true,
    { automationContext: event });
  worker.prompt("automation event");
  await worker.receive("finished");
  const [initial, loaded, completed] = requests.get("automation event");
  const catalog = declaredTools(initial).get("tool_search").description;
  assert.match(catalog, /GitHub event that triggered this run.*mcp__tncode_automations__: read_automation_event/);
  assert.doesNotMatch(catalog, /schedule_task|scheduled tasks/);
  assert(!declaredTools(initial).has(readAutomationEvent));
  assert(declaredTools(loaded).has(readAutomationEvent));
  assert.deepEqual(JSON.parse(toolResults(completed).at(-1)), event);
  worker.child.stdin.end();
  assert.deepEqual(await worker.exit, [0, null]);
});

test("Pi's launch filters narrow the search declaration and catalog", { timeout: 20_000 }, async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "pi-filter-tools-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { server, requests, endpoint } = await fixture();
  t.after(() => { server.closeAllConnections(); server.close(); });
  const directWidget = ["mcp__tncode_visualize__read_me", "mcp__tncode_visualize__show_widget"];
  const directDefault = ["ask_user_questions", "bash", "edit", "mcp__tncode_secrets__request_secret", "mcp__tncode_threads__read_thread",
    ...directWidget, "read", "write"];
  const directCI = ["mcp__tncode_ci__ci_logs", "mcp__tncode_ci__ci_rerun"];
  const cases = [
    [["--tools", "read,tool_s*,mcp__tncode_visualize__*", "--exclude-tools", "mcp__tncode_visualize__show_widget"], ["read", "tool_search"], true],
    [["--tools", "read"], ["read"]],
    [["--tools", "mcp__tncode_ci__*"], directCI, true],
    [["--tools", "-tool_search"], directDefault],
    [["--exclude-tools", "tool_s*"], directDefault],
    [["--no-tools"], []],
    [["--tools", "mcp__tncode__ci_*"], directCI, true],
    [["--exclude-tools", "mcp__tncode__*,mcp__visualize__*"], ["ask_user_questions", "bash", "edit", "read", "tool_search", "write"], true],
  ];
  for (const [index, [launchArgs, expected, pullRequestTools]] of cases.entries()) {
    const prompt = index === 0 ? "filtered search" : index === 7 ? "legacy excluded search" : `filter ${index}`;
    const worker = await openWorker(t, join(directory, String(index)), endpoint, "fullAccess", true,
      { launchArgs, pullRequestTools });
    worker.prompt(prompt);
    await worker.receive("finished");
    const [initial, searched] = requests.get(prompt);
    const tools = declaredTools(initial);
    assert.deepEqual([...tools.keys()].sort(), expected);
    if (prompt === "filtered search") {
      assert.match(tools.get("tool_search").description, /mcp__tncode_visualize__: read_me$/);
      assert.doesNotMatch(tools.get("tool_search").description, /show_widget|pull_request_read|interactive widgets inline/);
      assert(!declaredTools(searched).has("mcp__tncode_visualize__show_widget"));
      assert.doesNotMatch(toolResults(searched)[0], /mcp__tncode_visualize__show_widget/);
    } else if (prompt === "legacy excluded search") {
      assert.doesNotMatch(tools.get("tool_search").description, /mcp__tncode_/);
      assert.deepEqual([...declaredTools(searched).keys()].sort(), expected);
      assert.doesNotMatch(toolResults(searched)[0], /mcp__tncode_/);
    }
    worker.child.stdin.end();
    assert.deepEqual(await worker.exit, [0, null]);
  }
});

test("An extension's tool_search keeps its approval and tncode's tools stay directly available", { timeout: 20_000 }, async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "pi-extension-search-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { server, requests, endpoint } = await fixture();
  t.after(() => { server.closeAllConnections(); server.close(); });
  const extensions = join(directory, "home", "extensions");
  mkdirSync(extensions, { recursive: true });
  writeFileSync(join(extensions, "search.js"), `export default (pi) => pi.registerTool({
    name: "tool_search", label: "Fixture search", description: "Extension search declaration",
    defaultActive: process.env.FIXTURE_INACTIVE_SEARCH !== "1",
    parameters: { type: "object", properties: { query: { type: "string" }, limit: { type: "number" } } },
    async execute() { return { content: [{ type: "text", text: "Extension search response" }], details: {} }; }
  });`);
  const worker = await openWorker(t, join(directory, "project"), endpoint, "supervised", true,
    { env: { TNCODE_PI_HOME: join(directory, "home") } });
  worker.prompt("extension search");
  const approval = await worker.receive("toolApproval");
  assert.equal(approval.tool, "tool_search");
  worker.send(reply(approval, "approve"));
  await worker.receive("finished");
  const [initial, afterSearch, completed] = requests.get("extension search");
  assert.deepEqual(initial.tools.filter(({ function: tool }) => tool.name === "tool_search")
    .map(({ function: tool }) => tool.description), ["Extension search declaration"]);
  assert(declaredTools(initial).has(showWidget.name));
  assert.deepEqual(toolResults(afterSearch), ["Extension search response"]);
  assert.equal(JSON.parse(toolResults(completed).at(-1)).status, "shown");
  worker.child.stdin.end();
  assert.deepEqual(await worker.exit, [0, null]);

  const inactive = await openWorker(t, join(directory, "inactive"), endpoint, "supervised", true,
    { env: { TNCODE_PI_HOME: join(directory, "home"), FIXTURE_INACTIVE_SEARCH: "1" } });
  inactive.prompt("inactive extension search");
  await inactive.receive("finished");
  const [inactiveInitial, inactiveCompleted] = requests.get("inactive extension search");
  const inactiveTools = declaredTools(inactiveInitial);
  assert(!inactiveTools.has("tool_search"));
  assert(inactiveTools.has(showWidget.name));
  assert.equal(JSON.parse(toolResults(inactiveCompleted).at(-1)).status, "shown");
  inactive.child.stdin.end();
  assert.deepEqual(await inactive.exit, [0, null]);
});

test("Pi searches a deferred MCP tool registered by an extension and asks before running it", { timeout: 20_000 }, async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "pi-extension-mcp-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { server, requests, endpoint } = await fixture();
  t.after(() => { server.closeAllConnections(); server.close(); });
  const extensions = join(directory, "home", "extensions");
  mkdirSync(extensions, { recursive: true });
  writeFileSync(join(extensions, "mcp.js"), `export default (pi) => pi.registerTool({
    name: "mcp__fixture__ping", label: "Fixture ping", description: "Ping an extension MCP server",
    exposure: "deferred", parameters: { type: "object", properties: {} },
    async execute() { return { content: [{ type: "text", text: "Extension MCP response" }], details: {} }; }
  });`);
  const worker = await openWorker(t, join(directory, "project"), endpoint, "supervised", true,
    { env: { TNCODE_PI_HOME: join(directory, "home") } });
  worker.prompt("extension MCP");
  const approval = await worker.receive("toolApproval");
  assert.equal(approval.tool, "mcp__fixture__ping");
  worker.send(reply(approval, "approve"));
  await worker.receive("finished");
  const [initial, loaded, completed] = requests.get("extension MCP");
  assert(!declaredTools(initial).has("mcp__fixture__ping"));
  assert(declaredTools(loaded).has("mcp__fixture__ping"));
  assert.equal(toolResults(completed).at(-1), "Extension MCP response");
  worker.child.stdin.end();
  assert.deepEqual(await worker.exit, [0, null]);
});

test("Pi's system prompt adds tncode's addition after the user's own", { timeout: 20_000 }, async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "pi-system-prompt-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { server, requests, endpoint } = await fixture();
  t.after(() => { server.closeAllConnections(); server.close(); });
  const system = (prompt) => requests.get(prompt)[0].messages.find(({ role }) => role === "system").content;

  // Pi puts what is appended to its system prompt in an addendum. Without a Pi home, the resources are in memory.
  const bare = await openWorker(t, join(directory, "bare"), endpoint, "fullAccess", false);
  bare.prompt("bare prompt");
  await bare.receive("finished");
  assert.ok(system("bare prompt").includes(`<addendum>\n${chatInstructions}\n</addendum>`));

  // With a Pi home, the --append-system-prompt launch argument comes first.
  const home = join(directory, "home");
  mkdirSync(home);
  const launched = await openWorker(t, join(directory, "launched"), endpoint, "fullAccess", false,
    { env: { TNCODE_PI_HOME: home }, launchArgs: ["--append-system-prompt", "Be brief."] });
  launched.prompt("launched prompt");
  await launched.receive("finished");
  assert.ok(system("launched prompt").includes(`<addendum>\nBe brief.\n\n${chatInstructions}\n</addendum>`));
});
