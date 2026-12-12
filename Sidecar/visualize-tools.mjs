import { randomUUID } from "node:crypto";
import { copyFileSync, existsSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { toolError, toolJSON } from "./mcp-server.mjs";
import { maxWidgetCharacters, widgetHTML } from "./widget-html.mjs";

// `tncode_visualize` serves Claude Desktop's `read_me` and `show_widget` tools to each agent. Widget HTML stays in
// the thread's history folder (`visualizations/<id>.html`). The agent's transcript keeps a `visualization`
// record for it, and Pi keeps the call's result.

export const visualizeServerName = "tncode_visualize";
export const widgetFolder = "visualizations";
/** The name Pi gives show_widget, through mcp-bridge.mjs. */
export const piShowWidget = `mcp__${visualizeServerName}__show_widget`;
const piWidgetResultTools = new Set([piShowWidget, "mcp__visualize__show_widget"]);
const maxTitle = 200;
const modules = ["diagram", "mockup", "interactive", "chart", "data_viz", "art"];

const validID = (id) => typeof id === "string" && /^[a-f0-9-]{36}$/i.test(id);

// What the agent reads after a widget is shown, as T3 Code tells it after html_render.
const shownNote = "Shown to the user inline in this conversation, above your reply. Don't describe or repeat it; " +
  "reply with only what it doesn't already say.";

const coreRules = `# Widgets in tncode

show_widget renders HTML inline in the conversation. The sandboxed frame fills the reply column. Make it fit a
phone as well as a desktop. The frame grows up to 720px tall and scrolls inside beyond that.
The user sees it above your reply, and it stays in the conversation.

- Pass title and either widget_code (HTML or SVG) or path (an .html or .htm file). Put <style> and <script> inline.
- Keep the source within 400,000 characters and the saved HTML with embedded images within 8 MiB.
- In Full access, path reads an HTML file inside the thread workspace. Local PNG, JPEG, WebP and GIF <img src>
  files are embedded. Relative image paths start at the HTML file's folder for path and the workspace for widget_code.
  In other modes, use widget_code with inline SVG or data: URLs for images.
- Nothing loads from the network: external scripts, stylesheets, fonts, images, fetch and XHR are blocked. Use inline
  SVG and data: URLs, and draw charts yourself with SVG or canvas instead of a CDN library.
- Scripts run once the widget is shown. Links, form submissions, new windows, dialogs, the clipboard and storage that
  outlives the frame don't work. What the user does inside the widget doesn't reach you.
- Leave the background transparent and add no outer margin or padding: the conversation supplies the spacing.
- Use these CSS variables for every color, so the widget follows the app's light or dark theme:
  --color-text, --color-text-secondary, --color-background (the conversation behind the widget),
  --color-surface (cards and panels), --color-surface-muted, --color-border, --color-accent,
  --color-on-accent (text on --color-accent), --color-link, --color-success, --color-warning, --color-danger,
  --color-info, --color-code-background.
- Type: font-family var(--font-sans) at 14px for text and var(--font-mono) for code. --radius is the app's corner
  radius.
- title is a short snake_case name that tells this widget apart from others in the conversation.`;

const moduleRules = {
  diagram: `## diagram
Draw one <svg> with a viewBox about 680 units wide and width="100%". Keep text 12 to 14px, label every box and arrow,
draw arrows with marker-end, and fill shapes from the color variables. Lay the flow out left to right or top to bottom
so nothing crosses.`,
  mockup: `## mockup
Mock the real screen at its real size with realistic text, never lorem ipsum. Match the app the user is building: its
controls, spacing and states. To compare options or states, put them side by side or stacked, each with a short label,
and make controls that change state (tabs, toggles, menus) work with a little script.`,
  interactive: `## interactive
Keep the state in script and show each change right away. Use real <button>, <input> and <select> elements so the
keyboard works, and give every control a visible label.`,
  chart: `## chart
Draw with SVG: label both axes with units, start bars at zero, and add a legend only for more than one series. Use
font-variant-numeric: tabular-nums for numbers, and add a <title> to each mark for its exact value.`,
  data_viz: `## data_viz
Pick the simplest form that answers the question: a table, a bar chart or a line chart before anything unusual. Put the
data in the widget's script, sort it meaningfully, and highlight what matters with --color-accent while the rest stays
in --color-text-secondary.`,
  art: `## art
Use SVG or a canvas. Animate with CSS or requestAnimationFrame, and stop animations when
prefers-reduced-motion: reduce matches.`,
};

/** A widget's title as the transcript shows it. */
const shownTitle = (title) => title.trim().slice(0, maxTitle);

/**
 * read_me and show_widget for one thread. `sessionDir` is the thread's history folder; `currentTurn()` is the turn
 * in progress, if any; `onShown({ id, title })` hears of each widget once its HTML is saved.
 */
export function createVisualizeTools({ cwd, toolPermission, sessionDir, currentTurn, onShown = () => {} }) {
  const readMe = {
    name: "read_me",
    title: "Widget guidelines",
    description: "Loads the rules a show_widget widget follows in tncode: its CSS variables, size, what works inside " +
      "its frame, and advice for each kind of widget. Call it once before your first show_widget, and again for " +
      "another module. It is setup: don't mention it to the user.",
    inputSchema: {
      type: "object",
      properties: {
        modules: { type: "array", items: { type: "string", enum: modules }, description: "Which module(s) to load. Pick all that fit." },
        platform: { type: "string", enum: ["mobile", "desktop", "unknown"], description: "The same rules apply on all devices." },
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    async call({ modules: chosen = [] }) {
      const parts = [coreRules, ...[...new Set(chosen)].map((name) => moduleRules[name]).filter(Boolean)];
      return { content: [{ type: "text", text: parts.join("\n\n") }] };
    },
  };

  const showWidget = {
    name: "show_widget",
    title: "Show widget",
    description: "Shows an SVG or HTML widget (a diagram, chart, UI mockup, small tool or illustration) inline in " +
      "the conversation, above your reply. Provide exactly one of widget_code or path. Local file reads require Full access. " +
      "Call read_me before your first widget.",
    inputSchema: {
      type: "object",
      properties: {
        loading_messages: {
          type: "array", items: { type: "string" }, minItems: 1, maxItems: 4,
          description: "1–4 short lines about what is being drawn, in the user's language.",
        },
        title: {
          type: "string", minLength: 1, maxLength: maxTitle,
          description: "A short snake_case name that tells this widget apart from the others in the conversation, " +
            "e.g. checkout_flow_states rather than mockup.",
        },
        widget_code: {
          type: "string", minLength: 1, maxLength: maxWidgetCharacters,
          description: "The widget's inline HTML or SVG. Color it with the CSS variables from read_me, keep its " +
            "background transparent and give it no outer padding. Inline scripts run.",
        },
        path: {
          type: "string", minLength: 1,
          description: "Full access only. An absolute or workspace-relative path to an .html or .htm file inside the " +
            "thread workspace.",
        },
      },
      required: ["title"],
      additionalProperties: false,
    },
    annotations: { readOnlyHint: true },
    async call({ title, widget_code: code, path }) {
      if (!currentTurn()) return toolError("tncode shows a widget only while a turn runs.");
      const shown = shownTitle(title);
      if (!shown) return toolError("Give the widget a title.");
      if ((code === undefined) === (path === undefined)) return toolError("Provide exactly one of widget_code or path.");
      const html = widgetHTML({ cwd, toolPermission, code, path });
      const id = randomUUID().toUpperCase();
      const folder = join(sessionDir, widgetFolder);
      mkdirSync(folder, { recursive: true, mode: 0o700 });
      writeFileSync(join(folder, `${id}.html`), html, { mode: 0o600, flag: "wx", flush: true });
      onShown({ id, title: shown });
      return toolJSON({ status: "shown", widget: id, title: shown, note: shownNote });
    },
  };

  return { tools: [readMe, showWidget] };
}

/** The widget a Pi show_widget result shows, or undefined. */
export function piWidget(message) {
  if (message?.role !== "toolResult" || !piWidgetResultTools.has(message.toolName) || message.isError) return;
  const text = message.content?.find?.((block) => block?.type === "text")?.text;
  let result;
  try { result = JSON.parse(text); } catch { return; }
  return result?.status === "shown" && validID(result.widget) && typeof result.title === "string"
    ? { id: result.widget.toUpperCase(), title: result.title } : undefined;
}

/** Copies the HTML of `widgets` (ids) from one history folder to another, as a fork copies the records naming them. */
export function copyWidgets(from, to, widgets) {
  const ids = [...new Set(widgets)].filter(validID);
  if (!ids.length) return;
  mkdirSync(join(to, widgetFolder), { recursive: true, mode: 0o700 });
  for (const id of ids) {
    const source = join(from, widgetFolder, `${id}.html`);
    const destination = join(to, widgetFolder, `${id}.html`);
    if (existsSync(source) && !existsSync(destination)) copyFileSync(source, destination);
  }
}
