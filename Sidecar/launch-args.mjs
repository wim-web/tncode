import { homedir } from "node:os";
import { isAbsolute, join, resolve } from "node:path";

const packageSources = ["npm:", "git:", "github:", "http:", "https:", "ssh:", "builtin:"];

/** The pi command's resolveCliPaths: a package source stays as it is, and a path is read from the thread's folder. */
function cliPath(value, cwd) {
  if (packageSources.some((prefix) => value.trim().startsWith(prefix))) return value;
  const path = value === "~" ? homedir() : value.startsWith("~/") ? join(homedir(), value.slice(2)) : value;
  return isAbsolute(path) ? resolve(path) : resolve(cwd, path);
}

function defined(object) {
  return Object.fromEntries(Object.entries(object).filter(([, value]) => value !== undefined));
}

/**
 * Settings → Providers → Launch arguments, read by Pi's own parser and turned into the options the pi command gives
 * its session. The app has already refused the ones tncode decides: the model, its effort and the session.
 */
export function piLaunchOptions(args, cwd, parseArgs) {
  if (!Array.isArray(args) || args.length === 0) {
    return { projectTrustOverride: undefined, resources: {}, tools: {}, extensionFlags: new Map() };
  }
  const parsed = parseArgs(args);
  const error = parsed.diagnostics.find(({ type }) => type === "error");
  if (error) throw new Error(`Pi launch arguments: ${error.message}`);
  if (parsed.messages.length > 0 || parsed.fileArgs.length > 0) {
    throw new Error("Pi launch arguments cannot include positional prompts.");
  }
  const paths = (values) => values?.map((value) => cliPath(value, cwd));
  return {
    projectTrustOverride: parsed.projectTrustOverride,
    resources: defined({
      additionalExtensionPaths: paths(parsed.extensions),
      additionalSkillPaths: paths(parsed.skills),
      additionalPromptTemplatePaths: paths(parsed.promptTemplates),
      additionalThemePaths: paths(parsed.themes),
      noExtensions: parsed.noExtensions,
      disabledBuiltinExtensions: parsed.noMcp ? ["mcp"] : undefined,
      noSkills: parsed.noSkills,
      noPromptTemplates: parsed.noPromptTemplates,
      noThemes: parsed.noThemes,
      noContextFiles: parsed.noContextFiles,
      systemPrompt: parsed.systemPrompt,
      appendSystemPrompt: parsed.appendSystemPrompt,
    }),
    tools: defined({
      noTools: parsed.noTools ? "all" : parsed.noBuiltinTools ? "builtin" : undefined,
      tools: parsed.tools,
      excludeTools: parsed.excludeTools,
    }),
    extensionFlags: parsed.unknownFlags,
  };
}

function toolNamePattern(pattern) {
  return new RegExp(`^${pattern.replace(/[.+?^${}()|[\]\\]/g, "\\$&").replaceAll("*", ".*")}$`);
}

export function piMcpToolOptions(options, mcpTools) {
  const legacyNames = mcpTools.map(({ name }) => {
    const [, server, tool] = name.split("__");
    const legacyServer = server === "tncode_visualize" ? "visualize" : "tncode";
    return { name, legacy: `mcp__${legacyServer}__${tool}` };
  });
  // Preserve saved selectors for tncode's renamed tools. Extensions can still use the old names.
  const expand = (selectors, allowModifiers) => selectors?.flatMap((selector) => {
    const modifier = allowModifiers ? selector.match(/^[+-]/)?.[0] ?? "" : "";
    const pattern = toolNamePattern(selector.slice(modifier.length));
    return [selector, ...legacyNames.flatMap(({ name, legacy }) =>
      pattern.test(legacy) && !pattern.test(name) ? [modifier + name] : [])];
  });
  return { ...options, ...defined({ tools: expand(options.tools, true), excludeTools: expand(options.excludeTools, false) }) };
}

export function piToolSearchAllowed({ tools, excludeTools, noTools }) {
  const matches = (pattern) => toolNamePattern(pattern).test("tool_search");
  if (excludeTools?.some(matches)) return false;
  if (tools && !tools.some((name) => /^[+-]/.test(name))) return tools.some(matches);
  const modifier = tools?.findLast((name) => name === "+tool_search" || name === "-tool_search");
  return modifier ? modifier === "+tool_search" : noTools !== "all";
}

/** The pi command's applyExtensionFlagValues: each flag goes to the extension that registered it. */
export function applyExtensionFlags(extensionsResult, flags) {
  if (!flags?.size) return;
  const registered = new Map();
  for (const extension of extensionsResult.extensions) {
    for (const [name, flag] of extension.flags) registered.set(name, flag.type);
  }
  const unknown = [];
  for (const [name, value] of flags) {
    const type = registered.get(name);
    if (!type) unknown.push(`--${name}`);
    else if (type === "boolean") extensionsResult.runtime.flagValues.set(name, true);
    else if (typeof value === "string") extensionsResult.runtime.flagValues.set(name, value);
    else throw new Error(`Pi launch arguments: Extension flag "--${name}" requires a value`);
  }
  if (unknown.length > 0) {
    throw new Error(`Pi launch arguments: Unknown option${unknown.length === 1 ? "" : "s"}: ${unknown.join(", ")}`);
  }
}
