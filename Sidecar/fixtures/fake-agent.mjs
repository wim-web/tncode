// A stand-in agent adapter for agent-worker.test.mjs: it answers each prompt by its first word.
export async function open({ model, effort, permission, session, mcp: servers, runtime, contextWindows, host }) {
  const server = (name) => servers.find((entry) => entry.name === name);
  const threads = server("tncode_threads");
  if (!session) host.saveSession("fake-session-1");
  host.notice("info", `opened ${model}`);
  let steered = [];
  // The session the next turn runs in; a fresh session replaces it.
  let current = session ?? "fake-session-1";
  let fresh = 0;
  let backgroundStops = 0;
  // A session named "gone" is one the agent could not load, as Codex and Copilot find out when they open. The word
  // "lose" is a turn that finds its session gone, as Claude Code finds out when the turn starts. Either way the next
  // turn runs in a new session and answers with the prompt it got.
  let lost = session === "gone";
  // A session named "missing" is one the agent finds gone only once it starts, which Claude Code, Copilot and
  // OpenCode do ahead of the turn (prepare): the turn that follows already runs in a new session.
  let unstarted = session === "missing";
  let recovered = 0;
  const replaceLost = () => {
    current = `fake-recovered-${++recovered}`;
    host.saveSession(current);
    lost = false;
  };
  const agent = {
    supportsImages: true,
    get lostSession() { return lost; },
    prepare() {
      if (!unstarted) return undefined;
      return Promise.resolve().then(() => {
        unstarted = false;
        lost = true;
      });
    },
    contextWindow: model === "gpt-tiny" ? 30_000 : undefined,
    // A model named gpt-skills lists skills the way the Claude and Codex adapters return them.
    skills: model === "gpt-skills" ? [
      { name: "review", shortDescription: "Review the diff", description: "Reviews every change.", scope: "repo",
        path: "/repo/.codex/skills/review/SKILL.md", enabled: true },
      { name: "deploy", description: "Ships it.", scope: "user", path: "/home/.claude/skills/deploy/SKILL.md" },
      { name: "off", description: "Turned off.", enabled: false },
      { name: "model-only", description: "Only Claude calls it.", userInvocable: false },
      { name: "Review", description: "Same name, other case." },
      { name: " ", description: "No name." },
    ] : undefined,
    // A model named gpt-commands lists its own slash commands the way the OpenCode adapter returns them.
    commands: model === "gpt-commands" ? [
      { name: "compact", builtin: true }, { name: "init", description: " guided setup " }, { name: "Init" },
      { name: "two words" }, { name: "" },
    ] : undefined,
    // `/compact` is this agent's compaction command, as it is Claude Code's.
    compacts: (text) => text.trim() === "/compact",
    async turn({ text, images, mentions, onText, onActivity, signal }) {
      if (unstarted) {
        unstarted = false;
        lost = true;
        return { text: "", error: "The session is gone." };
      }
      if (lost) {
        replaceLost();
        return { text: `prompt=${text}` };
      }
      if (text.split(/\s/, 1)[0] === "lose") {
        lost = true;
        return { text: "", error: "The session is gone." };
      }
      if (text.trim() === "/compact") {
        // A model named gpt-slow-compact compacts until the turn stops.
        if (model === "gpt-slow-compact") {
          await new Promise((resolve) => signal.addEventListener("abort", resolve, { once: true }));
          return { text: "" };
        }
        host.contextCompaction(31_000, { beforeTokens: 250_000, idleAge: "1h 5m", ignored: true });
        return { text: "" };
      }
      const typed = mentions ? text.slice(mentions.from, mentions.to) : undefined;
      if (typed?.startsWith("mentions")) return { text: `typed=${typed}` };
      const word = text.split(/\s/, 1)[0];
      if (word === "mcp-servers") return { text: JSON.stringify(servers.map(({ name }) => name)) };
      if (word === "phases") return { text: "Final reply", progress: "First update\n\nSecond update" };
      if (word === "stream") {
        for (const text of ["A", "AB", "ABC"]) onText(text);
        onActivity("read");
        for (const text of ["D", "DE", "DEF"]) onText(text);
        await host.ask([{ header: "Next", prompt: "Continue?", options: [{ label: "Yes" }] }], signal);
        for (const text of ["G", "GH", "GHI"]) onText(text);
        await new Promise((resolve) => signal.addEventListener("abort", resolve, { once: true }));
        onText("GHIJ");
        return { text: "GHIJ" };
      }
      if (word === "approve") {
        onActivity("bash");
        const approved = await host.approve({ tool: "bash", details: "echo hi" });
        return { text: approved ? "approved" : "declined" };
      }
      if (word === "ask") {
        const result = await host.ask([{ header: "Color", prompt: "Pick one", options: [{ label: "Red" }, { label: "Blue" }] }], signal);
        return { text: JSON.stringify(result) };
      }
      if (word === "wait") {
        onText("partial reply");
        await new Promise((resolve) => signal.addEventListener("abort", resolve, { once: true }));
        return { text: "partial reply" };
      }
      if (word === "steer") {
        await new Promise((resolve) => setTimeout(resolve, 300));
        return { text: "steered: " + steered.join(",") };
      }
      // Also when the thread's history leads the prompt: the user's own words still open with it.
      if (word === "fail" || typed?.split(/\s/, 1)[0] === "fail") return { text: "", error: "The agent failed on purpose." };
      if (word === "subagents") {
        // The worker passes on what the app reads of each report and drops the rest.
        host.subagent({ nativeId: "task-1", status: "running", title: "Explore", prompt: "Map the repo", model: "m",
          startedAt: 1_000, completedAt: -1, stoppable: true, secret: "x" });
        host.subagent({ nativeId: "", status: "running" });
        host.subagent({ nativeId: "task-2", status: "sleeping" });
        host.subagentMessage({ nativeId: "task-1", id: "prompt:0", role: "user", text: "Map the repo" });
        host.subagentMessage({ nativeId: "task-1", id: "x", role: "system", text: "Not a role the app shows" });
        host.subagentActivity({ nativeId: "task-1", text: "rg open" });
        return { text: "delegated" };
      }
      if (word === "background") {
        // The worker passes on the shells the app can show and drops the rest.
        host.backgroundTasks([
          { id: "build", kind: "command", label: " npm run build ", startedAt: 1_000, secret: "x", command: " npm run build ",
            outputFile: "/tmp/claude-501/p/s/tasks/build.output" },
          { id: "watch", kind: "monitor", label: "tail -f log", startedAt: -1, command: 7, outputFile: "relative/watch.output" },
          { id: "serve", kind: "command", label: "serve", outputFile: "/etc/passwd" },
          { id: "", kind: "command", label: "no id" },
          { id: "agent", kind: "subagent", label: "Explore" },
        ]);
        host.backgroundTasks([]);
        return { text: "started" };
      }
      if (word === "which-session") return { text: current };
      if (word === "idle-mode") return { text: String(runtime.idleCompaction) };
      if (word === "server") return { text: JSON.stringify({ serverUrl: runtime.serverUrl, serverPassword: runtime.serverPassword }) };
      if (word === "dismiss") {
        host.resumeCompactionDismissed();
        return { text: "dismissed" };
      }
      if (word === "auto-compact") {
        onText("Before");
        host.contextCompaction(undefined);
        return { text: "After" };
      }
      if (word === "usage") {
        const reading = { usedTokens: 84_213, maxTokens: 200_000, autoCompactThreshold: 160_000 };
        host.contextUsage(reading);
        host.contextUsage({ ...reading });
        host.contextUsage({ usedTokens: 90_000.4, maxTokens: -1 });
        host.contextCompaction(30_000);
        host.contextUsage({ usedTokens: 90_000 });
        host.contextCompaction(undefined);
        host.contextWindow("claude-next-1", 256_000);
        host.contextWindow("claude-bad", 0);
        host.contextUsage(undefined);
        return { text: `counted window=${runtime.autoCompactWindow} known=${JSON.stringify(contextWindows)}` };
      }
      // "widget" says something, shows a widget with Claude Desktop's show_widget, then answers.
      if (word === "widget" || word === "widget-file") {
        const { McpClient, StreamableHttpTransport } = await import("@earendil-works/pi-mcp");
        const visualize = server("tncode_visualize");
        const client = new McpClient({ name: "fake-agent", version: "1.0.0" });
        await client.connect(new StreamableHttpTransport({ url: visualize.url, headers: visualize.headers }));
        try {
          const guide = await client.callTool("read_me", { modules: ["mockup"] }, { signal });
          const source = word === "widget-file" ? { path: "preview.html" } : { widget_code: "<p>Preparing</p>" };
          const shown = await client.callTool("show_widget", { title: "launch_states", ...source,
            loading_messages: ["Drawing"] }, { signal });
          return {
            progress: "Drawing the mock.",
            text: `guide=${guide.content[0].text.includes("## mockup")} shown=${shown.content[0].text}`,
          };
        } finally {
          await client.close();
        }
      }
      if (word === "read-thread" || word === "read-pr") {
        const { McpClient, StreamableHttpTransport } = await import("@earendil-works/pi-mcp");
        const mcp = word === "read-pr" ? server("tncode_pull_requests") : threads;
        const client = new McpClient({ name: "fake-agent", version: "1.0.0" });
        await client.connect(new StreamableHttpTransport({ url: mcp.url, headers: mcp.headers }));
        try {
          const result = word === "read-pr"
            ? await client.callTool("pull_request_read", { number: 42 }, { signal })
            : await client.callTool("read_thread", { threadId: text.split(/\s/)[1] }, { signal });
          return { text: result.content[0].text };
        } finally {
          await client.close();
        }
      }
      onActivity("read");
      onText("Hello");
      return {
        text: [model, permission, effort ?? "default", session ?? "new", `images=${images.length}`, threads.name,
          threads.url.startsWith("http://127.0.0.1:") ? "loopback" : "remote", text].join(" | "),
      };
    },
    async steer({ text }) {
      steered = [...steered, text];
      return true;
    },
    async stopSubagent(nativeId) {
      host.subagent({ nativeId, status: "cancelled", stoppable: false });
      return true;
    },
    // The first Stop on background work ends it; later ones find nothing it can stop.
    async stopBackgroundWork() {
      if (backgroundStops++ > 0) return false;
      host.backgroundTasks([]);
      return true;
    },
    async freshSession() {
      current = `fake-fresh-${++fresh}`;
      lost = false;
      host.saveSession(current);
    },
    async close() {},
  };
  // A model named gpt-forks… marks each turn and copies a session for a fork, as Codex, Claude Code and OpenCode do.
  // gpt-forks-refused cannot cut the session there, and gpt-forks-broken fails when asked.
  if (!model.startsWith("gpt-forks")) return agent;
  const answer = agent.turn;
  let turns = 0;
  agent.turn = async (input) => ({ ...await answer(input), cursor: `mark-${++turns}` });
  agent.fork = async (boundary) => {
    if (model === "gpt-forks-broken") throw new Error("The agent could not copy the session.");
    if (model === "gpt-forks-refused") return false;
    current = `fork of ${JSON.stringify(boundary)}`;
    lost = false;
    host.saveSession(current);
    return true;
  };
  return agent;
}
