import assert from "node:assert/strict";
import { test } from "node:test";
import { handoffBudget, isSlashCommand, recoveryContext } from "./context-handoff.mjs";

const threadID = "4F2C9A1E-0000-4000-8000-000000000001";
const user = (text, extra = {}) => ({ id: text, role: "user", text, ...extra });
const assistant = (text, extra = {}) => ({ id: text, role: "assistant", text, ...extra });

test("the history starts at the user's latest fresh context, which a scheduled task's fresh session does not move", () => {
  const context = recoveryContext({
    threadID, userText: "now",
    records: [
      user("before the clear"), assistant("old answer"),
      user("cleared", { freshContext: true }), assistant("fresh answer"),
      user("scheduled run", { freshContext: true, automationTaskID: "TASK-1" }), assistant("task answer"),
      { kind: "compaction", turn: "x" }, user("/compact", { idleCompaction: "onReturn" }),
    ],
  });
  assert.match(context, /Covered app runs: 2-3\.\nSource item range: 3 through 6\./);
  assert.ok(!context.includes("before the clear") && !context.includes("old answer"));
  assert.ok(!context.includes("/compact"), "a compaction the app sent on its own is not part of the conversation");
  // T3 Code's sender note: the scheduled task's prompt says who sent it.
  assert.ok(context.includes(`item=5; status=completed]\n[tncode: scheduled task "TASK-1" sent this prompt, not the user ` +
    "typing in this chat.]\n\nscheduled run"), context);
});

test("an interrupted reply says so, and a thread with nothing said yet hands over nothing", () => {
  const context = recoveryContext({ threadID, userText: "go", records: [user("hi"), assistant("partial", { incompleteReply: "interrupted" })] });
  assert.ok(context.includes("item=2; status=interrupted]\npartial"));
  assert.equal(recoveryContext({ threadID, userText: "go", records: [] }), undefined);
});

test("T3 Code's budget: at most 16,000 for the history, less what the message and attachments need", () => {
  assert.equal(handoffBudget({ userText: "hi" }), 16_000);
  // The work reserve is a quarter of the window, at least 16,000 and at most half of it.
  assert.equal(handoffBudget({ modelContextWindow: 30_000, userText: "x".repeat(4_000) }), 30_000 - 4_002 - 15_000);
  assert.equal(handoffBudget({ modelContextWindow: 30_000, userText: "x", attachments: [{ mimeType: "image/png" }] }),
    30_000 - 3 - 8192 - 15_000);
  assert.equal(handoffBudget({ modelContextWindow: 20_000, userText: "x".repeat(20_000) }), 0);
});

test("a message that opens with a native command defers the history, as T3 Code's slash command turns do", () => {
  for (const text of ["/compact", "  /review now"]) assert.equal(isSlashCommand(text), true, text);
  for (const text of ["hello /compact", "/", "//x", "path /a/b"]) assert.equal(isSlashCommand(text), false, text);
});
