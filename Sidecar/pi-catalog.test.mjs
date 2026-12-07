import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

async function catalog(t, request) {
  const root = mkdtempSync(join(tmpdir(), "pi-catalog-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const child = spawn(process.execPath, ["./pi-catalog.mjs"], {
    cwd: import.meta.dirname,
    env: { HOME: root, TMPDIR: root, PI_TELEMETRY: "0", PI_CODING_AGENT_DIR: join(root, "agent") },
    timeout: 10_000,
    killSignal: "SIGKILL",
  });
  let stdout = "";
  let stderr = "";
  child.stdout.setEncoding("utf8").on("data", (chunk) => { stdout += chunk; });
  child.stderr.setEncoding("utf8").on("data", (chunk) => { stderr += chunk; });
  child.stdin.end(JSON.stringify(request) + "\n");
  assert.deepEqual(await once(child, "close"), [0, null]);
  assert.equal(stderr, "");
  const lines = stdout.trim().split("\n");
  assert.equal(lines.length, 1);
  return JSON.parse(lines[0]);
}

test("The catalog lists every Pi provider with its sign-in, API key entry, default and models", async (t) => {
  const { type, providers, error } = await catalog(t, { type: "catalog" });
  assert.equal(type, "catalog");
  assert.equal(error, undefined);
  const byID = new Map(providers.map((provider) => [provider.id, provider]));
  assert(byID.size > 40);

  const zen = byID.get("opencode");
  assert.equal(zen.name, "OpenCode Zen");
  assert.equal(zen.oauth, undefined);
  assert.deepEqual(zen.apiKey, { name: "OpenCode API key", keyOnly: true });
  assert(zen.models.some(({ id }) => id === zen.defaultModel));

  // ChatGPT's sign-in has no API key; Amazon Bedrock asks Pi's own questions.
  const codex = byID.get("openai-codex");
  assert.equal(codex.oauth.name, "OpenAI (ChatGPT Plus/Pro)");
  assert.equal(codex.apiKey, undefined);
  assert.equal(codex.defaultModel, "gpt-6.2-sol");
  assert.deepEqual(codex.models.find(({ id }) => id === "gpt-6.2-sol").levels, ["low", "medium", "high", "xhigh", "max"]);
  assert.equal(byID.get("amazon-bedrock").apiKey.keyOnly, false);
  assert(byID.get("anthropic").oauth && byID.get("anthropic").apiKey.keyOnly);

  for (const provider of providers) {
    assert.match(provider.id, /^[a-z0-9][a-z0-9-]*$/);
    assert(provider.oauth || provider.apiKey, provider.id);
    for (const model of provider.models) {
      assert.equal(typeof model.id, "string");
      assert.equal(typeof model.name, "string");
    }
  }
});

test("The catalog refuses an unknown request", async (t) => {
  assert.deepEqual(await catalog(t, { type: "status" }), { type: "catalog", error: "invalid_request" });
});
