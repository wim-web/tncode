import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import {
  discoverClaudeSkills, parseSkillFrontmatter, planClaudeSkillDispatch, userInvocableSkills,
} from "./claude-skills.mjs";

function fixture(t) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "tncode-claude-skills-")));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const home = join(root, "home");
  const repo = join(root, "repo");
  mkdirSync(join(home, ".claude"), { recursive: true });
  mkdirSync(join(repo, ".git"), { recursive: true });
  return { root, home, repo, managed: join(root, "managed") };
}

function write(path, text) {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, text);
}

function skill(folder, name, frontmatter = `description: ${name} skill`) {
  write(join(folder, name, "SKILL.md"), `---\n${frontmatter}\n---\nDo ${name}.\n`);
}

function json(path, value) {
  write(path, JSON.stringify(value));
}

const discover = ({ home, repo, managed }, options = {}) =>
  discoverClaudeSkills({ cwd: repo, env: { HOME: home }, userHome: home, managed, ...options });

const summary = (skills) => skills.map(({ name, scope, description, enabled, userInvocationOnly, userInvocable }) =>
  ({ name, scope, description, enabled, userInvocationOnly, userInvocable }));

test("frontmatter reads Claude's YAML 1.1 booleans and unquoted values with a colon", () => {
  assert.deepEqual(parseSkillFrontmatter("---\nname: review\ndescription: Review: every change\n" +
    "disable-model-invocation: yes\nuser-invocable: off\n---\nBody"),
  { kind: "parsed", name: "review", description: "Review: every change", userInvocationOnly: true, userInvocable: false });
  assert.deepEqual(parseSkillFrontmatter("Just text"), { kind: "missing" });
  assert.deepEqual(parseSkillFrontmatter("---\n[unclosed\n---\n"), { kind: "malformed" });
});

test("managed, personal, project and --add-dir skills: the first of one name wins", (t) => {
  const paths = fixture(t);
  const { home, repo, managed, root } = paths;
  skill(join(managed, ".claude", "skills"), "policy");
  skill(join(home, ".claude", "skills"), "deploy", "description: Personal deploy");
  skill(join(home, ".claude", "skills"), "manual", "description: Only by hand\ndisable-model-invocation: true");
  skill(join(home, ".claude", "skills"), "hidden", "description: Claude only\nuser-invocable: false");
  skill(join(home, ".claude", "skills"), "broken", "description: [unclosed");
  write(join(home, ".claude", "skills", "notes.md"), "not a skill");
  skill(join(repo, ".claude", "skills"), "deploy", "description: Project deploy");
  skill(join(repo, ".claude", "skills"), "lint", "name: other-name");
  skill(join(root, "extra", ".claude", "skills"), "extra");
  const skills = discover(paths, { addDirectories: [join(root, "extra")] });
  assert.deepEqual(summary(skills), [
    { name: "deploy", scope: "user", description: "Personal deploy", enabled: true },
    { name: "extra", scope: "project", description: "extra skill", enabled: true },
    { name: "hidden", scope: "user", description: "Claude only", enabled: true, userInvocable: false },
    { name: "lint", scope: "project", description: undefined, enabled: true },
    { name: "manual", scope: "user", description: "Only by hand", enabled: true, userInvocationOnly: true },
    { name: "policy", scope: "user", description: "policy skill", enabled: true },
  ].map((entry) => Object.fromEntries(Object.entries({
    userInvocationOnly: undefined, userInvocable: undefined, ...entry,
  }))));
  assert.equal(skills[0].path, join(home, ".claude", "skills", "deploy", "SKILL.md"));
  assert.deepEqual(userInvocableSkills(skills).map(({ name }) => name), ["deploy", "extra", "lint", "manual", "policy"]);
});

test("skillOverrides turn skills off or make them the user's only, unless one value is unknown", (t) => {
  const paths = fixture(t);
  const { home, repo } = paths;
  for (const name of ["a", "b", "c"]) skill(join(home, ".claude", "skills"), name);
  write(join(home, ".claude", "settings.json"),
    '{\n  // Claude allows comments\n  "skillOverrides": { "a": "off", "b": "user-invocable-only", },\n}');
  assert.deepEqual(discover(paths).map(({ name, enabled, userInvocationOnly }) => [name, enabled, userInvocationOnly]),
    [["a", false, undefined], ["b", true, true], ["c", true, undefined]]);
  // An unknown value drops the file's overrides, as Claude Code does.
  json(join(repo, ".claude", "settings.local.json"), { skillOverrides: { a: "on", c: "sometimes" } });
  assert.equal(discover(paths).find(({ name }) => name === "a").enabled, false);
  json(join(repo, ".claude", "settings.local.json"), { skillOverrides: { a: "on" } });
  assert.equal(discover(paths).find(({ name }) => name === "a").enabled, true);
});

test("enabled plugins add their skills under the plugin's name, for this project or the user", (t) => {
  const paths = fixture(t);
  const { home, repo, root } = paths;
  const cache = join(home, ".claude", "plugins", "cache");
  const tools = join(cache, "market", "tools", "1.0.0");
  json(join(tools, ".claude-plugin", "plugin.json"), { name: "tools" });
  skill(join(tools, "skills"), "fmt", "description: Format code");
  skill(join(tools, "skills"), "two words");
  const elsewhere = join(cache, "market", "elsewhere", "1.0.0");
  skill(join(elsewhere, "skills"), "other");
  const off = join(cache, "market", "off", "1.0.0");
  skill(join(off, "skills"), "nope");
  json(join(home, ".claude", "plugins", "installed_plugins.json"), {
    version: 2,
    plugins: {
      "tools@market": [{ scope: "user", installPath: tools }],
      "elsewhere@market": [{ scope: "project", projectPath: join(root, "another"), installPath: elsewhere }],
      "off@market": [{ scope: "user", installPath: off }],
    },
  });
  json(join(home, ".claude", "settings.json"),
    { enabledPlugins: { "tools@market": true, "elsewhere@market": true, "off@market": false } });
  assert.deepEqual(discover(paths).map(({ name, scope, description }) => [name, scope, description]), [
    ["tools:fmt", "user", "Format code"],
    ["tools:two-words", "user", "two words skill"],
  ]);

  // --plugin-dir loads a plugin inline; a single-skill plugin is named by its folder.
  const inline = join(root, "inline-plugin");
  write(join(inline, "SKILL.md"), "---\nname: inline-plugin:solo\ndescription: Solo\n---\n");
  assert.equal(discover(paths, { pluginDirectories: [inline], cwd: repo })
    .find(({ name }) => name.startsWith("inline-plugin"))?.name, "inline-plugin:solo");
});

test("claude.ai plugins synced for the signed-in account count as the user's", (t) => {
  const paths = fixture(t);
  const { home } = paths;
  const organization = "11111111-2222-3333-4444-555555555555";
  const account = "66666666-7777-8888-9999-aaaaaaaaaaaa";
  json(join(home, ".claude.json"), { oauthAccount: { organizationUuid: organization, accountUuid: account } });
  const synced = join(home, ".claude", "plugins", "synced");
  const bucket = join(synced, `${organization}_${account}`);
  write(join(synced, `.bucket-${organization}_${account}`), "");
  json(join(bucket, "manifest.json"), { plugins: [
    { pluginId: "p1", name: "team-tools", generation: 2 },
    // `$Team Tools:x` cannot be typed, so Claude leaves a name with a space out.
    { pluginId: "p3", name: "Team Tools" },
    { pluginId: "p2", name: "muted" },
  ] });
  skill(join(bucket, "team-tools~g2", "skills"), "triage", "description: Triage issues");
  skill(join(bucket, "Team Tools", "skills"), "spaced");
  skill(join(bucket, "muted", "skills"), "quiet");
  json(join(home, ".claude", "settings.json"), { enabledPlugins: { "muted@synced": false } });
  assert.deepEqual(discover(paths).map(({ name, scope }) => [name, scope]), [["team-tools:triage", "user"]]);
  json(join(home, ".claude", "settings.json"), { syncClaudeAiPlugins: false });
  assert.deepEqual(discover(paths), []);
});

test("the last skill the user typed runs as /name; earlier ones become /name in the text", () => {
  const skills = new Map([
    ["review", { name: "review", path: "/s/review/SKILL.md" }],
    ["manual", { name: "manual", path: "/s/manual/SKILL.md", userInvocationOnly: true }],
  ]);
  assert.deepEqual(planClaudeSkillDispatch("$review this change", skills), {
    leadingText: undefined, commandText: "/review this change",
  });
  assert.deepEqual(planClaudeSkillDispatch("First $manual then €review it", skills), {
    leadingText: "First /manual [The user invoked this skill. Follow the instructions at: /s/manual/SKILL.md] " +
      "then /review it",
    commandText: "/review it",
  });
  assert.equal(planClaudeSkillDispatch("Costs $5 and $unknown", skills), undefined);
  // A side chat's context before the user's words and attached text after them name no skill.
  const prompt = "Context $review\n\nplain words\n\nAttached $review";
  assert.equal(planClaudeSkillDispatch(prompt, skills, { from: 17, to: 28 }), undefined);
});
