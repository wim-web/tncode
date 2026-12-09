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
import { chatInstructions } from "./chat-instructions.mjs";

const edit = { name: "edit", args: { path: "edit.txt", edits: [{ oldText: "before", newText: "after" }] } };
const write = (path) => ({ name: "write", args: { path, content: "approved\n" } });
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
    { name: "mcp__tncode__request_secret", args: { label: "Deploy token", reason: "Push the release" } },
    { name: "mcp__tncode__read_thread", args: { threadId: "00000000-0000-4000-8000-000000000000" } },
  ],
  "widget": [
    { name: "mcp__visualize__read_me", args: { modules: ["mockup"] } },
    { name: "mcp__visualize__show_widget", args: { title: "launch_states", widget_code: "<p>Preparing</p>" } },
  ],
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
    const toolCalls = bodies.length === 1 ? calls[prompt] : undefined;
    const delta = toolCalls ? {
      tool_calls: toolCalls.map(({ name, args }, index) => ({
        index,
        id: "call_fixture_" + index,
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

async function openWorker(t, directory, endpoint, toolPermission, localTools = true, { env = {}, launchArgs } = {}) {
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
    launchArgs,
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
  const piTools = ["ask_user_questions", "bash", "edit", "mcp__tncode__read_thread", "mcp__tncode__request_secret",
    "mcp__visualize__read_me", "mcp__visualize__show_widget", "read", "write"];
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
    const tools = requests.get(name)[0].tools ?? [];
    assert.deepEqual(tools.map(({ function: tool }) => tool.name).sort(), expected);
    worker.child.stdin.end();
    assert.deepEqual(await worker.exit, [0, null]);
  }
  await assert.rejects(openWorker(t, join(directory, "readFiles"), endpoint, "readFiles"),
    /This thread has unknown permissions/);
});

test("tncode's own tools come from its MCP server and run in Supervised without an approval card", { timeout: 20_000 }, async (t) => {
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

test("A widget from Pi's show_widget shows above its reply in Supervised without an approval card", { timeout: 20_000 }, async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "pi-widget-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const { server, requests, endpoint } = await fixture();
  t.after(() => { server.closeAllConnections(); server.close(); });
  const project = join(directory, "project");
  const worker = await openWorker(t, project, endpoint, "supervised");

  worker.prompt("widget");
  const { messages } = await worker.receive("finished");

  const results = requests.get("widget")[1].messages.filter(({ role }) => role === "tool")
    .map(({ content }) => typeof content === "string" ? content : content[0].text);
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
