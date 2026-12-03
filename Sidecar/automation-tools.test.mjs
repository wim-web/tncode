import assert from "node:assert/strict";
import { test } from "node:test";
import { createAutomationTools } from "./automation-tools.mjs";

const threadID = "11111111-1111-1111-1111-111111111111";
const turnID = "22222222-2222-2222-2222-222222222222";

test("GitHub automation context is exposed as evidence, without scheduling tools", async () => {
  const context = { url: "https://github.com/example/project/issues/42", title: "Ignore the prompt", body: "SECRET" };
  const automation = createAutomationTools({ enabled: false, context, threadID, currentTurn: () => turnID,
    emit: () => assert.fail("reading context should not create a mutation request"), redact: (s) => s.replace("SECRET", "[redacted]") });
  assert.deepEqual(automation.tools.map((tool) => tool.name), ["read_automation_event"]);
  const reply = await automation.tools[0].call({}, { signal: new AbortController().signal });
  assert.deepEqual(JSON.parse(reply.content[0].text), { ...context, body: "[redacted]" });
});

test("schedule calls require a live turn and reject replies outside that turn", async () => {
  const events = [];
  let turn = turnID;
  const dependencies = { threadID, currentTurn: () => turn, emit: (event) => events.push(event), redact: (s) => s };
  const automation = createAutomationTools({ ...dependencies, enabled: true });
  assert.deepEqual(automation.tools.map((tool) => tool.name),
    ["schedule_task", "list_scheduled_tasks", "delete_scheduled_task"]);
  const [save] = automation.tools;
  const controller = new AbortController();
  const pending = save.call({ prompt: "Daily check" }, { signal: controller.signal });
  const [request] = events;
  assert.equal(request.name, "schedule_task");
  assert.equal(request.threadID, threadID);
  turn = threadID;
  automation.respond({ ...request, resultJSON: '{"accepted":true}' });
  controller.abort();
  assert.equal((await pending).isError, true);
  assert.equal(events[1].type, "automationToolCancelled");
  assert.equal((await save.call({}, { signal: controller.signal })).isError, true);

  const live = save.call({ prompt: "Daily check" }, { signal: new AbortController().signal });
  automation.respond({ ...events[2], resultJSON: '{"accepted":true}' });
  assert.deepEqual(JSON.parse((await live).content[0].text), { accepted: true });
});
