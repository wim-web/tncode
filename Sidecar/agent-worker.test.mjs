import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { agentMessagesFile, agentThreadFile } from "./agent-transcript.mjs";

const png = Buffer.from("89504e470d0a1a0a0000000d49484452", "hex").toString("base64");

function startWorker(t, home) {
  const child = spawn(process.execPath, [join(import.meta.dirname, "agent-worker.mjs")], {
    cwd: home,
    env: { HOME: home, PATH: "/usr/bin:/bin", TNCODE_TEST_AGENT_ADAPTER: join(import.meta.dirname, "fixtures/fake-agent.mjs") },
    stdio: ["pipe", "pipe", "ignore"],
  });
  t.after(() => child.kill());
  const events = [];
  const waiters = [];
  createInterface({ input: child.stdout }).on("line", (line) => {
    const event = JSON.parse(line);
    const waiter = waiters.find(({ match }) => match(event));
    if (!waiter) return events.push(event);
    waiters.splice(waiters.indexOf(waiter), 1);
    waiter.resolve(event);
  });
  return {
    events,
    send: (command) => child.stdin.write(JSON.stringify(command) + "\n"),
    next: (match) => {
      const found = events.find(match);
      if (found) {
        events.splice(events.indexOf(found), 1);
        return Promise.resolve(found);
      }
      return new Promise((resolve) => waiters.push({ match, resolve }));
    },
    exited: new Promise((resolve) => child.once("exit", resolve)),
    close: () => child.stdin.end(),
  };
}

function openCommand(home, threadID, overrides = {}) {
  return {
    type: "open",
    cwd: home,
    sessionDir: join(home, "sessions", threadID),
    threadID,
    config: { provider: "codex", model: "gpt-test", thinkingLevel: "high" },
    toolPermission: "auto",
    runtime: { binaryPath: "", launchArgs: "" },
    ...overrides,
  };
}

test("progress reopens separately from the final reply", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const open = openCommand(home, randomUUID());
  const worker = startWorker(t, home);
  worker.send(open);
  await worker.next((event) => event.type === "ready");
  worker.send({ type: "prompt", turnID: randomUUID(), text: "phases" });
  const { messages } = await worker.next((event) => event.type === "finished");
  assert.deepEqual(messages.map(({ role, text, isProgress }) => [role, text, isProgress]), [
    ["user", "phases", undefined], ["assistant", "First update\n\nSecond update", true],
    ["assistant", "Final reply", undefined],
  ]);
  worker.close();
  await worker.exited;
  const reopened = startWorker(t, home);
  reopened.send(open);
  assert.deepEqual((await reopened.next((event) => event.type === "ready")).messages, messages);
  reopened.close();
});

test("streamed snapshots arrive in order with activity, questions and the interrupted history", { timeout: 10000 }, async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const threadID = randomUUID();
  const turnID = randomUUID();
  const worker = startWorker(t, home);
  worker.send(openCommand(home, threadID));
  await worker.next((event) => event.type === "notice");
  await worker.next((event) => event.type === "ready");
  worker.send({ type: "prompt", turnID, text: "stream" });
  const next = () => worker.next(() => true);
  assert.equal((await next()).type, "history");
  assert.equal((await next()).mode, "steer");
  assert.deepEqual(await next(), { type: "partial", text: "A" });
  assert.deepEqual(await next(), { type: "partial", text: "ABC" });
  assert.deepEqual(await next(), { type: "activity", text: "read" });
  assert.deepEqual(await next(), { type: "partial", text: "D" });
  assert.deepEqual(await next(), { type: "partial", text: "DEF" });
  const question = await next();
  assert.equal(question.type, "agentQuestion");
  worker.send({
    type: "agentQuestionResult", scope: question.scope, decision: "answer",
    answers: [{ questionID: "1", kind: "options", selected: [0] }],
  });
  assert.equal((await next()).type, "agentQuestionEnded");
  assert.deepEqual(await next(), { type: "partial", text: "G" });
  assert.deepEqual(await next(), { type: "partial", text: "GHI" });
  worker.send({ type: "cancel", turnID });
  assert.deepEqual(await next(), { type: "partial", text: "GHIJ" });
  assert.equal((await next()).mode, "waiting");
  const finished = await next();
  assert.equal(finished.type, "finished");
  assert.deepEqual([finished.messages.at(-1).text, finished.messages.at(-1).incompleteReply], ["GHIJ", "interrupted"]);
  worker.close();
  await worker.exited;
  assert.deepEqual(worker.events, []);
});

test("an agent thread runs turns, keeps tncode's own history and reopens the agent's session", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const threadID = randomUUID().toUpperCase();
  const worker = startWorker(t, home);
  worker.send(openCommand(home, threadID));
  assert.deepEqual(await worker.next((event) => event.type === "notice"), { type: "notice", level: "info", text: "opened gpt-test" });
  const ready = await worker.next((event) => event.type === "ready");
  assert.deepEqual(ready, { type: "ready", messages: [], supportsImages: true, commands: [] });
  // A new thread has no saved history to show early.
  assert(!worker.events.some((event) => event.type === "history"));

  const turnID = randomUUID().toUpperCase();
  const attachmentID = randomUUID().toUpperCase();
  const submissionID = randomUUID().toUpperCase();
  worker.send({
    type: "prompt", turnID, text: "hello there", submissionID,
    attachments: [{ id: attachmentID, name: "dot.png", payload: { mimeType: "image/png", data: png } }],
  });
  assert.equal((await worker.next((event) => event.type === "activity")).text, "read");
  assert.equal((await worker.next((event) => event.type === "partial")).text, "Hello");
  const finished = await worker.next((event) => event.type === "finished");
  assert.equal(finished.error, undefined);
  assert.deepEqual(finished.messages.map(({ role, text }) => [role, text]), [
    ["user", "hello there"],
    ["assistant", "gpt-test | auto | high | new | images=1 | tncode | loopback | hello there"],
  ]);
  assert.equal(finished.messages[0].submissionID, submissionID);
  assert.deepEqual(finished.messages[0].attachments,
    [{ id: attachmentID, name: "dot.png", mimeType: "image/png", hasImage: true }]);

  const requestID = randomUUID().toUpperCase();
  worker.send({ type: "readSentImage", requestID, messageID: finished.messages[0].id, attachmentID });
  assert.deepEqual((await worker.next((event) => event.type === "sentImage")).image, { mimeType: "image/png", data: png });

  const failing = randomUUID().toUpperCase();
  worker.send({ type: "prompt", turnID: failing, text: "fail now" });
  assert.equal((await worker.next((event) => event.type === "finished")).error, "The agent failed on purpose.");
  worker.close();
  await worker.exited;

  const sessionDir = join(home, "sessions", threadID);
  assert.deepEqual(JSON.parse(readFileSync(join(sessionDir, agentThreadFile), "utf8")),
    { version: 1, agent: "codex", session: "fake-session-1" });
  assert.equal(readFileSync(join(sessionDir, agentMessagesFile), "utf8").trim().split("\n").length, 3);

  // Opening again continues the agent's own session and shows the saved history.
  const reopened = startWorker(t, home);
  reopened.send(openCommand(home, threadID));
  // The saved history arrives before the agent's program opens, and `ready` repeats it.
  await reopened.next((event) => event.type === "notice");
  const early = reopened.events.find((event) => event.type === "history");
  const again = await reopened.next((event) => event.type === "ready");
  assert.deepEqual(again.messages.map(({ role }) => role), ["user", "assistant", "user"]);
  assert.deepEqual(early?.messages, again.messages);
  const next = randomUUID().toUpperCase();
  reopened.send({ type: "prompt", turnID: next, text: "again" });
  const done = await reopened.next((event) => event.type === "finished");
  assert.equal(done.messages.at(-1).text, "gpt-test | auto | high | fake-session-1 | images=0 | tncode | loopback | again");

  // The thread belongs to Codex; another agent cannot open it.
  reopened.close();
  const other = startWorker(t, home);
  other.send(openCommand(home, threadID, { config: { provider: "claude", model: "claude-test" } }));
  assert.equal((await other.next((event) => event.type === "fatal")).error, "This conversation was made with another agent.");
});

test("a message takes up to 100 attachments, as in T3 Code", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const worker = startWorker(t, home);
  worker.send(openCommand(home, randomUUID().toUpperCase()));
  await worker.next((event) => event.type === "ready");
  const images = (count) => Array.from({ length: count }, (_, index) =>
    ({ id: randomUUID().toUpperCase(), name: `shot-${index}.png`, payload: { mimeType: "image/png", data: png } }));

  worker.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text: "too many", attachments: images(101) });
  assert.equal((await worker.next((event) => event.type === "finished")).error, "Enter a message or attach up to 100 files.");
  worker.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text: "all of them", attachments: images(100) });
  const finished = await worker.next((event) => event.type === "finished");
  assert.equal(finished.error, undefined);
  assert.match(finished.messages.at(-1).text, /\| images=100 \|/);
  assert.equal(finished.messages.at(-2).attachments.length, 100);
});

test("an agent reads an attached Pi thread with read_thread", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const { SessionManager } = await import("@earendil-works/pi-coding-agent");
  const piThread = randomUUID().toUpperCase();
  const piDir = join(home, "sessions", piThread);
  mkdirSync(piDir, { recursive: true });
  const manager = SessionManager.create(home, piDir, { id: piThread });
  manager.appendMessage({ role: "user", content: [{ type: "text", text: "Pi question" }], timestamp: Date.now() });
  manager.appendMessage({
    role: "assistant", content: [{ type: "text", text: "Pi answer" }], stopReason: "stop", timestamp: Date.now(),
  });

  const worker = startWorker(t, home);
  worker.send(openCommand(home, randomUUID().toUpperCase(), {
    readableThreads: [{ threadID: piThread, title: "Pi thread", sessionDir: piDir }],
  }));
  await worker.next((event) => event.type === "ready");
  worker.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text: `read-thread ${piThread}` });
  const finished = await worker.next((event) => event.type === "finished");
  assert.equal(finished.error, undefined);
  const read = JSON.parse(finished.messages.at(-1).text);
  assert.equal(read.title, "Pi thread");
  assert.deepEqual(read.messages.map(({ role, text }) => [role, text]), [["user", "Pi question"], ["assistant", "Pi answer"]]);
});

test("approvals, questions, steering and Stop go through tncode's cards and inputs", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const threadID = randomUUID().toUpperCase();
  const worker = startWorker(t, home);
  worker.send(openCommand(home, threadID, { toolPermission: "supervised" }));
  await worker.next((event) => event.type === "ready");

  const approveTurn = randomUUID().toUpperCase();
  worker.send({ type: "prompt", turnID: approveTurn, text: "approve it" });
  const card = await worker.next((event) => event.type === "toolApproval");
  assert.deepEqual({ ...card, requestID: undefined },
    { type: "toolApproval", requestID: undefined, threadID, turnID: approveTurn, tool: "bash", details: "echo hi" });
  worker.send({ type: "toolApprovalResult", requestID: card.requestID, threadID, turnID: approveTurn, decision: "approve" });
  assert.equal((await worker.next((event) => event.type === "finished")).messages.at(-1).text, "approved");

  const askTurn = randomUUID().toUpperCase();
  worker.send({ type: "prompt", turnID: askTurn, text: "ask me" });
  const question = await worker.next((event) => event.type === "agentQuestion");
  assert.deepEqual(question.questions.map(({ header, options }) => [header, options.map(({ label }) => label)]),
    [["Color", ["Red", "Blue"]]]);
  worker.send({
    type: "agentQuestionResult", scope: question.scope, decision: "answer",
    answers: [{ questionID: "1", kind: "options", selected: [1] }],
  });
  assert.deepEqual(JSON.parse((await worker.next((event) => event.type === "finished")).messages.at(-1).text),
    { status: "answered", answers: [{ questionID: "1", selected: ["Blue"] }] });

  const steerTurn = randomUUID().toUpperCase();
  worker.send({ type: "prompt", turnID: steerTurn, text: "steer please" });
  assert.equal((await worker.next((event) => event.type === "inputMode")).mode, "steer");
  const queuedID = randomUUID().toUpperCase();
  worker.send({ type: "steer", turnID: steerTurn, queuedID, text: "also this" });
  const steered = await worker.next((event) => event.type === "finished");
  assert.deepEqual(steered.messages.slice(-3).map(({ role, text, queuedID: id }) => [role, text, id]), [
    ["user", "steer please", undefined],
    ["user", "also this", queuedID],
    ["assistant", "steered: also this", undefined],
  ]);

  const waitTurn = randomUUID().toUpperCase();
  worker.send({ type: "prompt", turnID: waitTurn, text: "wait forever" });
  await worker.next((event) => event.type === "partial" && event.text === "partial reply");
  worker.send({ type: "cancel", turnID: waitTurn });
  const stopped = await worker.next((event) => event.type === "finished");
  assert.equal(stopped.error, undefined);
  assert.deepEqual([stopped.messages.at(-1).text, stopped.messages.at(-1).incompleteReply], ["partial reply", "interrupted"]);
});

test("an agent's skills reach the composer, and only the user's own words name them", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const worker = startWorker(t, home);
  worker.send(openCommand(home, randomUUID().toUpperCase(), { config: { provider: "codex", model: "gpt-skills" } }));
  const ready = await worker.next((event) => event.type === "ready");
  assert.deepEqual(ready.commands, [
    { name: "skill:review", source: "skill", description: "Review the diff", scope: "repo",
      path: "/repo/.codex/skills/review/SKILL.md" },
    { name: "skill:deploy", source: "skill", description: "Ships it.", scope: "user",
      path: "/home/.claude/skills/deploy/SKILL.md" },
  ]);

  // A side chat's context comes before the user's words, attached text after them.
  const turnID = randomUUID().toUpperCase();
  const attachmentID = randomUUID().toUpperCase();
  worker.send({
    type: "prompt", turnID, text: "mentions $review", sideChatContext: "Earlier: $deploy",
    attachments: [{ id: attachmentID, name: "notes.txt",
      payload: { mimeType: "text/plain", data: Buffer.from("$deploy").toString("base64") } }],
  });
  assert.equal((await worker.next((event) => event.type === "finished")).messages.at(-1).text, "typed=mentions $review");
});

test("a folder with Pi's history does not open on an agent", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const threadID = randomUUID().toUpperCase();
  const command = openCommand(home, threadID);
  const { mkdirSync } = await import("node:fs");
  mkdirSync(command.sessionDir, { recursive: true });
  writeFileSync(join(command.sessionDir, threadID + ".jsonl"), "{}\n");
  const worker = startWorker(t, home);
  worker.send(command);
  assert.equal((await worker.next((event) => event.type === "fatal")).error, "This conversation was made with Pi.");
});

test("an unsent draft moves to another agent, and its first message claims it", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const threadID = randomUUID().toUpperCase();
  const codex = openCommand(home, threadID);
  const claude = openCommand(home, threadID, { config: { provider: "claude", model: "claude-test" } });
  const threadFile = join(codex.sessionDir, agentThreadFile);

  const draft = startWorker(t, home);
  draft.send(codex);
  await draft.next((event) => event.type === "ready");
  draft.close();
  await draft.exited;
  assert.equal(existsSync(threadFile), false);

  // Earlier versions named the agent as soon as the draft opened.
  writeFileSync(threadFile, JSON.stringify({ version: 1, agent: "codex", session: "codex-draft" }) + "\n");
  const switched = startWorker(t, home);
  switched.send(claude);
  await switched.next((event) => event.type === "ready");
  assert.equal(existsSync(threadFile), false);
  switched.send({ type: "prompt", turnID: randomUUID(), text: "hello" });
  const { messages } = await switched.next((event) => event.type === "finished");
  assert.equal(messages.at(-1).text, "claude-test | auto | default | new | images=0 | tncode | loopback | hello");
  switched.close();
  await switched.exited;
  assert.deepEqual(JSON.parse(readFileSync(threadFile, "utf8")), { version: 1, agent: "claude", session: "fake-session-1" });

  const back = startWorker(t, home);
  back.send(codex);
  assert.equal((await back.next((event) => event.type === "fatal")).error, "This conversation was made with another agent.");
});

test("agent-status reports each agent's program and leaves out what the app does not read", async (t) => {
  const child = spawn(process.execPath, [join(import.meta.dirname, "agent-status.mjs")], {
    env: { HOME: tmpdir(), PATH: "/usr/bin:/bin", TNCODE_TEST_AGENT_STATUS: join(import.meta.dirname, "fixtures/fake-status.mjs") },
    stdio: ["pipe", "pipe", "ignore"],
  });
  t.after(() => child.kill());
  const lines = [];
  createInterface({ input: child.stdout }).on("line", (line) => lines.push(JSON.parse(line)));
  child.stdin.write(JSON.stringify({ type: "status", agents: [
    { provider: "codex", binaryPath: "/opt/codex" }, { provider: "claude" }, { provider: "pi:anthropic" },
  ] }) + "\n");
  await new Promise((resolve) => child.once("exit", resolve));
  assert.deepEqual(lines, [
    { type: "agentStatus", provider: "codex", installed: true, version: "1.2.3", auth: "authenticated",
      authLabel: "ChatGPT Pro", models: [{ id: "m1", name: "Model 1", efforts: ["low", "high"], isDefault: true,
        options: [{ id: "fastMode", label: "Fast Mode", type: "boolean", currentValue: false }] }] },
    { type: "agentStatus", provider: "claude", installed: true, auth: "unknown", models: [], error: "The probe crashed." },
    { type: "done" },
  ]);
});

test("native agent workers pass PR tool calls to the owning app turn", { timeout: 15_000 }, async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  for (const provider of ["codex", "claude", "copilot"]) {
    const worker = startWorker(t, home);
    const threadID = randomUUID();
    const turnID = randomUUID();
    worker.send(openCommand(home, threadID, {
      config: { provider, model: "fixture" },
      pullRequestTools: true,
    }));
    await worker.next((event) => event.type === "ready");
    worker.send({ type: "prompt", turnID, text: "read-pr" });
    const request = await worker.next((event) => event.type === "pullRequestTool");
    assert.equal(request.threadID, threadID);
    assert.equal(request.turnID, turnID);
    assert.deepEqual(JSON.parse(request.argumentsJSON), { number: 42 });
    worker.send({ ...request, type: "pullRequestToolResult", resultJSON: '{"number":42}' });
    const finished = await worker.next((event) => event.type === "finished");
    assert.equal(finished.messages.at(-1).text, '{"number":42}');
    worker.close();
    await worker.exited;
  }
});
