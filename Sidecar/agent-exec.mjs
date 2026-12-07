import { spawn, spawnSync } from "node:child_process";
import { accessSync, closeSync, constants, existsSync, openSync, readdirSync, readSync, realpathSync, statSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, delimiter, dirname, isAbsolute, join, relative, resolve, sep } from "node:path";

// Finding and starting an agent's own program (codex, claude, copilot), as T3 Code runs each provider's CLI.

export class AgentError extends Error {
  constructor(code, message) {
    super(message);
    this.code = code;
  }
}

function canonical(path) {
  if (!path || !isAbsolute(path)) return undefined;
  try { return realpathSync(path); } catch { return undefined; }
}

function inside(path, directory) {
  const suffix = relative(directory, path);
  return suffix === "" || (!isAbsolute(suffix) && suffix !== ".." && !suffix.startsWith(".." + sep));
}

// A program the project could have planted, or one any user can replace, never runs.
function trusted(path, project, { explicit = false } = {}) {
  if (project && inside(path, project)) return false;
  if (!explicit && [canonical(tmpdir()), canonical("/tmp")].some((temp) => temp && inside(path, temp))) return false;
  try {
    let entry = path;
    while (true) {
      const { uid, mode } = statSync(entry);
      if (uid !== 0 && uid !== process.getuid()) return false;
      // An explicit override may live below a sticky system temp directory.
      if (mode & 0o022 && !(explicit && entry !== path && (mode & 0o1000))) return false;
      if (existsSync(join(entry, ".git"))) return false;
      const parent = dirname(entry);
      if (parent === entry) return true;
      entry = parent;
    }
  } catch {
    return false;
  }
}

function executable(candidate, project, explicit = false) {
  const path = canonical(candidate);
  if (!path || !trusted(resolve(candidate), project, { explicit }) || !trusted(path, project, { explicit })) return;
  try {
    accessSync(path, constants.X_OK);
    return statSync(path).isFile() ? path : undefined;
  } catch {
    return undefined;
  }
}

function installedVersions(root) {
  try {
    return readdirSync(root).filter((name) => /^(?:rust-v|v)?\d+\.\d+\.\d+(?:[-+][\w.-]+)?$/.test(name))
      .sort((a, b) => b.localeCompare(a, "en", { numeric: true }));
  } catch {
    return [];
  }
}

/** The folders searched for agent programs: the login shell's PATH, then the usual install places. */
export function searchFolders(env = process.env, cwd) {
  const home = canonical(env.HOME) ?? canonical(homedir());
  const directory = canonical(cwd);
  const project = directory && directory !== home && directory !== "/" ? directory : undefined;
  const mise = isAbsolute(env.MISE_DATA_DIR ?? "") ? env.MISE_DATA_DIR : home && join(home, ".local", "share", "mise");
  const system = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"];
  const user = home ? [".local/bin", "bin", ".npm-global/bin", ".npm-packages/bin", ".claude/local", ".bun/bin"]
    .map((folder) => join(home, folder)) : [];
  const node = mise ? installedVersions(join(mise, "installs", "node")).map((version) =>
    join(mise, "installs", "node", version, "bin")) : [];
  const folders = [...(env.PATH ?? "").split(delimiter), ...system, ...user, ...node];
  return {
    home,
    project,
    folders: [...new Set(folders.flatMap((folder) => {
      const path = canonical(folder);
      return path && trusted(resolve(folder), project) && trusted(path, project) ? [path] : [];
    }))],
  };
}

// aqua and mise put a shim on PATH that picks a version from the current folder's config. Ask them, from the home
// folder, which program the shim runs, so a project's config cannot swap the agent.
function throughShim(path, name, { home, folders, project }) {
  const shim = basename(path);
  const tool = shim.startsWith("aqua-proxy") ? "aqua" : shim === "mise" ? "mise" : undefined;
  if (!tool) return path;
  const runner = folders.map((folder) => join(folder, tool)).find((candidate) => executable(candidate, project));
  const sibling = tool === "aqua" ? executable(join(home ?? homedir(), ".local/share/aquaproj-aqua/bin/aqua")) : undefined;
  const command = runner ? executable(runner, project) : sibling;
  if (!command) return;
  const result = spawnSync(command, ["which", name], {
    cwd: home ?? homedir(), encoding: "utf8", timeout: 10_000, stdio: ["ignore", "pipe", "ignore"],
  });
  const found = result.status === 0 ? result.stdout.trim().split("\n").at(-1) : undefined;
  const real = found && executable(found, project);
  return real && !["aqua-proxy", "mise"].some((shimName) => basename(real).startsWith(shimName)) ? real : undefined;
}

const nativeHeaders = new Set([
  0xfeedface, 0xcefaedfe, 0xfeedfacf, 0xcffaedfe, 0xcafebabe, 0xbebafeca, 0xcafebabf, 0xbfbafeca, // Mach-O
  0x7f454c46, // ELF
]);

// A launcher from PATH can set its own CLAUDE_CONFIG_DIR. A native executable or the npm CLI takes ours.
function isDirectClaude(path) {
  const npm = path.endsWith("/node_modules/@anthropic-ai/claude-code/cli.js");
  try {
    const file = openSync(path, "r");
    try {
      const header = Buffer.alloc(npm ? 128 : 4);
      const count = readSync(file, header, 0, header.length, 0);
      if (count >= 4 && nativeHeaders.has(header.readUInt32BE())) return true;
      return npm && /^#!(?:\/usr\/bin\/env node|\/[^ \r\n]+\/node)(?:\s|$)/.test(header.toString("utf8", 0, count));
    } finally {
      closeSync(file);
    }
  } catch {
    return false;
  }
}

/**
 * The agent program to run: the Binary path setting when there is one, else `name` on the search folders.
 * Throws an AgentError with code `not_installed` or `invalid_executable`.
 */
export function findAgent(name, { binaryPath, cwd, env = process.env, label = name, namedClaude = false } = {}) {
  const search = searchFolders(env, cwd);
  if (binaryPath) {
    const explicit = isAbsolute(binaryPath)
      ? executable(binaryPath, search.project, true)
      : search.folders.map((folder) => executable(join(folder, binaryPath), search.project)).find(Boolean);
    const path = explicit && throughShim(explicit, basename(binaryPath), search);
    if (!path) throw new AgentError("invalid_executable", `The configured ${label} executable is unavailable.`);
    if (namedClaude && !isDirectClaude(path)) {
      throw new AgentError("invalid_executable", "Choose a Claude Code executable installed by Anthropic for this account.");
    }
    return { path, folders: search.folders };
  }
  for (const folder of search.folders) {
    const candidate = executable(join(folder, name), search.project);
    const path = candidate && throughShim(candidate, name, search);
    if (path && (!namedClaude || isDirectClaude(path))) return { path, folders: search.folders };
  }
  if (namedClaude) {
    // The native installer keeps versioned binaries here even when the user replaces its PATH symlink.
    const dataHome = isAbsolute(env.XDG_DATA_HOME ?? "") ? env.XDG_DATA_HOME : join(search.home ?? homedir(), ".local", "share");
    const versions = join(dataHome, "claude", "versions");
    for (const version of installedVersions(versions)) {
      const path = executable(join(versions, version), search.project);
      if (path && isDirectClaude(path)) return { path, folders: search.folders };
    }
    throw new AgentError("not_installed", "Set Binary path to the Claude Code executable to use this configuration directory.");
  }
  throw new AgentError("not_installed", `${label} was not found.`);
}

/** Splits launch arguments like a shell would, honoring quotes and backslashes. */
export function launchArguments(text) {
  const args = [];
  let current = "";
  let quote = null;
  let started = false;
  for (let index = 0; index < (text ?? "").length; index += 1) {
    const char = text[index];
    if (quote) {
      if (char === quote) quote = null;
      else if (char === "\\" && quote === '"' && index + 1 < text.length) current += text[++index];
      else current += char;
    } else if (char === '"' || char === "'") {
      quote = char;
      started = true;
    } else if (char === "\\" && index + 1 < text.length) {
      current += text[++index];
      started = true;
    } else if (/\s/.test(char)) {
      if (started) args.push(current);
      current = "";
      started = false;
    } else {
      current += char;
      started = true;
    }
  }
  if (quote) throw new AgentError("invalid_arguments", "The launch arguments have an unclosed quote.");
  if (started) args.push(current);
  return args;
}

// Variables for tncode's own helpers, or from a parent agent session, that must not reach the agent.
const privateVariables = [
  "NODE_OPTIONS", "ELECTRON_RUN_AS_NODE", "PI_CODING_AGENT_DIR", "PI_OFFLINE", "PI_TELEMETRY", "CODEX_THREAD_ID",
  // A Claude Code session tncode was started from, as T3 Code's ClaudeHome removes them.
  "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_SSE_PORT", "CLAUDE_CODE_HOST_SESSION_ID",
  "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_SESSION_ATTENDED", "CLAUDE_CODE_MESSAGING_SOCKET",
  "CLAUDE_CODE_MESSAGING_TOKEN", "CLAUDE_CODE_EXECPATH", "CLAUDE_CODE_DESKTOP_APP_VERSION", "CLAUDE_EFFORT", "CLAUDE_PID",
  "CLAUDE_AGENT_SDK_VERSION",
];

/** The environment an agent runs with: the app's (the user's login shell), its folders on PATH, and the instance's own variables. */
export function agentEnvironment({ env = process.env, folders, extra = {} } = {}) {
  const next = Object.fromEntries(Object.entries(env).filter(([key]) =>
    !privateVariables.includes(key) && !key.startsWith("TNCODE_")));
  if (folders?.length) next.PATH = [...new Set([...(env.PATH ?? "").split(delimiter).filter(Boolean), ...folders])].join(delimiter);
  for (const [key, value] of Object.entries(extra)) {
    if (/^[A-Za-z_][A-Za-z0-9_]*$/.test(key) && typeof value === "string") next[key] = value;
  }
  return next;
}

// Named Claude accounts take their credentials and endpoint from Claude's own settings or sign-in.
export const claudeSignInUnsetEnv = Object.freeze([
  "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "ANTHROPIC_CUSTOM_HEADERS",
  "CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR",
  "CLAUDE_CODE_OAUTH_REFRESH_TOKEN", "CLAUDE_CODE_OAUTH_SCOPES", "CLAUDE_CODE_CUSTOM_OAUTH_URL", "CLAUDE_CODE_OAUTH_CLIENT_ID",
  "ANTHROPIC_CONFIG_DIR", "ANTHROPIC_PROFILE", "ANTHROPIC_FEDERATION_RULE_ID", "ANTHROPIC_ORGANIZATION_ID",
  "ANTHROPIC_IDENTITY_TOKEN_FILE", "ANTHROPIC_WORKSPACE_ID",
  "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_MANTLE", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY",
  "CLAUDE_CODE_USE_ANTHROPIC_AWS", "CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD",
  "ANTHROPIC_BEDROCK_BASE_URL", "ANTHROPIC_BEDROCK_MANTLE_BASE_URL", "AWS_BEARER_TOKEN_BEDROCK",
  "ANTHROPIC_VERTEX_BASE_URL", "ANTHROPIC_VERTEX_PROJECT_ID", "ANTHROPIC_FOUNDRY_BASE_URL",
  "ANTHROPIC_FOUNDRY_RESOURCE", "ANTHROPIC_FOUNDRY_API_KEY", "ANTHROPIC_FOUNDRY_AUTH_TOKEN",
  "ANTHROPIC_AWS_API_KEY", "ANTHROPIC_AWS_BASE_URL", "ANTHROPIC_AWS_WORKSPACE_ID",
  "ANTHROPIC_GOOGLE_CLOUD_BASE_URL", "ANTHROPIC_GOOGLE_CLOUD_LOCATION", "ANTHROPIC_GOOGLE_CLOUD_PROJECT",
  "ANTHROPIC_GOOGLE_CLOUD_WORKSPACE_ID",
]);

export function claudeEnvironment(runtime, folders) {
  const env = agentEnvironment({ env: runtime.env, folders });
  if (runtime.namedClaude) {
    for (const name of claudeSignInUnsetEnv) delete env[name];
  }
  const configDir = runtime.home?.trim();
  if (configDir) {
    const userHome = env.HOME || homedir();
    const path = configDir === "~" ? userHome : configDir.startsWith("~/") ? join(userHome, configDir.slice(2)) : configDir;
    env.CLAUDE_CONFIG_DIR = runtime.namedClaude ? resolve(userHome, path) : resolve(path);
  }
  return env;
}

/** The first line `program --version` prints, or undefined. */
export function programVersion(path, { env, args = ["--version"] } = {}) {
  const result = spawnSync(path, args, { encoding: "utf8", env, timeout: 15_000, stdio: ["ignore", "pipe", "ignore"] });
  if (result.status !== 0) return;
  return result.stdout.match(/\d+\.\d+\.\d+(?:[-+][\w.-]+)?/)?.[0];
}

/**
 * Starts the program in its own process group with piped stdin/stdout, so closing it ends everything it started.
 * `kill()` signals the group; the group is also killed when this process exits.
 */
export function spawnAgent(path, args, { cwd, env }) {
  let child;
  try {
    child = spawn(path, args, { cwd, env, detached: true, stdio: ["pipe", "pipe", "ignore"] });
  } catch {
    throw new AgentError("unavailable", `Could not start ${basename(path)}.`);
  }
  const signal = (name) => {
    if (!child.pid) return;
    try { process.kill(-child.pid, name); } catch { /* the group has exited */ }
  };
  const killOnExit = () => signal("SIGKILL");
  process.once("exit", killOnExit);
  const exited = new Promise((resolve) => child.once("close", () => {
    process.removeListener("exit", killOnExit);
    resolve();
  }));
  return {
    child,
    exited,
    async kill() {
      child.stdin.destroy();
      signal("SIGTERM");
      const force = setTimeout(() => signal("SIGKILL"), 1000);
      await exited;
      clearTimeout(force);
    },
  };
}
