import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { credentials, resets } from "./fixtures/limits-upstream.mjs";

const secrets = Object.values(credentials).flatMap(({ access, refresh }) => [access, refresh]);

function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), "pi-limits-"));
  const loginDir = join(root, "login");
  const authPath = join(loginDir, "auth.json");
  const log = join(root, "requests");
  mkdirSync(loginDir, { mode: 0o700 });
  t.after(() => rmSync(root, { recursive: true, force: true }));

  async function run(request) {
    const child = spawn(process.execPath, [
      "--import", join(import.meta.dirname, "fixtures", "limits-upstream.mjs"),
      join(import.meta.dirname, "limits.mjs"),
    ], {
      cwd: root,
      env: {
        PATH: "/usr/bin:/bin", HOME: root, TMPDIR: root, PI_CODING_AGENT_DIR: join(root, "agent"),
        TNCODE_LOGIN_DIR: loginDir, TNCODE_LIMITS_FIXTURE_LOG: log, PI_OFFLINE: "1", PI_TELEMETRY: "0",
      },
      timeout: 10_000,
    });
    let stdout = "";
    let stderr = "";
    child.stdout.setEncoding("utf8").on("data", (text) => { stdout += text; });
    child.stderr.setEncoding("utf8").on("data", (text) => { stderr += text; });
    child.stdin.end(JSON.stringify(request) + "\n");
    const [code, signal] = await once(child, "close");
    assert.equal(signal, null);
    assert.equal(code, 0, stderr);
    for (const secret of secrets) {
      assert(!stdout.includes(secret), "Credential in limits output");
      assert(!stderr.includes(secret), "Credential in limits errors");
    }
    const events = stdout.trim().split("\n").map((line) => JSON.parse(line));
    assert.equal(events.at(-1).type, "done");
    return events;
  }

  return {
    authPath,
    run,
    auth(entries) { writeFileSync(authPath, JSON.stringify(entries), { mode: 0o600 }); },
    saved() { return JSON.parse(readFileSync(authPath, "utf8")); },
    requests() { return existsSync(log) ? readFileSync(log, "utf8").trim().split("\n").sort() : []; },
  };
}

function byProvider(events) {
  return Object.fromEntries(events.filter(({ type }) => type === "limits").map(({ type, provider, ...rest }) => [provider, rest]));
}

test("reads each saved sign-in's windows and refreshes an expired Claude login for Pi", async (t) => {
  const limits = fixture(t);
  limits.auth({ anthropic: credentials.claudeExpired, "openai-codex": credentials.codex, "github-copilot": credentials.copilot,
    other: { type: "api_key", key: "kept" } });
  const started = Date.now();
  const results = byProvider(await limits.run({ type: "limits", providers: ["anthropic", "openai-codex", "github-copilot"] }));

  assert.deepEqual(results.anthropic, { windows: [
    { id: "five_hour", kind: "session", usedPercent: 28.4, resetsAt: new Date(resets.claudeSession).toISOString(), windowMinutes: 300 },
    { id: "seven_day", kind: "weekly", usedPercent: 59, resetsAt: resets.claudeWeek, windowMinutes: 10_080 },
    { id: "seven_day_opus", kind: "weekly", usedPercent: 12, resetsAt: resets.claudeWeek, windowMinutes: 10_080, model: "Opus" },
  ] });

  const [session, week] = results["openai-codex"].windows;
  assert.equal(results["openai-codex"].plan, "pro");
  assert.deepEqual({ ...session, resetsAt: undefined }, { id: "primary", kind: "session", usedPercent: 3, resetsAt: undefined, windowMinutes: 300 });
  const sessionReset = Date.parse(session.resetsAt) - started;
  assert(sessionReset >= 7_190_000 && sessionReset <= 7_210_000 + (Date.now() - started), "Reset after seconds counts from now");
  assert.deepEqual(week, { id: "secondary", kind: "weekly", usedPercent: 38,
    resetsAt: new Date(resets.codexWeek * 1000).toISOString(), windowMinutes: 10_080 });

  assert.deepEqual(results["github-copilot"], { plan: "individual", windows: [
    { id: "premium", kind: "monthly", usedPercent: 24.5, resetsAt: new Date(resets.copilot).toISOString() },
  ] });

  const saved = limits.saved();
  assert.equal(saved.anthropic.access, credentials.claudeRotated.access);
  assert.equal(saved.anthropic.refresh, credentials.claudeRotated.refresh);
  assert(saved.anthropic.expires > Date.now());
  assert.deepEqual(saved["openai-codex"], credentials.codex);
  assert.deepEqual(saved["github-copilot"], credentials.copilot, "Copilot's session token is not refreshed for limits");
  assert.deepEqual(saved.other, { type: "api_key", key: "kept" });
  assert.deepEqual(limits.requests(), ["claude", "claude-refresh", "codex", "copilot"]);
});

test("asks to sign in again when a provider rejects the saved login, without touching other accounts", async (t) => {
  const limits = fixture(t);
  limits.auth({ anthropic: credentials.claudeRevoked, "openai-codex": credentials.codexRejected });
  const results = byProvider(await limits.run({ type: "limits", providers: ["anthropic", "openai-codex", "github-copilot", "unknown"] }));
  assert.deepEqual(results, {
    anthropic: { error: "sign_in_again" },
    "openai-codex": { error: "sign_in_again" },
    "github-copilot": { error: "signed_out" },
    unknown: { error: "unavailable" },
  });
  assert.deepEqual(limits.saved(), { anthropic: credentials.claudeRevoked, "openai-codex": credentials.codexRejected });
  assert.deepEqual(limits.requests(), ["claude-refresh", "codex"]);
});

test("keeps away from an endpoint that answered 429 until its Retry-After has passed", async (t) => {
  const limits = fixture(t);
  limits.auth({ anthropic: credentials.claudeLimited, "openai-codex": credentials.codex });
  const providers = ["anthropic", "openai-codex"];
  const first = byProvider(await limits.run({ type: "limits", providers }));
  assert.deepEqual(first.anthropic, { error: "rate_limited", retryAfter: 120 });
  assert.equal(first["openai-codex"].plan, "pro");
  const second = byProvider(await limits.run({ type: "limits", providers }));
  assert.equal(second.anthropic.error, "rate_limited");
  assert(second.anthropic.retryAfter > 100 && second.anthropic.retryAfter <= 120, "The wait counts down");
  assert.equal(second["openai-codex"].plan, "pro");
  assert.deepEqual(limits.requests(), ["claude", "codex", "codex"]);
});

test("reports every provider as signed out without a saved login file, and rejects other requests", async (t) => {
  const limits = fixture(t);
  assert.deepEqual(await limits.run({ type: "limits", providers: ["anthropic", "openai-codex"] }), [
    { type: "limits", provider: "anthropic", error: "signed_out" },
    { type: "limits", provider: "openai-codex", error: "signed_out" },
    { type: "done" },
  ]);
  assert(!existsSync(limits.authPath), "Reading limits created the saved login file");
  assert.deepEqual(await limits.run({ type: "login", provider: "anthropic" }), [{ type: "done", error: "invalid_request" }]);
  assert.deepEqual(limits.requests(), []);
});
