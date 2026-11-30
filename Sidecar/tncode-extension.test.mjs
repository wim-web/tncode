import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createTncodeExtension, expandSkillChips, parseCompactCommand, sessionCommands } from "./tncode-extension.mjs";

test("/compact parses like T3 Code's Pi command", () => {
  assert.deepEqual(parseCompactCommand("/compact"), {});
  assert.deepEqual(parseCompactCommand("  /compact  "), {});
  assert.deepEqual(parseCompactCommand("/compact keep the API notes"), { customInstructions: "keep the API notes" });
  assert.equal(parseCompactCommand("/compacting"), null);
  assert.equal(parseCompactCommand("please /compact"), null);
});

test("the command list follows Pi's get_commands with /compact first", () => {
  const commands = sessionCommands({
    extensionRunner: { getRegisteredCommands: () => [
      { invocationName: "deploy", description: "Deploy the app" }, { invocationName: "compact", description: "dup" },
    ] },
    promptTemplates: [{ name: "review", description: "Review the diff" }],
    resourceLoader: { getSkills: () => ({ skills: [
      { name: "pdf", description: "Read PDFs", sourceInfo: { scope: "user" } },
    ] }) },
  });
  assert.deepEqual(commands, [
    { name: "compact", description: "Summarize the conversation and reduce context usage", source: "builtin" },
    { name: "deploy", description: "Deploy the app", source: "extension" },
    { name: "review", description: "Review the diff", source: "prompt" },
    { name: "skill:pdf", description: "Read PDFs", source: "skill", scope: "user" },
  ]);
});

test("$skill chips append each skill once, like T3 Code", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "tncode-skills-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const file = join(root, "SKILL.md");
  writeFileSync(file, "---\nname: pdf\ndescription: Read PDFs\n---\nUse pdftotext.\n");
  const skills = [{ name: "pdf", filePath: file }, { name: "gone", filePath: join(root, "missing.md") }];

  assert.deepEqual(await expandSkillChips("no chips", skills), { text: "no chips", failed: [] });
  assert.deepEqual(await expandSkillChips("costs $5 and $unknown", skills), { text: "costs $5 and $unknown", failed: [] });
  const expanded = await expandSkillChips("Read $pdf then $pdf again", skills);
  assert.equal(expanded.text, `Read $pdf then $pdf again\n\n<skill name="pdf" location="${file}">\n` +
    `References are relative to ${root}.\n\nUse pdftotext.\n</skill>`);
  assert.equal((await expandSkillChips("/skill:pdf with $pdf", skills)).text, "/skill:pdf with $pdf");
  assert.deepEqual((await expandSkillChips("$gone", skills)).failed, [skills[1]]);
});

test("the tncode extension reports an untrusted folder once", async () => {
  const handlers = {};
  const events = [];
  createTncodeExtension({ emit: (event) => events.push(event), skills: () => [] })({
    on: (name, handler) => { handlers[name] = handler; },
  });
  const ctx = { isProjectTrusted: () => false, cwd: "/repo" };
  handlers.before_agent_start({}, ctx);
  handlers.before_agent_start({}, ctx);
  assert.deepEqual(events, [{ type: "notice", level: "warning", code: "projectUntrusted", text: "/repo" }]);
  assert.equal(await handlers.input({ text: "plain" }), undefined);
});
