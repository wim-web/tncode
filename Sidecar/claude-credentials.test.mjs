import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { claudeKeychainService, parseClaudeCredential, readClaudeCredential } from "./claude-credentials.mjs";

const saved = (oauth) => JSON.stringify({ claudeAiOauth: oauth });

test("the keychain item is named after the config folder Claude Code was given", () => {
  assert.equal(claudeKeychainService({}), "Claude Code-credentials");
  // `printf %s /Users/me/.claude-work | shasum -a 256`
  assert.equal(claudeKeychainService({ CLAUDE_CONFIG_DIR: "/Users/me/.claude-work" }), "Claude Code-credentials-1e91dd84");
  assert.equal(claudeKeychainService({ CLAUDE_CONFIG_DIR: "/elsewhere", CLAUDE_SECURESTORAGE_CONFIG_DIR: "/Users/me/.claude-work" }),
    "Claude Code-credentials-1e91dd84");
  assert.equal(claudeKeychainService({ CLAUDE_CONFIG_DIR: "/Users/me/Café" }), "Claude Code-credentials-63a76eb4");
});

test("a saved sign-in reads as its access token, plan and scopes", () => {
  const oauth = { accessToken: "token", refreshToken: "refresh", expiresAt: 1_796_984_907_837,
    scopes: ["user:inference", "user:profile", 3], subscriptionType: "team", rateLimitTier: "default_claude_max_5x" };
  const expected = { access: "token", plan: "team", scopes: ["user:inference", "user:profile"] };
  assert.deepEqual(parseClaudeCredential(saved(oauth)), expected);
  assert.deepEqual(parseClaudeCredential(Buffer.from(saved(oauth)).toString("hex") + "\n"), expected);
  assert.deepEqual(parseClaudeCredential(saved({ accessToken: "token" })), { access: "token" });
  for (const text of [undefined, "", "{", saved({}), saved({ accessToken: "" }), saved({ accessToken: "a\nb" }),
    JSON.stringify({ accessToken: "token" })]) {
    assert.equal(parseClaudeCredential(text), undefined);
  }
});

test("the keychain comes first on macOS, then the folder's .credentials.json", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "tncode-claude-credentials-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const folder = join(root, "work");
  mkdirSync(folder);
  mkdirSync(join(root, ".claude"));
  writeFileSync(join(folder, ".credentials.json"), saved({ accessToken: "file" }));
  writeFileSync(join(root, ".claude", ".credentials.json"), saved({ accessToken: "default" }));
  const asked = [];
  const keychain = (answer) => async (service, account) => {
    asked.push([service, account]);
    return answer;
  };
  const env = { HOME: root, CLAUDE_CONFIG_DIR: folder };

  assert.deepEqual(await readClaudeCredential(env, { platform: "darwin", keychain: keychain(saved({ accessToken: "keychain" })),
    account: "me" }), { access: "keychain" });
  assert.deepEqual(asked, [[claudeKeychainService(env), "me"]]);
  assert.deepEqual(await readClaudeCredential(env, { platform: "darwin", keychain: keychain(undefined), account: "me" }),
    { access: "file" });
  assert.deepEqual(await readClaudeCredential({ HOME: root }, { platform: "linux", keychain: keychain(saved({ accessToken: "no" })) }),
    { access: "default" });
  assert.equal(asked.length, 2);
  assert.equal(await readClaudeCredential({ HOME: root, CLAUDE_CONFIG_DIR: join(root, "missing") }, { platform: "linux" }),
    undefined);
});
