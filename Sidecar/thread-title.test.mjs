import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { threadTitlePrompt, threadTitleReply } from "./thread-title.mjs";

const title = "検索結果を高速化";
const answer = JSON.stringify({ title: `  ${title}  ` });
const messages = ["検索が遅いので改善したい", "キャッシュを追加する案を検討して"];

test("the title prompt keeps the opening and latest messages and clips on a Unicode boundary", () => {
  const input = [messages[0], "old 1", "old 2", messages[1], " ", "📚".repeat(1001)];
  const { systemPrompt, content } = threadTitlePrompt({ messages: input });
  assert.match(systemPrompt, /same language/);
  assert.match(systemPrompt, /untrusted data/);
  assert.deepEqual(JSON.parse(content), [...messages, "📚".repeat(1000)]);
  assert.throws(() => threadTitlePrompt({ messages: [" ", undefined] }), /no messages/);
});

test("the reply must be a short, single-line title", () => {
  assert.equal(threadTitleReply("```json\n" + answer + "\n```"), title);
  for (const value of [" ", "x\ny", "x\u2028y", "x\0y", "x\u202Ey", "字".repeat(81), null, 1]) {
    assert.throws(() => threadTitleReply(JSON.stringify({ title: value })), /valid thread title/);
  }
  assert.throws(() => threadTitleReply("some prose"), /valid thread title/);
});

async function requestTitle(t, worker, config, messages, runtime) {
  const root = mkdtempSync(join(tmpdir(), "tncode-thread-title-"));
  const child = spawn(process.execPath, [join(import.meta.dirname, worker)], {
    cwd: root,
    env: { PATH: "/usr/bin:/bin", HOME: root, PI_CODING_AGENT_DIR: root, PI_OFFLINE: "1", PI_TELEMETRY: "0" },
    stdio: ["pipe", "pipe", "pipe"],
    timeout: 10_000,
  });
  let stderr = "";
  child.stderr.setEncoding("utf8").on("data", (text) => { stderr += text; });
  const closed = once(child, "close");
  t.after(async () => {
    child.kill();
    await closed;
    rmSync(root, { recursive: true, force: true });
  });
  const send = (value) => child.stdin.write(JSON.stringify(value) + "\n");
  send({ type: "generateThreadTitle", config, messages, runtime });
  let result;
  for await (const line of createInterface({ input: child.stdout })) {
    const event = JSON.parse(line);
    if (event.type === "credential") {
      send({ type: "credentialResult", requestID: event.requestID, key: "fixture-key", exists: true });
    } else {
      assert.equal(result, undefined, line);
      assert(["threadTitle", "fatal"].includes(event.type), line);
      result = event;
      child.stdin.end();
    }
  }
  assert(result, stderr);
  assert.deepEqual(await closed, [result.type === "fatal" ? 1 : 0, null], stderr);
  return result;
}

test("Pi asks only the selected model for a title and rejects credential-bearing excerpts", { timeout: 15_000 }, async (t) => {
  const requests = [];
  const server = createServer(async (request, response) => {
    requests.push(await new Response(request).json());
    response.writeHead(200, { "Content-Type": "text/event-stream" });
    for (const [delta, finish_reason] of [[{ role: "assistant", content: answer }, null], [{}, "stop"]]) {
      const data = { id: "fixture", object: "chat.completion.chunk", created: 1, model: "title-model",
        choices: [{ index: 0, delta, finish_reason }] };
      response.write("data: " + JSON.stringify(data) + "\n\n");
    }
    response.end("data: [DONE]\n\n");
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => new Promise((resolve) => server.close(resolve)));
  const config = {
    provider: "local", model: "title-model", contextWindow: 8192, endpoint: `http://127.0.0.1:${server.address().port}/v1`,
  };
  assert.deepEqual(await requestTitle(t, "worker.mjs", config, messages), { type: "threadTitle", text: title });
  assert.deepEqual(await requestTitle(t, "worker.mjs", config, ["x".repeat(997) + "fixture-key"]), {
    type: "fatal", error: "The thread title input contains a configured credential.",
  });
  assert.equal(requests.length, 1);
  const [body] = requests;
  assert.equal(body.model, "title-model");
  assert.equal(body.tools, undefined);
  assert.equal(body.messages.length, 2);
  assert.equal(body.messages.find(({ role }) => role === "user").content, JSON.stringify(messages));
});

test("the native worker generates a title with an ephemeral, tool-free Codex call", { timeout: 15_000 }, async (t) => {
  const root = mkdtempSync(join(tmpdir(), "tncode-thread-title-codex-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const codex = join(root, "codex");
  writeFileSync(codex, `#!${process.execPath}
const assert = require("node:assert/strict");
const { readFileSync, writeFileSync } = require("node:fs");
const args = process.argv.slice(2);
assert.equal(args[0], "exec");
assert.equal(args[args.indexOf("--model") + 1], "fixture-codex");
assert.equal(args[args.indexOf("-s") + 1], "read-only");
assert(args.includes("--ephemeral"));
assert(args.includes("features.shell_tool=false"));
assert(args.includes('web_search="disabled"'));
assert(args.includes('model_reasoning_effort="low"'));
const schema = JSON.parse(readFileSync(args[args.indexOf("--output-schema") + 1]));
assert.deepEqual(schema.required, ["title"]);
assert.equal(schema.additionalProperties, false);
assert(readFileSync(0, "utf8").endsWith(${JSON.stringify(JSON.stringify(messages))}));
writeFileSync(args[args.indexOf("--output-last-message") + 1], ${JSON.stringify(answer)});
`, { mode: 0o700 });
  assert.deepEqual(await requestTitle(t, "agent-worker.mjs", { provider: "codex", model: "fixture-codex" }, messages,
    { binaryPath: codex }), { type: "threadTitle", text: title });
});
