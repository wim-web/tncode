import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, copyFileSync, mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { expandHome, findAgent } from "./agent-exec.mjs";

// A fresh home outside any repository, with a launcher in libexec that prints the name it was started by.
function fakeHome(t) {
  const root = mkdtempSync(join(tmpdir(), "tncode-agent-exec-test-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(join(root, "bin"));
  mkdirSync(join(root, "libexec"));
  const launcher = join(root, "libexec", "launcher");
  writeFileSync(launcher, "#!/bin/sh\nbasename \"$0\"\n");
  chmodSync(launcher, 0o755);
  return { root, launcher, env: { HOME: root, PATH: "/usr/bin:/bin" } };
}

test("expandHome reads ~ and ~/ from the home folder and leaves other paths alone", () => {
  const env = { HOME: "/Users/someone" };
  assert.equal(expandHome("~", env), "/Users/someone");
  assert.equal(expandHome("~/.local/bin/claude", env), "/Users/someone/.local/bin/claude");
  assert.equal(expandHome("/opt/homebrew/bin/claude", env), "/opt/homebrew/bin/claude");
  assert.equal(expandHome("claude", env), "claude");
  assert.equal(expandHome("~other/bin/claude", env), "~other/bin/claude");
});

test("a Binary path starting with ~/ is found in the home folder", (t) => {
  const { root, launcher, env } = fakeHome(t);
  copyFileSync(launcher, join(root, "bin", "copilot"));
  chmodSync(join(root, "bin", "copilot"), 0o755);
  const { path } = findAgent("copilot", { binaryPath: "~/bin/copilot", env, cwd: root });
  assert.equal(path, join(root, "bin", "copilot"));
});

test("a launcher symlink starts by its own name, as a shell runs it, so it can pick and install the program", (t) => {
  const { root, env } = fakeHome(t);
  const link = join(root, "bin", "claude");
  symlinkSync("../libexec/launcher", link);
  const { path } = findAgent("claude", { binaryPath: link, env, cwd: root });
  assert.equal(path, link);
  assert.equal(spawnSync(path, { encoding: "utf8" }).stdout.trim(), "claude");
});

test("a named Claude account takes a native launcher but not a script that can set its own config folder", (t) => {
  const { root, launcher, env } = fakeHome(t);
  const native = join(root, "libexec", "native");
  copyFileSync("/usr/bin/true", native);
  chmodSync(native, 0o755);
  const link = join(root, "bin", "claude");
  symlinkSync("../libexec/native", link);
  assert.equal(findAgent("claude", { binaryPath: "~/bin/claude", env, cwd: root, namedClaude: true }).path, link);

  assert.throws(() => findAgent("claude", { binaryPath: launcher, env, cwd: root, namedClaude: true }),
    { code: "invalid_executable", message: "Choose a Claude Code executable installed by Anthropic for this account." });
});

test("a Binary path that names nothing runnable is reported as unavailable", (t) => {
  const { env, root } = fakeHome(t);
  assert.throws(() => findAgent("claude", { binaryPath: "~/bin/missing", env, cwd: root, label: "Claude Agent CLI" }),
    { code: "invalid_executable", message: "The configured Claude Agent CLI executable is unavailable." });
});
