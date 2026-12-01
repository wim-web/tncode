import { existsSync, readdirSync, readFileSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { parse } from "yaml";
import { mentionRange, skillMentionPattern } from "./skill-mentions.mjs";

// The skills Claude Code loads, read from its folders as T3 Code's ClaudeSkills.ts reads them, so the composer lists
// them before Claude Code starts: managed, the user's, the project's, --add-dir folders, then plugins.

const managedFolder = "/Library/Application Support/ClaudeCode";
const frontmatterPattern = /^---\r?\n([\s\S]*?)\r?\n---(?:\r?\n|$)/;
const uuidPattern = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
const overrideValues = ["on", "name-only", "user-invocable-only", "off"];

const isObject = (value) => typeof value === "object" && value !== null && !Array.isArray(value);
const nonEmpty = (value) => typeof value === "string" && value.length > 0;
const stringList = (value) => typeof value === "string" || (Array.isArray(value) && value.every((item) => typeof item === "string"));

function readText(path) {
  try {
    return readFileSync(path, "utf8");
  } catch {
    return undefined;
  }
}

function readJSON(path) {
  const text = readText(path);
  if (text === undefined) return undefined;
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
}

/** Claude's settings files allow comments and trailing commas. */
function readLenientJSON(path) {
  const text = readText(path);
  if (text === undefined) return undefined;
  const withoutComments = text.replace(/("(?:[^"\\]|\\.)*")|\/\/[^\r\n]*|\/\*[\s\S]*?\*\//g,
    (match, string) => string ? match : " ");
  const withoutTrailingCommas = withoutComments.replace(/("(?:[^"\\]|\\.)*")|,(\s*[}\]])/g,
    (match, string, bracket) => string ? match : bracket ?? "");
  try {
    return JSON.parse(withoutTrailingCommas);
  } catch {
    return undefined;
  }
}

function realPath(path) {
  try {
    return realpathSync(path);
  } catch {
    return undefined;
  }
}

function listFolder(path) {
  try {
    return readdirSync(path);
  } catch {
    return [];
  }
}

function expandHome(path, home) {
  return path === "~" ? home : path.startsWith("~/") ? join(home, path.slice(2)) : path;
}

/** Claude accepts YAML 1.1 booleans that YAML 1.2 leaves as strings or numbers. */
function frontmatterBoolean(value) {
  if (typeof value === "boolean") return value;
  if (typeof value === "number") return value === 1 ? true : value === 0 ? false : undefined;
  if (typeof value !== "string") return undefined;
  switch (value.trim().toLowerCase()) {
    case "true": case "yes": case "on": case "y": return true;
    case "false": case "no": case "off": case "n": return false;
    default: return undefined;
  }
}

/** A SKILL.md's frontmatter. Like Claude, an unquoted value with `: ` in it still reads. */
export function parseSkillFrontmatter(contents) {
  const match = frontmatterPattern.exec(contents);
  if (!match) return { kind: "missing" };
  const frontmatter = match[1] ?? "";
  let parsed;
  try {
    parsed = parse(frontmatter);
  } catch {
    const repaired = frontmatter.replace(/^([\w-]+:[ \t]*)([^\r\n]*)/gm, (line, prefix, value) => {
      const scalar = value.split(/[ \t]+#/)[0] ?? "";
      if (!/:[ \t]/.test(scalar) || /^(?:["'[\]{}|>&*!#%@`]|[-?:](?:[ \t]|$))/.test(scalar)) return line;
      return `${prefix}${JSON.stringify(scalar)}${value.slice(scalar.length)}`;
    });
    try {
      parsed = parse(repaired);
    } catch {
      return { kind: "malformed" };
    }
  }
  if (typeof parsed !== "object" || parsed === null) return { kind: "malformed" };
  const name = typeof parsed.name === "string" ? parsed.name.trim() : "";
  const description = typeof parsed.description === "string" ? parsed.description.trim() : "";
  return {
    kind: "parsed",
    ...(name && { name }),
    ...(description && { description }),
    ...(frontmatterBoolean(parsed["disable-model-invocation"]) === true && { userInvocationOnly: true }),
    ...(frontmatterBoolean(parsed["user-invocable"]) === false && { userInvocable: false }),
  };
}

function managedSettingsPaths(managed) {
  return managed ? [join(managed, "managed-settings.json")] : [];
}

/** Claude Code's settings files, lowest precedence first. */
function settingsPaths(configDir, cwd, repositoryRoot, managed) {
  const root = repositoryRoot !== undefined && repositoryRoot !== cwd ? repositoryRoot : undefined;
  return [
    join(configDir, "settings.json"),
    ...(cwd ? [join(cwd, ".claude", "settings.json"), join(cwd, ".claude", "settings.local.json")] : []),
    ...(root ? [join(root, ".claude", "settings.local.json")] : []),
    ...managedSettingsPaths(managed),
  ];
}

function findRepositoryRoot(cwd) {
  for (let current = resolve(cwd); ; current = dirname(current)) {
    if (existsSync(join(current, ".git"))) return current;
    if (dirname(current) === current) return undefined;
  }
}

/** The main checkout of a worktree, which Claude matches project plugins against. */
function findPluginRepositoryRoot(cwd) {
  const root = findRepositoryRoot(cwd);
  if (root === undefined) return undefined;
  const gitFile = (readText(join(root, ".git")) ?? "").trim();
  if (!gitFile.startsWith("gitdir:")) return root;
  const gitDirectory = resolve(root, gitFile.slice(7).trim());
  const commonFile = (readText(join(gitDirectory, "commondir")) ?? "").trim();
  const worktreeFile = (readText(join(gitDirectory, "gitdir")) ?? "").trim();
  if (!commonFile || !worktreeFile) return root;
  const commonDirectory = resolve(gitDirectory, commonFile);
  const backlink = realPath(resolve(gitDirectory, worktreeFile));
  const worktreeGit = realPath(join(root, ".git"));
  if (dirname(gitDirectory) !== join(commonDirectory, "worktrees") || backlink === undefined || backlink !== worktreeGit) {
    return root;
  }
  return basename(commonDirectory) === ".git" ? dirname(commonDirectory) : commonDirectory;
}

// The CLI drops every override in a file when one value is unknown, and the file's other settings with them.
function decodeSkillSettings(value) {
  if (!isObject(value)) return undefined;
  const { skillOverrides, enabledPlugins } = value;
  if (skillOverrides !== undefined &&
      (!isObject(skillOverrides) || !Object.values(skillOverrides).every((item) => overrideValues.includes(item)))) {
    return undefined;
  }
  if (enabledPlugins !== undefined && !isObject(enabledPlugins)) return undefined;
  return value;
}

function parseSkillOverride(value) {
  switch (value) {
    case "off": return { enabled: false, userInvocationOnly: false };
    case "user-invocable-only": return { enabled: true, userInvocationOnly: true };
    default: return { enabled: true, userInvocationOnly: false };
  }
}

/** Claude compares plugin names case-insensitively. */
function pluginNameKey(name) {
  return name.normalize("NFC").toLowerCase();
}

function readSkillSettings(configDir, cwd, managed) {
  const overrides = new Map();
  const enabledPlugins = new Map();
  const managedPluginNames = new Set();
  const managedPaths = new Set(managedSettingsPaths(managed));
  const projectSettings = cwd === undefined ? undefined : join(cwd, ".claude", "settings.json");
  let syncedPluginsHidden = false;
  const repositoryRoot = cwd === undefined ? undefined : findRepositoryRoot(cwd);
  for (const path of settingsPaths(configDir, cwd, repositoryRoot, managed)) {
    const settings = decodeSkillSettings(readLenientJSON(path));
    if (!settings) continue;
    for (const [name, value] of Object.entries(settings.skillOverrides ?? {})) overrides.set(name, parseSkillOverride(value));
    for (const [key, enabled] of Object.entries(settings.enabledPlugins ?? {})) {
      if (typeof enabled === "boolean") {
        enabledPlugins.set(key, enabled);
        if (managedPaths.has(path) && key.includes("@")) managedPluginNames.add(pluginNameKey(key.slice(0, key.indexOf("@"))));
      } else {
        enabledPlugins.delete(key);
      }
    }
    if (settings.syncClaudeAiPlugins === false && path !== projectSettings) syncedPluginsHidden = true;
  }
  return { overrides, enabledPlugins, managedPluginNames, syncedPluginsHidden };
}

function readPluginManifest(pluginPath) {
  const manifest = readJSON(join(pluginPath, ".claude-plugin", "plugin.json"));
  if (!isObject(manifest)) return undefined;
  if (manifest.name !== undefined && !nonEmpty(manifest.name)) return undefined;
  if (manifest.skills !== undefined && !stringList(manifest.skills)) return undefined;
  return manifest;
}

function isInside(directory, candidate) {
  const path = relative(directory, candidate);
  return path !== ".." && !path.startsWith(`..${sep}`) && !isAbsolute(path);
}

/** Declared skill folders that exist inside the install, through links too, as Claude's loader requires. */
function containedSkillDirectories(installPath, declared) {
  const canonicalInstall = realPath(installPath);
  const directories = [];
  for (const path of declared) {
    const directory = resolve(installPath, path);
    if (!isInside(installPath, directory) || canonicalInstall === undefined) continue;
    const canonical = realPath(directory);
    if (canonical !== undefined && isInside(canonicalInstall, canonical)) directories.push(directory);
  }
  return directories;
}

function pluginSkillRoots(installPath, scope, prefix, manifest, entrySkills) {
  const defaultDirectory = join(installPath, "skills");
  const entryDirectories = entrySkills === undefined ? [] : containedSkillDirectories(installPath, entrySkills);
  if (entryDirectories.length) {
    return entryDirectories.map((directory) => ({
      directory: directory === installPath ? defaultDirectory : directory, scope, prefix,
    }));
  }
  const roots = [];
  const hasDefault = existsSync(defaultDirectory);
  if (hasDefault) roots.push({ directory: defaultDirectory, scope, prefix });
  const declared = manifest?.skills;
  if (declared === undefined && !hasDefault && existsSync(join(installPath, "SKILL.md"))) {
    roots.push({ directory: installPath, scope, prefix });
  }
  const declaredList = typeof declared === "string" ? [declared] : declared ?? [];
  for (const directory of containedSkillDirectories(installPath, declaredList)) roots.push({ directory, scope, prefix });
  return roots;
}

/** The `<org>_<account>` folder Claude syncs the signed-in account's claude.ai plugins into. */
function syncedPluginBucket({ customConfig, configDir, env, home }) {
  const account = readJSON(customConfig ? join(configDir, ".claude.json") : join(home, ".claude.json"))?.oauthAccount;
  const oauthAccount = isObject(account) ? account : undefined;
  const organization = env.CLAUDE_CODE_ORGANIZATION_UUID ?? oauthAccount?.organizationUuid;
  const environmentAccount = env.CLAUDE_CODE_ACCOUNT_UUID;
  const accountID = oauthAccount !== undefined && !env.CLAUDE_CODE_OAUTH_TOKEN
    ? (typeof oauthAccount.accountUuid === "string" ? oauthAccount.accountUuid : undefined)
    : environmentAccount && uuidPattern.test(environmentAccount) ? environmentAccount : "unbound";
  if (typeof organization !== "string" || !organization || !accountID || !uuidPattern.test(organization) ||
      (accountID !== "unbound" && !uuidPattern.test(accountID))) {
    return undefined;
  }
  return `${organization.toLowerCase()}_${accountID.toLowerCase()}`;
}

/** A plugin folder itself, or else the plugins with a manifest directly inside it. */
function expandInlinePluginDirectory(directory) {
  for (const part of [join(".claude-plugin", "plugin.json"), "skills", "SKILL.md"]) {
    if (existsSync(join(directory, part))) return [directory];
  }
  return listFolder(directory).sort().map((child) => join(directory, child))
    .filter((child) => existsSync(join(child, ".claude-plugin", "plugin.json")));
}

/** Plugin folders Claude Code loads inline, from --plugin-dir and then CLAUDE_CODE_PLUGIN_DIRS. */
function inlinePluginSkillRoots({ pluginDirectories, environmentDirectories, cwd, home, enabledPlugins, managedPluginNames }) {
  const roots = [];
  const names = new Set();
  const seen = new Set();
  const directories = [
    ...pluginDirectories.filter((directory) => directory && (cwd || isAbsolute(directory)))
      .map((directory) => resolve(cwd ?? ".", directory)),
    ...(environmentDirectories ?? "").split(":").map((entry) => expandHome(entry.trim(), home))
      .filter((directory) => directory && isAbsolute(directory)).map((directory) => resolve(directory)),
  ];
  for (const directory of directories) {
    for (const installPath of expandInlinePluginDirectory(directory)) {
      if (seen.has(installPath)) continue;
      seen.add(installPath);
      const manifest = readPluginManifest(installPath);
      const prefix = manifest?.name ?? basename(installPath);
      const setting = enabledPlugins.get(`${prefix}@inline`);
      if (setting === false || (setting === undefined && manifest?.defaultEnabled === false)) continue;
      if (managedPluginNames.has(pluginNameKey(prefix))) continue;
      names.add(pluginNameKey(prefix));
      roots.push(...pluginSkillRoots(installPath, "user", prefix, manifest));
    }
  }
  return { roots, names };
}

function installedPluginRecord(value) {
  if (!isObject(value) || !["user", "project", "local", "managed"].includes(value.scope) || !nonEmpty(value.installPath)) {
    return undefined;
  }
  if (value.projectPath !== undefined && !nonEmpty(value.projectPath)) return undefined;
  return value;
}

/** Installed and synced plugins that are on for this folder. */
function pluginRoots({ configDir, cwd, home, env, enabledPlugins, inlineNames, syncedBucket }) {
  const cacheDir = env.CLAUDE_CODE_PLUGIN_CACHE_DIR;
  const pluginsPath = cacheDir ? resolve(cwd ?? ".", expandHome(cacheDir, home)) : join(configDir, "plugins");
  const installed = readJSON(join(pluginsPath, "installed_plugins.json"));
  const installedPlugins = isObject(installed?.plugins) &&
    Object.values(installed.plugins).every(Array.isArray) ? installed.plugins : {};
  const roots = [];
  const claimed = new Set(inlineNames);
  const workspace = cwd === undefined ? undefined : realPath(cwd) ?? resolve(cwd);
  const projectRoots = new Map();
  const repositoryRoot = workspace === undefined ? undefined : findPluginRepositoryRoot(workspace);
  const known = readJSON(join(pluginsPath, "known_marketplaces.json"));
  const marketplaces = isObject(known) ? known : {};
  const marketplaceEntries = new Map();
  const rootEntrySkills = (marketplace, plugin) => {
    if (!marketplaceEntries.has(marketplace)) {
      const location = marketplaces[marketplace]?.installLocation;
      const manifest = nonEmpty(location) ? readJSON(join(location, ".claude-plugin", "marketplace.json")) : undefined;
      marketplaceEntries.set(marketplace, Array.isArray(manifest?.plugins) ? manifest.plugins : []);
    }
    const entry = marketplaceEntries.get(marketplace).find((candidate) => isObject(candidate) &&
      typeof candidate.name === "string" && "source" in candidate &&
      (candidate.skills === undefined || stringList(candidate.skills)) && candidate.name === plugin);
    if (entry?.skills === undefined || typeof entry.source !== "string" ||
        !entry.source.split(/[\\/]/).every((segment) => segment === "" || segment === ".")) {
      return undefined;
    }
    return typeof entry.skills === "string" ? [entry.skills] : entry.skills;
  };
  for (const [key, entries] of Object.entries(installedPlugins).sort(([left], [right]) => (left < right ? -1 : left > right ? 1 : 0))) {
    if (enabledPlugins.get(key) !== true) continue;
    const applicable = entries.map(installedPluginRecord).filter(Boolean).filter((record) => {
      if (record.scope === "user" || record.scope === "managed") return true;
      if (record.projectPath === undefined || workspace === undefined) return false;
      const projectPath = resolve(record.projectPath);
      if (projectPath === workspace) return true;
      if (repositoryRoot === undefined) return false;
      if (!projectRoots.has(projectPath)) projectRoots.set(projectPath, findPluginRepositoryRoot(projectPath));
      return projectRoots.get(projectPath) === repositoryRoot;
    });
    const existing = applicable.find((record) => existsSync(resolve(cwd ?? ".", record.installPath)));
    const install = existing ?? applicable[0];
    if (!install) continue;
    const scope = install.scope === "user" || install.scope === "managed" ? "user" : "project";
    const installPath = resolve(cwd ?? ".", install.installPath);
    const manifest = readPluginManifest(installPath);
    const prefix = manifest?.name ?? key.split("@")[0];
    if (!prefix || inlineNames.has(pluginNameKey(prefix))) continue;
    if (existing) claimed.add(pluginNameKey(prefix));
    const separator = key.lastIndexOf("@");
    const entrySkills = separator > 0 ? rootEntrySkills(key.slice(separator + 1), key.slice(0, separator)) : undefined;
    roots.push(...pluginSkillRoots(installPath, scope, prefix, manifest, entrySkills));
  }
  if (syncedBucket === undefined) return roots;
  const syncedPath = join(configDir, "plugins", "synced");
  const bucketPath = join(syncedPath, syncedBucket);
  const disabledSynced = new Set([...enabledPlugins].flatMap(([key, enabled]) =>
    !enabled && key.endsWith("@synced") ? [pluginNameKey(key.slice(0, -7))] : []));
  if (!existsSync(join(syncedPath, `.bucket-${syncedBucket}`))) return roots;
  const synced = readJSON(join(bucketPath, "manifest.json"));
  for (const row of Array.isArray(synced?.plugins) ? synced.plugins : []) {
    if (!isObject(row) || typeof row.pluginId !== "string" || typeof row.name !== "string" ||
        (row.generation !== undefined && typeof row.generation !== "number")) {
      continue;
    }
    const directoryName = syncedPluginDirectoryName(row.name);
    if (!directoryName || directoryName.startsWith(".")) continue;
    const generation = row.generation;
    const pluginPath = join(bucketPath, generation !== undefined && Number.isInteger(generation) && generation >= 2
      ? `${directoryName}~g${generation}` : directoryName);
    const manifest = readPluginManifest(pluginPath);
    const prefix = manifest?.name ?? directoryName;
    const nameKey = pluginNameKey(prefix);
    if (claimed.has(nameKey) || disabledSynced.has(nameKey)) continue;
    claimed.add(nameKey);
    roots.push(...pluginSkillRoots(pluginPath, "user", prefix, manifest));
  }
  return roots;
}

/** Claude's folder for a synced plugin: reserved characters become `_`, trailing dots and spaces go. */
function syncedPluginDirectoryName(name) {
  const replaced = name.replace(/[<>:"|?*\\/]/g, "_");
  let end = replaced.length;
  while (end > 0 && (replaced[end - 1] === "." || replaced[end - 1] === " ")) end -= 1;
  return replaced.slice(0, end);
}

/** The folder Claude Code keeps its settings in: the instance's Claude home, CLAUDE_CONFIG_DIR, or ~/.claude. */
export function claudeConfigDirectory({ home: customHome, cwd, env, userHome }) {
  if (customHome?.trim()) return resolve(expandHome(customHome.trim(), userHome));
  const inherited = env.CLAUDE_CONFIG_DIR?.trim() ?? "";
  if (inherited) return cwd ? resolve(cwd, inherited) : resolve(inherited);
  return join(userHome, ".claude");
}

/** CLAUDE_CODE_PLUGIN_DIRS from the `env` of Claude's user and managed settings; later files win. */
function settingsPluginDirectories(configDir, managed) {
  let value;
  for (const path of settingsPaths(configDir, undefined, undefined, managed)) {
    const settings = readLenientJSON(path);
    const env = isObject(settings) && isObject(settings.env) ? settings.env : undefined;
    if (env && "CLAUDE_CODE_PLUGIN_DIRS" in env && typeof env.CLAUDE_CODE_PLUGIN_DIRS === "string") {
      value = env.CLAUDE_CODE_PLUGIN_DIRS;
    }
  }
  return value;
}

/**
 * Every skill Claude Code would load for `cwd`, sorted by name. The first of two with one name wins: managed, then the
 * user's, the project's, --add-dir folders', then plugins'. `addDirectories` and `pluginDirectories` are the Launch
 * arguments' --add-dir and --plugin-dir folders, resolved.
 */
export function discoverClaudeSkills({
  cwd, home, env = process.env, userHome = env.HOME || homedir(), addDirectories = [], pluginDirectories = [],
  managed = managedFolder,
} = {}) {
  const configDir = claudeConfigDirectory({ home, cwd, env, userHome });
  const { overrides, enabledPlugins, managedPluginNames, syncedPluginsHidden } = readSkillSettings(configDir, cwd, managed);
  const syncedBucket = !syncedPluginsHidden && existsSync(join(configDir, "plugins", "synced"))
    ? syncedPluginBucket({ customConfig: Boolean(home?.trim() || env.CLAUDE_CONFIG_DIR?.trim()), configDir, env, home: userHome })
    : undefined;
  const inline = inlinePluginSkillRoots({
    pluginDirectories,
    environmentDirectories: settingsPluginDirectories(configDir, managed) ?? env.CLAUDE_CODE_PLUGIN_DIRS,
    cwd, home: userHome, enabledPlugins, managedPluginNames,
  });
  const roots = [
    ...(managed ? [{ directory: join(managed, ".claude", "skills"), scope: "user" }] : []),
    { directory: join(configDir, "skills"), scope: "user" },
    ...(cwd ? [{ directory: join(cwd, ".claude", "skills"), scope: "project" }] : []),
    ...addDirectories.filter((directory) => directory && (cwd || isAbsolute(directory)))
      .map((directory) => ({ directory: join(resolve(cwd ?? ".", directory), ".claude", "skills"), scope: "project" })),
    ...inline.roots,
    ...pluginRoots({ configDir, cwd, home: userHome, env, enabledPlugins, inlineNames: inline.names, syncedBucket }),
  ];
  const skills = new Map();
  for (const root of roots) {
    const single = root.prefix !== undefined && existsSync(join(root.directory, "SKILL.md"));
    const entries = single ? [basename(root.directory)] : listFolder(root.directory);
    for (const entry of [...entries].sort()) {
      const path = single ? join(root.directory, "SKILL.md") : join(root.directory, entry, "SKILL.md");
      const contents = readText(path);
      if (contents === undefined) continue;
      const frontmatter = parseSkillFrontmatter(contents);
      if (frontmatter.kind === "malformed") continue;
      if (!entry.trim()) continue;
      let name = entry.trim();
      if (root.prefix) {
        const declared = single && frontmatter.kind === "parsed" ? frontmatter.name : "";
        const unprefixed = declared?.startsWith(`${root.prefix}:`) ? declared.slice(root.prefix.length + 1) : declared;
        name = `${root.prefix}:${(unprefixed || entry).replace(/[^a-zA-Z0-9_-]/g, "-")}`;
        const [mention] = `$${name}`.matchAll(skillMentionPattern);
        if (mention?.[2] !== name) continue;
      }
      if (skills.has(name)) continue;
      const override = root.prefix ? undefined : overrides.get(name);
      const userInvocationOnly = (frontmatter.kind === "parsed" && frontmatter.userInvocationOnly === true) ||
        override?.userInvocationOnly === true;
      skills.set(name, {
        name,
        path,
        enabled: override?.enabled ?? true,
        scope: root.scope,
        ...(frontmatter.kind === "parsed" && frontmatter.description && { description: frontmatter.description }),
        ...(userInvocationOnly && { userInvocationOnly: true }),
        ...(frontmatter.kind === "parsed" && frontmatter.userInvocable === false && { userInvocable: false }),
      });
    }
  }
  return [...skills.values()].sort((left, right) => left.name.localeCompare(right.name));
}

/** The skills a user can call: on, and not hidden from the user. */
export function userInvocableSkills(skills) {
  return skills.filter((skill) => skill.enabled && skill.userInvocable !== false);
}

/**
 * T3 Code's ClaudeSkillDispatch.ts. Claude expands one skill per message, and only when `/name` starts a text block,
 * so the last `$name` the user typed becomes that block with the rest of the message as its arguments; earlier ones
 * become `/name` in the text before it. A skill Claude may not run on its own gets a pointer to its file once.
 * Returns undefined when the message names no skill.
 */
export function planClaudeSkillDispatch(prompt, skills, range) {
  const { from, to } = mentionRange(range, prompt);
  const mentions = [...prompt.matchAll(skillMentionPattern)].flatMap((match) => {
    const name = match[2] ?? "";
    const skill = skills.get(name);
    const start = match.index + (match[1]?.length ?? 0);
    const end = match.index + match[0].length;
    return skill && start >= from && end <= to ? [{ name, skill, start, end }] : [];
  });
  const last = mentions.at(-1);
  if (!last) return undefined;
  const annotated = new Set([last.name]);
  let withSlashes = "";
  let cursor = 0;
  for (const mention of mentions) {
    withSlashes += `${prompt.slice(cursor, mention.start)}/${mention.name}`;
    if (mention.skill.userInvocationOnly === true && !annotated.has(mention.name)) {
      withSlashes += ` [The user invoked this skill. Follow the instructions at: ${mention.skill.path}]`;
      annotated.add(mention.name);
    }
    cursor = mention.end;
  }
  withSlashes = `${withSlashes}${prompt.slice(cursor)}`.trimEnd();
  return {
    leadingText: prompt.slice(0, last.start).trim().length > 0 ? withSlashes : undefined,
    commandText: `/${last.name}${prompt.slice(last.end)}`.trimEnd(),
  };
}
