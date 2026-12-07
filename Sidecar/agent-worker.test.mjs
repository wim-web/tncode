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

test("the agent's own subagents reach the app as child thread events, and Stop reaches one of them", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const worker = startWorker(t, home);
  worker.send(openCommand(home, randomUUID()));
  await worker.next((event) => event.type === "ready");
  worker.send({ type: "prompt", turnID: randomUUID(), text: "subagents" });
  const { messages } = await worker.next((event) => event.type === "finished");
  assert.deepEqual(messages.map(({ text }) => text), ["subagents", "delegated"]);
  const reported = worker.events.filter((event) => event.type.startsWith("subagent"));
  assert.deepEqual(reported, [
    { type: "subagent", nativeId: "task-1", status: "running", stoppable: true, title: "Explore", model: "m",
      prompt: "Map the repo", startedAt: 1_000 },
    { type: "subagentMessage", nativeId: "task-1", id: "prompt:0", role: "user", text: "Map the repo" },
    { type: "subagentActivity", nativeId: "task-1", text: "rg open" },
  ]);
  worker.send({ type: "stopSubagent", nativeId: "task-1" });
  assert.deepEqual(await worker.next((event) => event.type === "subagent" && event.status === "cancelled"),
    { type: "subagent", nativeId: "task-1", status: "cancelled", stoppable: false });
  worker.close();
});

test("the agent's background shells reach the app with only the fields it reads", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const worker = startWorker(t, home);
  worker.send(openCommand(home, randomUUID()));
  await worker.next((event) => event.type === "ready");
  worker.send({ type: "prompt", turnID: randomUUID(), text: "background" });
  await worker.next((event) => event.type === "finished");
  assert.deepEqual(worker.events.filter((event) => event.type === "backgroundTasks"), [
    { type: "backgroundTasks", tasks: [
      { id: "build", kind: "command", label: "npm run build", startedAt: 1_000, command: "npm run build",
        outputFile: "/tmp/claude-501/p/s/tasks/build.output" },
      { id: "watch", kind: "monitor", label: "tail -f log" },
      { id: "serve", kind: "command", label: "serve" },
    ] },
    { type: "backgroundTasks", tasks: [] },
  ]);
  worker.close();
});

test("Stop on background work reaches the agent between turns, and the app hears when it could not stop", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const worker = startWorker(t, home);
  worker.send(openCommand(home, randomUUID()));
  await worker.next((event) => event.type === "ready");
  worker.send({ type: "stopBackgroundWork" });
  assert.deepEqual(await worker.next((event) => event.type.startsWith("background")), { type: "backgroundTasks", tasks: [] });
  worker.send({ type: "stopBackgroundWork" });
  assert.deepEqual(await worker.next((event) => event.type.startsWith("background")), { type: "backgroundWorkStopFailed" });
  worker.close();
});

test("the agent's context readings reach the app once each, with only real counts", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const worker = startWorker(t, home);
  worker.send(openCommand(home, randomUUID(), {
    runtime: { binaryPath: "", launchArgs: "", autoCompactWindow: " 150000 " },
    contextWindows: { "claude-next-1": 256_000, "": 5, "claude-zero": 0, "claude-text": "1" },
  }));
  await worker.next((event) => event.type === "ready");
  worker.send({ type: "prompt", turnID: randomUUID(), text: "usage" });
  const { messages } = await worker.next((event) => event.type === "finished");
  assert.equal(messages.at(-1).text, `counted window=150000 known=${JSON.stringify({ "claude-next-1": 256_000 })}`);
  const context = ({ type, usage, afterTokens, model, tokens }) =>
    type === "contextUsage" ? usage : type === "contextCompaction" ? { compacted: afterTokens } : { model, tokens };
  // The same reading again after a compaction goes out, since it is newer than the compaction.
  assert.deepEqual(worker.events.filter((event) => event.type.startsWith("context")).map(context), [
    { usedTokens: 84_213, maxTokens: 200_000, autoCompactThreshold: 160_000 }, { usedTokens: 90_000 },
    { compacted: 30_000 }, { usedTokens: 90_000 }, { compacted: undefined }, { model: "claude-next-1", tokens: 256_000 },
    null,
  ]);
  worker.close();
});

test("an idle compaction keeps why it ran and the compaction on its message, and a turn's compaction shows at once", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const open = openCommand(home, randomUUID(), {
    runtime: { binaryPath: "", launchArgs: "", idleCompaction: "beforeCacheExpires" },
  });
  const worker = startWorker(t, home);
  worker.send(open);
  await worker.next((event) => event.type === "ready");
  worker.send({ type: "prompt", turnID: randomUUID(), text: "idle-mode" });
  assert.equal((await worker.next((event) => event.type === "finished")).messages.at(-1).text, "beforeCacheExpires");

  const turnID = randomUUID();
  worker.send({ type: "prompt", turnID, text: "/compact", idleCompaction: "beforeCacheExpires" });
  assert.equal((await worker.next((event) => event.type === "inputMode" && event.turnID === turnID)).mode, "compacting");
  const { messages, error } = await worker.next((event) => event.type === "finished");
  assert.equal(error, undefined);
  const compaction = messages.at(-1);
  assert.equal(compaction.text, "/compact");
  assert.equal(compaction.idleCompaction, "beforeCacheExpires");
  assert.deepEqual(compaction.compactions, [{ beforeTokens: 250_000, afterTokens: 31_000, idleAge: "1h 5m" }]);
  // Only the agent's compaction command keeps a reason, and an unknown reason is dropped.
  worker.send({ type: "prompt", turnID: randomUUID(), text: "idle-mode", idleCompaction: "onReturn" });
  assert.equal((await worker.next((event) => event.type === "finished")).messages.at(-2).idleCompaction, undefined);
  worker.send({ type: "prompt", turnID: randomUUID(), text: "/compact", idleCompaction: "later" });
  assert.equal((await worker.next((event) => event.type === "finished")).messages.at(-1).idleCompaction, undefined);

  // A compaction in the middle of an ordinary turn reaches the app before the turn ends.
  worker.send({ type: "prompt", turnID: randomUUID(), text: "auto-compact" });
  const mid = await worker.next((event) => event.type === "history" && event.messages.at(-1).text === "auto-compact" &&
    event.messages.at(-1).compactions);
  assert.deepEqual(mid.messages.at(-1).compactions, [{}]);
  const ended = await worker.next((event) => event.type === "finished");
  assert.deepEqual(ended.messages.slice(-2).map(({ role, text, compactions }) => [role, text, compactions]),
    [["user", "auto-compact", [{}]], ["assistant", "After", undefined]]);

  worker.send({ type: "prompt", turnID: randomUUID(), text: "dismiss" });
  await worker.next((event) => event.type === "resumeCompactionDismissed");
  await worker.next((event) => event.type === "finished");
  worker.close();
  await worker.exited;
  // The history reopens with the reasons and the compactions.
  const reopened = startWorker(t, home);
  reopened.send(open);
  const history = (await reopened.next((event) => event.type === "ready")).messages;
  assert.equal(history.find(({ idleCompaction }) => idleCompaction)?.compactions?.[0]?.afterTokens, 31_000);
  reopened.close();
});

test("Skip compaction stops a compacting turn for the queued message, and a turn that is not compacting refuses it", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const worker = startWorker(t, home);
  worker.send(openCommand(home, randomUUID(), { config: { provider: "codex", model: "gpt-slow-compact" } }));
  await worker.next((event) => event.type === "ready");
  const turnID = randomUUID();
  const queuedID = randomUUID();
  worker.send({ type: "prompt", turnID, text: "/compact", idleCompaction: "onReturn" });
  await worker.next((event) => event.type === "inputMode" && event.mode === "compacting");
  worker.send({ type: "steer", turnID, queuedID, text: "too early" });
  assert.equal((await worker.next((event) => event.type === "queueRejected")).queuedID, queuedID);
  worker.send({ type: "skipCompaction", turnID, queuedID });
  assert.deepEqual(await worker.next((event) => event.type === "compactionSkipped"),
    { type: "compactionSkipped", turnID, queuedID });
  const finished = await worker.next((event) => event.type === "finished");
  assert.equal(finished.turnID, turnID);
  assert.equal(finished.error, undefined);

  const steering = randomUUID();
  worker.send({ type: "prompt", turnID: steering, text: "steer" });
  await worker.next((event) => event.type === "inputMode" && event.mode === "steer");
  worker.send({ type: "skipCompaction", turnID: steering, queuedID });
  assert.deepEqual(await worker.next((event) => event.type === "queueRejected"),
    { type: "queueRejected", turnID: steering, queuedID });
  await worker.next((event) => event.type === "finished");
  worker.close();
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
  // T3 Code's paragraph streaming: text with no finished paragraph shows whole before a tool call or a question.
  assert.deepEqual(await next(), { type: "partial", text: "ABC" });
  assert.deepEqual(await next(), { type: "activity", text: "read" });
  assert.deepEqual(await next(), { type: "partial", text: "DEF" });
  const question = await next();
  assert.equal(question.type, "agentQuestion");
  worker.send({
    type: "agentQuestionResult", scope: question.scope, decision: "answer",
    answers: [{ questionID: "1", kind: "options", selected: [0] }],
  });
  assert.equal((await next()).type, "agentQuestionEnded");
  // Text that stops mid-paragraph shows once it has been idle for 800ms; the stopped turn's history has the rest.
  assert.deepEqual(await next(), { type: "partial", text: "GHI" });
  worker.send({ type: "cancel", turnID });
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
  const finished = await worker.next((event) => event.type === "finished");
  assert.equal(finished.error, undefined);
  // The reply, shorter than a paragraph, waits for the turn's history instead of streaming.
  assert(!worker.events.some((event) => event.type === "partial"));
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

test("a fresh context starts the agent's new session, and a scheduled task's message keeps the task", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const threadID = randomUUID().toUpperCase();
  const taskID = randomUUID().toUpperCase();
  const worker = startWorker(t, home);
  worker.send(openCommand(home, threadID));
  await worker.next((event) => event.type === "ready");

  worker.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text: "which-session", automationTaskID: "nope" });
  const first = await worker.next((event) => event.type === "finished");
  assert.equal(first.messages.at(-1).text, "fake-session-1");
  assert.equal(first.messages[0].automationTaskID, undefined);

  worker.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text: "which-session", freshContext: true,
    automationTaskID: taskID });
  const fresh = await worker.next((event) => event.type === "finished");
  assert.equal(fresh.messages.at(-1).text, "fake-fresh-1");
  // tncode's history keeps the earlier messages; the scheduled task stays on the message it sent.
  assert.deepEqual(fresh.messages.map(({ role }) => role), ["user", "assistant", "user", "assistant"]);
  assert.equal(fresh.messages[2].automationTaskID, taskID);
  worker.close();
  await worker.exited;

  const sessionDir = join(home, "sessions", threadID);
  assert.equal(JSON.parse(readFileSync(join(sessionDir, agentThreadFile), "utf8")).session, "fake-fresh-1");
  const reopened = startWorker(t, home);
  reopened.send(openCommand(home, threadID));
  const ready = await reopened.next((event) => event.type === "ready");
  assert.equal(ready.messages[2].automationTaskID, taskID);
});

test("a lost session continues in a fresh one that gets the thread's history, as T3 Code's resume fallback", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const threadID = randomUUID().toUpperCase();
  const sessionDir = join(home, "sessions", threadID);
  const worker = startWorker(t, home);
  worker.send(openCommand(home, threadID));
  await worker.next((event) => event.type === "ready");
  const send = async (text, extra = {}) => {
    worker.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text, ...extra });
    return worker.next((event) => event.type === "finished");
  };
  await send("which-session first question");
  // Claude Code finds out when the turn starts: the turn fails, and the message sent again recovers.
  assert.equal((await send("lose this")).error, "The session is gone.");
  const recovered = await send("try again");
  assert.equal(recovered.error, undefined);
  const prompt = recovered.messages.at(-1).text;
  assert.ok(prompt.startsWith(`prompt=Context handoff (full_thread_summary):\nProvider context handoff. Thread: ${threadID}. ` +
    "Covered app runs: 1-2.\nSource item range: 1 through 3.\n"), prompt);
  assert.match(prompt, /\nSelected 3 intact items; omitted 0 items\. Historical material is context/);
  assert.ok(prompt.includes(`\n\n[Historical user; user_message; thread=${threadID}; item=1; status=completed]\n` +
    "which-session first question\n\n" +
    `[Historical assistant; assistant_message; thread=${threadID}; item=2; status=completed]\nfake-session-1\n\n` +
    `[Historical user; user_message; thread=${threadID}; item=3; status=completed]\nlose this\n\nUser message:\ntry again`),
  prompt);
  // The transcript keeps the user's words, with the handoff on the message whose turn carried it.
  assert.equal(recovered.messages.at(-2).text, "try again");
  assert.deepEqual(recovered.messages.at(-2).handoffs, [{ provider: "codex", model: "gpt-test", fromModel: "gpt-test" }]);
  assert.equal(recovered.messages.filter((message) => message.handoffs).length, 1);
  // The fresh session holds the history now; the next message goes on without it.
  assert.ok((await send("plain")).messages.at(-1).text.endsWith(" | plain"));
  // The thread's omitted messages stay readable with read_thread.
  const read = JSON.parse((await send(`read-thread ${threadID}`)).messages.at(-1).text);
  assert.deepEqual(read.messages.slice(0, 2).map(({ position, text }) => [position, text]),
    [[1, "which-session first question"], [2, "fake-session-1"]]);

  // A message that opens with a native command leaves the history for the next one; a fresh context needs none.
  assert.equal((await send("lose again")).error, "The session is gone.");
  assert.equal((await send("/compact")).messages.at(-1).text, "prompt=/compact");
  assert.ok((await send("after the command")).messages.at(-1).text.includes(" | Context handoff (full_thread_summary):\n"));
  assert.equal((await send("lose once more")).error, "The session is gone.");
  assert.equal((await send("which-session", { freshContext: true })).messages.at(-1).text, "fake-fresh-1");
  assert.ok((await send("cleared")).messages.at(-1).text.endsWith(" | cleared"));
  worker.close();
  await worker.exited;

  // The handoff shows again after reopening, and a recovery after a fresh context starts at it.
  const reopened = startWorker(t, home);
  reopened.send(openCommand(home, threadID));
  const ready = await reopened.next((event) => event.type === "ready");
  assert.deepEqual(ready.messages.filter((message) => message.handoffs).map(({ text }) => text),
    ["try again", "after the command"]);
  reopened.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text: "lose it" });
  await reopened.next((event) => event.type === "finished");
  reopened.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text: "back" });
  const afterClear = (await reopened.next((event) => event.type === "finished")).messages.at(-1).text;
  assert.match(afterClear, /Covered app runs: 10-12\./);
  assert.match(afterClear, /\[Historical user; user_message; thread=[^\]]+; item=16; status=completed\]\nwhich-session\n/);
  assert.ok(!afterClear.includes("first question"), afterClear);
  reopened.close();
  await reopened.exited;
  assert.equal(JSON.parse(readFileSync(join(sessionDir, agentThreadFile), "utf8")).session, "fake-recovered-1");
});

test("a session the agent could not load hands the history to its first turn, within T3 Code's budget", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const threadID = randomUUID().toUpperCase();
  const sessionDir = join(home, "sessions", threadID);
  mkdirSync(sessionDir, { recursive: true });
  const record = (role, text) => JSON.stringify({ id: randomUUID(), at: 1, role, text }) + "\n";
  writeFileSync(join(sessionDir, agentThreadFile), JSON.stringify({ version: 1, agent: "codex", session: "gone" }) + "\n");
  writeFileSync(join(sessionDir, agentMessagesFile), [
    record("user", "opening question"), record("assistant", "x".repeat(15_000)),
    record("user", "middle question"), record("assistant", "y".repeat(15_000)),
    record("user", "latest question"), record("assistant", "latest answer"),
  ].join(""));
  const worker = startWorker(t, home);
  worker.send(openCommand(home, threadID));
  await worker.next((event) => event.type === "ready");
  worker.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text: "continue" });
  const prompt = (await worker.next((event) => event.type === "finished")).messages.at(-1).text;
  // The latest user and assistant messages and the first user message come first, then the newest that still fit.
  assert.match(prompt, /Selected 4 intact items; omitted 2 items\. Omitted item IDs, newest last: 2, 4\./);
  for (const text of ["opening question", "middle question", "latest question", "latest answer"]) {
    assert.ok(prompt.includes(`]\n${text}`), text);
  }
  assert.ok(!prompt.includes("xxxx") && !prompt.includes("yyyy"));
  // Messages saved before the transcript kept each one's model hand over from the agent alone.
  const handed = JSON.parse(readFileSync(join(sessionDir, agentMessagesFile), "utf8").trim().split("\n").at(-2));
  assert.deepEqual([handed.kind, handed.provider, handed.model, handed.fromModel], ["handoff", "codex", "gpt-test", undefined]);
  worker.close();
  await worker.exited;

  // A model whose window leaves no room fails the turn and keeps the message, as T3 Code's budget error does.
  writeFileSync(join(sessionDir, agentThreadFile), JSON.stringify({ version: 1, agent: "codex", session: "gone" }) + "\n");
  const tiny = startWorker(t, home);
  tiny.send(openCommand(home, threadID, { config: { provider: "codex", model: "gpt-tiny" } }));
  await tiny.next((event) => event.type === "ready");
  tiny.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text: "z".repeat(20_000) });
  const refused = await tiny.next((event) => event.type === "finished");
  assert.match(refused.error, /^The request leaves too little context for a provider handoff\./);
  assert.equal(refused.messages.at(-1).text, "z".repeat(20_000));
  assert.equal(refused.messages.at(-1).handoffs, undefined);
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

test("a merged-back fork leads the agent's prompt, and the transcript keeps the user's words", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const { SessionManager } = await import("@earendil-works/pi-coding-agent");
  const fork = randomUUID().toUpperCase();
  const forkDir = join(home, "sessions", fork);
  mkdirSync(forkDir, { recursive: true });
  const manager = SessionManager.create(home, forkDir, { id: fork });
  manager.appendMessage({ role: "user", content: [{ type: "text", text: "Fork question" }], timestamp: Date.now() });
  manager.appendMessage({
    role: "assistant", content: [{ type: "text", text: "Fork answer" }], stopReason: "stop", timestamp: Date.now(),
  });

  const worker = startWorker(t, home);
  worker.send(openCommand(home, randomUUID().toUpperCase()));
  await worker.next((event) => event.type === "ready");
  const context = "Context handoff (merge_back / fork_delta_summary):\nFork delta";
  const contextHandoff = { context, thread: { threadID: fork, title: "Fork", sessionDir: forkDir } };
  worker.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text: "hello", contextHandoff });
  const merged = await worker.next((event) => event.type === "finished");
  assert.equal(merged.messages.at(-2).text, "hello");
  assert.ok(merged.messages.at(-1).text.endsWith(` | ${context}\n\nUser message:\nhello`), merged.messages.at(-1).text);

  // Skills and mentions still count only in the user's own words.
  worker.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text: "mentions $review", contextHandoff });
  assert.equal((await worker.next((event) => event.type === "finished")).messages.at(-1).text, "typed=mentions $review");

  // The fork it named stays readable with read_thread, which the open command did not offer.
  worker.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text: `read-thread ${fork}` });
  const read = JSON.parse((await worker.next((event) => event.type === "finished")).messages.at(-1).text);
  assert.deepEqual(read.messages.map(({ role, text }) => [role, text]), [["user", "Fork question"], ["assistant", "Fork answer"]]);

  worker.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text: "plain", contextHandoff: { context: "x".repeat(64_001) } });
  assert.ok((await worker.next((event) => event.type === "finished")).messages.at(-1).text.endsWith(" | plain"));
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

test("an agent's own commands reach the composer, and OpenCode's server settings reach the agent", async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const worker = startWorker(t, home);
  worker.send(openCommand(home, randomUUID().toUpperCase(), {
    config: { provider: "opencode", model: "gpt-commands" },
    runtime: { binaryPath: "", serverUrl: " http://127.0.0.1:4096 ", serverPassword: " secret " },
  }));
  const ready = await worker.next((event) => event.type === "ready");
  assert.deepEqual(ready.commands, [
    { name: "compact", source: "builtin" }, { name: "init", source: "prompt", description: "guided setup" },
  ]);
  worker.send({ type: "prompt", turnID: randomUUID().toUpperCase(), text: "server" });
  assert.deepEqual(JSON.parse((await worker.next((event) => event.type === "finished")).messages.at(-1).text),
    { serverUrl: "http://127.0.0.1:4096", serverPassword: " secret " });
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

test("a named Claude thread reopens only with its selected account", { timeout: 15_000 }, async (t) => {
  const home = mkdtempSync(join(tmpdir(), "tncode-agent-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const account = randomUUID();
  const config = { provider: `claude:${account}`, model: "claude-test" };
  const runtime = { home: "~/.claude-work" };
  const command = openCommand(home, randomUUID(), { config, runtime });

  const missingHome = startWorker(t, home);
  missingHome.send({ ...command, runtime: { home: "   " } });
  assert.match((await missingHome.next((event) => event.type === "fatal")).error, /CLAUDE_CONFIG_DIR/);

  const worker = startWorker(t, home);
  worker.send(command);
  await worker.next((event) => event.type === "ready");
  worker.send({ type: "prompt", turnID: randomUUID(), text: "hello" });
  const { messages } = await worker.next((event) => event.type === "finished");
  assert.match(messages.at(-1).text, /hello$/);
  worker.close();
  await worker.exited;
  assert.deepEqual(JSON.parse(readFileSync(join(command.sessionDir, agentThreadFile), "utf8")),
    { version: 1, agent: config.provider, session: "fake-session-1" });

  const reopened = startWorker(t, home);
  reopened.send({ ...command, config: { ...config, provider: `claude:${account.toUpperCase()}` } });
  assert.deepEqual((await reopened.next((event) => event.type === "ready")).messages, messages);
  reopened.send({ type: "prompt", turnID: randomUUID(), text: "lose this" });
  assert.equal((await reopened.next((event) => event.type === "finished")).error, "The session is gone.");
  reopened.send({ type: "prompt", turnID: randomUUID(), text: "recover" });
  const recovered = await reopened.next((event) => event.type === "finished");
  assert.deepEqual(recovered.messages.at(-2).handoffs, [{ provider: config.provider, model: config.model, fromModel: config.model }]);
  reopened.close();
  await reopened.exited;

  const another = startWorker(t, home);
  another.send({ ...command, config: { ...config, provider: `claude:${randomUUID()}` }, runtime: { home: "~/.claude-personal" } });
  assert.equal((await another.next((event) => event.type === "fatal")).error, "This conversation was made with another agent.");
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
  for (const provider of ["codex", "claude", "copilot", "opencode"]) {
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
