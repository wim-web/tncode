import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createSecretRequests } from "./secret-requests.mjs";

function fixture({ timeout } = {}) {
  const events = [];
  const state = { turnID: randomUUID() };
  const threadID = randomUUID();
  const requests = createSecretRequests({
    threadID,
    currentTurn: () => state.turnID,
    emit: (event) => events.push(event),
    redact: (text) => text.replaceAll("sk-live", "[API key removed]"),
    timeout,
  });
  const ask = (args, signal) => requests.tool.execute("call", args, signal)
    .then((result) => JSON.parse(result.content[0].text));
  return { events, state, requests, ask };
}

test("a saved card gives the agent file paths and never the value", async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "secret-requests-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const email = join(directory, "a".repeat(32));
  const password = join(directory, "b".repeat(32));
  writeFileSync(email, "you@example.com", { mode: 0o600 });
  writeFileSync(password, "hunter2", { mode: 0o600 });
  const { events, requests, ask } = fixture();

  const saved = ask({
    label: "App Store Connect sign-in",
    reason: "Upload with sk-live",
    url: "https://appleid.apple.com/",
    fields: [
      { name: "email", label: "Email", secret: false },
      { name: "password", label: "Password" },
    ],
  });
  const [card] = events;
  assert.equal(card.type, "agentQuestion");
  assert.deepEqual(card.secret, {
    label: "App Store Connect sign-in",
    reason: "Upload with [API key removed]",
    placeholder: undefined,
    url: "https://appleid.apple.com/",
    fields: [
      { name: "email", label: "Email", placeholder: undefined, secret: false },
      { name: "password", label: "Password", placeholder: undefined, secret: true },
    ],
  });

  // Wrong count, a missing file and a relative path are turned back; the card stays open.
  requests.respond({ scope: card.scope, decision: "save", files: [email] });
  requests.respond({ scope: card.scope, decision: "save", files: [email, join(directory, "missing")] });
  requests.respond({ scope: card.scope, decision: "save", files: [email, "relative"] });
  assert.deepEqual(events.slice(1).map(({ type }) => type),
    ["agentQuestionRejected", "agentQuestionRejected", "agentQuestionRejected"]);

  requests.respond({ scope: card.scope, decision: "save", files: [email, password] });
  const result = await saved;
  assert.deepEqual(result, { status: "saved", files: { email, password } });
  assert.doesNotMatch(JSON.stringify(result), /hunter2|you@example\.com/);
  assert.deepEqual(events.slice(-2), [
    { type: "agentQuestionEnded", scope: card.scope, status: "answered" },
    { type: "notice", level: "info", code: "secretSaved", text: "App Store Connect sign-in" },
  ]);
});

test("one value comes back as `file`, and a page that is not http(s) is left out", async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "secret-requests-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const file = join(directory, "c".repeat(32));
  writeFileSync(file, "1234", { mode: 0o600 });
  const { events, requests, ask } = fixture();
  const saved = ask({ label: "Pairing code", reason: "adb pair", url: "file:///etc/passwd" });
  const { scope, secret } = events[0];
  assert.equal(secret.url, undefined);
  requests.respond({ scope, decision: "save", files: [file] });
  assert.deepEqual(await saved, { status: "saved", file });
});

test("declined, stopped and unanswered cards tell the agent not to ask in chat", async () => {
  const { events, state, requests, ask } = fixture({ timeout: 10 });

  const declined = ask({ label: "sudo password", reason: "Restart a service" });
  requests.respond({ scope: events.at(-1).scope, decision: "decline" });
  const declinedResult = await declined;
  assert.equal(declinedResult.status, "declined");
  assert.match(declinedResult.note, /Don't ask for it in chat/);
  assert.deepEqual(events.at(-1), { type: "notice", level: "info", code: "secretDeclined", text: "sudo password" });

  const controller = new AbortController();
  const stopped = ask({ label: "Token", reason: "Push" }, controller.signal);
  const stoppedScope = events.at(-1).scope;
  controller.abort();
  assert.equal((await stopped).status, "cancelled");
  assert.deepEqual(events.slice(-2), [
    { type: "agentQuestionEnded", scope: stoppedScope, status: "cancelled" },
    { type: "notice", level: "info", code: "secretEnded", text: "Token" },
  ]);

  // Running out of time closes the card without stopping the turn.
  const expired = await ask({ label: "PIN", reason: "Unlock" });
  assert.equal(expired.status, "timed_out");
  assert.match(expired.note, /Don't ask in chat/);
  assert.equal(events.at(-2).status, "cancelled");

  // A late answer, an answer for another thread and one after the turn ended change nothing.
  const late = ask({ label: "PIN", reason: "Unlock" });
  const lateScope = events.at(-1).scope;
  requests.respond({ scope: stoppedScope, decision: "decline" });
  requests.respond({ scope: { ...lateScope, threadID: randomUUID() }, decision: "decline" });
  state.turnID = randomUUID();
  requests.respond({ scope: lateScope, decision: "decline" });
  requests.cancel();
  assert.equal((await late).status, "cancelled");
});

test("a card opened while another waits is refused, and duplicate field names fail", async () => {
  const { events, requests, ask } = fixture();
  const first = ask({ label: "Token", reason: "Push" });
  assert.equal((await ask({ label: "Other", reason: "Other" })).status, "cancelled");
  assert.equal(events.filter(({ type }) => type === "agentQuestion").length, 1);
  requests.cancel();
  await first;
  await assert.rejects(ask({
    label: "Login", reason: "Sign in",
    fields: [{ name: "user", label: "User" }, { name: "user", label: "Again" }],
  }), /Field names must differ/);
});
