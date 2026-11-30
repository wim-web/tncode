import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { test } from "node:test";
import { createExtensionUI, extensionQuestion } from "./extension-ui.mjs";

function bridge() {
  const events = [];
  const threadID = randomUUID().toUpperCase();
  let turnID = randomUUID().toUpperCase();
  const ui = createExtensionUI({
    threadID, currentTurn: () => turnID, emit: (event) => events.push(event), redact: (text) => text,
  });
  return { ui, events, threadID, turn: () => turnID, endTurn: () => { turnID = undefined; } };
}

test("an extension's select, input and editor become question cards", async () => {
  const { ui, events, threadID, turn } = bridge();
  const choice = ui.uiContext.select("Pick a branch", ["main", ""]);
  const asked = events.at(-1);
  assert.equal(asked.type, "agentQuestion");
  assert.equal(asked.source, "extension");
  assert.deepEqual(asked.questions, [{
    id: "1", header: "Question", prompt: "Pick a branch", multiSelect: false,
    options: [{ label: "main", description: "main" }, { label: "Empty value", description: "Empty value" }],
  }]);
  assert.equal(ui.respondQuestion({
    scope: asked.scope, decision: "answer", answers: [{ questionID: "1", kind: "options", selected: [1] }],
  }), true);
  assert.equal(await choice, "");
  assert.deepEqual(events.at(-1), { type: "agentQuestionEnded", scope: asked.scope, status: "answered" });

  const name = ui.uiContext.input("Name", "Your name");
  const input = events.at(-1);
  assert.equal(input.questions[0].header, "Name");
  assert.equal(input.questions[0].prompt, "Your name");
  assert.deepEqual(input.questions[0].options.map(({ label }) => label), ["Submit empty value"]);
  ui.respondQuestion({ scope: input.scope, decision: "answer", answers: [{ questionID: "1", kind: "text", text: " " }] });
  assert.deepEqual(events.at(-1), { type: "agentQuestionRejected", scope: input.scope });
  ui.respondQuestion({ scope: input.scope, decision: "answer", answers: [{ questionID: "1", kind: "text", text: " Ada " }] });
  assert.equal(await name, "Ada");

  const note = ui.uiContext.editor("Notes", "draft");
  const editor = events.at(-1);
  assert.deepEqual(editor.questions[0].options, []);
  ui.respondQuestion({ scope: editor.scope, decision: "decline" });
  assert.equal(await note, undefined);
  assert.deepEqual(events.at(-1), { type: "agentQuestionEnded", scope: editor.scope, status: "declined" });
  assert.equal(editor.scope.threadID, threadID);
  assert.equal(editor.scope.turnID, turn());

  // A question from the question tool is not the extension's.
  assert.equal(ui.respondQuestion({ scope: { ...editor.scope, requestID: randomUUID() }, decision: "decline" }), false);
});

test("an extension's confirm is an approval card and stale replies are ignored", async () => {
  const { ui, events, threadID, turn } = bridge();
  const confirmed = ui.uiContext.confirm("Allow deploy?", "Deploys to staging");
  const request = events.at(-1);
  assert.deepEqual({ ...request, requestID: undefined, turnID: undefined }, {
    type: "toolApproval", threadID, requestID: undefined, turnID: undefined, tool: "extension",
    title: "Allow deploy?", details: "Deploys to staging",
  });
  assert.equal(ui.respondApproval({ threadID, turnID: randomUUID(), requestID: request.requestID, decision: "approve" }), true);
  assert.equal(ui.respondApproval({ threadID, turnID: turn(), requestID: randomUUID(), decision: "approve" }), false);
  ui.respondApproval({ threadID, turnID: turn(), requestID: request.requestID, decision: "approve" });
  assert.equal(await confirmed, true);
  assert.deepEqual(events.at(-1), { type: "toolApprovalEnded", requestID: request.requestID });
});

test("dialogs outside a turn, cancelled or timed out return Pi's defaults", async () => {
  const { ui, events, endTurn } = bridge();
  const waiting = ui.uiContext.confirm("Allow?", "");
  ui.cancel();
  assert.equal(await waiting, false);
  assert.equal(await ui.uiContext.select("Quick", ["a"], { timeout: 5 }), undefined);
  const controller = new AbortController();
  const aborted = ui.uiContext.input("Name", "", { signal: controller.signal });
  controller.abort();
  assert.equal(await aborted, undefined);

  ui.uiContext.notify("Indexed 40 files", "info");
  ui.uiContext.notify("Low disk", "warning");
  ui.uiContext.setStatus("index", "Indexing");
  ui.uiContext.setStatus("index", undefined);
  assert.deepEqual(events.slice(-4), [
    { type: "notice", level: "info", text: "Indexed 40 files" },
    { type: "notice", level: "warning", text: "Low disk" },
    { type: "extensionStatus", key: "index", text: "Indexing" },
    { type: "extensionStatus", key: "index", text: null },
  ]);
  endTurn();
  const count = events.length;
  assert.equal(await ui.uiContext.confirm("Allow?", ""), false);
  ui.uiContext.notify("After the turn", "info");
  assert.equal(events.length, count);
});

test("questions follow T3 Code's piQuestion wording", () => {
  const redact = (text) => text;
  assert.deepEqual(extensionQuestion("input", { title: "", placeholder: "" }, redact).header, "Question");
  assert.deepEqual(extensionQuestion("confirm", { title: "Allow?", message: "Run it" }, redact).prompt, "Run it");
  assert.equal(extensionQuestion("select", { title: "Pick", options: "nope" }, redact).options.length, 0);
});
