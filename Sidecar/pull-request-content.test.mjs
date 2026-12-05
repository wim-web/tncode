import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { formatPullRequestContent, pullRequestContentPrompt, pullRequestContentSchema } from "./pull-request-content.mjs";

const range = {
  baseBranch: "main",
  headBranch: "feature/login",
  commitSummary: "abc1234 Add the login form",
  diffSummary: " src/login.ts | 12 ++++++++++++\n 1 file changed, 12 insertions(+)",
  diffPatch: "diff --git a/src/login.ts b/src/login.ts\n+export const login = true;\n",
};
const answer = { title: "Add the login form\nsecond line", body: "## Summary\n- Adds the form\n\n## Testing\n- Not run\n" };

test("the prompt carries T3 Code's rules and the branch's range, bounded", () => {
  const { systemPrompt, content } = pullRequestContentPrompt({ ...range, diffPatch: "x".repeat(50_000) });
  assert.match(systemPrompt, /Return a JSON object with keys: title, body\./);
  assert.match(systemPrompt, /'## Summary' and '## Testing'/);
  assert.match(content, /^Base branch: main\nHead branch: feature\/login\n/);
  assert.match(content, /Commits:\nabc1234 Add the login form\n/);
  assert.match(content, /x{40000}\n\n\[truncated\]/);
  assert.doesNotMatch(content, /x{40001}/);
  assert.deepEqual(pullRequestContentSchema.required, ["title", "body"]);
});

test("the reply keeps a one-line title and the trimmed body", () => {
  assert.deepEqual(formatPullRequestContent("```json\n" + JSON.stringify(answer) + "\n```"),
    { title: "Add the login form", body: "## Summary\n- Adds the form\n\n## Testing\n- Not run" });
  assert.deepEqual(formatPullRequestContent(JSON.stringify({ title: "  ", body: "" })),
    { title: "Update project changes", body: "" });
  assert.throws(() => formatPullRequestContent("not json"), /valid pull request description/);
  assert.throws(() => formatPullRequestContent(JSON.stringify({ title: 1, body: "" })), /valid pull request description/);
});

function start(t, worker, config, runtime, input = range) {
  const root = mkdtempSync(join(tmpdir(), "tncode-pr-content-"));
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
  const output = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const send = (value) => child.stdin.write(JSON.stringify(value) + "\n");
  send({ type: "generatePullRequestContent", config, runtime, ...input });
  return {
    async result() {
      for (;;) {
        const { done, value } = await output.next();
        assert(!done, stderr);
        const event = JSON.parse(value);
        if (event.type === "credential") {
          send({ type: "credentialResult", requestID: event.requestID, key: "fixture-key", exists: true });
        } else {
          assert(["pullRequestContent", "fatal"].includes(event.type), value);
          return event;
        }
      }
    },
    async close(code) {
      child.stdin.end();
      assert.deepEqual(await closed, [code, null], stderr);
    },
  };
}

test("the Pi worker asks the text model for the title and body and refuses a range holding the API key", { timeout: 15_000 }, async (t) => {
  const requests = [];
  const server = createServer(async (request, response) => {
    requests.push({ url: request.url, body: await new Response(request).json() });
    response.writeHead(200, { "Content-Type": "text/event-stream" });
    for (const [delta, finish_reason] of [[{ role: "assistant", content: JSON.stringify(answer) }, null], [{}, "stop"]]) {
      response.write("data: " + JSON.stringify({
        id: "fixture", object: "chat.completion.chunk", created: 1, model: "pr-model",
        choices: [{ index: 0, delta, finish_reason }],
      }) + "\n\n");
    }
    response.end("data: [DONE]\n\n");
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => new Promise(resolve => server.close(resolve)));
  const config = {
    provider: "local", model: "pr-model", contextWindow: 8192, endpoint: `http://127.0.0.1:${server.address().port}/v1`,
  };
  const worker = start(t, "worker.mjs", config);
  assert.deepEqual(await worker.result(), {
    type: "pullRequestContent", title: "Add the login form", body: "## Summary\n- Adds the form\n\n## Testing\n- Not run",
  });
  await worker.close(0);
  assert.equal(requests.length, 1);
  const { body } = requests[0];
  assert.equal(body.model, "pr-model");
  assert.equal(body.tools, undefined);
  assert.match(body.messages.find(({ role }) => role === "system").content, /source control change request content/);
  assert.match(body.messages.find(({ role }) => role === "user").content, /Head branch: feature\/login/);

  const rejected = start(t, "worker.mjs", config, undefined, { ...range, diffPatch: "+fixture-key" });
  assert.deepEqual(await rejected.result(), {
    type: "fatal", error: "The pull request changes contain the configured API key.",
  });
  await rejected.close(1);
  assert.equal(requests.length, 1);
});

test("the native worker asks Codex for the structured title and body", { timeout: 15_000 }, async (t) => {
  const root = mkdtempSync(join(tmpdir(), "tncode-pr-content-codex-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const codex = join(root, "codex");
  writeFileSync(codex, `#!${process.execPath}
const assert = require("node:assert/strict");
const { readFileSync, writeFileSync } = require("node:fs");
const args = process.argv.slice(2);
assert.equal(args[0], "exec");
assert.equal(args[args.indexOf("--model") + 1], "fixture-codex");
const schema = JSON.parse(readFileSync(args[args.indexOf("--output-schema") + 1]));
assert.deepEqual(schema.required, ["title", "body"]);
const input = readFileSync(0, "utf8");
assert(input.includes("Head branch: feature/login"));
writeFileSync(args[args.indexOf("--output-last-message") + 1], ${JSON.stringify(JSON.stringify(answer))});
`, { mode: 0o700 });
  const worker = start(t, "agent-worker.mjs", { provider: "codex", model: "fixture-codex" }, { binaryPath: codex });
  assert.deepEqual(await worker.result(), {
    type: "pullRequestContent", title: "Add the login form", body: "## Summary\n- Adds the form\n\n## Testing\n- Not run",
  });
  await worker.close(0);
});
