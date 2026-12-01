import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { hasOtherAgentProjectSkills, otherAgentSkillDirs, withOtherAgentSkills } from "./agent-skills.mjs";

const { DefaultResourceLoader, loadSkillsFromDir, SettingsManager } = await import("@earendil-works/pi-coding-agent");

function skill(dir, name, description = `${name} skill`) {
  mkdirSync(join(dir, name), { recursive: true });
  writeFileSync(join(dir, name, "SKILL.md"), `---\nname: ${name}\ndescription: ${description}\n---\nDo ${name}.\n`);
}

function fixture(t) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "tncode-agent-skills-")));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const home = join(root, "home");
  const repo = join(home, "src", "repo");
  const cwd = join(repo, "app");
  mkdirSync(join(repo, ".git"), { recursive: true });
  mkdirSync(cwd, { recursive: true });
  mkdirSync(join(home, ".pi", "agent"), { recursive: true });
  // Pi finds ~/.agents/skills through HOME.
  const savedHome = process.env.HOME;
  process.env.HOME = home;
  t.after(() => { process.env.HOME = savedHome; });
  return { root, home, repo, cwd };
}

async function loadedSkills({ home, cwd }, projectTrusted) {
  const agentDir = join(home, ".pi", "agent");
  const settingsManager = SettingsManager.create(cwd, agentDir, { projectTrusted });
  const loader = new DefaultResourceLoader({
    cwd, agentDir, settingsManager, noExtensions: true,
    skillsOverride: (result) => withOtherAgentSkills(result, {
      cwd, home, projectTrusted: settingsManager.isProjectTrusted(), loadSkillsFromDir,
    }),
  });
  await loader.reload();
  return loader.getSkills().skills.map(({ name, description, sourceInfo }) => ({ name, description, scope: sourceInfo.scope }));
}

test("project folders stop at the Git root and leave out the home folder's own", (t) => {
  const { home, repo, cwd } = fixture(t);
  const dirs = otherAgentSkillDirs(cwd, home);
  assert.deepEqual(dirs.user, [join(home, ".claude", "skills"), join(home, ".codex", "skills")]);
  assert.deepEqual(dirs.project, [
    join(cwd, ".claude", "skills"), join(cwd, ".codex", "skills"),
    join(repo, ".claude", "skills"), join(repo, ".codex", "skills"),
  ]);
  assert.equal(hasOtherAgentProjectSkills(cwd, home), false);
  skill(join(home, ".claude", "skills"), "mine");
  assert.equal(hasOtherAgentProjectSkills(cwd, home), false);
  skill(join(repo, ".claude", "skills"), "deploy");
  assert.equal(hasOtherAgentProjectSkills(cwd, home), true);
});

test("Claude Code's and Codex's personal skills appear beside Pi's", async (t) => {
  const paths = fixture(t);
  const { home } = paths;
  skill(join(home, ".pi", "agent", "skills"), "pi-own");
  skill(join(home, ".claude", "skills"), "claude-own");
  skill(join(home, ".claude", "skills", "synced", "bucket"), "synced-own");
  skill(join(home, ".codex", "skills"), "codex-own");
  assert.deepEqual(await loadedSkills(paths, true), [
    { name: "pi-own", description: "pi-own skill", scope: "user" },
    { name: "claude-own", description: "claude-own skill", scope: "user" },
    { name: "synced-own", description: "synced-own skill", scope: "user" },
    { name: "codex-own", description: "codex-own skill", scope: "user" },
  ]);
});

test("project skills load only in a trusted folder and come before personal ones", async (t) => {
  const paths = fixture(t);
  const { home, repo } = paths;
  skill(join(repo, ".claude", "skills"), "deploy");
  skill(join(repo, ".codex", "skills"), "release");
  skill(join(home, ".codex", "skills"), "mine");
  assert.deepEqual(await loadedSkills(paths, false), [{ name: "mine", description: "mine skill", scope: "user" }]);
  assert.deepEqual(await loadedSkills(paths, true), [
    { name: "deploy", description: "deploy skill", scope: "project" },
    { name: "release", description: "release skill", scope: "project" },
    { name: "mine", description: "mine skill", scope: "user" },
  ]);
});

test("a skill Pi already has keeps Pi's copy, by name or through a link", async (t) => {
  const paths = fixture(t);
  const { home, repo } = paths;
  skill(join(home, ".pi", "agent", "skills"), "review", "Pi's review");
  skill(join(home, ".claude", "skills"), "review", "Claude's review");
  skill(join(repo, ".claude", "skills"), "dev-build");
  mkdirSync(join(repo, ".agents"), { recursive: true });
  symlinkSync("../.claude/skills", join(repo, ".agents", "skills"));
  assert.deepEqual(await loadedSkills(paths, true), [
    { name: "dev-build", description: "dev-build skill", scope: "project" },
    { name: "review", description: "Pi's review", scope: "user" },
  ]);
});
