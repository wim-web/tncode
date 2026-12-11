import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, dirname, join } from "node:path";
import { test } from "node:test";

const fakeClaude = `#!${process.execPath}
const { appendFileSync, readFileSync } = require("node:fs");
const { join } = require("node:path");
const { createInterface } = require("node:readline");
const { version, plan } = JSON.parse(readFileSync(join(process.env.CLAUDE_CONFIG_DIR, "account.json"), "utf8"));
const usingShellAccount = process.env.ANTHROPIC_API_KEY || process.env.CLAUDE_CODE_OAUTH_TOKEN ||
  process.env.ANTHROPIC_AUTH_TOKEN || process.env.CLAUDE_CODE_USE_BEDROCK;
if (process.argv.includes("--version")) {
  process.stdout.write(version + "\\n");
} else {
  appendFileSync(join(process.env.HOME, "starts"), process.env.CLAUDE_CONFIG_DIR + "\\n");
  createInterface({ input: process.stdin }).on("line", (line) => {
    const { request_id, request } = JSON.parse(line);
    if (request?.subtype !== "initialize") return;
    const response = { account: usingShellAccount ? { tokenSource: "none", apiKeySource: "ANTHROPIC_API_KEY" }
      : { tokenSource: "claude.ai", subscriptionType: plan }, models: [] };
    process.stdout.write(JSON.stringify({ type: "control_response", response: { subtype: "success", request_id, response } }) + "\\n");
  });
}
`;

// Claude's /usage endpoint for the accounts' saved sign-ins, loaded into agent-status.mjs.
const usageEndpoint = `
const used = { "Bearer work-token": 30, "Bearer personal-token": 75 };
globalThis.fetch = async (url, init) => {
  const usedPercent = used[init.headers.authorization];
  if (String(url) !== "https://api.anthropic.com/api/oauth/usage" || usedPercent === undefined) {
    return new Response("", { status: 401 });
  }
  return Response.json({ five_hour: { utilization: usedPercent } });
};
`;

test("Claude status and usage remain separate for simultaneous account checks", (t) => {
  const home = realpathSync(mkdtempSync(join(tmpdir(), "tncode-claude-status-")));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const npm = join(home, "node_modules", "@anthropic-ai", "claude-code");
  mkdirSync(npm, { recursive: true });
  const claude = join(npm, "cli.js");
  writeFileSync(claude, fakeClaude, { mode: 0o755 });
  const launcher = join(home, "claude");
  writeFileSync(launcher, '#!/bin/sh\nexport CLAUDE_CONFIG_DIR="$HOME/personal"\n' +
    'exec "$HOME/node_modules/@anthropic-ai/claude-code/cli.js" "$@"\n', { mode: 0o755 });

  const work = `claude:${randomUUID()}`;
  const personal = `claude:${randomUUID().toUpperCase()}`;
  const incomplete = `claude:${randomUUID()}`;
  const wrapper = `claude:${randomUUID()}`;
  const shellEnv = {
    ANTHROPIC_API_KEY: "shell-key", CLAUDE_CODE_OAUTH_TOKEN: "shell-oauth", ANTHROPIC_AUTH_TOKEN: "shell-bearer",
    ANTHROPIC_BASE_URL: "https://shell-gateway.example", CLAUDE_CODE_USE_BEDROCK: "1",
  };
  for (const [folder, details] of [
    ["work", { version: "2.1.310", plan: "pro" }],
    ["personal", { version: "2.1.332", plan: "max" }],
  ]) {
    mkdirSync(join(home, folder));
    writeFileSync(join(home, folder, "account.json"), JSON.stringify(details));
    // Where Claude Code keeps a sign-in outside the keychain.
    writeFileSync(join(home, folder, ".credentials.json"), JSON.stringify({ claudeAiOauth: {
      accessToken: `${folder}-token`, expiresAt: Date.now() + 3_600_000, scopes: ["user:inference", "user:profile"],
      subscriptionType: details.plan,
    } }));
  }
  const preload = join(home, "usage-endpoint.mjs");
  writeFileSync(preload, usageEndpoint);
  const starts = join(home, "starts");
  const request = (type) => {
    rmSync(starts, { force: true });
    const output = execFileSync(process.execPath, ["--import", preload, join(import.meta.dirname, "agent-status.mjs")], {
      env: { HOME: home, PATH: [dirname(process.execPath), "/usr/bin", "/bin"].join(delimiter),
        CLAUDE_CONFIG_DIR: join(home, "ignored"), ...shellEnv },
      input: JSON.stringify({ type, agents: [
        { provider: work, home: "~/work", binaryPath: claude },
        { provider: personal, home: "~/personal", binaryPath: claude },
        { provider: incomplete, home: "   ", binaryPath: claude },
        { provider: wrapper, home: "~/work", binaryPath: launcher },
        { provider: "claude", home: "~/work", binaryPath: launcher },
        { provider: `claude:${randomUUID()}\n`, home: "~/work", binaryPath: claude },
      ] }) + "\n",
      encoding: "utf8",
      timeout: 15_000,
    });
    const events = output.trim().split("\n").map(JSON.parse);
    assert.deepEqual(events.pop(), { type: "done" });
    assert.equal(events.length, 5);
    return new Map(events.map((event) => [event.provider, event]));
  };

  const statuses = request("status");
  for (const [provider, version, authLabel] of [
    [work, "2.1.310", "Claude Pro Subscription"], [personal, "2.1.332", "Claude Max Subscription"],
  ]) {
    const status = statuses.get(provider);
    assert.deepEqual(
      [status.type, status.version, status.executablePath, status.auth, status.authLabel, status.supportsLimits],
      ["agentStatus", version, claude, "authenticated", authLabel, true],
    );
    assert.ok(Object.keys(shellEnv).every((name) => status.signInUnsetEnv.includes(name)));
  }
  assert.match(statuses.get(incomplete).error, /CLAUDE_CONFIG_DIR/);
  assert.match(statuses.get(wrapper).error, /Choose a Claude Code executable/);
  assert.equal(statuses.get(wrapper).executablePath, undefined);
  const builtin = statuses.get("claude");
  assert.equal(builtin.version, "2.1.332");
  assert.equal(builtin.executablePath, launcher);
  assert.equal(builtin.authLabel, "Custom API endpoint");
  // The app reads limits only for accounts whose status supports them.
  assert.ok(!builtin.supportsLimits);
  assert.equal(builtin.signInUnsetEnv, undefined);

  const usage = request("limits");
  assert.ok(!existsSync(starts), "Reading limits with a saved sign-in started Claude Code");
  for (const [provider, plan, usedPercent] of [[work, "pro", 30], [personal, "max", 75]]) {
    assert.deepEqual(usage.get(provider), {
      type: "limits", provider, plan, windows: [{ id: "five_hour", kind: "session", usedPercent, windowMinutes: 300 }],
    });
  }
  for (const provider of [incomplete, wrapper]) {
    assert.deepEqual(usage.get(provider), { type: "limits", provider, error: "unavailable" });
  }
});
