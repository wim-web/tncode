import { readFile } from "node:fs/promises";
import { dirname } from "node:path";

/** T3 Code's PI_COMPACT_SLASH_COMMAND: Pi's RPC command list leaves out its TUI builtins, so the app adds /compact. */
export const compactCommand = {
  name: "compact",
  description: "Summarize the conversation and reduce context usage",
  source: "builtin",
};

/** T3 Code's parsePiCompactCommand. */
export function parseCompactCommand(text) {
  if (typeof text !== "string") return null;
  const trimmed = text.trim();
  if (trimmed === "/compact") return {};
  if (!trimmed.startsWith("/compact")) return null;
  const rest = trimmed.slice("/compact".length);
  if (!/^\s/.test(rest)) return null;
  const customInstructions = rest.trim();
  return customInstructions ? { customInstructions } : {};
}

/** Pi RPC's get_commands: extension commands, prompt templates, then skills. */
export function sessionCommands(session) {
  const text = (value) => typeof value === "string" ? value : undefined;
  return [
    compactCommand,
    ...session.extensionRunner.getRegisteredCommands()
      .filter(({ invocationName }) => invocationName !== compactCommand.name)
      .map(({ invocationName, description }) => ({ name: invocationName, description: text(description), source: "extension" })),
    ...session.promptTemplates.map(({ name, description }) => ({ name, description: text(description), source: "prompt" })),
    ...session.resourceLoader.getSkills().skills.map(({ name, description, sourceInfo }) => ({
      name: `skill:${name}`, description: text(description), source: "skill", scope: text(sourceInfo?.scope),
    })),
  ].filter(({ name }) => typeof name === "string" && name.length > 0);
}

function stripFrontmatter(text) {
  if (!text.startsWith("---")) return text;
  const end = text.indexOf("\n---", 3);
  if (end === -1) return text;
  const after = text.indexOf("\n", end + 4);
  return after === -1 ? "" : text.slice(after + 1);
}

/** T3 Code's skill chips: `$name` anywhere in the message, with the skill's instructions appended. */
export async function expandSkillChips(text, skills) {
  if (typeof text !== "string" || !text.includes("$")) return { text, failed: [] };
  const native = /^\/skill:([^ ]+)(?: |$)/.exec(text)?.[1];
  const seen = new Set(native === undefined ? [] : [native]);
  const blocks = [];
  const failed = [];
  for (const match of text.matchAll(/(^|\s)\$([^\s]+)(?=\s|$)/g)) {
    const name = match[2];
    if (seen.has(name)) continue;
    const skill = skills.find((candidate) => candidate.name === name);
    if (!skill) continue;
    seen.add(name);
    try {
      const body = stripFrontmatter(await readFile(skill.filePath, "utf8")).trim();
      blocks.push(`<skill name="${name}" location="${skill.filePath}">\nReferences are relative to ${dirname(skill.filePath)}.\n\n${body}\n</skill>`);
    } catch {
      failed.push(skill);
    }
  }
  return { text: blocks.length ? text + "\n\n" + blocks.join("\n\n") : text, failed };
}

/**
 * The extension tncode loads with the user's own: it expands skill chips and, like T3 Code, says on a session's
 * first turn when Pi skipped the folder's project resources because the folder is not trusted. `--no-approve` in the
 * Launch arguments turns them off on purpose, so it stays quiet then.
 */
export function createTncodeExtension({ emit, skills, quietUntrusted = false }) {
  return (pi) => {
    let trustChecked = false;
    pi.on("before_agent_start", (_event, ctx) => {
      if (trustChecked) return;
      trustChecked = true;
      if (!ctx.isProjectTrusted() && !quietUntrusted) emit({ type: "notice", level: "warning", code: "projectUntrusted", text: ctx.cwd });
    });
    pi.on("input", async (event) => {
      const { text, failed } = await expandSkillChips(event.text, skills());
      for (const skill of failed) {
        emit({ type: "notice", level: "error", code: "skillUnreadable", text: skill.filePath });
      }
      if (text === event.text) return;
      return { action: "transform", text, images: event.images };
    });
  };
}
