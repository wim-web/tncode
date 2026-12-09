import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import {
  chosenVariant, formAnswer, formQuestions, generateOpenCodeText, modelReasoning, notInstalledMessage, open, parseModel,
  readableProviderErrorMessage, readLimits, sessionRules, status, statusModels, subagentOutput, usageWindows,
} from "./opencode-agent.mjs";
import { chatInstructions } from "./chat-instructions.mjs";
import { assertPublishedStatus } from "./fixtures/agent-status.mjs";

const png = Buffer.from("89504e470d0a1a0a0000000d49484452", "hex").toString("base64");
const mcp = [
  { name: "tncode", type: "http", url: "http://127.0.0.1:4100/mcp", headers: { Authorization: "Bearer secret" } },
  { name: "visualize", type: "http", url: "http://127.0.0.1:4101/mcp", headers: { Authorization: "Bearer other" } },
];

// A fake `opencode` in a fresh folder: findAgent runs only an executable outside the project and any repository.
function fakeOpenCode(t, env = {}) {
  const root = mkdtempSync(join(tmpdir(), "tncode-opencode-test-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(join(root, "bin"));
  const binaryPath = join(root, "bin", "opencode");
  copyFileSync(join(import.meta.dirname, "fixtures/opencode-server.mjs"), binaryPath);
  chmodSync(binaryPath, 0o755);
  const cwd = join(root, "project");
  mkdirSync(cwd);
  const logFile = join(root, "requests.jsonl");
  const runtime = {
    binaryPath,
    env: { HOME: root, PATH: `${dirname(process.execPath)}:/usr/bin:/bin`, FAKE_OPENCODE_LOG: logFile, ...env },
  };
  const entries = () => existsSync(logFile)
    ? readFileSync(logFile, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)) : [];
  return {
    root, cwd, runtime, entries,
    requests: (method, path) => entries().filter((entry) => entry.method === method &&
      (path instanceof RegExp ? path.test(entry.path) : entry.path === path)),
    starts: () => entries().filter((entry) => entry.pid),
  };
}

function fakeHost({ approve = async () => true, ask = async () => ({ status: "cancelled" }) } = {}) {
  const seen = {
    saved: [], notices: [], cards: [], questions: [], usage: [], compactions: 0, subagents: [], subagentMessages: [], activities: [],
  };
  return {
    seen,
    host: {
      saveSession: (id) => seen.saved.push(id),
      approve: async (card) => {
        seen.cards.push(card);
        return approve(card);
      },
      ask: async (questions, signal) => {
        seen.questions.push(questions);
        return ask(questions, signal);
      },
      notice: (level, text) => seen.notices.push([level, text]),
      contextUsage: (usage) => seen.usage.push(usage),
      contextCompaction: () => { seen.compactions += 1; },
      subagent: (state) => seen.subagents.push(state),
      subagentMessage: (message) => seen.subagentMessages.push(message),
      subagentActivity: (activity) => seen.activities.push(activity),
    },
  };
}

async function openOpenCode(t, fake, { host = fakeHost().host, ...options } = {}) {
  const agent = await open({
    cwd: fake.cwd, model: "opencode/big-pickle", permission: "supervised", mcp, runtime: fake.runtime, host, ...options,
  });
  t.after(() => agent.close());
  return agent;
}

async function turn(agent, text, { images = [], signal = new AbortController().signal, onText, mentions } = {}) {
  const texts = [];
  const activities = [];
  const result = await agent.turn({
    text, images, signal, mentions,
    onText: (value) => {
      texts.push(value);
      onText?.(value);
    },
    onActivity: (label) => activities.push(label),
  });
  return { ...result, texts, activities };
}

const alive = (pid) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
};

async function until(check, timeoutMs = 3000) {
  const deadline = Date.now() + timeoutMs;
  while (!check()) {
    if (Date.now() > deadline) throw new Error("timed out");
    await delay(10);
  }
}

test("variants become tncode's efforts with T3 Code's default, or a Reasoning option where they do not fit", () => {
  assert.deepEqual(modelReasoning({ providerID: "opencode", variants: [] }), {});
  assert.deepEqual(modelReasoning({ providerID: "opencode", variants: [{ id: "none" }, { id: "high" }] }),
    { efforts: ["off", "high"], defaultEffort: "high" });
  assert.deepEqual(modelReasoning({ providerID: "openai", variants: ["none", "low", "medium", "high", "xhigh"].map((id) => ({ id })) }),
    { efforts: ["off", "low", "medium", "high", "xhigh"], defaultEffort: "medium" });
  assert.deepEqual(modelReasoning({ providerID: "anthropic", variants: [{ id: "high" }, { id: "max" }] }),
    { efforts: ["high", "max"], defaultEffort: "high" });
  // No default is known: T3 Code's Default choice sends no variant.
  assert.deepEqual(modelReasoning({ providerID: "xai", variants: [{ id: "low" }, { id: "high" }] }), {
    options: [{ id: "variant", label: "Reasoning", type: "select", currentValue: "default",
      options: [{ id: "default", label: "Default" }, { id: "low", label: "Low" }, { id: "high", label: "High" }] }],
  });
  assert.deepEqual(modelReasoning({ providerID: "custom", variants: [{ id: "fast" }, { id: "extra-deep" }] }).options[0].options,
    [{ id: "default", label: "Default" }, { id: "fast", label: "Fast" }, { id: "extra-deep", label: "Extra Deep" }]);
  assert.deepEqual(modelReasoning({ providerID: "opencode", variants: [{ id: "xhigh" }, { id: "turbo" }] }).options[0].options[2],
    { id: "turbo", label: "Turbo" });

  const parsed = parseModel("opencode/hy4-flash-free");
  const entry = { providerID: "opencode", variants: [{ id: "none" }, { id: "high" }] };
  assert.equal(chosenVariant(parsed, entry, "off"), "none");
  assert.equal(chosenVariant(parsed, entry, "medium"), "high");
  assert.equal(chosenVariant(parsed, entry, undefined), "high");
  assert.equal(chosenVariant(parsed, entry, "high", { variant: "default" }), undefined);
  assert.equal(chosenVariant(parseModel("xai/grok-5"), { providerID: "xai", variants: [{ id: "low" }, { id: "high" }] }, undefined), undefined);
  assert.equal(chosenVariant(parsed, undefined, "xhigh"), "xhigh");
  assert.equal(parseModel("big-pickle"), undefined);
  assert.deepEqual(parseModel("ollama/qwen3:8b/q4"), { providerID: "ollama", id: "qwen3:8b/q4" });
});

test("models are listed by name with their provider, OpenCode's default and without disabled ones", () => {
  const models = statusModels([
    { providerID: "openai", id: "gpt-5.5", name: "GPT-5.5", variants: [] },
    { providerID: "opencode", id: "big-pickle", name: "Big Pickle", variants: [] },
    { providerID: "openai", id: "off", name: "Off", variants: [], enabled: false },
  ], new Map([["openai", "OpenAI"], ["opencode", "OpenCode"]]), "opencode/big-pickle");
  assert.deepEqual(models, [
    { id: "opencode/big-pickle", name: "Big Pickle", isDefault: true },
    { id: "openai/gpt-5.5", name: "GPT-5.5 · OpenAI" },
  ]);
});

test("permission rules follow T3 Code's runtime modes, plan mode and the thread's own MCP servers", () => {
  const paths = [{ action: "edit", resource: "/plans/*", effect: "allow" }];
  const mcpRules = [
    { action: "tncode-*", resource: "*", effect: "deny" }, { action: "tncode-ab_*", resource: "*", effect: "allow" },
    { action: "tncode-ab-visualize_*", resource: "*", effect: "allow" },
  ];
  assert.deepEqual(sessionRules({ permission: "supervised", agent: "build", paths,
    mcpNames: ["tncode-ab", "tncode-ab-visualize"] }), [
    { action: "shell", resource: "*", effect: "ask" }, { action: "edit", resource: "*", effect: "ask" },
    { action: "external_directory", resource: "*", effect: "ask" }, ...paths, ...mcpRules,
  ]);
  assert.equal(sessionRules({ permission: "autoAcceptEdits", agent: "build" })[1].effect, "allow");
  assert.deepEqual(sessionRules({ permission: "auto", agent: "build" }), sessionRules({ permission: "supervised", agent: "build" }));
  assert.deepEqual(sessionRules({ permission: "fullAccess", agent: "build", paths }), [{ action: "*", resource: "*", effect: "allow" }]);
  assert.deepEqual(sessionRules({ permission: "fullAccess", agent: "plan", paths }), [
    { action: "*", resource: "*", effect: "allow" }, { action: "edit", resource: "*", effect: "deny" }, ...paths,
  ]);
});

test("OpenCode's forms become question cards and answers go back as values", () => {
  const form = { fields: [
    { key: "color", type: "string", title: "Color", description: "Pick one", options: [{ value: "red", label: "Red" }, { value: "blue", label: "Blue", description: "Calm" }] },
    { key: "extras", type: "multiselect", options: [{ value: "a", label: "Alpha" }, { value: "b" }] },
    { key: "note", type: "string" },
  ] };
  assert.deepEqual(formQuestions(form).questions, [
    { header: "Color", prompt: "Pick one", options: [{ label: "Red" }, { label: "Blue", description: "Calm" }], multiSelect: false },
    { header: "Question 2", prompt: "Question 2", options: [{ label: "Alpha" }, { label: "b" }], multiSelect: true },
    { header: "Question 3", prompt: "Question 3", options: [], multiSelect: false },
  ]);
  assert.deepEqual(formAnswer(form, [
    { questionID: "1", selected: ["Blue"] }, { questionID: "2", selected: ["Alpha", "b"] }, { questionID: "3", text: "free text" },
  ]), { color: "blue", extras: ["a", "b"], note: "free text" });
  assert.deepEqual(formQuestions({ fields: [{ key: "x", type: "external", url: "https://example.com" }] }), { unsupported: "a link to open" });
  assert.deepEqual(formQuestions({ fields: [{ key: "x", type: "boolean" }] }), { unsupported: "a boolean value" });
  assert.deepEqual(formQuestions({ fields: [{ key: "x", type: "string", hidden: true }] }), { unsupported: "a hidden field" });
  assert.deepEqual(formQuestions({ fields: [{ key: "x", type: "string", when: [{ key: "y", op: "eq", value: 1 }] }] }),
    { unsupported: "a field that depends on another" });
});

test("provider errors and subagent reports read as T3 Code shows them", () => {
  assert.equal(readableProviderErrorMessage("Rate limited", 429), "Rate limited");
  assert.equal(readableProviderErrorMessage("<none>", 502, "<html><title>Bad Gateway</title></html>"), "Bad Gateway (HTTP 502).");
  assert.equal(readableProviderErrorMessage("<none>", 500), "The model provider failed the request (HTTP 500).");
  assert.equal(readableProviderErrorMessage("<none>"), "The model provider failed the request and did not include an error message.");
  assert.equal(readableProviderErrorMessage(""), undefined);
  assert.equal(subagentOutput('<subagent id="x">\nFound it\n</subagent>'), "Found it");
  assert.equal(subagentOutput("plain"), "plain");
});

test("OpenCode Go's meters and Console budgets become limit windows", () => {
  const resetsAt = Date.parse("2030-01-01T00:00:00Z");
  assert.deepEqual(usageWindows({
    go: { rolling: { percent: 12, limited: false, resetsAt }, weekly: { percent: 40, limited: true, resetsAt }, monthly: { percent: 5, limited: false, resetsAt } },
    budgets: [
      { id: "b1", limit: 50, spent: 10, scope: "combined", per: "set", coverage: "all", models: [], shared: false, resetsAt },
      { id: "b2", limit: 10, spent: 0, scope: "each", per: "model", coverage: "models", shared: false, resetsAt,
        models: [{ providerID: "opencode", modelID: "m", name: "M", spent: 5 }] },
    ],
  }), [
    { id: "go_rolling", kind: "session", usedPercent: 12, resetsAt: "2030-01-01T00:00:00.000Z", windowMinutes: 300, model: "Go" },
    { id: "go_weekly", kind: "weekly", usedPercent: 100, resetsAt: "2030-01-01T00:00:00.000Z", windowMinutes: 10080, model: "Go" },
    { id: "go_monthly", kind: "monthly", usedPercent: 5, resetsAt: "2030-01-01T00:00:00.000Z", model: "Go" },
    { id: "budget_b1", kind: "other", usedPercent: 20, resetsAt: "2030-01-01T00:00:00.000Z", model: "Console · Shared · All spend" },
    { id: "budget_b2_opencode_m", kind: "other", usedPercent: 50, resetsAt: "2030-01-01T00:00:00.000Z", model: "Console · Individual · M" },
  ]);
});

test("the status check starts a server in a fresh folder, lists its models and stops it", async (t) => {
  const fake = fakeOpenCode(t);
  const result = await status({ runtime: fake.runtime, cwd: fake.root });
  assert.deepEqual(result, {
    installed: true, version: "2.4.5", auth: "authenticated",
    models: [
      { id: "opencode/big-pickle", name: "Big Pickle" },
      { id: "openai/gpt-5.5", name: "GPT-5.5 · OpenAI", efforts: ["off", "low", "medium", "high", "xhigh"], defaultEffort: "medium" },
      { id: "xai/grok-5", name: "Grok 5 · xAI", options: [{ id: "variant", label: "Reasoning", type: "select", currentValue: "default",
        options: [{ id: "default", label: "Default" }, { id: "low", label: "Low" }, { id: "high", label: "High" }] }] },
      { id: "opencode/hy4-flash-free", name: "Hy4 flash Free", efforts: ["off", "high"], defaultEffort: "high", isDefault: true },
      { id: "opencode/seaglass-alpha-free", name: "Seaglass Alpha Free",
        efforts: ["minimal", "low", "medium", "high", "xhigh", "max"], defaultEffort: "medium" },
      { id: "custom/thinker", name: "Thinker · Custom", options: [{ id: "variant", label: "Reasoning", type: "select", currentValue: "default",
        options: [{ id: "default", label: "Default" }, { id: "fast", label: "Fast" }, { id: "deep", label: "Deep" }] }] },
    ],
  });
  const [start] = fake.starts();
  assert.deepEqual(start.args, ["serve", "--hostname=127.0.0.1", "--port=0"]);
  assert.deepEqual(start.env, { OPENCODE_PASSWORD: true, OPENCODE_SERVER_PASSWORD: true, OPENCODE_CONFIG_CONTENT: "{}", cwd: start.env.cwd });
  assert.match(start.env.cwd, /tncode-opencode-/);
  assert.equal(existsSync(start.env.cwd), false);
  await until(() => !alive(start.pid));
  // The models are read once the location has booted and two reads agree.
  assert.ok(fake.requests("GET", "/api/model").length >= 3);
  assertPublishedStatus("opencode", fake.runtime, result);
});

test("the status check names a missing or old OpenCode and limits it can read", async (t) => {
  const fake = fakeOpenCode(t);
  const missing = await status({ runtime: { env: { HOME: fake.root, PATH: "/usr/bin:/bin" } }, cwd: fake.root });
  assert.deepEqual(missing, { installed: false, auth: "unknown", models: [], error: notInstalledMessage });

  const old = fakeOpenCode(t, { FAKE_OPENCODE_VERSION: "1.14.2" });
  const result = await status({ runtime: old.runtime, cwd: old.root });
  assert.equal(result.installed, true);
  assert.equal(result.version, "1.14.2");
  assert.match(result.error, /needs OpenCode 2 or later, and OpenCode 1\.14\.2 is installed/);
  assert.equal(old.starts().length, 0);

  const limited = fakeOpenCode(t, { FAKE_OPENCODE_LIMITS: JSON.stringify({ workspace: { id: "w", usageURL: "https://opencode.ai" },
    go: { rolling: { percent: 10, limited: false, resetsAt: 0 }, weekly: { percent: 0, limited: false, resetsAt: 0 },
      monthly: { percent: 0, limited: false, resetsAt: 0 } }, budgets: [] }) });
  const reading = await status({ runtime: limited.runtime, cwd: limited.root });
  assert.equal(reading.supportsLimits, true);
  assertPublishedStatus("opencode", limited.runtime, reading);
});

async function externalServer(t, password = "pw") {
  const fake = fakeOpenCode(t, { FAKE_OPENCODE_PASSWORD: password });
  const child = spawn(process.execPath, [fake.runtime.binaryPath, "serve", "--hostname=127.0.0.1", "--port=0"], {
    env: fake.runtime.env, stdio: ["ignore", "pipe", "ignore"],
  });
  t.after(() => child.kill());
  const url = await new Promise((resolve) => {
    let output = "";
    child.stdout.on("data", (chunk) => {
      output += chunk;
      const match = output.match(/listening on (\S+)/);
      if (match) resolve(match[1]);
    });
  });
  return { ...fake, url };
}

test("a configured server URL is read with its password, as T3 Code's probe reports it", async (t) => {
  const server = await externalServer(t);
  const runtime = { env: { HOME: server.root, PATH: "/usr/bin:/bin" }, serverUrl: server.url, serverPassword: "pw" };
  const result = await status({ runtime, cwd: server.root });
  assert.equal(result.auth, "authenticated");
  assert.equal(result.models.length, 6);
  // No location: the server's own.
  assert.ok(server.requests("GET", "/api/model").every(({ query }) => !query["location[directory]"]));
  assertPublishedStatus("opencode", runtime, result);

  assert.deepEqual(await status({ runtime: { ...runtime, serverPassword: "wrong" }, cwd: server.root }), {
    installed: true, models: [], auth: "unauthenticated",
    error: "OpenCode server rejected authentication. Check the server URL and password.",
  });
  assert.deepEqual(await status({ runtime: { ...runtime, serverUrl: "http://127.0.0.1:9" }, cwd: server.root }), {
    installed: true, models: [], auth: "unknown",
    error: "Couldn't reach the configured OpenCode server at http://127.0.0.1:9. Check that the server is running and the URL is correct.",
  });
  assert.equal((await status({ runtime: { ...runtime, serverUrl: "ftp://x" }, cwd: server.root })).error,
    "The OpenCode server URL must start with http:// or https://.");
});

test("a new thread starts a session with its model, rules and tncode's MCP server, and streams the reply", async (t) => {
  const fake = fakeOpenCode(t);
  const { seen, host } = fakeHost();
  const agent = await openOpenCode(t, fake, { host, model: "opencode/hy4-flash-free", effort: "off" });
  assert.equal(agent.supportsImages, true);
  assert.deepEqual(agent.skills, [
    { name: "opencode", description: "About OpenCode" },
    { name: "review-code", description: "Reviews code", path: "/skills/review-code/SKILL.md" },
  ]);
  assert.deepEqual(agent.commands, [
    { name: "compact", builtin: true }, { name: "init", description: "guided AGENTS.md setup" }, { name: "goal", description: "keep working" },
  ]);
  const result = await turn(agent, "hello $review-code", { images: [{ mimeType: "image/png", data: png }], mentions: { from: 0, to: 18 } });
  assert.equal(result.error, undefined);
  assert.equal(result.text, "Echo: hello $review-code");
  assert.ok(result.texts.length >= 2);
  assert.equal(result.texts.at(-1), "Echo: hello $review-code");

  const [created] = fake.requests("POST", "/api/session");
  // Each of the thread's servers goes under a name of its own; Claude Desktop's widgets go beside tncode's tools.
  const added = fake.requests("PUT", /^\/api\/experimental\/mcp\//);
  const mcpNames = added.map(({ path }) => path.split("/").at(-1));
  assert.match(mcpNames[0], /^tncode-[0-9a-f]{8}$/);
  assert.deepEqual(mcpNames, [mcpNames[0], `${mcpNames[0]}-visualize`]);
  assert.deepEqual(created.body, {
    location: { directory: fake.cwd }, model: { providerID: "opencode", id: "hy4-flash-free", variant: "none" }, agent: "build",
    permissions: sessionRules({ permission: "supervised", agent: "build", mcpNames }),
  });
  assert.deepEqual(added.map(({ body }) => body), [
    { config: { type: "remote", url: mcp[0].url, headers: { Authorization: "Bearer secret" }, oauth: false } },
    { config: { type: "remote", url: mcp[1].url, headers: { Authorization: "Bearer other" }, oauth: false } },
  ]);
  const [prompt] = fake.requests("POST", /\/prompt$/);
  assert.match(prompt.body.id, /^msg_tncode_/);
  assert.deepEqual(prompt.body.files, [{ uri: `data:image/png;base64,${png}`, name: "image-1.png" }]);
  assert.deepEqual(prompt.body.skills, [{ id: "review-code" }]);
  assert.equal(seen.saved.length, 1);
  assert.match(seen.saved[0], /^ses_fake_/);
  assert.equal(prompt.path, `/api/session/${seen.saved[0]}/prompt`);
  assert.deepEqual(seen.usage.at(-1), { usedTokens: 1500, maxTokens: 160_000 });

  // The next turn keeps the session and its settings.
  await turn(agent, "again");
  assert.equal(fake.requests("POST", "/api/session").length, 1);
  assert.equal(fake.requests("PATCH", /^\/api\/session\//).length, 0);
  assert.equal(fake.requests("POST", /\/model$/).length, 0);
  assert.equal(fake.requests("PUT", /^\/api\/experimental\/mcp\//).length, 2);
});

test("approvals answer OpenCode's permission requests, and a declined one tells OpenCode not to retry", async (t) => {
  const fake = fakeOpenCode(t);
  let allow = true;
  const { seen, host } = fakeHost({ approve: async () => allow });
  const agent = await openOpenCode(t, fake, { host });
  const approved = await turn(agent, "PERMISSION please");
  assert.equal(approved.text, "Ran ls.");
  assert.deepEqual(seen.cards, [{ tool: "bash", details: "ls -la" }]);
  assert.ok(approved.activities.includes("ls -la"));
  assert.deepEqual(fake.requests("POST", /\/permission\/per_1\/reply$/).map(({ body }) => body), [{ decision: "once" }]);

  allow = false;
  const declined = await turn(agent, "PERMISSION again");
  assert.equal(declined.text, "Skipped ls.");
  assert.deepEqual(fake.requests("POST", /\/permission\/per_1\/reply$/).at(-1).body,
    { decision: "reject", message: "The user declined this request." });
  assert.deepEqual(fake.requests("POST", /\/synthetic$/).map(({ body }) => body), [{
    text: "The user declined the shell request (ls -la). Do not retry it; continue without it or ask the user how to proceed.",
    delivery: "steer", resume: false,
  }]);
});

test("OpenCode's questions show as question cards; one tncode cannot show fails the turn", async (t) => {
  const fake = fakeOpenCode(t);
  const { seen, host } = fakeHost({
    ask: async () => ({ status: "answered", answers: [{ questionID: "1", selected: ["Blue"] }, { questionID: "2", selected: ["Alpha", "Beta"] }] }),
  });
  const agent = await openOpenCode(t, fake, { host });
  const answered = await turn(agent, "FORM");
  assert.equal(answered.text, 'Answer: {"color":"blue","extras":["a","b"]}');
  assert.equal(seen.questions[0][0].header, "Color");
  assert.equal(seen.questions[0][1].multiSelect, true);

  const unsupported = await turn(agent, "LINKFORM");
  assert.equal(unsupported.error, "OpenCode asked for a link to open, which tncode can't show. The question was declined.");
  await until(() => fake.requests("DELETE", /\/form\/frm_link$/).length === 1);
});

test("a failed execution reports the provider's error, and stopping interrupts OpenCode and keeps the reply", async (t) => {
  const fake = fakeOpenCode(t);
  const { seen, host } = fakeHost();
  const agent = await openOpenCode(t, fake, { host });
  assert.deepEqual(await turn(agent, "FAIL").then(({ text, error }) => ({ text, error })), { text: "", error: "Bad Gateway (HTTP 502)." });

  const controller = new AbortController();
  const stopped = await turn(agent, "SLOW", { signal: controller.signal, onText: (value) => value && controller.abort() });
  assert.equal(stopped.error, undefined);
  assert.match(stopped.text, /^Work/);
  assert.equal(fake.requests("POST", /\/interrupt$/).length, 1);

  const retried = await turn(agent, "RETRY");
  assert.equal(retried.text, "Recovered.");
  assert.deepEqual(seen.notices, [["warning", "OpenCode is retrying (attempt 2): Rate limited"]]);
});

test("a steer joins the running turn", async (t) => {
  const fake = fakeOpenCode(t);
  const agent = await openOpenCode(t, fake);
  let steered;
  const result = await turn(agent, "STEER", {
    onText: (value) => {
      if (value === "First part." && !steered) steered = agent.steer({ text: "also this", images: [] });
    },
  });
  assert.equal(await steered, true);
  assert.equal(result.text, "First part.\n\nSteered: also this");
  assert.equal(fake.requests("POST", /\/prompt$/).at(-1).body.delivery, "steer");
});

test("OpenCode's subagents become child threads, and a background one holds the turn until it reports", async (t) => {
  const fake = fakeOpenCode(t);
  const { seen, host } = fakeHost();
  const agent = await openOpenCode(t, fake, { host });
  const result = await turn(agent, "SUBAGENT");
  assert.equal(result.text, "The subagent finished.");
  assert.deepEqual(seen.subagents.map(({ status, title, result: reply }) => [status, title, reply]), [
    ["running", "Explore files", undefined], ["completed", "Explore files", "Found it"],
  ]);
  assert.equal(seen.subagents[0].stoppable, true);
  assert.deepEqual(seen.subagentMessages.map(({ role, text }) => [role, text]), [
    ["user", "Look around the project"], ["assistant", "Child says hi"], ["assistant", "Found it"],
  ]);
  assert.deepEqual(seen.activities.map(({ text }) => text), ["/project/a.txt"]);

  const background = await turn(agent, "SUBAGENT BACKGROUND");
  assert.equal(background.text, "Started a subagent.\n\nThe subagent reported.");
  assert.equal(seen.subagents.at(-1).status, "completed");
  assert.equal(seen.subagents.at(-1).result, "Background result");
});

test("a shell left running in the background holds the turn until OpenCode answers its report", async (t) => {
  const fake = fakeOpenCode(t);
  const agent = await openOpenCode(t, fake);
  const result = await turn(agent, "SHELLBG");
  assert.equal(result.text, "Started the tests.\n\nThe tests passed.");
});

test("/compact compacts, OpenCode's commands run as commands, and /goal holds the turn while the goal is active", async (t) => {
  const fake = fakeOpenCode(t);
  const { seen, host } = fakeHost();
  const agent = await openOpenCode(t, fake, { host });
  assert.equal(agent.compacts("/compact "), true);
  assert.equal(agent.compacts("/compact now"), false);
  await turn(agent, "start");
  const compacted = await turn(agent, "/compact");
  assert.equal(compacted.error, undefined);
  assert.equal(seen.compactions, 1);
  assert.equal(fake.requests("POST", /\/compact$/).length, 1);

  const init = await turn(agent, "/init now");
  assert.equal(init.text, "Echo: Ran /init now");
  assert.deepEqual(fake.requests("POST", /\/command$/)[0].body, { name: "init", text: "now" });
  // An unknown command is a prompt.
  assert.equal((await turn(agent, "/unknown")).text, "Echo: /unknown");

  assert.deepEqual(await turn(agent, "/goal pause").then(({ text, error }) => ({ text, error })), { text: "", error: undefined });
  assert.equal((await turn(agent, "/goal")).text, "No goal is set.");
  const goal = await turn(agent, "/goal ship it");
  assert.equal(goal.text, "Echo: Working on the goal");
  assert.equal((await turn(agent, "/goal")).text, "Goal (complete, 1 round): ship it\n\nDone");
});

test("a session OpenCode no longer has starts over for the worker's history, and plan mode runs the plan agent", async (t) => {
  const fake = fakeOpenCode(t);
  const firstHost = fakeHost();
  const first = await openOpenCode(t, fake, { host: firstHost.host });
  await turn(first, "hello");
  await first.close();

  const { seen, host } = fakeHost();
  const reopened = await openOpenCode(t, fake, { host, session: firstHost.seen.saved[0], interactionMode: "plan" });
  // The new server does not know the old one's sessions. As T3 Code's resume fallback, the new session's first prompt
  // carries the thread's history from the worker.
  assert.deepEqual(seen.notices, []);
  assert.equal(reopened.lostSession, true);
  assert.equal(reopened.prepare(), undefined, "an open server needs no start before the turn");
  await turn(reopened, "plan this");
  assert.equal(reopened.lostSession, false);
  const created = fake.requests("POST", "/api/session").at(-1).body;
  assert.equal(created.agent, "plan");
  assert.deepEqual(created.permissions.slice(3, 5), [
    { action: "edit", resource: "*", effect: "deny" }, { action: "edit", resource: "/plans/*", effect: "allow" },
  ]);
  assert.equal(seen.saved.length, 1);
});

test("a saved session reopens on the same server and refuses what it asked before, and a fresh one starts over", async (t) => {
  const server = await externalServer(t);
  const runtime = { env: { HOME: server.root, PATH: "/usr/bin:/bin" }, serverUrl: server.url, serverPassword: "pw" };
  const firstHost = fakeHost();
  const first = await openOpenCode(t, server, { runtime, host: firstHost.host });
  await turn(first, "LEAVE requests open");
  const [id] = firstHost.seen.saved;
  // A loopback server gets tncode's tools.
  assert.equal(server.requests("PUT", /^\/api\/experimental\/mcp\//).length, 2);
  await first.close();
  assert.equal(server.requests("DELETE", /^\/api\/experimental\/mcp\//).length, 2);

  const { seen, host } = fakeHost();
  const agent = await openOpenCode(t, server, { runtime, host, session: id, permission: "fullAccess", model: "openai/gpt-5.5", effort: "high" });
  assert.deepEqual(seen.notices, []);
  assert.deepEqual(server.requests("POST", `/api/session/${id}/permission/per_old/reply`).map(({ body }) => body),
    [{ decision: "reject" }]);
  assert.equal(server.requests("DELETE", `/api/session/${id}/form/frm_old`).length, 1);
  await turn(agent, "more");
  assert.equal(server.requests("POST", "/api/session").length, 1);
  assert.deepEqual(server.requests("PATCH", `/api/session/${id}`).at(-1).body.permissions[0], { action: "*", resource: "*", effect: "allow" });
  assert.deepEqual(server.requests("POST", `/api/session/${id}/model`).at(-1).body,
    { model: { providerID: "openai", id: "gpt-5.5", variant: "high" } });

  await agent.freshSession();
  assert.equal(seen.usage.at(-1), undefined);
  await turn(agent, "fresh");
  assert.equal(server.requests("POST", "/api/session").length, 2);
  assert.equal(seen.saved.length, 1);
});

test("each session gets tncode's addition to the system prompt once, as an instruction entry", async (t) => {
  const fake = fakeOpenCode(t);
  const { seen, host } = fakeHost();
  const agent = await openOpenCode(t, fake, { host });
  const entries = () => fake.requests("PUT", /\/instructions\/entries\//).map(({ path, body }) => [path, body]);
  await turn(agent, "one");
  await turn(agent, "two");
  // A fresh session gets its own.
  await agent.freshSession();
  await turn(agent, "three");
  assert.deepEqual(entries(), seen.saved.map((id) =>
    [`/api/experimental/session/${id}/instructions/entries/tncode`, { value: chatInstructions }]));
  assert.equal(seen.saved.length, 2);

  // An OpenCode without session instructions runs the thread without them.
  const older = fakeOpenCode(t, { FAKE_OPENCODE_NO_INSTRUCTIONS: "1" });
  const reply = await turn(await openOpenCode(t, older), "hello");
  assert.deepEqual([reply.text, reply.error], ["Echo: hello", undefined]);
  assert.equal(older.requests("PUT", /\/instructions\/entries\//).length, 1);
});

test("a fork's session is OpenCode's copy of the source session before the turn after the fork's, in the thread's folder", async (t) => {
  const server = await externalServer(t);
  const runtime = { env: { HOME: server.root, PATH: "/usr/bin:/bin" }, serverUrl: server.url, serverPassword: "pw" };
  const sourceHost = fakeHost();
  const source = await openOpenCode(t, server, { runtime, host: sourceHost.host });
  const first = await turn(source, "one");
  const second = await turn(source, "two");
  const [id] = sourceHost.seen.saved;
  // Each turn names its prompt, a message of the session; a compaction names none.
  const prompts = server.requests("POST", `/api/session/${id}/prompt`).map(({ body }) => body.id);
  assert.deepEqual([first.cursor, second.cursor], prompts);
  assert.equal((await turn(source, "/compact")).cursor, undefined);

  const elsewhere = join(server.root, "elsewhere");
  mkdirSync(elsewhere);
  const { seen, host } = fakeHost();
  const agent = await openOpenCode(t, server, { runtime, host, cwd: elsewhere, permission: "fullAccess" });
  // A turn the session has gone on from is cut before the prompt after it; without that prompt OpenCode is not asked.
  assert.equal(await agent.fork({ session: id, cursor: prompts[0], latest: false }), false);
  assert.equal(server.requests("POST", `/api/session/${id}/fork`).length, 0);
  assert.equal(await agent.fork({ session: id, cursor: prompts[0], latest: false, next: prompts[1] }), true);
  assert.deepEqual(server.requests("POST", `/api/session/${id}/fork`).map(({ body }) => body), [{ before: prompts[1] }]);
  const [copy] = seen.saved;
  assert.notEqual(copy, id);
  assert.deepEqual(server.requests("POST", `/api/session/${copy}/move`).map(({ body }) => body), [{ directory: elsewhere }]);
  assert.equal(agent.lostSession, false);
  // The fork's turns run in the copy, with the thread's own settings, and the copy is made once.
  await turn(agent, "next");
  assert.equal(server.requests("POST", "/api/session").length, 1);
  assert.equal(server.requests("POST", `/api/session/${copy}/prompt`).length, 1);
  assert.deepEqual(server.requests("PATCH", `/api/session/${copy}`).at(-1).body.permissions[0], { action: "*", resource: "*", effect: "allow" });
  assert.equal(await agent.fork({ session: id, latest: true }), false);
  assert.equal(server.requests("POST", `/api/session/${id}/fork`).length, 1);

  // A turn that is still the session's last takes the whole session, which stays in a folder it is already in.
  const wholeHost = fakeHost();
  const whole = await openOpenCode(t, server, { runtime, host: wholeHost.host });
  assert.equal(await whole.fork({ session: id, latest: true }), true);
  assert.deepEqual(server.requests("POST", `/api/session/${id}/fork`).at(-1).body, {});
  assert.equal(server.requests("POST", `/api/session/${wholeHost.seen.saved[0]}/move`).length, 0);

  // A session or a prompt OpenCode no longer has leaves the fork to start a new session, which the worker gives the
  // history.
  const lostHost = fakeHost();
  const lost = await openOpenCode(t, server, { runtime, host: lostHost.host });
  await assert.rejects(lost.fork({ session: "ses_gone", latest: true }));
  await assert.rejects(lost.fork({ session: id, latest: false, next: "msg_unknown" }));
  assert.deepEqual(lostHost.seen.saved, []);
  await turn(lost, "next");
  assert.equal(server.requests("POST", "/api/session").length, 2);
  assert.equal(lostHost.seen.saved.length, 1);
});

test("closing stops the server, and a server that stops ends the turn", async (t) => {
  const fake = fakeOpenCode(t);
  const agent = await openOpenCode(t, fake);
  const [start] = fake.starts();
  const running = turn(agent, "STUCK", { onText: () => process.kill(start.pid, "SIGKILL") });
  assert.deepEqual(await running.then(({ error }) => error), "The OpenCode server stopped. Send the message again to restart it.");
  // The worker's prepare starts a new server before the next turn's prompt is put together.
  await agent.prepare();
  assert.equal(fake.starts().length, 2);
  // The new fake server does not have the session, so the worker hands the thread's history to the new one.
  assert.equal(agent.lostSession, true);
  assert.equal((await turn(agent, "back")).text, "Echo: back");
  assert.equal(agent.lostSession, false);
  const [, restarted] = fake.starts();
  assert.equal(fake.starts().length, 2);
  await agent.close();
  await until(() => !alive(restarted.pid));
});

test("a busy database is retried, and a server that fails to start says why", async (t) => {
  const locked = fakeOpenCode(t);
  locked.runtime.env.FAKE_OPENCODE_LOCKED = join(locked.root, "locked");
  const agent = await openOpenCode(t, locked);
  assert.equal(locked.starts().length, 2);
  await agent.close();

  const failing = fakeOpenCode(t, { FAKE_OPENCODE_FAIL_START: "1" });
  await assert.rejects(open({ cwd: failing.cwd, model: "opencode/big-pickle", permission: "supervised", runtime: failing.runtime,
    host: fakeHost().host }), /OpenCode server exited before startup completed \(code: 3\)\.\nError: the fake server could not start/);
  await assert.rejects(open({ cwd: failing.cwd, model: "big-pickle", permission: "supervised", runtime: failing.runtime,
    host: fakeHost().host }), /must use the provider\/model format/);
});

test("limits come from the server's workspace usage, else are unavailable", async (t) => {
  const resetsAt = Date.parse("2030-01-01T00:00:00Z");
  const fake = fakeOpenCode(t, { FAKE_OPENCODE_LIMITS: JSON.stringify({ workspace: { id: "w", usageURL: "https://opencode.ai" },
    go: { rolling: { percent: 25, limited: false, resetsAt }, weekly: { percent: 50, limited: false, resetsAt },
      monthly: { percent: 75, limited: false, resetsAt } }, budgets: [] }) });
  assert.deepEqual((await readLimits({ runtime: fake.runtime, cwd: fake.root })).windows.map(({ id, usedPercent }) => [id, usedPercent]),
    [["go_rolling", 25], ["go_weekly", 50], ["go_monthly", 75]]);
  const none = fakeOpenCode(t);
  assert.deepEqual(await readLimits({ runtime: none.runtime, cwd: none.root }), { error: "unavailable" });
});

test("OpenCode Go's key on this Mac reads its usage without a server", async (t) => {
  const fake = fakeOpenCode(t, { OPENCODE_AUTH_CONTENT: JSON.stringify({ "opencode-go": { type: "api", key: "go-key" } }) });
  const original = globalThis.fetch;
  t.after(() => { globalThis.fetch = original; });
  const calls = [];
  globalThis.fetch = async (url, init) => {
    calls.push([String(url), init.headers.Authorization]);
    return new Response(JSON.stringify({ usage: {
      rolling: { percent: 1, resetsAt: "2030-01-01T00:00:00Z" }, weekly: { percent: 2, resetsAt: "2030-01-01T00:00:00Z" },
      monthly: { percent: 3, resetsAt: "2030-01-01T00:00:00Z" },
    } }), { headers: { "content-type": "application/json" } });
  };
  const reading = await readLimits({ runtime: fake.runtime, cwd: fake.root });
  assert.deepEqual(calls, [["https://opencode.ai/zen/go/v1/usage", "Bearer go-key"]]);
  assert.deepEqual(reading.windows.map(({ id, kind, usedPercent }) => [id, kind, usedPercent]),
    [["go_rolling", "session", 1], ["go_weekly", "weekly", 2], ["go_monthly", "monthly", 3]]);
  assert.equal(fake.starts().length, 0);
});

test("text generation runs a session that may use no tools and removes it", async (t) => {
  const fake = fakeOpenCode(t);
  const text = await generateOpenCodeText({
    model: "opencode/seaglass-alpha-free", effort: "low", runtime: fake.runtime, cwd: fake.cwd,
    systemPrompt: "Write a commit message.", prompt: "diff",
  });
  assert.equal(text, "Echo: Write a commit message.\n\ndiff");
  const [created] = fake.requests("POST", "/api/session");
  assert.deepEqual(created.body.permissions, [{ action: "*", resource: "*", effect: "ask" }]);
  assert.deepEqual(created.body.model, { providerID: "opencode", id: "seaglass-alpha-free", variant: "low" });
  assert.equal(fake.requests("DELETE", /^\/api\/session\//).length, 1);
  await until(() => !alive(fake.starts()[0].pid));
});

test("prompt-only generation denies every OpenCode tool", async (t) => {
  const fake = fakeOpenCode(t);
  await generateOpenCodeText({
    model: "opencode/seaglass-alpha-free", runtime: fake.runtime, cwd: fake.cwd,
    systemPrompt: "Write a thread title.", prompt: "conversation", promptOnly: true,
  });
  const [created] = fake.requests("POST", "/api/session");
  assert.deepEqual(created.body.permissions, [{ action: "*", resource: "*", effect: "deny" }]);
  assert.equal(fake.requests("DELETE", /^\/api\/session\//).length, 1);
});
