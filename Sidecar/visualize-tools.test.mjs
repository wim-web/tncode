import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { McpClient, StreamableHttpTransport } from "@earendil-works/pi-mcp";
import { startMcpServer } from "./mcp-server.mjs";
import { copyWidgets, createVisualizeTools, piShowWidget, piWidget, visualizeServerName, widgetFolder } from "./visualize-tools.mjs";

function folder(t) {
  const directory = mkdtempSync(join(tmpdir(), "tncode-widgets-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  return directory;
}

async function serve(t, options) {
  const server = await startMcpServer({ name: visualizeServerName, tools: createVisualizeTools(options).tools });
  t.after(() => server.close());
  const client = new McpClient({ name: "another-agent", version: "1.0.0" });
  await client.connect(new StreamableHttpTransport({ url: server.config.url, headers: server.config.headers }));
  t.after(() => client.close());
  return { server, client };
}

const text = (result) => result.content[0].text;

test("the visualize server offers Claude Desktop's read_me and show_widget under the same names", async (t) => {
  const { server, client } = await serve(t, { sessionDir: folder(t), currentTurn: () => "turn" });
  assert.equal(server.config.name, "visualize");
  assert.equal(client.serverInfo.name, "visualize");
  const tools = await client.listTools();
  assert.deepEqual(tools.map(({ name, annotations }) => [name, annotations]),
    [["read_me", { readOnlyHint: true }], ["show_widget", { readOnlyHint: true }]]);
  const show = tools.find(({ name }) => name === "show_widget");
  assert.deepEqual(show.inputSchema.required, ["title", "widget_code"]);
  assert.deepEqual(Object.keys(show.inputSchema.properties), ["loading_messages", "title", "widget_code"]);
  assert.equal(piShowWidget, "mcp__visualize__show_widget");
});

test("read_me hands over the core rules and only the modules asked for", async (t) => {
  const { client } = await serve(t, { sessionDir: folder(t), currentTurn: () => undefined });
  const core = text(await client.callTool("read_me", {}));
  assert.match(core, /--color-text-secondary/);
  assert.match(core, /--font-sans/);
  assert.doesNotMatch(core, /## mockup/);

  const chosen = text(await client.callTool("read_me", { modules: ["mockup", "chart", "mockup"], platform: "desktop" }));
  assert(chosen.startsWith(core));
  assert.equal(chosen.match(/## mockup/g).length, 1);
  assert.match(chosen, /## chart/);
  assert.doesNotMatch(chosen, /## diagram/);

  const wrong = await client.callTool("read_me", { modules: ["slides"] });
  assert.equal(wrong.isError, true);
});

test("show_widget saves the HTML in the history folder and tells the agent it is shown", async (t) => {
  const sessionDir = folder(t);
  const shown = [];
  const { client } = await serve(t, { sessionDir, currentTurn: () => "turn", onShown: (widget) => shown.push(widget) });

  const result = await client.callTool("show_widget", {
    loading_messages: ["Drawing the launch states"],
    title: "  launch_states ",
    widget_code: "<svg viewBox=\"0 0 10 10\"></svg>",
  });
  assert.equal(result.isError, undefined);
  const answer = JSON.parse(text(result));
  assert.equal(answer.status, "shown");
  assert.equal(answer.title, "launch_states");
  assert.match(answer.widget, /^[0-9A-F-]{36}$/);
  assert.match(answer.note, /above your reply/);
  assert.deepEqual(shown, [{ id: answer.widget, title: "launch_states" }]);
  const file = join(sessionDir, widgetFolder, answer.widget + ".html");
  assert.equal(readFileSync(file, "utf8"), "<svg viewBox=\"0 0 10 10\"></svg>");
  assert.equal(statSync(file).mode & 0o777, 0o600);
  assert.equal(statSync(join(sessionDir, widgetFolder)).mode & 0o777, 0o700);

  // A title of spaces or empty code shows nothing.
  assert.equal((await client.callTool("show_widget", { title: "  ", widget_code: "<p>x</p>" })).isError, true);
  assert.equal((await client.callTool("show_widget", { title: "empty", widget_code: " \n" })).isError, true);
  assert.equal((await client.callTool("show_widget", { widget_code: "<p>x</p>" })).isError, true);
  assert.equal(shown.length, 1);
  assert.equal(readdirSync(join(sessionDir, widgetFolder)).length, 1);
});

test("show_widget shows nothing outside a turn", async (t) => {
  const sessionDir = folder(t);
  const shown = [];
  const { client } = await serve(t, { sessionDir, currentTurn: () => undefined, onShown: (widget) => shown.push(widget) });
  const result = await client.callTool("show_widget", { title: "late", widget_code: "<p>late</p>" });
  assert.equal(result.isError, true);
  assert.match(text(result), /only while a turn runs/);
  assert.deepEqual(shown, []);
  assert.equal(existsSync(join(sessionDir, widgetFolder)), false);
});

test("piWidget reads the widget only from a successful show_widget result", () => {
  const id = "0f8fad5b-d9cb-469f-a165-70867728950e";
  const result = (toolName, value, extra = {}) => ({
    role: "toolResult", toolName, content: [{ type: "text", text: JSON.stringify(value) }], ...extra,
  });
  assert.deepEqual(piWidget(result(piShowWidget, { status: "shown", widget: id, title: "flow" })),
    { id: id.toUpperCase(), title: "flow" });
  assert.equal(piWidget(result(piShowWidget, { status: "shown", widget: id, title: "flow" }, { isError: true })), undefined);
  assert.equal(piWidget(result("mcp__tncode__read_thread", { status: "shown", widget: id, title: "flow" })), undefined);
  assert.equal(piWidget(result(piShowWidget, { status: "shown", widget: "../x", title: "flow" })), undefined);
  assert.equal(piWidget(result(piShowWidget, { status: "saved", widget: id, title: "flow" })), undefined);
  assert.equal(piWidget({ role: "toolResult", toolName: piShowWidget, content: [{ type: "text", text: "not json" }] }), undefined);
  assert.equal(piWidget({ role: "assistant", content: [] }), undefined);
  assert.equal(piWidget(undefined), undefined);
});

test("copyWidgets copies the named widgets once and skips missing or invalid ones", (t) => {
  const from = folder(t);
  const to = folder(t);
  const kept = "0F8FAD5B-D9CB-469F-A165-70867728950E";
  const other = "7C9E6679-7425-40DE-944B-E07FC1F90AE7";
  const missing = "16FD2706-8BAF-433B-82EB-8C7FADA847DA";
  mkdirSync(join(from, widgetFolder));
  writeFileSync(join(from, widgetFolder, kept + ".html"), "<p>kept</p>");
  writeFileSync(join(from, widgetFolder, other + ".html"), "<p>other</p>");

  copyWidgets(from, to, []);
  assert.equal(existsSync(join(to, widgetFolder)), false);

  copyWidgets(from, to, [kept, kept, missing, "../escape"]);
  assert.deepEqual(readdirSync(join(to, widgetFolder)), [kept + ".html"]);
  assert.equal(readFileSync(join(to, widgetFolder, kept + ".html"), "utf8"), "<p>kept</p>");

  // A widget already in the destination stays as it is.
  writeFileSync(join(to, widgetFolder, kept + ".html"), "<p>edited</p>");
  copyWidgets(from, to, [kept]);
  assert.equal(readFileSync(join(to, widgetFolder, kept + ".html"), "utf8"), "<p>edited</p>");
});
