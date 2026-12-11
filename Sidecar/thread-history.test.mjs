import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { agentHistory, openAgentTranscript, readAgentThread } from "./agent-transcript.mjs";
import { agentHistoryType, freshContextType, piSessionRecords } from "./thread-history.mjs";
import { piShowWidget } from "./visualize-tools.mjs";

const { parseSessionEntries, SessionManager } = await import("@earendil-works/pi-coding-agent");
const loadPi = async () => ({ parseSessionEntries, SessionManager });
const text = (role, value, fields = {}) => ({ role, content: [{ type: "text", text: value }], timestamp: Date.now(), ...fields });
const toolResult = (toolName, value) => text("toolResult", JSON.stringify(value), { toolName, isError: false });
const png = Buffer.from("89504e470d0a1a0a0000000d49484452", "hex").toString("base64");

test("Pi's saved session reads as the records an agent's history keeps", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "tncode-thread-history-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const manager = SessionManager.create(root, root, { id: randomUUID() });
  const legacyWidget = randomUUID();
  const widget = randomUUID();
  const task = randomUUID();
  const file = randomUUID();
  const image = randomUUID();
  const submissionID = randomUUID();
  // An older message names no account: the model that answered stands for it.
  const first = manager.appendMessage({
    ...text("user", "expanded"), workspaceInput: { text: "/skill:review" }, workspaceAutomationTaskID: task,
  });
  const along = manager.appendMessage(text("assistant", "Looking", { stopReason: "toolUse", provider: "anthropic", model: "claude-test" }));
  manager.appendMessage(toolResult("mcp__tncode__read_thread", { messages: [{ role: "user", text: "Another thread" }] }));
  manager.appendMessage(toolResult("mcp__tncode__request_secret", { status: "saved", file: "/tmp/private-credential" }));
  manager.appendMessage(toolResult("mcp__tncode__pull_request_update", { number: 42, state: "open" }));
  const legacyShown = manager.appendMessage(toolResult("mcp__visualize__show_widget",
    { status: "shown", widget: legacyWidget, title: "Diagram" }));
  const shown = manager.appendMessage(toolResult(piShowWidget, { status: "shown", widget, title: "Chart" }));
  const done = manager.appendMessage(text("assistant", "Done", { stopReason: "stop", provider: "anthropic", model: "claude-test" }));
  const previousLeaf = manager.getLeafId();
  manager.resetLeaf();
  manager.appendCustomEntry(freshContextType, { previousLeaf });
  // The agent's part of the thread stays as the agent saved it.
  const held = [{ id: "a1", role: "user", text: "On the agent", model: "gpt-test", provider: "codex" },
    { id: "a2", role: "assistant", text: "Agent reply", provider: "codex", session: "s", cursor: "c" }];
  manager.appendCustomEntry(agentHistoryType, { records: held });
  const second = manager.appendMessage({
    role: "user", timestamp: Date.now(),
    content: [{ type: "text", text: "Look" }, { type: "image", mimeType: "image/png", data: png }],
    workspaceInput: { text: "Look", attachments: [
      { id: file, name: "notes.txt", mimeType: "text/plain", textData: "aGk=" }, { id: image, name: "shot.png", mimeType: "image/png" },
    ] },
    workspaceModel: { provider: "pi-key:openrouter", model: "kimi" }, workspaceSubmissionID: submissionID,
    workspaceHandoff: { fromModel: "gpt-test", fromProvider: "codex" },
  });
  const cut = manager.appendMessage(text("assistant", "Half", { stopReason: "aborted" }));

  const records = (await piSessionRecords(root, loadPi)).map(({ at, ...record }) => {
    assert.equal(typeof at === "number" || at === undefined, true);
    return record;
  });
  assert.deepEqual(records, [
    { id: first, source: "pi", role: "user", text: "/skill:review", model: "claude-test", provider: "pi:anthropic",
      automationTaskID: task },
    { id: along, source: "pi", role: "assistant", text: "Looking", provider: "pi:anthropic", isProgress: true },
    { id: legacyShown, source: "pi", kind: "visualization", turn: first, widget: legacyWidget.toUpperCase(), title: "Diagram" },
    { id: shown, source: "pi", kind: "visualization", turn: first, widget: widget.toUpperCase(), title: "Chart" },
    { id: done, source: "pi", role: "assistant", text: "Done", provider: "pi:anthropic" },
    ...held,
    { id: second, source: "pi", role: "user", text: "Look", provider: "pi-key:openrouter", model: "kimi", submissionID,
      attachments: [{ id: file, name: "notes.txt", mimeType: "text/plain", textData: "aGk=" },
        { id: image, name: "shot.png", mimeType: "image/png", imageData: png }],
      freshContext: true },
    { id: `${second}:handoff`, source: "pi", kind: "handoff", turn: second, provider: "pi-key:openrouter", model: "kimi",
      fromModel: "gpt-test", fromProvider: "codex" },
    { id: cut, source: "pi", role: "assistant", text: "Half", provider: "pi-key:openrouter", incompleteReply: "interrupted" },
  ]);

  // The transcript shows them as it shows an agent's own: the widget above the reply, the handoff on its message.
  const shownMessages = agentHistory(records);
  assert.deepEqual(shownMessages.map(({ role, text: value, isProgress, widget: card, canFork }) =>
    [role, card ? "widget" : value, isProgress === true, canFork]), [
    ["user", "/skill:review", false, false], ["assistant", "Looking", true, false],
    ["assistant", "widget", false, false], ["assistant", "widget", false, false],
    ["assistant", "Done", false, true], ["user", "On the agent", false, false], ["assistant", "Agent reply", false, true],
    ["user", "Look", false, false], ["assistant", "Half", false, false],
  ]);
  assert.deepEqual(shownMessages.at(-2).handoffs,
    [{ provider: "pi-key:openrouter", model: "kimi", fromModel: "gpt-test", fromProvider: "codex" }]);
  assert.deepEqual(shownMessages.at(-2).attachments.map(({ hasImage, hasText }) => [hasImage, hasText]),
    [[false, true], [true, undefined]]);
});

test("an agent's history takes in Pi's session once, and its session is owed what Pi added", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "tncode-thread-history-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const sessionDir = join(root, randomUUID());
  mkdirSync(sessionDir);
  assert.deepEqual(await piSessionRecords(sessionDir, () => assert.fail("A folder without a session loads no SDK.")), []);

  // The thread starts on the agent.
  let transcript = openAgentTranscript(sessionDir, { agent: "codex" });
  const sent = transcript.append({ role: "user", text: "one", model: "gpt-test", provider: "codex" });
  const reply = transcript.append({ role: "assistant", text: "first", provider: "codex", session: "s1", cursor: "c1" });
  transcript.saveSession("s1");

  // Then on Pi, whose session keeps the agent's part and adds a turn.
  const manager = SessionManager.create(root, sessionDir, { id: randomUUID() });
  manager.appendCustomEntry(agentHistoryType, { records: transcript.records() });
  const asked = manager.appendMessage({ ...text("user", "two"), workspaceModel: { provider: "local", model: "m" } });
  const answered = manager.appendMessage(text("assistant", "second", { stopReason: "stop" }));

  transcript = openAgentTranscript(sessionDir, { agent: "codex", foreign: await piSessionRecords(sessionDir, loadPi) });
  assert.deepEqual(transcript.records().map(({ id }) => id), [sent.id, reply.id, asked, answered]);
  assert.deepEqual(transcript.catchUp, { after: reply.id });
  assert.equal(transcript.session, "s1");
  // Opening again adds nothing, and the handoff stays owed until it goes out.
  transcript = openAgentTranscript(sessionDir, { agent: "codex", foreign: await piSessionRecords(sessionDir, loadPi) });
  assert.equal(transcript.records().length, 4);
  assert.deepEqual(readAgentThread(sessionDir).catchUp, { after: reply.id });
  transcript.settleCatchUp();

  // Another agent has no session for the thread: it is owed all of it, and the first agent keeps what it saw.
  transcript = openAgentTranscript(sessionDir, { agent: "claude", foreign: await piSessionRecords(sessionDir, loadPi) });
  assert.deepEqual(readAgentThread(sessionDir), {
    agent: "claude", session: undefined, others: { codex: { session: "s1", seen: answered } },
    catchUp: { after: undefined, from: "codex" },
  });
});
