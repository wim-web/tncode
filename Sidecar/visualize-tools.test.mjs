import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";
import { McpClient, StreamableHttpTransport } from "@earendil-works/pi-mcp";
import { startMcpServer } from "./mcp-server.mjs";
import { copyWidgets, createVisualizeTools, piShowWidget, piWidget, visualizeServerName, widgetFolder } from "./visualize-tools.mjs";

const png = Buffer.from("89504e470d0a1a0a0000000d49484452", "hex");
const pngURL = `data:image/png;base64,${png.toString("base64")}`;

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
const saved = (sessionDir, result) => {
  assert.equal(result.isError, undefined, text(result));
  const { widget } = JSON.parse(text(result));
  return readFileSync(join(sessionDir, widgetFolder, widget + ".html"), "utf8");
};

test("tncode_visualize offers read_me and show_widget", async (t) => {
  const { server, client } = await serve(t, { sessionDir: folder(t), currentTurn: () => "turn" });
  assert.equal(server.config.name, "tncode_visualize");
  assert.equal(client.serverInfo.name, "tncode_visualize");
  const tools = await client.listTools();
  assert.deepEqual(tools.map(({ name, annotations }) => [name, annotations]),
    [["read_me", { readOnlyHint: true }], ["show_widget", { readOnlyHint: true }]]);
  const show = tools.find(({ name }) => name === "show_widget");
  assert.deepEqual(show.inputSchema.required, ["title"]);
  assert.deepEqual(Object.keys(show.inputSchema.properties), ["loading_messages", "title", "widget_code", "path"]);
  assert.equal(piShowWidget, "mcp__tncode_visualize__show_widget");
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
  for (const source of [{}, { widget_code: "<p>x</p>", path: "x.html" }]) {
    const invalid = await client.callTool("show_widget", { title: "invalid", ...source });
    assert.equal(invalid.isError, true);
    assert.match(text(invalid), /exactly one of widget_code or path/);
  }
  assert.equal(shown.length, 1);
  assert.equal(readdirSync(join(sessionDir, widgetFolder)).length, 1);
});

test("show_widget captures a workspace HTML file with image paths relative to that file", async (t) => {
  const cwd = folder(t);
  const sessionDir = folder(t);
  const nested = join(cwd, "previews");
  mkdirSync(nested);
  writeFileSync(join(nested, "near & far.png"), png);
  writeFileSync(join(cwd, "root.gif"), "GIF89a");
  const path = join(nested, "design.HTM");
  const markup = `<!doctype html><html><head><title>Detail</title><script>const x = '<img src="unused.png">';</script>
</head><body><!-- <img src="unused.png"> --><IMG alt="a > b" SRC='near%20&amp;%20far.png?cache=1#crop'>
<img src=../root.gif><img src="https://example.invalid/test.jpg"><img src="data:image/png;base64,already">
<svg><image href="unused.png"/></svg></body></html>`;
  writeFileSync(path, markup);
  const { client } = await serve(t, { cwd, toolPermission: "fullAccess", sessionDir, currentTurn: () => "turn" });
  const expected = markup.replace("SRC='near%20&amp;%20far.png?cache=1#crop'", `src="${pngURL}"`)
    .replace("src=../root.gif", 'src="data:image/gif;base64,R0lGODlh"');
  const relative = await client.callTool("show_widget", { title: "detail", path: "previews/design.HTM" });
  const absolute = await client.callTool("show_widget", { title: "whole_page", path });
  rmSync(nested, { recursive: true });
  rmSync(join(cwd, "root.gif"));
  assert.equal(saved(sessionDir, relative), expected);
  assert.equal(saved(sessionDir, absolute), expected);
});

test("show_widget captures inline local images from the workspace and keeps the surrounding source", async (t) => {
  const cwd = folder(t);
  const sessionDir = folder(t);
  const jpeg = Buffer.from("ffd8ffe0", "hex");
  const webp = Buffer.from("RIFF\0\0\0\0WEBP");
  const jpegPath = join(cwd, "photo.jpg");
  writeFileSync(jpegPath, jpeg);
  writeFileSync(join(cwd, "detail.webp"), webp);
  const { client } = await serve(t, { cwd, sessionDir, toolPermission: "fullAccess", currentTurn: () => "turn" });
  const result = await client.callTool("show_widget", { title: "inline", widget_code:
    `<template><img src='${pathToFileURL(jpegPath)}'></template><img alt='example' src=detail.webp><img src=//example.invalid/remote.png>` });
  assert.equal(saved(sessionDir, result), `<template><img src="data:image/jpeg;base64,${jpeg.toString("base64")}"></template>` +
    `<img alt='example' src="data:image/webp;base64,${webp.toString("base64")}"><img src=//example.invalid/remote.png>`);
});

test("restricted threads can still show inline widgets without reading workspace files", async (t) => {
  const cwd = folder(t);
  writeFileSync(join(cwd, "preview.html"), "<p>Preview</p>");
  writeFileSync(join(cwd, "photo.png"), png);
  for (const toolPermission of ["supervised", "autoAcceptEdits", "auto"]) {
    const sessionDir = folder(t);
    const { client } = await serve(t, { cwd, toolPermission, sessionDir, currentTurn: () => "turn" });
    const render = (source) => client.callTool("show_widget", { title: "preview", ...source });
    for (const source of [{ path: "preview.html" }, { widget_code: "<img src=photo.png>" }]) {
      const result = await render(source);
      assert.equal(result.isError, true);
      assert.match(text(result), /require Full access/);
    }
    assert.equal(existsSync(join(sessionDir, widgetFolder)), false);
    const inline = `<img src="${pngURL}"><p>Preview</p>`;
    assert.equal(saved(sessionDir, await render({ widget_code: inline })), inline);
  }
});

test("show_widget rejects escapes, outside symlinks and invalid input without saving a widget", async (t) => {
  const parent = folder(t);
  const cwd = join(parent, "workspace");
  const sibling = join(parent, "workspace-other");
  mkdirSync(cwd);
  mkdirSync(sibling);
  writeFileSync(join(sibling, "outside.html"), "<p>Outside</p>");
  writeFileSync(join(sibling, "outside.png"), png);
  symlinkSync(join(sibling, "outside.html"), join(cwd, "link.html"));
  symlinkSync(sibling, join(cwd, "assets"));
  mkdirSync(join(cwd, "directory.html"));
  writeFileSync(join(cwd, "wrong.txt"), "<p>Wrong extension</p>");
  writeFileSync(join(cwd, "invalid.html"), Buffer.from([0xff]));
  writeFileSync(join(cwd, "empty.html"), " \n");
  writeFileSync(join(cwd, "wrong.png"), "<svg></svg>");
  const sessionDir = folder(t);
  const { client } = await serve(t, { cwd, toolPermission: "fullAccess", sessionDir, currentTurn: () => "turn" });
  const invalid = [
    [{ path: "../workspace-other/outside.html" }, /inside the thread workspace/],
    [{ path: join(sibling, "outside.html") }, /inside the thread workspace/],
    [{ path: "link.html" }, /inside the thread workspace/],
    [{ path: "assets/outside.html" }, /inside the thread workspace/],
    [{ path: "directory.html" }, /regular files/],
    [{ path: "wrong.txt" }, /\.html or .htm/],
    [{ path: "invalid.html" }, /UTF-8/],
    [{ path: "empty.html" }, /empty/],
    [{ widget_code: "<p>\0</p>" }, /valid HTML text/],
    [{ widget_code: "<img src='assets/outside.png'>" }, /inside the thread workspace/],
    [{ widget_code: "<img src='%2e%2e/workspace-other/outside.png'>" }, /inside the thread workspace/],
    [{ widget_code: '<img src="' + pathToFileURL(join(sibling, "outside.png")) + '">' }, /inside the thread workspace/],
    [{ widget_code: "<img src='wrong.png'>" }, /PNG, JPEG, WebP or GIF/],
    [{ widget_code: "<img src='missing.png'>" }, /Could not read/],
    [{ widget_code: "<img src='%not-a-path'>" }, /valid file path/],
  ];
  for (const [source, error] of invalid) {
    const result = await client.callTool("show_widget", { title: "invalid", ...source });
    assert.equal(result.isError, true, JSON.stringify(source));
    assert.match(text(result), error);
  }
  assert.equal(existsSync(join(sessionDir, widgetFolder)), false);
});

test("show_widget limits input characters and the final UTF-8 HTML size over MCP", async (t) => {
  const cwd = folder(t);
  const sessionDir = folder(t);
  const { client } = await serve(t, { cwd, toolPermission: "fullAccess", sessionDir, currentTurn: () => "turn" });
  const render = (source) => client.callTool("show_widget", { title: "size", ...source });
  const code = "é".repeat(400_000);
  assert.equal(saved(sessionDir, await render({ widget_code: code })), code);
  assert.equal((await render({ widget_code: code + "!" })).isError, true);
  const fileCode = "🙂".repeat(400_000);
  writeFileSync(join(cwd, "multibyte.html"), fileCode);
  assert.equal(saved(sessionDir, await render({ path: "multibyte.html" })), fileCode);
  writeFileSync(join(cwd, "too_long.html"), "x".repeat(400_001));
  assert.match(text(await render({ path: "too_long.html" })), /at most 400,000 characters/);

  const bytes = Buffer.alloc(4 * 1024 * 1024);
  png.copy(bytes);
  writeFileSync(join(cwd, "large.png"), bytes);
  const image = "<img src=large.png>";
  const result = await render({ widget_code: image.repeat(2) });
  assert.equal(result.isError, true);
  assert.match(text(result), /at most 8 MiB/);
  assert.equal(readdirSync(join(sessionDir, widgetFolder)).length, 2);
  assert.equal(saved(sessionDir, await render({ widget_code: image })), `<img src="data:image/png;base64,${bytes.toString("base64")}">`);

  const nearLimit = Buffer.alloc(6 * 1024 * 1024 - 96);
  png.copy(nearLimit);
  writeFileSync(join(cwd, "almost.png"), nearLimit);
  writeFileSync(join(cwd, "tiny.png"), png);
  const shrunk = await render({ widget_code: `<img src=almost.png><img src='tiny.png?${"x".repeat(1_000)}'>` });
  const captured = saved(sessionDir, shrunk);
  assert.ok(Buffer.byteLength(captured) <= 8 * 1024 * 1024);
  assert.ok(captured.endsWith(`<img src="${pngURL}">`));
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
  assert.equal(piWidget(result("mcp__tncode_threads__read_thread", { status: "shown", widget: id, title: "flow" })), undefined);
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
