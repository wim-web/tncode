import { RouterProvider, createMemoryHistory, createRootRoute, createRoute, createRouter } from "@tanstack/react-router";
import { mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import type { ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { test } from "vitest";
import type { Session } from "../src/api";
import type { AccountLimits, Message, ModelPicker, PermissionPicker, ThreadList, ThreadState, WorkspacePicker } from "../src/shared/protocol";
import { attachments } from "../src/ui/attachments";
import { emptyThread } from "../src/ui/live";
import { ModelSheet } from "../src/ui/ModelSheet";
import { NewThreadView } from "../src/ui/NewThread";
import { Pairing } from "../src/ui/Pairing";
import { LanguageProvider } from "../src/ui/text";
import { ThreadListView } from "../src/ui/ThreadList";
import { ThreadScreenView } from "../src/ui/ThreadScreen";

// Writes each screen as a still page with the built styles, for RemotePageSnapshotTests to draw offscreen:
// `npm --prefix Remote run preview`, then the test with TNCODE_DESIGN_SNAPSHOTS and TNCODE_REMOTE_PREVIEW set.

const output = resolve(process.env.TNCODE_REMOTE_PREVIEW ?? "dist/preview");
const assets = resolve("dist/client/assets");
const styles = readdirSync(assets).filter((name) => name.endsWith(".css")).map((name) => readFileSync(join(assets, name), "utf8")).join("\n");

const now = Date.UTC(2026, 11, 11, 4, 30);
const threadID = "0F8FAD5B-D9CB-469F-A165-70867728950E";
const session: Session = { paired: true, device: "iPhone", appName: "tncode", dev: false, japanese: true };
const id = (digit: number) => `${String(digit).repeat(8)}-${String(digit).repeat(4)}-4${String(digit).repeat(3)}-8${String(digit).repeat(3)}-${String(digit).repeat(12)}`;

/** The sidebar as the Mac lays it out with Group by project and two-line rows on: a pinned card, then the folders. */
const list: ThreadList = {
  grouped: true, multiline: true, machine: { kind: "laptop", label: "MacBook Pro" },
  pinned: [{ id: id(1), title: "リリースの準備", project: "tncode", projectID: "p1", monogram: "TN", pinned: true, provider: "claude",
    canSnooze: true, updatedAt: now - 20 * 60_000, pullRequest: { text: "+2", state: "open", checks: "pending", label: "PR" } }],
  projects: [
    { id: "p1", title: "tncode", monogram: "TN", model: { provider: "claude", name: "Fable 5.2", effort: "High" }, threads: [
      { id: threadID, title: "リモートアクセスの段階 2", status: "working", receded: true, updatedAt: now, provider: "claude", subagents: 2, terminals: 1 },
      { id: id(2), title: "サイドバーの並び順が保存されない", status: "done", provider: "claude", canSnooze: true,
        pullRequest: { text: "131", state: "open", checks: "passed", label: "PR #131" }, issues: { text: "88", label: "Issue #88" } },
      { id: id(3), title: "チャット内のリンクを既定のアプリで開く", receded: true, updatedAt: now - 2 * 3_600_000, provider: "openai", canSnooze: true,
        unsent: true, pullRequest: { text: "127", state: "merged", label: "PR #127" } },
    ] },
    { id: "p2", title: "dotfiles", monogram: "DF", threads: [
      { id: id(4), title: "fish の補完を整理する", receded: true, updatedAt: now - 26 * 3_600_000, provider: "github", canSnooze: true },
      { id: id(5), title: "mise に Node 26 を追加する", receded: true, updatedAt: now - 75 * 3_600_000, provider: "opencode", canSnooze: true,
        pullRequest: { text: "12", state: "closed", label: "PR #12" } },
    ] },
    { id: "p3", title: "infra-scripts", monogram: "IS", threads: [
      { id: id(6), title: "バックアップのログを日ごとに分ける", status: "input", provider: "claude" },
    ] },
  ],
  snoozed: [{ id: id(8), title: "あとで見る", project: "tncode", projectID: "p1", monogram: "TN", wakesAt: now + 3_600_000 },
    { id: id(9), title: "来週の件", project: "dotfiles", projectID: "p2", monogram: "DF", wakesAt: now + 7 * 86_400_000 }],
  settled: Array.from({ length: 14 }, (_, index) => ({ id: `${id(0).slice(0, -2)}${String(index).padStart(2, "0")}`, title: `済んだ件 ${index + 1}`,
    project: "tncode", projectID: "p1", monogram: "TN", updatedAt: now - (index + 1) * 86_400_000 })),
  groups: [{ id: "g1", name: "仕事", projects: ["p1", "p3"] }],
  scratchModel: { provider: "claude", name: "Fable 5.2", effort: "High" },
};

/** The same threads as the Mac lists them without folders: every one a card. */
const flat: ThreadList = { ...list, grouped: false,
  active: list.projects.flatMap((project) => project.threads.map((row) => ({ ...row, project: project.title, projectID: project.id, monogram: project.monogram }))),
  projects: list.projects.map((project) => ({ ...project, threads: [] })) };

const rowActions = { run: async () => ({ ok: true as const }), snoozes: async () => ({ ok: true as const }), snooze: async () => ({ ok: true as const }) };
const snoozePresets = [{ id: "later", label: "あとで", detail: "18:00" }, { id: "tomorrow", label: "明日", detail: "12月12日(土) 9:00" },
  { id: "week", label: "来週", detail: "12月14日(月) 9:00" }];

const limits: AccountLimits[] = [
  { id: "claude", title: "Claude · Max", logo: "claude", color: "#d97757", outer: "five_hour", inner: "seven_day", windows: [
    { id: "five_hour", label: "5h", remaining: 72, resetsAt: now + (2 * 60 + 14) * 60_000 },
    { id: "seven_day", label: "週", remaining: 41, resetsAt: now + 3 * 86_400_000 },
    { id: "seven_day_opus", label: "週 · Opus", remaining: 58, resetsAt: now + 3 * 86_400_000 }] },
  { id: "codex", title: "Codex · Pro", logo: "openai", outer: "primary", inner: "secondary", windows: [
    { id: "primary", label: "5h", remaining: 35, resetsAt: now + (4 * 60 + 2) * 60_000 },
    { id: "secondary", label: "週", remaining: 80, resetsAt: now + 5 * 86_400_000 }] },
];

/** A picture for a tile, where no file was chosen. */
const picture = "data:image/svg+xml;base64," + Buffer.from(
  `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><defs><linearGradient id="g" x2="1" y2="1">` +
  `<stop offset="0" stop-color="#346bf1"/><stop offset="1" stop-color="#00d492"/></linearGradient></defs><rect width="64" height="64" fill="url(#g)"/></svg>`).toString("base64");

const messages: Message[] = [
  { id: "m1", role: "user", text: "段階 1 を main に入れて" },
  { id: "m2", role: "assistant", text: "入れました。PR #131 を merge 済みです。" },
  { id: "m3", role: "user", text: "iPhone からメッセージを送れるようにして。承認もそこで返したい。" },
  { id: "m4", role: "assistant", text: "まず送信の経路を調べます。", progress: true },
  { id: "m5", role: "assistant", text: "送信と承認の経路を足しました。変更は 2 か所です。\n\n- サーバーに `/api/send` と `/api/approve` を追加\n- 入力欄と承認カードを画面に追加\n\n```sh\nnode scripts/verify-headless.mjs\n```" },
];
const model = { provider: "claude", name: "Fable 5.2", effort: "High" };

/** The Mac's picker for a thread on Claude: two Claude accounts, Codex, a Copilot that is not signed in, and OpenRouter through Pi. */
const picker: ModelPicker = {
  providers: [
    { id: "claude", title: "Claude", logo: "claude", family: "claude", familyTitle: "Claude", agent: true, models: [
      { id: "claude-fable-5-2", name: "Claude Fable 5.2", favorite: true },
      { id: "claude-opus-5-5", name: "Claude Opus 5.5", favorite: true },
      { id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5" },
      { id: "claude-haiku-5-5", name: "Claude Haiku 5.5" }] },
    { id: "claude-work", title: "Claude (仕事)", logo: "claude", family: "claude", familyTitle: "Claude", agent: true, models: [
      { id: "claude-opus-5-5", name: "Claude Opus 5.5", favorite: true },
      { id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5" }] },
    { id: "codex", title: "Codex", logo: "openai", family: "codex", familyTitle: "Codex", agent: true, models: [
      { id: "gpt-6.2-sol", name: "GPT-6.2 Sol", favorite: true },
      { id: "gpt-6.2-sol-mini", name: "GPT-6.2 Sol mini" },
      { id: "gpt-5.5-codex", name: "GPT-5.5 Codex", unavailable: "このモデルは Codex のプランに含まれていません。" }] },
    { id: "copilot", title: "GitHub Copilot", logo: "github", agent: true, setup: "GitHub Copilot にサインインしていません。", models: [
      { id: "auto", name: "Auto" }] },
    { id: "openrouter-key", title: "OpenRouter (API キー)", initial: "O", models: [
      { id: "moonshotai/kimi-k3", name: "Kimi K3" }, { id: "z-ai/glm-5", name: "GLM 5" }] },
  ],
  choice: { account: "claude", model: "claude-fable-5-2", level: "xhigh" },
  name: "Claude Fable 5.2",
  chip: { provider: "claude", name: "Fable 5.2", effort: "xhigh", logo: "claude", speed: "fast", context: "1M" },
  effort: { levels: [{ id: "low", label: "Low" }, { id: "medium", label: "Medium" }, { id: "high", label: "High" }, { id: "xhigh", label: "xhigh" },
    { id: "max", label: "max" }], selected: "xhigh", defaultLevel: "high" },
  options: [{ id: "contextWindow", label: "コンテキストウィンドウ", value: "1m", valueLabel: "1M",
    choices: [{ id: "200k", label: "200k", isDefault: true }, { id: "1m", label: "1M" }] }],
  speed: { option: "fastMode", selected: "fast", tiers: [{ id: "standard", label: "Standard", value: false }, { id: "fast", label: "Fast", mark: "fast", value: true }] },
  ultracode: { id: "ultracode", label: "Ultracode", value: false, valueLabel: "オフ" },
};
/** The same picker for a model whose effort is Thinking on or off. */
const haiku: ModelPicker = { ...picker, choice: { account: "claude", model: "claude-haiku-5-5" }, name: "Claude Haiku 5.5",
  chip: { provider: "claude", name: "Haiku 5.5", effort: "思考 オン", logo: "claude" }, effort: undefined, options: undefined, speed: undefined,
  ultracode: undefined, thinking: { id: "thinking", label: "思考", value: true, valueLabel: "オン" } };
const sheet = { failure: "", busy: false, change: () => {}, close: () => {}, t: (_: string, japanese: string) => japanese };

/** The Mac's Workspace menu for a project with a repository whose last thread ran in a worktree. */
const workspace: WorkspacePicker = {
  choices: [{ id: "local", label: "現在のチェックアウト" }, { id: "worktree", label: "新しいワークツリー" },
    { id: "previous", label: "前のワークツリー", detail: "fix/sidebar-order" }],
  selected: "worktree",
};

const permission: PermissionPicker = {
  chip: { mode: "auto", label: "自動レビュー · プロジェクトの設定" }, scope: "project", provider: "Claude", project: "tncode",
  modes: [
    { id: "supervised", title: "要承認", summary: "コマンドとファイルの変更の前に確認します。" },
    { id: "autoAcceptEdits", title: "編集を自動承認", summary: "ファイルの編集は自動で承認し、その他の操作の前に確認します。" },
    { id: "auto", title: "自動レビュー", summary: "安全性チェッカーが、確認が必要な操作かどうかを判断します。" },
    { id: "fullAccess", title: "フルアクセス", summary: "確認なしでコマンドの実行とファイルの編集を許可します。" },
  ],
  selected: "auto", base: "要承認",
};

/** `tweak` changes the markup where a still page cannot show what a finger does: a row swiped open. */
async function page(name: string, node: ReactNode, tweak: (markup: string) => string = (markup) => markup) {
  const root = createRootRoute({ component: () => <LanguageProvider value>{node}</LanguageProvider> });
  const routes = [createRoute({ getParentRoute: () => root, path: "/" }), createRoute({ getParentRoute: () => root, path: "/new" }),
    createRoute({ getParentRoute: () => root, path: "/t/$threadId" })];
  const router = createRouter({ routeTree: root.addChildren(routes), history: createMemoryHistory({ initialEntries: ["/"] }) });
  await router.load();
  const markup = tweak(renderToStaticMarkup(<RouterProvider router={router} />));
  writeFileSync(join(output, `${name}.html`), `<!doctype html><html lang="ja"><head><meta charset="utf-8">` +
    `<meta name="viewport" content="width=device-width, initial-scale=1"><style>${styles}</style></head><body>${markup}</body></html>\n`);
}

function thread(state: Partial<ThreadState>, shown = messages, partial = "") {
  return { ...emptyThread(threadID), loaded: true, messages: shown, partial,
    state: { phase: "ready" as const, title: "リモートアクセスの段階 2", project: "tncode", monogram: "TN", model, ...state } };
}

test("writes the screens", async () => {
  mkdirSync(output, { recursive: true });
  await page("1-list", <ThreadListView session={session} list={list} limits={limits} online now={now} actions={rowActions} />);
  await page("2-thread-working", <ThreadScreenView threadID={threadID} list={list} online now={now}
    thread={thread({ phase: "running", activity: "bash", workingSince: now - 72_000, queued: [{ id: "q", text: "テストも足して" }] })} />);
  await page("3-thread-approval", <ThreadScreenView threadID={threadID} list={list} online now={now}
    thread={thread({ phase: "running", workingSince: now - 72_000,
      approval: { id: "r", title: "bash を許可しますか？", directory: "~/src/tncode", details: "git push origin remote-access-stage-2" } })} />);
  await page("4-thread-idle", <ThreadScreenView threadID={threadID} list={list} online now={now}
    thread={thread({ model: picker.chip, permission: permission.chip })} />);
  await page("5-pairing", <Pairing appName="tncode" />);
  await page("6-list-filter", <ThreadListView session={session} list={list} limits={limits} online now={now} chosen={["p1"]} open="projects" />);
  await page("7-list-usage", <ThreadListView session={session} list={list} limits={limits} online now={now} open="usage" />);
  const second = list.projects[0]?.threads[1];
  // The third row of the list, swiped to the left over its two buttons.
  await page("19-list-swiped", <ThreadListView session={session} list={list} limits={limits} online now={now} actions={rowActions} />,
    (markup) => {
      let seen = 0;
      return markup.replace(/<div class="swipe( of-card)?">(<div class="swipe-actions"[^>]*>.*?<\/div>)<div class="swipe-slider">/g, (row, card: string | undefined, buttons: string) =>
        ((seen += 1) === 3 ? `<div class="swipe${card ?? ""} revealing">${buttons}<div class="swipe-slider" style="transform:translateX(-152px)">` : row));
    });
  await page("16-list-cards", <ThreadListView session={session} list={flat} limits={limits} online now={now} actions={rowActions} />);
  if (second) {
    await page("17-list-row-menu", <ThreadListView session={session} list={list} limits={limits} online now={now} actions={rowActions}
      menu={{ row: second, kind: "folder" }} />);
    await page("18-list-snooze", <ThreadListView session={session} list={list} limits={limits} online now={now} actions={rowActions}
      menu={{ row: second, kind: "folder", presets: snoozePresets }} />);
  }
  const start = async () => ({ ok: true as const });
  const options = { workspace, permission };
  await page("8-new-thread", <NewThreadView list={list} online start={start} project="p1" shown={options} />);
  await page("14-new-thread-workspace", <NewThreadView list={list} online start={start} project="p1" shown={{ ...options, sheet: "workspace" }} />);
  await page("15-new-thread-permission", <NewThreadView list={list} online start={start} project="p1"
    permissions={async () => ({ ok: true, permission })} shown={{ ...options, sheet: "permission" }} />);

  attachments.picture = () => picture;
  attachments.upload = async () => ({ ok: true, id: "id" });
  const text = (value: string) => value;
  attachments.add(threadID, [new File(["x"], "IMG_2041.jpeg", { type: "image/jpeg" }), new File(["y"], "IMG_2042.jpeg", { type: "image/jpeg" }),
    new File(["z".repeat(18_000)], "verify-headless.log", { type: "text/plain" })], text);
  await new Promise((resolve) => setTimeout(resolve, 50));
  await page("9-thread-attachments", <ThreadScreenView threadID={threadID} list={list} online now={now} thread={thread({})} />);
  attachments.sent(threadID);

  // The model picker over the thread it was opened from: its sheet covers the screen, wherever it is put in it.
  const idle = <ThreadScreenView threadID={threadID} list={list} online now={now} thread={thread({ model: picker.chip })} />;
  await page("10-model-favorites", <>{idle}<ModelSheet picker={picker} {...sheet} /></>);
  await page("11-model-account", <>{idle}<ModelSheet picker={picker} tab={{ account: "claude" }} {...sheet} /></>);
  await page("12-model-unavailable", <>{idle}<ModelSheet picker={haiku} tab={{ account: "codex" }} {...sheet} /></>);
  await page("13-model-setup", <>{idle}<ModelSheet picker={{ ...picker, disabled: "モデルの選択は無効になっています" }} tab={{ account: "copilot" }} {...sheet} /></>);
});
