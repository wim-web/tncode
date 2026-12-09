import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline";

const sidecar = resolve(process.argv[2] ?? join(import.meta.dirname, "../Sidecar"));
const sdk = join(sidecar, "node_modules/@earendil-works/pi-coding-agent");
assert.equal(JSON.parse(readFileSync(join(sdk, "package.json"), "utf8")).version, "1.6.1");
const { SessionManager } = await import(join(sdk, "dist/index.js"));
const root = mkdtempSync(join(tmpdir(), "pi-conversation-fork-"));
const cwd = join(root, "checkout");
const sessions = join(root, "sessions");
const parentID = randomUUID().toUpperCase();
const childID = randomUUID().toUpperCase();
const receipt = randomUUID();
const key = randomUUID();
const model = "fork-fixture";
const requests = [];
let replyMode = "stop";
let heldReply;
let fixtureFailure;
let child;

const server = createServer(async (request, response) => {
  try {
    assert.equal(request.url, "/v1/chat/completions");
    assert.equal(request.headers.authorization, `Bearer ${key}`);
    const body = await new Response(request).json();
    assert.equal(body.model, model);
    assert(!JSON.stringify(body).includes(key));
    requests.push(body.messages);
    response.writeHead(200, { "Content-Type": "text/event-stream" });
    writeChunk(response, { role: "assistant", content: `Reply ${requests.length}` });
    if (replyMode === "hold") heldReply = response;
    else finishReply(response, replyMode);
  } catch (error) {
    fixtureFailure = error;
    response.destroy();
  }
});

function writeChunk(response, delta, reason = null) {
  response.write(`data: ${JSON.stringify({
    id: "fork", object: "chat.completion.chunk", created: 1, model,
    choices: [{ index: 0, delta, finish_reason: reason }],
  })}\n\n`);
}

function finishReply(response, reason = "stop") {
  writeChunk(response, {}, reason);
  response.end("data: [DONE]\n\n");
}

function send(command) {
  child.stdin.write(JSON.stringify(command) + "\n");
}

let closed;
let events;
let stderr;
function open(threadID, forkMessageID, requireHistory = false) {
  child = spawn(process.execPath, [join(sidecar, "worker.mjs")], {
    cwd,
    env: {
      PATH: "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
      HOME: root,
      TMPDIR: root,
      PI_CODING_AGENT_DIR: join(root, "config"),
      PI_OFFLINE: "1",
      PI_TELEMETRY: "0",
    },
    timeout: 30_000,
  });
  closed = once(child, "close");
  events = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  stderr = "";
  child.stderr.setEncoding("utf8").on("data", (text) => { stderr += text; });
  send({
    type: "open", cwd, sessionDir: join(sessions, threadID), threadID, forkMessageID, requireHistory,
    toolPermission: "fullAccess",
    config: {
      provider: "local", model, contextWindow: 8192, endpoint: `http://127.0.0.1:${server.address().port}/v1`,
    },
  });
}

async function receive(type) {
  for (;;) {
    const { value, done } = await events.next();
    if (fixtureFailure) throw fixtureFailure;
    assert(!done, `Worker exited before ${type}: ${stderr}`);
    assert(!value.includes(key), "A credential reached stdout");
    const event = JSON.parse(value);
    if (event.type === type) return event;
    assert.notEqual(event.type, "fatal", event.error);
    if (event.type === "credential") {
      send({ type: "credentialResult", requestID: event.requestID, key, exists: true });
    }
  }
}

async function close(code = 0) {
  child.stdin.end();
  assert.deepEqual(await closed, [code, null], stderr);
  assert(!stderr.includes(key));
  child = undefined;
}

function prompt(text, queuedID) {
  const turnID = randomUUID();
  send({ type: "prompt", turnID, text, queuedID });
  return turnID;
}

async function completed(turnID) {
  const event = await receive("finished");
  assert.equal(event.turnID, turnID);
  assert.equal(event.error, undefined);
  return event.messages;
}

async function fork(threadID, messageID) {
  send({ type: "fork", threadID, messageID });
  const event = await receive("forked");
  assert.equal(event.threadID, threadID);
  return event;
}

function reserve(threadID = randomUUID()) {
  const directory = join(sessions, threadID);
  mkdirSync(directory);
  return { threadID, file: join(directory, threadID + ".jsonl") };
}

function spokenContext(messages) {
  return messages.filter(({ role }) => role === "user" || role === "assistant").map(({ role, content }) => ({
    role, text: typeof content === "string" ? content : content.map(({ text }) => text).join(""),
  }));
}

async function verifyInterruptedForks() {
  const sourceID = randomUUID();
  const sourceDir = join(sessions, sourceID);
  open(sourceID);
  await receive("ready");
  await completed(prompt("Completed before interruption"));

  for (const [reason, mode] of [["aborted", "hold"], ["error", "network_error"], ["length", "length"]]) {
    replyMode = mode;
    const turnID = prompt(`Question before ${reason}`);
    // T3 Code's paragraph streaming shows the held reply once it has been idle; a reply that ends at once comes only
    // with the turn's history.
    const partial = reason === "aborted" ? await receive("partial") : undefined;
    if (reason === "aborted") send({ type: "cancel", turnID });
    const finished = await receive("finished");
    assert.equal(finished.turnID, turnID);
    if (reason === "error") assert(finished.error);
    const origin = finished.messages.at(-1);
    assert.equal(origin.role, "assistant");
    assert.match(origin.text, /^Reply \d+$/);
    if (partial) assert.equal(origin.text, partial.text);
    assert.equal(origin.incompleteReply, reason === "length" ? "truncated" : "interrupted");
    assert.equal(origin.canFork, false);

    const legacy = reserve();
    assert.match((await fork(legacy.threadID, origin.id)).error, /completed text response/);
    assert(!existsSync(legacy.file));
    await close();

    // Recreate the previous version's child file from actual persisted Pi entries.
    const sourceFile = join(sourceDir, readdirSync(sourceDir)[0]);
    const source = readFileSync(sourceFile, "utf8");
    const manager = SessionManager.open(sourceFile, sourceDir, cwd);
    const entries = manager.getBranch(origin.id);
    assert.equal(entries.at(-1).message.stopReason, reason);
    const header = { ...manager.getHeader(), id: legacy.threadID, parentSession: sourceFile };
    const inherited = [header, ...entries].map(entry => JSON.stringify(entry) + "\n").join("");
    writeFileSync(legacy.file, inherited);
    open(legacy.threadID, origin.id);
    assert.deepEqual((await receive("ready")).messages, finished.messages);
    assert.equal(readFileSync(legacy.file, "utf8"), inherited);
    replyMode = "stop";
    const continuation = "Continue legacy " + reason;
    const continued = await completed(prompt(continuation));
    assert.deepEqual(continued.slice(0, -2), finished.messages);
    assert.equal(continued.at(-1).canFork, true);
    assert.deepEqual(spokenContext(requests.at(-1)), [
      ...finished.messages.filter(m => !m.incompleteReply).map(({ role, text }) => ({ role, text })),
      { role: "user", text: continuation },
    ]);
    assert(readFileSync(legacy.file, "utf8").startsWith(inherited));
    await close();
    open(legacy.threadID, origin.id);
    assert.deepEqual((await receive("ready")).messages, continued);
    await close();
    open(sourceID);
    assert.deepEqual((await receive("ready")).messages, finished.messages);
    assert.equal(readFileSync(sourceFile, "utf8"), source);
  }
  await close();
}

try {
  mkdirSync(cwd);
  mkdirSync(sessions);
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  open(parentID);
  assert.deepEqual((await receive("ready")).messages, []);
  await completed(prompt("Question 1"));
  const prefix = await completed(prompt(`Question 2 ${key}`, receipt));
  assert.equal(prefix[2].queuedID, receipt);
  const firstReply = prefix[1];
  const cutoff = prefix[3];
  assert.equal(firstReply.canFork, true);
  assert.equal(cutoff.canFork, true);

  replyMode = "hold";
  const third = prompt("Question 3");
  await receive("partial");
  // As T3 Code forks from a finished run while a later one runs, the fork ends at the finished reply.
  const during = reserve();
  assert.equal((await fork(during.threadID, cutoff.id)).error, undefined);
  const duringCopy = readFileSync(during.file, "utf8");
  assert(!duringCopy.includes("Question 3") && !duringCopy.includes(key) && !duringCopy.includes(receipt));
  const destination = reserve(childID);
  finishReply(heldReply);
  replyMode = "stop";
  const parent = await completed(third);
  assert.deepEqual(parent.map(({ text }) => text), [
    "Question 1", "Reply 1", "Question 2 [API key removed]", "Reply 2", "Question 3", "Reply 3",
  ]);
  await close();

  const parentDir = join(sessions, parentID);
  const [parentFileName] = readdirSync(parentDir);
  const parentFile = join(parentDir, parentFileName);
  const manager = SessionManager.open(parentFile, parentDir, cwd);
  const duringBranch = SessionManager.open(during.file, join(sessions, during.threadID), cwd).getBranch();
  assert.deepEqual(duringBranch.map(({ id }) => id), manager.getBranch(cutoff.id).map(({ id }) => id));
  const currentLeaf = manager.getLeafId();
  manager.branch(firstReply.id);
  manager.appendMessage({ role: "user", content: "Stale branch question", timestamp: Date.now() });
  const stale = manager.appendMessage({
    ...manager.getEntry(firstReply.id).message, content: [{ type: "text", text: "Stale branch response" }],
  });
  manager.branch(currentLeaf);
  manager.appendSessionInfo("Active branch");
  const source = readFileSync(parentFile, "utf8");

  open(parentID);
  // The saved history arrives before Pi's tools and session start, and `ready` repeats it.
  assert.deepEqual((await receive("history")).messages, parent);
  assert.deepEqual((await receive("ready")).messages, parent);
  assert.match((await fork(childID, stale)).error, /active conversation branch/);
  assert.match((await fork(childID, prefix[2].id)).error, /active conversation branch/);
  assert(!existsSync(destination.file));

  const moved = parentFile + ".moved";
  renameSync(parentFile, moved);
  assert.match((await fork(childID, cutoff.id)).error, /history is missing/);
  renameSync(moved, parentFile);
  const collision = reserve();
  writeFileSync(collision.file, "Keep existing file");
  assert.match((await fork(collision.threadID, cutoff.id)).error, /save the fork history/);
  assert.equal(readFileSync(collision.file, "utf8"), "Keep existing file");

  assert.equal((await fork(childID, cutoff.id)).error, undefined);
  assert.equal(requests.length, 3);
  const inherited = prefix.map(({ queuedID, ...message }) => message);
  const copied = readFileSync(destination.file, "utf8");
  assert(!copied.includes(key) && !copied.includes(receipt) && !copied.includes(stale));
  const childManager = SessionManager.open(destination.file, join(sessions, childID), cwd);
  assert.equal(childManager.getHeader().id, childID);
  assert.equal(childManager.getHeader().cwd, cwd);
  assert.equal(childManager.getHeader().parentSession, parentFile);
  assert.deepEqual(childManager.getBranch().map(({ id }) => id), manager.getBranch(cutoff.id).map(({ id }) => id));
  assert.equal(readFileSync(parentFile, "utf8"), source);
  await close();

  open(childID, cutoff.id);
  assert.deepEqual((await receive("history")).messages, inherited);
  assert.deepEqual((await receive("ready")).messages, inherited);
  const continued = await completed(prompt("Child continuation"));
  assert.deepEqual(continued.slice(0, 4), inherited);
  assert.deepEqual(continued.slice(4).map(({ text }) => text), ["Child continuation", "Reply 4"]);
  assert.equal(requests.length, 4);
  assert.deepEqual(spokenContext(requests[3]), [
    ...inherited.map(({ role, text }) => ({ role, text })), { role: "user", text: "Child continuation" },
  ]);
  await close();

  open(parentID);
  assert.deepEqual((await receive("ready")).messages, parent);
  assert.equal(readFileSync(parentFile, "utf8"), source);
  await close();
  open(childID, cutoff.id);
  assert.deepEqual((await receive("ready")).messages, continued);
  await close();
  assert.equal(requests.length, 4);

  const lines = copied.trimEnd().split("\n");
  const cutoffEntry = JSON.parse(lines.at(-1));
  assert.equal(cutoffEntry.id, cutoff.id);
  for (const damaged of [
    [lines[0], ...lines.slice(2)], // cutoff present, ancestor missing
    [...lines, JSON.stringify({ ...cutoffEntry, id: "other", parentId: null })], // different active branch
  ]) {
    writeFileSync(destination.file, damaged.join("\n") + "\n");
    open(childID, cutoff.id);
    assert.match((await receive("fatal")).error, /fork history is incomplete/);
    await close(1);
  }
  cutoffEntry.message.content = [{ type: "text", text: "   " }];
  writeFileSync(destination.file, [...lines.slice(0, -1), JSON.stringify(cutoffEntry)].join("\n") + "\n");
  open(childID, cutoff.id);
  assert.equal((await receive("ready")).messages.at(-1).canFork, false);
  await close();

  const missing = reserve();
  open(missing.threadID, cutoff.id);
  assert.match((await receive("fatal")).error, /fork history is missing/);
  await close(1);
  assert(!existsSync(missing.file));
  open(missing.threadID, undefined, true);
  assert.match((await receive("fatal")).error, /linked thread’s history is missing/);
  await close(1);
  assert.deepEqual(readdirSync(join(sessions, missing.threadID)), []);
  await verifyInterruptedForks();
  console.log("PASS replayable cutoffs, active-branch checks, and durable legacy forks after abort and provider error");
} finally {
  if (child) {
    child.kill();
    await closed;
  }
  server.closeAllConnections();
  await new Promise((resolve) => server.close(resolve));
  rmSync(root, { recursive: true, force: true });
}
