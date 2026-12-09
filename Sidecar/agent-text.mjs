import { spawn, spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { agentEnvironment, AgentError, claudeEnvironment, findAgent } from "./agent-exec.mjs";
import { agentProviderKind, isNamedClaude, requireAccountHome } from "./agent-provider.mjs";
import { compileClaudeSelection } from "./claude-models.mjs";

// One-off text from an agent's own CLI, such as a commit message, as T3 Code's text generators run them:
// `codex exec --ephemeral` in a read-only sandbox and `claude -p` without tools, neither keeping a session, and an
// OpenCode session whose tool requests are all refused, removed afterwards (opencode-agent.mjs).
// GitHub Copilot has no text generator in T3 Code.

const timeoutMs = 180_000;
const outputLimit = 4 * 1024 * 1024;

const expandHome = (path) => path === "~" || path.startsWith("~/") ? join(homedir(), path.slice(2)) : path;

function run(path, args, { cwd, env, input, signal, label }) {
  return new Promise((resolve, reject) => {
    let child;
    try {
      child = spawn(path, args, { cwd, env, detached: true, stdio: ["pipe", "pipe", "pipe"] });
    } catch {
      reject(new AgentError("unavailable", `Could not start ${label}.`));
      return;
    }
    const kill = () => { try { process.kill(-child.pid, "SIGKILL"); } catch { /* it has exited */ } };
    const stdout = [];
    const stderr = [];
    let size = 0;
    const collect = (chunks) => (chunk) => {
      size += chunk.length;
      if (size <= outputLimit) chunks.push(chunk);
    };
    child.stdout.on("data", collect(stdout));
    child.stderr.on("data", collect(stderr));
    const timer = setTimeout(() => {
      kill();
      reject(new AgentError("timeout", `${label} did not answer in time.`));
    }, timeoutMs);
    const abort = () => {
      kill();
      reject(new AgentError("cancelled", "Commit message generation was interrupted or timed out."));
    };
    signal?.addEventListener("abort", abort, { once: true });
    process.once("exit", kill);
    child.once("error", () => reject(new AgentError("unavailable", `Could not start ${label}.`)));
    child.once("close", (status) => {
      clearTimeout(timer);
      signal?.removeEventListener("abort", abort);
      process.removeListener("exit", kill);
      resolve({ status, stdout: Buffer.concat(stdout).toString("utf8"), stderr: Buffer.concat(stderr).toString("utf8") });
    });
    child.stdin.on("error", () => {});
    child.stdin.end(input);
  });
}

// The last line of a CLI's error output, which names the problem.
const failure = (label, stderr) =>
  `${label} failed: ${stderr.trim().split("\n").filter(Boolean).at(-1)?.slice(0, 300) || "it exited with an error."}`;

// A user's MCP server could act on the prompt, so the run turns off each one the user's config.toml files define, as
// T3 Code does (Codex merges a mcp_servers table instead of replacing it, so each is named). Servers that plugins and
// apps add are off with those features; naming them here would make Codex reject the incomplete entry.
function configuredServers(paths) {
  return new Set(paths.flatMap((path) => {
    let text;
    try { text = readFileSync(path, "utf8"); } catch { return []; }
    return [...text.matchAll(/^\s*\[\s*mcp_servers\.(?:"([^"]+)"|([A-Za-z0-9_-]+))\s*\]/gm)].map((match) => match[1] ?? match[2]);
  }));
}

function codexMcpServers(path, { cwd, env }) {
  const home = env.CODEX_HOME || join(env.HOME || homedir(), ".codex");
  const configured = configuredServers([join(home, "config.toml"), join(cwd, ".codex", "config.toml")]);
  if (!configured.size) return [];
  const result = spawnSync(path, ["mcp", "list", "--json"], {
    cwd, env, encoding: "utf8", timeout: 10_000, stdio: ["ignore", "pipe", "ignore"],
  });
  try {
    const servers = JSON.parse(result.stdout);
    return Array.isArray(servers) ? servers.filter((server) => server?.enabled !== false && configured.has(server?.name))
      .map(({ name }) => name) : [...configured];
  } catch {
    return [...configured];
  }
}

async function codexText({ model, effort, modelOptions = {}, runtime, cwd, systemPrompt, prompt, schema, signal, promptOnly }) {
  const { path, folders } = findAgent("codex", { binaryPath: runtime.binaryPath, cwd, env: runtime.env, label: "Codex CLI" });
  const env = agentEnvironment({ env: runtime.env, folders,
    extra: runtime.home ? { CODEX_HOME: expandHome(runtime.home) } : {} });
  const servers = codexMcpServers(path, { cwd, env });
  const off = servers.length
    ? ["--config", `mcp_servers={${servers.map((name) => `${JSON.stringify(name)}={enabled=false}`).join(",")}}`] : [];
  const folder = mkdtempSync(join(tmpdir(), "tncode-codex-text-"));
  try {
    const schemaPath = join(folder, "schema.json");
    const outputPath = join(folder, "output.txt");
    writeFileSync(schemaPath, JSON.stringify(schema), { mode: 0o600 });
    const args = [
      "exec", ...off,
      "--config", "features.connectors=false", "--config", "features.plugins=false", "--config", "features.apps=false",
      "--config", "features.codex_hooks=false", "--config", "features.hooks=false",
      ...(promptOnly ? ["--config", 'web_search="disabled"', "--config", "features.shell_tool=false",
        "--config", "features.multi_agent=false", "--config", "features.multi_agent_v2=false"] : []),
      "--ephemeral", "--skip-git-repo-check", "-s", "read-only", "--model", model,
      ...(effort ? ["--config", `model_reasoning_effort="${effort === "off" ? "none" : effort}"`] : []),
      // The chosen speed, as T3 Code's CodexTextGeneration sends it.
      ...(typeof modelOptions.serviceTier === "string" && /^[A-Za-z0-9_-]+$/.test(modelOptions.serviceTier)
        ? ["--config", `service_tier="${modelOptions.serviceTier}"`] : []),
      "--output-schema", schemaPath, "--output-last-message", outputPath, "-",
    ];
    const result = await run(path, args, { cwd, env, input: systemPrompt + "\n\n" + prompt, signal, label: "Codex" });
    if (result.status !== 0) throw new AgentError("failed", failure("Codex", result.stderr));
    return readFileSync(outputPath, "utf8");
  } finally {
    rmSync(folder, { recursive: true, force: true });
  }
}

async function claudeText({ model, effort, modelOptions, runtime, cwd, systemPrompt, prompt, schema, signal, promptOnly }) {
  const { path, folders } = findAgent("claude", {
    binaryPath: runtime.binaryPath, cwd, env: runtime.env, label: "Claude Code", namedClaude: runtime.namedClaude,
  });
  const env = claudeEnvironment(runtime, folders);
  // The model with its context window, the effort Claude Code takes for it, and the chosen options as settings, as
  // T3 Code's ClaudeTextGeneration sends them; Fast Mode only when it is on.
  const selection = compileClaudeSelection({ model, effort, modelOptions });
  const { fastMode, ...settings } = selection.settings;
  if (fastMode) settings.fastMode = true;
  if (promptOnly) settings.disableAllHooks = true;
  const args = [
    "-p", "--output-format", "json", "--json-schema", JSON.stringify(schema), "--model", selection.model,
    ...(selection.effort ? ["--effort", selection.effort] : []),
    ...(Object.keys(settings).length ? ["--settings", JSON.stringify(settings)] : []),
    "--system-prompt", systemPrompt, "--tools", "", "--disable-slash-commands", "--no-session-persistence",
    "--strict-mcp-config", "--permission-mode", "dontAsk",
    ...(promptOnly ? ["--setting-sources", ""] : []),
  ];
  const result = await run(path, args, { cwd, env, input: prompt, signal, label: "Claude Code" });
  let envelope;
  try { envelope = JSON.parse(result.stdout); } catch { /* reported below */ }
  if (!envelope || typeof envelope !== "object") throw new AgentError("failed", failure("Claude Code", result.stderr));
  if (envelope.is_error) {
    const reason = [envelope.result, ...(Array.isArray(envelope.errors) ? envelope.errors : [])]
      .find((value) => typeof value === "string" && value.trim());
    throw new AgentError("failed", reason ? `Claude Code failed: ${reason.slice(0, 300)}` : failure("Claude Code", result.stderr));
  }
  if (envelope.structured_output !== undefined) return JSON.stringify(envelope.structured_output);
  if (typeof envelope.result === "string") return envelope.result;
  throw new AgentError("failed", "Claude Code returned no answer.");
}

/** The agent's answer to `prompt` under `systemPrompt`, held to `schema`. */
export async function generateText({ provider, ...options }) {
  const kind = agentProviderKind(provider);
  requireAccountHome(provider, options.runtime?.home);
  if (kind === "codex") return codexText(options);
  if (kind === "claude") {
    return claudeText({ ...options, runtime: { ...options.runtime, namedClaude: isNamedClaude(provider) } });
  }
  if (kind === "opencode") {
    const { generateOpenCodeText } = await import("./opencode-agent.mjs");
    return generateOpenCodeText(options);
  }
  throw new AgentError("unsupported",
    "GitHub Copilot can’t write commit messages. Choose another model under Settings › Source control & issues.");
}
