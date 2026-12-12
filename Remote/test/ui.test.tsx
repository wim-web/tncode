import { RouterProvider, createMemoryHistory, createRootRoute, createRoute, createRouter, defaultParseSearch } from "@tanstack/react-router";
import { readFileSync } from "node:fs";
import type { ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, test } from "vitest";
import type { Session } from "../src/api";
import { Route as NewThreadRoute } from "../src/routes/new";
import { maxFilesPerMessage, type AccountLimits, type ModelPicker, type PermissionPicker, type ThreadList, type ThreadState,
  type WorkspacePicker } from "../src/shared/protocol";
import { Attachments, attachments, refusal, sizeLabel } from "../src/ui/attachments";
import { keyFor, messageKey } from "../src/ui/Composer";
import { applyThread, emptyThread, type ThreadView } from "../src/ui/live";
import { Markdown } from "../src/ui/Markdown";
import { ModelSheet } from "../src/ui/ModelSheet";
import { accountName, effortHeading, openingTab, pickerRows, railGroups, railName, railSelected, sameChoice, type PickerRow, type PickerTab } from "../src/ui/models";
import { NewThreadView, startingPlace } from "../src/ui/NewThread";
import { rowMenuItems } from "../src/ui/RowMenu";
import { activeGroup, filtered } from "../src/ui/projects";
import { LanguageProvider, type Text } from "../src/ui/text";
import { providerLogos } from "../src/ui/logos";
import { ThreadListView } from "../src/ui/ThreadList";
import { swipeActions, swipeButtonWidth, swipeOffset, swipeStaysOpen, ThreadRowView } from "../src/ui/ThreadRows";
import { ThreadScreenView } from "../src/ui/ThreadScreen";
import { compactAge, elapsed, workingDuration } from "../src/ui/time";
import { untilReset } from "../src/ui/Usage";

const threadID = "0F8FAD5B-D9CB-469F-A165-70867728950E";
const session: Session = { paired: true, device: "iPhone", appName: "tncode", dev: false, japanese: true };
const now = 1_700_000_000_000;

/** The markup a screen starts with, inside the page's router, in Japanese unless asked otherwise. */
async function render(node: ReactNode, japanese = true) {
  const root = createRootRoute({ component: () => <LanguageProvider value={japanese}>{node}</LanguageProvider> });
  const routes = [createRoute({ getParentRoute: () => root, path: "/" }), createRoute({ getParentRoute: () => root, path: "/new" }),
    createRoute({ getParentRoute: () => root, path: "/t/$threadId" })];
  const router = createRouter({ routeTree: root.addChildren(routes), history: createMemoryHistory({ initialEntries: ["/"] }) });
  await router.load();
  return renderToStaticMarkup(<RouterProvider router={router} />);
}

const japanese: Text = (_, translated) => translated;
const english: Text = (plain) => plain;

const list: ThreadList = {
  projects: [
    { id: "p1", title: "tncode", monogram: "TN", threads: [
      { id: threadID, title: "リモートアクセスの段階 2", status: "working", receded: true, updatedAt: now },
      { id: "11111111-1111-4111-8111-111111111111", title: "並び順が保存されない", status: "approval" },
      { id: "22222222-2222-4222-8222-222222222222", title: "リンクを既定のアプリで開く", receded: true, updatedAt: now - 2 * 3_600_000 },
    ] },
    { id: "p2", title: "empty", monogram: "EM", threads: [] },
  ],
  snoozed: [{ id: "33333333-3333-4333-8333-333333333333", title: "あとで見る", project: "tncode", wakesAt: now + 3_600_000 }],
  settled: [{ id: "44444444-4444-4444-8444-444444444444", title: "済んだ件", project: "dotfiles" }, { id: "55555555-5555-4555-8555-555555555555", title: "済んだ件 2", project: "dotfiles" }],
};

/** A sidebar with three projects, a group of two of them, and a thread of each on the shelves. */
/** The Mac's Workspace menu for a project with a repository whose last thread ran in a worktree. */
const workspace: WorkspacePicker = {
  choices: [{ id: "local", label: "現在のチェックアウト" }, { id: "worktree", label: "新しいワークツリー" },
    { id: "previous", label: "前のワークツリー", detail: "fix/sidebar-order" }],
  selected: "worktree",
};

/** The permissions of a thread in a project that set its own mode for the provider. */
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

const wide: ThreadList = {
  projects: [
    { id: "p1", title: "tncode", monogram: "TN", model: { provider: "claude", name: "Fable 5.2", effort: "High" },
      threads: [{ id: threadID, title: "リモートアクセス", status: "working" }] },
    { id: "p2", title: "dotfiles", monogram: "DF", model: { provider: "codex", name: "GPT-5.5" },
      threads: [{ id: "11111111-1111-4111-8111-111111111111", title: "fish の補完", receded: true, updatedAt: now }] },
    { id: "p3", title: "プロジェクトなし", monogram: "NP", scratch: true,
      threads: [{ id: "22222222-2222-4222-8222-222222222222", title: "調べもの", receded: true, updatedAt: now }] },
  ],
  snoozed: [],
  settled: [{ id: "44444444-4444-4444-8444-444444444444", title: "済んだ tncode", project: "tncode", projectID: "p1" },
    { id: "55555555-5555-4555-8555-555555555555", title: "済んだ dotfiles", project: "dotfiles", projectID: "p2" }],
  groups: [{ id: "g1", name: "仕事", projects: ["p1", "p2"] }],
  scratchModel: { provider: "claude", name: "Sonnet 5.5" },
};

const limits: AccountLimits[] = [
  { id: "claude", title: "Claude · Max", logo: "claude", color: "#d97757", outer: "five_hour", inner: "seven_day", windows: [
    { id: "five_hour", label: "5h", remaining: 72, resetsAt: now + (2 * 60 + 14) * 60_000 },
    { id: "seven_day", label: "週", remaining: 8, resetsAt: now + 3 * 86_400_000 }] },
  { id: "codex", title: "Codex", logo: "openai", failure: "上限を読み取れませんでした。", outer: "five_hour", windows: [{ id: "five_hour", label: "5h", remaining: 35 }] },
];

describe("the thread list", () => {
  test("lists each project's threads with their status or age, as the Mac sidebar does", async () => {
    const html = await render(<ThreadListView session={session} list={list} online now={now} />);
    expect(html).toContain('<h1 class="wordmark">tn<span>code</span></h1>');
    expect(html).toContain('<span class="monogram" aria-hidden="true">TN</span><span class="folder-name">tncode</span>');
    // A row leads to its thread; a quiet one recedes; what needs the user stays bright.
    expect(html).toMatch(new RegExp(`<a[^>]*class="row receded"[^>]*href="/t/${threadID}"|<a[^>]*href="/t/${threadID}"[^>]*class="row receded"`));
    expect(html).toMatch(/class="status-label working"><svg[^>]*>.*?<\/svg>作業中<\/span>/);
    expect(html).toMatch(/class="status-label approval"><svg[^>]*>.*?<\/svg>承認待ち<\/span>/);
    expect(html).toContain('<span class="age">2時間</span>');
    // A project without threads has no folder.
    expect(html).not.toContain(">empty<");
  });

  test("offers a new-thread link beside each folder toggle", async () => {
    const sidebar = <ThreadListView session={session} list={wide} online now={now} />;
    const html = await render(sidebar);
    const links = [...html.matchAll(/<\/button><a(?=[^>]*aria-label="([^"]+)")[^>]*href="\/new(\?[^"]+)"/g)];
    const { validateSearch } = NewThreadRoute.options;
    expect.assert(typeof validateSearch === "function");
    const destination = (query: string) => validateSearch(defaultParseSearch(query));
    expect(links.map(([, label, query = ""]) => [label, destination(query)])).toEqual([
      ["tncodeで新しいスレッドを作成", { project: "p1" }],
      ["dotfilesで新しいスレッドを作成", { project: "p2" }],
      ["プロジェクトなしで新しいスレッドを作成", { project: null }],
    ]);
    expect(destination("")).toEqual({});
    const plain = await render(sidebar, false);
    expect(plain).toContain('aria-label="New thread in tncode"');
    expect(plain).toContain('aria-label="New thread without a project"');
  });

  test("keeps snoozed and settled threads in closed shelves with their counts", async () => {
    const html = await render(<ThreadListView session={session} list={list} online now={now} />);
    expect(html).toMatch(/aria-expanded="false"><span class="shelf-title">スヌーズ中<\/span><span class="count">1<\/span>/);
    expect(html).toMatch(/aria-expanded="false"><span class="shelf-title">対応済み<\/span><span class="count">2<\/span>/);
    expect(html).not.toContain("あとで見る");
  });

  test("says when it is loading, empty or reconnecting", async () => {
    expect(await render(<ThreadListView session={session} list={null} online now={now} />)).toContain("読み込み中…");
    const empty = await render(<ThreadListView session={session} list={{ projects: [], snoozed: [], settled: [] }} online={false} now={now} />);
    expect(empty).toContain("スレッドはまだありません");
    expect(empty).toContain("再接続中…");
    expect(await render(<ThreadListView session={session} list={null} online now={now} />, false)).toContain("Loading…");
  });
});

/** The Mac's sidebar grouped by project with two-line rows, a pinned thread on top, and one thread on each shelf. */
const laidOut: ThreadList = {
  grouped: true, multiline: true, machine: { kind: "laptop", label: "MacBook Pro" },
  pinned: [{ id: "66666666-6666-4666-8666-666666666666", title: "リリースの準備", project: "tncode", projectID: "p1", monogram: "TN",
    pinned: true, status: "working", workingSince: now - 72_000, provider: "claude", canSnooze: true }],
  projects: [
    { id: "p1", title: "tncode", monogram: "TN", threads: [
      { id: threadID, title: "並び順が保存されない", status: "done", provider: "claude", canSnooze: true,
        pullRequest: { text: "131", state: "open", checks: "passed", label: "PR #131 - オープン: 並び順を保存する · チェックは成功しています" },
        issues: { text: "+2", label: "リンクされた Issue 2 件" }, subagents: 2, terminals: 1 },
      { id: "11111111-1111-4111-8111-111111111111", title: "リンクを既定のアプリで開く", receded: true, updatedAt: now - 2 * 3_600_000,
        unsent: true, provider: "openai", pullRequest: { text: "127", state: "merged", label: "PR #127 - マージ済み: リンク" } },
    ] },
    { id: "p2", title: "dotfiles", monogram: "DF", threads: [] },
  ],
  snoozed: [{ id: "33333333-3333-4333-8333-333333333333", title: "あとで見る", project: "tncode", projectID: "p1", monogram: "TN",
    wakesAt: now + 3_600_000 }],
  settled: [{ id: "44444444-4444-4444-8444-444444444444", title: "済んだ件", project: "dotfiles", projectID: "p2", monogram: "DF",
    updatedAt: now - 86_400_000 }],
};

describe("the list's layout", () => {
  test("follows the Mac's: pinned threads as cards, then folders whose rows take two lines", async () => {
    const html = await render(<ThreadListView session={session} list={laidOut} online now={now} />);
    // The card: the project's line with the pin and the status, the title, then the details.
    expect(html).toMatch(/<ul class="cards"><li><div class="swipe of-card"><div class="swipe-slider"><a[^>]*class="card-row"[^>]*><span class="card-line"><span class="monogram" aria-hidden="true">TN<\/span><span class="pin-mark" aria-hidden="true"><svg.*?<\/svg><\/span><span class="card-project">tncode<\/span><span class="status-label working"><svg.*?<\/svg>作業中<\/span><\/span><span class="card-title"><span class="row-title">リリースの準備<\/span><\/span><span class="row-details">/);
    expect(html.indexOf('class="cards"')).toBeLessThan(html.indexOf('class="folder"'));
    // A folder's row: the title's line, then the machine, what runs, the pull request, the issues and the provider.
    const row = /<a[^>]*class="row two-line"[^>]*>.*?<\/a>/.exec(html)?.[0] ?? "";
    expect(row).toMatch(/^<a[^>]*><span class="row-line"><span class="row-title">並び順が保存されない<\/span><span class="status-label done">/);
    expect(row).toMatch(/<span class="row-details"><span class="machine"><svg.*?<\/svg><span>MacBook Pro<\/span><\/span><span class="spacer"><\/span><span class="terminal-pulse" role="img" aria-label="ターミナルで 1 件を実行中">/);
    expect(row).toMatch(/<span class="link-badge" role="img" aria-label="サブエージェント 2 件が作業中"><svg.*?<\/svg>2<\/span><span class="link-badge pr-open" role="img" aria-label="PR #131[^"]*"><svg.*?<\/svg>131<span class="checks passed"><svg.*?<\/svg><\/span><\/span><span class="link-badge" role="img" aria-label="リンクされた Issue 2 件"><svg.*?<\/svg>\+2<\/span><span class="provider-mark"><svg class="logo"/);
    // A message left unsent on the Mac marks its row; a merged pull request has its own color.
    expect(html).toMatch(/<a[^>]*class="row two-line receded"[^>]*><span class="row-line"><span class="unsent" role="img" aria-label="未送信の下書き">/);
    expect(html).toContain('class="link-badge pr-merged"');
    expect(html).toContain('<span class="age">2時間</span>');
    expect(html).not.toContain(">dotfiles</span><span class=\"chevron");
  });

  test("puts a folder's row on one line where the Mac does, with what runs and the issues after the title", async () => {
    const html = await render(<ThreadListView session={session} list={{ ...laidOut, multiline: false }} online now={now} />);
    expect(html).not.toContain('class="row two-line');
    const row = /<a[^>]*class="row"[^>]*>.*?<\/a>/.exec(html)?.[0] ?? "";
    expect(row).toMatch(/<span class="row-title">並び順が保存されない<\/span><span class="terminal-pulse"[^>]*>.*?<\/span><span class="link-badge" role="img" aria-label="リンクされた Issue 2 件">.*?<\/span><span class="status-label done">/);
    expect(row).not.toContain("row-details");
    expect(row).not.toContain("pr-open");
  });

  test("lists every thread as a card, in the Mac's order, when they are not grouped", async () => {
    const flat: ThreadList = { ...laidOut, grouped: false,
      active: [{ id: threadID, title: "並び順が保存されない", project: "tncode", projectID: "p1", monogram: "TN", status: "done" },
        { id: "77777777-7777-4777-8777-777777777777", title: "fish の補完", project: "dotfiles", projectID: "p2", monogram: "DF", receded: true, updatedAt: now - 5 * 60_000 }],
      projects: laidOut.projects.map((project) => ({ ...project, threads: [] })) };
    const html = await render(<ThreadListView session={session} list={flat} online now={now} />);
    expect(html).not.toContain('class="folder"');
    expect(html.match(/class="card-row[^"]*"/g)).toEqual(['class="card-row"', 'class="card-row"', 'class="card-row receded"']);
    expect(html).toMatch(/<span class="card-project">dotfiles<\/span><span class="age">5分<\/span>/);
    // The device's filter still narrows the cards, by the project each belongs to.
    const narrowed = await render(<ThreadListView session={session} list={flat} online now={now} chosen={["p2"]} />);
    expect(narrowed.match(/class="card-row[^"]*"/g)).toEqual(['class="card-row receded"']);
  });

  test("draws the shelves' rows on one line, with the project's icon and when a snoozed thread wakes", async () => {
    const shelf = (kind: "snoozed" | "settled") => render(
      <ThreadRowView row={kind === "snoozed" ? laidOut.snoozed[0]! : laidOut.settled[0]!} kind={kind} machine={laidOut.machine} now={now} t={japanese} />);
    const snoozed = await shelf("snoozed");
    expect(snoozed).toMatch(/<a[^>]*class="row shelf-row snoozed"[^>]*><span class="row-line"><span class="monogram dimmed" aria-hidden="true">TN<\/span><span class="row-title">あとで見る<\/span><span class="wakes"><svg.*?<\/svg>[^<]+<\/span><\/span><\/a>/);
    const settled = await shelf("settled");
    expect(settled).toMatch(/<span class="monogram dimmed" aria-hidden="true">DF<\/span><span class="row-title">済んだ件<\/span><span class="age">1日<\/span>/);
    expect(settled).not.toContain("row-details");
    expect(rowMenuItems(laidOut.snoozed[0]!, "snoozed", japanese).map((item) => item.action)).toEqual(["wake", "settle"]);
  });

  test("counts a card's working time as the Mac sidebar writes it", () => {
    expect(workingDuration(12_900, english)).toBe("12s");
    expect(workingDuration(4 * 60_000 + 59_000, english)).toBe("4m");
    expect(workingDuration(65 * 60_000, english)).toBe("1h 5m");
    expect(workingDuration(65 * 60_000, japanese)).toBe("1時間5分");
  });
});

describe("a row's menu", () => {
  const actions = { run: async () => ({ ok: true as const }), snoozes: async () => ({ ok: true as const }), snooze: async () => ({ ok: true as const }) };
  const [pinned] = laidOut.pinned ?? [];
  const [first, second] = laidOut.projects[0]?.threads ?? [];

  test("has Snooze and Settle behind it, uncovered by a swipe to the left", async () => {
    const html = await render(<ThreadListView session={session} list={laidOut} online now={now} actions={actions} />);
    // Behind the row until it is swiped: out of the way of a screen reader and the Tab key.
    expect(html).toMatch(/<div class="swipe"><div class="swipe-actions" aria-hidden="true"><button type="button" class="swipe-action info" tabindex="-1"><svg.*?<\/svg>スヌーズ<\/button><button type="button" class="swipe-action success" tabindex="-1"><svg.*?<\/svg>対応済み<\/button><\/div><div class="swipe-slider"><a[^>]*class="row two-line"/);
    const buttons = (row: typeof first, kind: Parameters<typeof swipeActions>[1]) => swipeActions(row!, kind, japanese).map((swipe) => [swipe.action, swipe.label]);
    expect(buttons(first, "folder")).toEqual([["snooze", "スヌーズ"], ["settle", "対応済み"]]);
    // What the Mac would not snooze now has Settle alone.
    expect(buttons(second, "folder")).toEqual([["settle", "対応済み"]]);
    expect(buttons(pinned, "card")).toEqual([["snooze", "スヌーズ"], ["settle", "対応済み"]]);
    expect(buttons(laidOut.snoozed[0], "snoozed")).toEqual([["wake", "再開"], ["settle", "対応済み"]]);
    expect(buttons(laidOut.settled[0], "settled")).toEqual([["unsettle", "戻す"]]);
    // A list that cannot reach the Mac has rows that do not swipe.
    expect(await render(<ThreadListView session={session} list={laidOut} online now={now} />)).not.toContain("swipe-action");
  });

  test("follows the finger no further than its buttons, and stays open past half of them", () => {
    const width = 2 * swipeButtonWidth;
    expect(swipeOffset(0, -40, width)).toBe(-40);
    expect(swipeOffset(0, -400, width)).toBe(-width);
    expect(swipeOffset(0, 60, width)).toBe(0);
    expect(swipeOffset(-width, 50, width)).toBe(50 - width);
    expect(swipeStaysOpen(-width / 2 - 1, width)).toBe(true);
    expect(swipeStaysOpen(-width / 2, width)).toBe(false);
    expect(swipeStaysOpen(-10, 0)).toBe(false);
  });

  test("offers what the Mac's row offers under the pointer, for the kind of row it is", () => {
    const labels = (row: typeof first, kind: Parameters<typeof rowMenuItems>[1]) => rowMenuItems(row!, kind, japanese).map((item) => item.label);
    expect(labels(first, "folder")).toEqual(["スレッドをスヌーズ", "スレッドを対応済みにする", "スレッドをピン留め"]);
    // What the Mac would not snooze now is not offered a snooze.
    expect(labels(second, "folder")).toEqual(["スレッドを対応済みにする", "スレッドをピン留め"]);
    expect(labels(pinned, "card")).toEqual(["スレッドをスヌーズ", "スレッドを対応済みにする", "スレッドのピン留めを解除"]);
    expect(labels({ ...first!, status: "woke" }, "folder")[0]).toBe("再開の通知を閉じる");
    expect(labels(laidOut.settled[0], "settled")).toEqual(["スレッドの対応済みを解除"]);
    expect(rowMenuItems(first!, "folder", english).map((item) => item.action)).toEqual([undefined, "settle", "pin"]);
  });

  test("opens as a sheet named after the thread, and lists the Mac's snooze presets with when each wakes", async () => {
    const html = await render(<ThreadListView session={session} list={laidOut} online now={now} actions={actions}
      menu={{ row: first!, kind: "folder" }} />);
    expect(html).toContain('<div class="sheet" role="dialog" aria-modal="true" aria-label="並び順が保存されない">');
    expect(html).toMatch(/<div class="sheet-list" role="menu"><button type="button" class="option" role="menuitem"><svg.*?<\/svg><span class="option-name">スレッドをスヌーズ<\/span><\/button><button type="button" class="option" role="menuitem"><svg.*?<\/svg><span class="option-name">スレッドを対応済みにする<\/span>/);

    const snoozing = await render(<ThreadListView session={session} list={laidOut} online now={now} actions={actions}
      menu={{ row: first!, kind: "folder", presets: [{ id: "later", label: "あとで", detail: "18:00" }, { id: "tomorrow", label: "明日", detail: "12月12日(土) 9:00" }] }} />);
    expect(snoozing).toContain('<h3 class="sheet-label sheet-heading">スレッドをスヌーズ</h3>');
    expect(snoozing).toMatch(/<span class="option-name">あとで<\/span><span class="option-detail">18:00<\/span>/);
    expect(snoozing).toMatch(/<span class="option-name">明日<\/span><span class="option-detail">12月12日\(土\) 9:00<\/span>/);
    // Without a way to reach the Mac the rows have no menu.
    expect(await render(<ThreadListView session={session} list={laidOut} online now={now} menu={{ row: first!, kind: "folder" }} />)).not.toContain('role="menu"');
  });
});

describe("the list's header and footer", () => {
  test("offer the project filter and New thread, as the Mac sidebar's header does", async () => {
    const html = await render(<ThreadListView session={session} list={wide} online now={now} />);
    expect(html).toMatch(/<button[^>]*aria-label="プロジェクト"[^>]*aria-expanded="false"/);
    expect(html).toMatch(/<a[^>]*href="\/new"[^>]*aria-label="新しいスレッド"|<a[^>]*aria-label="新しいスレッド"[^>]*href="\/new"/);
    // Nothing chosen lists every project.
    for (const title of ["tncode", "dotfiles", "プロジェクトなし"]) expect(html).toContain(`<span class="folder-name">${title}</span>`);
  });

  test("list only the chosen projects, on the shelves too, and show whose they are", async () => {
    const html = await render(<ThreadListView session={session} list={wide} online now={now} chosen={["p2", "gone"]} />);
    expect(html).toContain('<span class="folder-name">dotfiles</span>');
    expect(html).not.toContain('<span class="folder-name">tncode</span>');
    expect(html).toContain('href="/new?project=p2"');
    expect(html).not.toContain('href="/new?project=p1"');
    expect(html).toMatch(/aria-label="プロジェクト: dotfiles"[^>]*>(<[^>]*>)*<span class="monogram" aria-hidden="true">DF<\/span>/);
    expect(html).toMatch(/<span class="shelf-title">対応済み<\/span><span class="count">1<\/span>/);
    // A project that is gone no longer narrows the list.
    expect(await render(<ThreadListView session={session} list={wide} online now={now} chosen={["gone"]} />))
      .toContain('<span class="folder-name">tncode</span>');
    expect(filtered(wide.projects, ["gone", "p3"]).map((project) => project.id)).toEqual(["p3"]);
  });

  test("name the group whose projects are the ones chosen", async () => {
    const html = await render(<ThreadListView session={session} list={wide} online now={now} chosen={["p2", "p1"]} />);
    expect(html).toMatch(/aria-label="グループ: 仕事"[^>]*><span class="group-name">仕事<\/span>/);
    expect(activeGroup(wide.groups, wide.projects, ["p1"])).toBeUndefined();
    expect(activeGroup(wide.groups, wide.projects, [])).toBeUndefined();
  });

  test("open the filter as the Mac's picker: every project, the groups, and a check on what is chosen", async () => {
    const html = await render(<ThreadListView session={session} list={wide} online now={now} chosen={["p1"]} open="projects" />);
    expect(html).toContain('role="dialog" aria-modal="true" aria-label="プロジェクト"');
    expect(html).toContain('placeholder="プロジェクトを検索…"');
    expect(html).toMatch(/aria-checked="false"[^>]*>(<svg.*?<\/svg>)<span class="option-name">すべてのプロジェクト<\/span><\/button>/);
    expect(html).toContain('<h3 class="sheet-label">グループ</h3>');
    expect(html).toMatch(/aria-checked="false"[^>]*><span class="option-name">仕事<\/span><\/button>/);
    expect(html).toMatch(/aria-checked="true"[^>]*><span class="monogram" aria-hidden="true">TN<\/span><span class="option-name">tncode<\/span><span class="option-check">/);
    expect(html).toMatch(/aria-checked="false"[^>]*><span class="monogram" aria-hidden="true">DF<\/span><span class="option-name">dotfiles<\/span><\/button>/);
  });

  test("draw each account's limits as the sidebar's double ring, and none where the Mac shows none", async () => {
    const html = await render(<ThreadListView session={session} list={wide} limits={limits} online now={now} />);
    expect(html).toContain('aria-label="使用上限: Claude · Max: 5h 72% · 週 8%, Codex: 上限を読み取れませんでした。"');
    // 72% of the outer ring in the account's color; a window nearly spent turns red whatever the color.
    expect(html).toMatch(/<circle class="ring-arc" cx="12" cy="12" r="10.9" stroke="#d97757" stroke-dasharray="49.3\d* 68.4\d*"/);
    expect(html).toMatch(/<circle class="ring-arc low" cx="12" cy="12" r="6"/);
    // An account that reports no weekly window has a dotted inner ring, and one that failed is dimmed.
    expect(html).toMatch(/<svg class="rings failed".*?<circle class="ring-track dotted" cx="12" cy="12" r="6"/);
    // The provider's mark sits in the middle: Claude's in its own color, the others in the text's.
    expect(html).toMatch(/<svg class="logo" x="8.75" y="8.75" width="6.5" height="6.5" viewBox="0 0 256 257" aria-hidden="true"><path fill="#d97757" fill-rule="evenodd" d="m50\.228 /);
    expect(html).toMatch(/<svg class="logo" x="8.75" y="8.75" width="6.5" height="6.5" viewBox="100 100 411 411" aria-hidden="true"><path class="ink" fill-rule="evenodd" d="M252\.794 /);
    // A mark the page does not know is left out, not guessed.
    const unknown = [{ ...limits[0]!, logo: "constructor" as never }];
    expect(await render(<ThreadListView session={session} list={wide} limits={unknown} online now={now} />)).not.toContain('class="logo"');
    expect(html).not.toMatch(/\sstyle="/);
    for (const none of [null, []]) {
      expect(await render(<ThreadListView session={session} list={wide} limits={none} online now={now} />)).not.toContain("limits-button");
    }
  });

  test("draws the providers' marks from the paths the Mac draws", () => {
    const swift = readFileSync(new URL("../../Sources/tncode/ProviderLogo.swift", import.meta.url), "utf8");
    for (const logo of Object.values(providerLogos)) {
      expect(swift).toContain(`"${logo.outline}"`);
      if (logo.inset) expect(swift).toContain(`"${logo.inset}"`);
      const [x, y, width, height] = logo.viewBox.split(" ");
      expect(swift).toContain(`CGRect(x: ${x}, y: ${y}, width: ${width}, height: ${height})`);
    }
    expect(swift).toContain("0xd9 / 255, green: 0x77 / 255, blue: 0x57 / 255");
    expect(providerLogos.claude.color).toBe("#d97757");
  });

  test("say what each window has left and when it resets", async () => {
    const html = await render(<ThreadListView session={session} list={wide} limits={limits} online now={now} open="usage" />);
    expect(html).toContain('role="dialog" aria-modal="true" aria-label="使用上限"');
    expect(html).toMatch(/<h3><svg class="logo" width="12" height="12" viewBox="0 0 256 257" aria-hidden="true"><path fill="#d97757"[^>]*><\/path><\/svg>Claude · Max<\/h3>/);
    expect(html).toMatch(/<span class="window-name">5h<\/span><span class="window-left">72%<\/span><span class="window-reset">あと2時間14分<\/span>/);
    expect(html).toMatch(/<span class="window-name">週<\/span><span class="window-left">8%<\/span><span class="window-reset">あと3日<\/span>/);
    expect(html).toMatch(/<p class="muted">上限を読み取れませんでした。<\/p><div class="window stale">/);
    expect(untilReset((26 * 60 + 5) * 60_000, english)).toBe("1d 2h");
    expect(untilReset(2 * 3_600_000, english)).toBe("2h");
    expect(untilReset(59_000, japanese)).toBe("0分");
  });
});

describe("a new thread", () => {
  const start = async () => ({ ok: true as const });

  test("asks what to build in a project that can be chosen, and says where it starts", async () => {
    const html = await render(<NewThreadView list={wide} online start={start} project="p1" />);
    expect(html).toContain('<span class="bar-title">新しいスレッド</span>');
    expect(html).toMatch(/<h1><button[^>]*class="project-pick"[^>]*><span class="monogram" aria-hidden="true">TN<\/span><span class="project-pick-name">tncode<\/span>.*?<\/button> で何を作りますか？<\/h1>/);
    // Where it starts and the mode its tools run in are the Mac's to say: nothing stands in for them until it has.
    expect(html).not.toContain('class="strip-workspace"');
    expect(html).not.toContain('class="strip-permission"');
    expect(html).toContain("またはプロジェクトなしで開始");
    expect(html).toMatch(/<\/form><div class="strip"><span[^>]*aria-label="モデル: Fable 5.2 High"[^>]*><b>Fable 5.2<\/b><span class="effort">High<\/span>/);
    expect(html).toContain('aria-label="ファイルを添付"');
    const plain = await render(<NewThreadView list={wide} online start={start} project="p2" />, false);
    expect(plain).toMatch(/<h1>What should we build in <button.*?<\/button>\?<\/h1>/);
  });

  test("names where the thread starts and the mode its tools run in, under the composer, as the Mac's draft does", async () => {
    const html = await render(<NewThreadView list={wide} online start={start} project="p1" shown={{ workspace, permission }} />);
    expect(html).toMatch(/<button[^>]*aria-label="スレッドのワークスペース、新しいワークツリー"[^>]*aria-haspopup="dialog"/);
    expect(html).toMatch(/<span[^>]*aria-label="権限: 自動レビュー · プロジェクトの設定"[^>]*><svg.*?<\/svg><span>自動レビュー<\/span>/);
    expect(html).toContain('aria-label="スレッド設定"');
    // A project without a repository has one place, which is named and not offered.
    const folder = await render(<NewThreadView list={wide} online start={start} project="p1"
      shown={{ workspace: { choices: [{ id: "local", label: "ローカル" }], selected: "local" } }} />);
    expect(folder).toMatch(/<span[^>]*aria-label="スレッドのワークスペース、ローカル"[^>]*><svg.*?<\/svg><span>ローカル<\/span>/);
    // A thread without a project has no place to choose.
    const none = await render(<NewThreadView list={wide} online start={start} project={null} shown={{ workspace, permission }} />);
    expect(none).not.toContain("新しいワークツリー");
    expect(none).toContain("自動レビュー · プロジェクトの設定");
  });

  test("offers the places a thread can start in, as the Mac's Workspace menu does", async () => {
    const html = await render(<NewThreadView list={wide} online start={start} project="p1" shown={{ workspace, permission, sheet: "workspace" }} />);
    expect(html).toContain('<div class="sheet" role="dialog" aria-modal="true" aria-label="ワークスペース">');
    expect(html).toMatch(/role="radio" aria-checked="false"><svg.*?<\/svg><span class="option-name">現在のチェックアウト<\/span><\/button>/);
    expect(html).toMatch(/role="radio" aria-checked="true"><svg.*?<\/svg><span class="option-name">新しいワークツリー<\/span><span class="option-check">/);
    expect(html).toMatch(/<span class="option-name">前のワークツリー<small>fix\/sidebar-order<\/small><\/span>/);
  });

  test("offers the modes, says which setting a pick changes, and checks the one in force", async () => {
    const html = await render(<NewThreadView list={wide} online start={start} project="p1" permissions={async () => ({ ok: true, permission })}
      shown={{ workspace, permission, sheet: "permission" }} />);
    expect(html).toContain('<div class="sheet" role="dialog" aria-modal="true" aria-label="権限">');
    expect(html).toContain("tncode での Claude の権限を変えます。このプロジェクトのすべてのスレッドに効きます。");
    // The project follows the provider's setting until it picks a mode of its own.
    expect(html).toMatch(/role="radio" aria-checked="false"><svg.*?<\/svg><span class="option-name">プロバイダーのデフォルト<small>要承認<\/small><\/span><\/button>/);
    expect(html).toMatch(/role="radio" aria-checked="true"><svg.*?<\/svg><span class="option-name">自動レビュー<small>.*?<\/small><\/span><span class="option-check">/);
    expect(html.match(/class="option wraps"/g)).toHaveLength(5);
    // The strip's button opens it.
    expect(html).toMatch(/<button[^>]*aria-label="権限: 自動レビュー · プロジェクトの設定"[^>]*aria-haspopup="dialog"/);

    const locked = await render(<NewThreadView list={wide} online start={start} project={null}
      shown={{ permission: { ...permission, scope: "thread", project: undefined, base: undefined, disabled: "実行中の操作が完了するまでお待ちください。" }, sheet: "permission" }} />);
    expect(locked).toContain('<p class="sheet-note">実行中の操作が完了するまでお待ちください。</p>');
    expect(locked).not.toContain("プロバイダーのデフォルト");
    expect(locked.match(/class="option wraps" role="radio" aria-checked="(true|false)" disabled=""/g)).toHaveLength(4);
  });

  test("tells the Mac the place picked here, and nothing where none was picked or the project no longer has it", () => {
    expect(startingPlace(null, "local")).toEqual({});
    // Nothing picked: the strip names where New thread starts there, and the Mac decides.
    expect(startingPlace(workspace, null)).toEqual({ shown: "worktree" });
    expect(startingPlace(workspace, "local")).toEqual({ shown: "local", sent: "local" });
    expect(startingPlace(workspace, "previous")).toEqual({ shown: "previous", sent: "previous" });
    const withoutPrevious = { ...workspace, choices: workspace.choices.slice(0, 2) };
    expect(startingPlace(withoutPrevious, "previous")).toEqual({ shown: "worktree" });
  });

  test("starts without a project when none is chosen", async () => {
    const html = await render(<NewThreadView list={wide} online start={start} project={null} />);
    expect(html).toContain("<h1>何に取り組みましょうか？</h1>");
    expect(html).toContain('<span class="project-pick-name">プロジェクトを選択</span>');
    expect(html).toContain('aria-label="モデル: Sonnet 5.5"><b>Sonnet 5.5</b>');
    expect(html).not.toContain("またはプロジェクトなしで開始");
  });

  test("keeps asking for the project that was chosen when it has left the list", async () => {
    // The screen shows that no project is named now, and offers both ways on: another project, or none.
    const html = await render(<NewThreadView list={wide} online start={start} project="gone" />);
    expect(html).toContain("<h1>何に取り組みましょうか？</h1>");
    expect(html).toContain('<span class="project-pick-name">プロジェクトを選択</span>');
    expect(html).toContain("またはプロジェクトなしで開始");
  });

  test("gives a message one key for as long as it is the same message", () => {
    const first = keyFor(null, "a");
    expect(first.key).toMatch(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
    expect(keyFor(first, "a")).toBe(first);
    expect(keyFor(first, "b").key).not.toBe(first.key);
    expect(messageKey()).not.toBe(messageKey());
  });

  test("lists the projects to start in, without the folder of threads that have none", async () => {
    const html = await render(<NewThreadView list={wide} online start={start} project="p2" picking />);
    expect(html).toContain('aria-label="新しいスレッドの作成先..."');
    expect(html).toMatch(/aria-checked="true"[^>]*><span class="monogram" aria-hidden="true">DF<\/span>/);
    expect(html).not.toContain("すべてのプロジェクト");
    expect(html).not.toMatch(/option-name">プロジェクトなし/);
  });

  test("waits for the list before it offers a composer", async () => {
    const html = await render(<NewThreadView list={null} online={false} start={start} />);
    expect(html).toContain("読み込み中…");
    expect(html).toContain("再接続中…");
    expect(html).not.toContain("composer");
  });
});

describe("a message's files", () => {
  const file = (name: string, type: string, bytes: number | Uint8Array<ArrayBuffer>) =>
    new File([typeof bytes === "number" ? new Uint8Array(bytes).fill(97) : bytes], name, { type });
  const settled = () => new Promise((resolve) => setTimeout(resolve, 20));

  test("are refused as the Mac composer refuses them, before they are sent anywhere", async () => {
    expect(await refusal(file("photo.jpeg", "image/jpeg", 10), japanese)).toBeNull();
    expect(await refusal(file("notes.md", "text/markdown", 10), japanese)).toBeNull();
    expect(await refusal(file("build.log", "", 10), japanese)).toBeNull();
    expect(await refusal(file("empty.txt", "text/plain", 0), japanese)).toBe("ファイルが空です。");
    expect(await refusal(file("photo.heic", "image/heic", 10), japanese)).toBe("PNG、JPEG、または UTF-8 のテキストファイルを選択してください。");
    expect(await refusal(file("clip.mov", "video/quicktime", 10), english)).toBe("Choose a PNG, JPEG, or UTF-8 text file.");
    expect(await refusal(file("data.bin", "", new Uint8Array([1, 0, 2])), english)).toBe("Choose a PNG, JPEG, or UTF-8 text file.");
    expect(await refusal(file("latin1.txt", "text/plain", new Uint8Array([0xe9, 0x20])), english)).toBe("Choose a PNG, JPEG, or UTF-8 text file.");
    expect(await refusal(file("long.txt", "text/plain", 64 * 1024 + 1), japanese)).toBe("テキストファイルは 64 KB 以下にしてください。");
    expect(sizeLabel(1)).toBe("1 KB");
    expect(sizeLabel(1536)).toBe("2 KB");
    expect(sizeLabel(3 * 1024 * 1024)).toBe("3.0 MB");
  });

  test("go to the Mac as they are chosen, and the message waits for them", async () => {
    const store = new Attachments();
    const sent: Blob[] = [];
    let arrive: (() => void) | undefined;
    store.picture = () => "blob:picture";
    store.upload = (blob) => new Promise((resolve) => {
      sent.push(blob);
      arrive = () => resolve({ ok: true, id: `id-${sent.length}` });
    });
    const discarded: string[] = [];
    store.discard = (id) => discarded.push(id);

    expect(store.add("draft", [file("shot.png", "image/png", 10)], japanese)).toBeNull();
    expect(store.list("draft")).toMatchObject([{ name: "shot.png", image: true, preview: "blob:picture", state: "sending" }]);
    expect(store.ready("draft")).toBeNull();
    await settled();
    arrive?.();
    await settled();
    expect(store.list("draft")).toMatchObject([{ state: "ready", id: "id-1" }]);
    expect(store.ready("draft")).toEqual([{ id: "id-1", name: "shot.png" }]);
    expect(store.list("other")).toEqual([]);

    // One the Mac would not take stays with its reason, and holds the message back until it is removed.
    store.add("draft", [file("clip.mov", "video/quicktime", 10)], japanese);
    await settled();
    const [, refused] = store.list("draft");
    expect(refused).toMatchObject({ state: "failed", error: "PNG、JPEG、または UTF-8 のテキストファイルを選択してください。" });
    expect(sent).toHaveLength(1);
    expect(store.ready("draft")).toBeNull();
    store.remove("draft", refused?.key ?? "");
    expect(store.ready("draft")).toHaveLength(1);

    // Taking a file back tells the server; so does one that arrives after it was taken back.
    store.remove("draft", store.list("draft")[0]?.key ?? "");
    expect(discarded).toEqual(["id-1"]);
    store.add("draft", [file("late.txt", "text/plain", 10)], japanese);
    await settled();
    store.remove("draft", store.list("draft")[0]?.key ?? "");
    arrive?.();
    await settled();
    expect(discarded).toEqual(["id-1", "id-2"]);
    expect(store.list("draft")).toEqual([]);
  });

  test("are given back by the page that follows a reload, which no longer knows what they were for", async () => {
    const noted = new Map<string, string>([["tncode.remote.uploads", JSON.stringify(["left-1", "left-2", 3])]]);
    const notes = { getItem: (key: string) => noted.get(key) ?? null, setItem: (key: string, value: string) => void noted.set(key, value) };
    const waiting = () => JSON.parse(noted.get("tncode.remote.uploads") ?? "null") as string[];
    const store = new Attachments(notes);
    const discarded: string[] = [];
    store.discard = (id) => discarded.push(id);
    store.picture = () => "blob:picture";
    store.upload = async () => ({ ok: true, id: "new-1" });

    // Until the page reaches the server, what was left stays noted beside what is sent now.
    store.add("draft", [file("shot.png", "image/png", 10)], japanese);
    await settled();
    expect(waiting()).toEqual(["left-1", "left-2", "new-1"]);
    store.reclaim();
    expect(discarded).toEqual(["left-1", "left-2"]);
    expect(waiting()).toEqual(["new-1"]);
    // A file that went with its message, or was taken back, waits no longer.
    store.sent("draft");
    expect(waiting()).toEqual([]);
    // A page that cannot keep notes works without them.
    const plain = new Attachments(null);
    plain.reclaim();
    expect(plain.list("draft")).toEqual([]);
  });

  test("are at most ten a message, and say why one did not reach the Mac", async () => {
    const store = new Attachments();
    store.upload = async () => ({ ok: false, error: "busy" });
    const many = Array.from({ length: maxFilesPerMessage + 2 }, (_, index) => file(`${index}.txt`, "text/plain", 4));
    expect(store.add("draft", many, japanese)).toBe(`1 つのメッセージに添付できるファイルは最大 ${maxFilesPerMessage} 個です。`);
    expect(store.list("draft")).toHaveLength(maxFilesPerMessage);
    await settled();
    expect(store.list("draft")[0]).toMatchObject({ state: "failed", error: "送信待ちのファイルが多すぎます。先に送信するか、いくつか外してください。" });
    store.sent("draft");
    expect(store.list("draft")).toEqual([]);
  });

  test("show above the text as the Mac composer shows them: pictures as tiles, files a row each", async () => {
    attachments.picture = () => "data:image/png;base64,AAAA";
    attachments.upload = async () => ({ ok: true, id: "id" });
    attachments.add(threadID, [file("shot.png", "image/png", 10), file("verify.log", "text/plain", 2048), file("clip.mov", "video/quicktime", 10)], japanese);
    await settled();
    const html = await render(<ThreadScreenView threadID={threadID} list={list} online thread={thread({})} />);
    attachments.sent(threadID);
    expect(html).toMatch(/<div class="tile ready" title="shot.png"><img src="data:image\/png;base64,AAAA" alt="shot.png"\/><button[^>]*aria-label="shot.png を削除"/);
    expect(html).toMatch(/<div class="file-row ready">.*?<span class="file-name">verify.log<\/span><span class="file-size">2 KB<\/span><button[^>]*aria-label="verify.log を削除"/);
    expect(html).toContain('<p class="error" role="alert">clip.mov: PNG、JPEG、または UTF-8 のテキストファイルを選択してください。</p>');
    // One file cannot go, so nothing is sent yet.
    expect(html).toMatch(/<button type="submit" class="primary-round" disabled=""/);
    expect(html).not.toMatch(/\sstyle="/);
  });
});

function thread(state: Partial<ThreadState>, extra: Partial<ThreadView> = {}): ThreadView {
  return { ...emptyThread(threadID), loaded: true,
    state: { phase: "ready", title: "リモートアクセスの段階 2", project: "tncode", monogram: "TN", ...state }, ...extra };
}

const conversation = [
  { id: "m1", role: "user" as const, text: "iPhone から送れるようにして", attachments: ["design.png"] },
  { id: "m2", role: "assistant" as const, text: "まず経路を調べます。", progress: true },
  { id: "m3", role: "assistant" as const, text: "送信の経路を足しました。\n\n- `/api/send` を追加\n\n```sh\nnode scripts/verify-headless.mjs\n```", incomplete: "interrupted" as const },
];

describe("a thread", () => {
  test("names its project and title, and draws the conversation as the Mac does", async () => {
    const html = await render(<ThreadScreenView threadID={threadID} thread={thread({}, { messages: conversation })} list={null} online />);
    expect(html).toContain('<span class="bar-project">tncode</span><span class="bar-slash">/</span><span class="bar-title">リモートアクセスの段階 2</span>');
    expect(html).toContain('<span class="attachment">design.png</span><div class="bubble">iPhone から送れるようにして</div>');
    // An update on the way is folded away under its own disclosure.
    expect(html).toMatch(/<details class="progress row-gap"><summary><svg.*?<\/svg>作業の経過<\/summary><div class="prose"><p>まず経路を調べます。<\/p><\/div><\/details>/);
    expect(html).toContain("<code>/api/send</code>");
    expect(html).toContain('<div class="code-head"><span>sh</span>');
    expect(html).toContain('<pre class="wrap"><code>node scripts/verify-headless.mjs</code></pre>');
    expect(html).toContain('<span class="capsule">中断</span>');
    // Idle with nothing typed: a send button that waits for text.
    expect(html).toMatch(/<button type="submit" class="primary-round" disabled="" aria-label="送信">/);
    expect(html).toContain('placeholder="何でも聞いてください..."');
  });

  test("shows image attachments beside ordinary files and uses the committed message for progress images", async () => {
    const html = await render(<ThreadScreenView threadID={threadID} online list={null}
      thread={thread({ phase: "running" }, {
        messages: [
          { id: "sent", role: "user", text: "Compare these", attachments: ["notes.txt", "Mac screenshot.png", "Phone photo.heic"],
            imageAttachments: [{ index: 1, id: "a" }, { index: 2, id: "b" }] },
          { id: "progress", role: "assistant", progress: true, text: "![Progress plot](progress.png)" },
        ],
        partial: "![Draft plot](draft.png)",
      })} />);
    const endpoint = `/api/image?threadID=${threadID}&amp;messageID=`;
    expect(html).toContain('<span class="attachment">notes.txt</span>');
    expect(html).toContain(`src="${endpoint}sent&amp;size=thumb&amp;attachmentID=a"`);
    expect(html).toContain(`src="${endpoint}sent&amp;size=thumb&amp;attachmentID=b"`);
    expect(html).toContain('alt="Mac screenshot.png"');
    expect(html).toContain('alt="Phone photo.heic"');
    expect(html).toContain(`src="${endpoint}progress&amp;size=thumb&amp;path=progress.png"`);
    expect(html).toContain("Draft plot");
    expect(html).not.toContain("draft.png");
  });

  test("frames widgets and legacy visualizations at their positions in the transcript", async () => {
    const code = 'visualize{"path":"sample.html"}';
    const html = await render(<ThreadScreenView threadID={threadID} online list={null}
      thread={thread({ phase: "running" }, { messages: [
        { id: "widget #1", role: "assistant", text: 'Widget <plot>', widget: true },
        { id: "answer", role: "assistant", text: `[Before][ref]\r\nvisualize{"path":"private.html"}\r\nAfter\r\n\r\n` +
          `\`\`\`\r\n${code}\r\n\`\`\`\r\n\r\n[ref]: https://example.com`,
          visualizations: [{ line: 1, title: "Diagram" }] },
      ], partial: code })} />);
    const frames = [...html.matchAll(/<iframe([^>]+)>/g)].map((entry) => entry[1] ?? "");
    expect(frames).toHaveLength(2);
    expect(frames[0]).toContain(`title="Widget &lt;plot&gt;" src="/api/preview?threadID=${threadID}&amp;messageID=widget+%231&amp;kind=widget"`);
    expect(frames[1]).toContain(`title="Diagram" src="/api/preview?threadID=${threadID}&amp;messageID=answer&amp;kind=visualization&amp;line=1"`);
    for (const frame of frames) {
      expect(frame).toContain('sandbox="allow-scripts"');
      expect(frame).toContain('loading="lazy"');
      expect(frame).toContain('referrerPolicy="no-referrer"');
    }
    expect(html).toMatch(/<a href="https:\/\/example\.com"[^>]*>Before<\/a><\/p>\s*<iframe[^>]*title="Diagram"[^>]*><\/iframe>\s*<p>After<\/p>/);
    expect(html).toContain('sample.html');
    expect(html).not.toContain('private.html');
  });

  test("keeps the model, effort, compact permission, and settings together below the input", async () => {
    const html = await render(<ThreadScreenView threadID={threadID} online list={null} thread={thread({
      model: { provider: "codex", name: "6.3 Astra", effort: "max", speed: "fast", context: "1M" },
      permission: { mode: "auto", label: "Automatic review · Provider settings" },
    })} />, false);
    const [form, controls] = html.split("</form>");
    expect(form).toMatch(/aria-label="Attach files".*?<textarea[^>]*aria-label="Message".*?aria-label="Send"/);
    expect(form).not.toContain("6.3 Astra");
    expect(controls).toMatch(/aria-label="Model: 6.3 Astra max Fast mode on 1M"[^>]*><b>6.3 Astra<\/b><span class="effort">max<\/span>/);
    expect(controls).toMatch(/aria-label="Permissions: Automatic review · Provider settings"[^>]*><svg.*?<\/svg><span>Automatic review<\/span>/);
    expect(controls).toMatch(/<button[^>]*aria-label="Thread settings"[^>]*><svg.*?<\/svg>Settings<\/button>/);
  });

  test("shows a running turn: the reply so far, what the agent is doing, and Stop", async () => {
    const html = await render(<ThreadScreenView threadID={threadID} online list={null}
      thread={thread({ phase: "running", activity: "bash", model: { provider: "claude", name: "Fable 5.2", effort: "High" },
        queued: [{ id: "q1", text: "テストも足して" }] }, { messages: conversation.slice(0, 1), partial: "書いて**います**" })} />);
    const timed = await render(<ThreadScreenView threadID={threadID} online list={null} now={now}
      thread={thread({ phase: "running", workingSince: now - 72_000 })} />);
    expect(timed).toContain('<div class="working-row" role="status"><span>作業中 1分12秒</span></div>');
    expect(html).toContain('<div class="reply"><div class="prose"><p>書いて<strong>います</strong></p></div></div>');
    expect(html).toContain('<div class="working-row" role="status"><span>作業中...</span><span class="activity">bash</span></div>');
    expect(html).toContain('<div class="queued">テストも足して</div>');
    expect(html).toMatch(/<\/form><div class="strip"><button[^>]*aria-label="モデル: Fable 5.2 High"[^>]*aria-haspopup="dialog"/);
    expect(html).toMatch(/<button type="button" class="primary-round stop" aria-label="停止">/);
  });

  test("asks for an approval above the composer", async () => {
    const html = await render(<ThreadScreenView threadID={threadID} online list={null}
      thread={thread({ phase: "running", activity: "bash", approval: { id: "r1", title: "bash", directory: "~/src/tncode", details: "git push origin main" } })} />);
    expect(html).toContain("承認を待っています…");
    expect(html).not.toContain('class="activity"');
    expect(html).toMatch(/<section class="card approval"><h2><svg.*?<\/svg>bash<\/h2><p class="directory">~\/src\/tncode<\/p><pre>git push origin main<\/pre>/);
    expect(html).toMatch(/<button type="button">拒否<\/button><button type="button" class="primary">承認<\/button>/);
  });

  test("leaves a question to the Mac, and says what went wrong", async () => {
    const html = await render(<ThreadScreenView threadID={threadID} online={false} list={null}
      thread={thread({ phase: "running", question: { questions: ["Branch: どのブランチにしますか"] }, error: "Pi is unavailable." })} />);
    expect(html).toContain("回答を待っています…");
    expect(html).toContain("Branch: どのブランチにしますか");
    expect(html).toContain("Mac で回答してください。");
    expect(html).toContain('<p class="error" role="alert">Pi is unavailable.</p>');
    expect(html).toContain("再接続中…");
  });

  test("takes no message where the Mac would not", async () => {
    const readOnly = await render(<ThreadScreenView threadID={threadID} online list={null} thread={thread({ readOnly: "独立して実行" })} />);
    expect(readOnly).toContain('<div class="read-only">独立して実行</div>');
    expect(readOnly).not.toContain("<textarea");
    const missing = await render(<ThreadScreenView threadID={threadID} online list={null} thread={thread({ missing: true })} />);
    expect(missing).toContain("このスレッドは利用できなくなりました。");
    expect(missing).not.toContain('class="dock"');
  });

  test("is named from the list until it arrives", async () => {
    const html = await render(<ThreadScreenView threadID={threadID.toLowerCase()} thread={emptyThread(threadID)} list={list} online />, false);
    expect(html).toContain('<span class="bar-title">リモートアクセスの段階 2</span>');
    expect(html).toContain("Loading…");
    expect(html).not.toContain('class="dock"');
  });
});

describe("the model picker", () => {
  /** The Mac's picker for a thread on Claude: two Claude accounts, Codex, a Copilot that is not signed in, and OpenRouter through Pi. */
  const picker: ModelPicker = {
    providers: [
      { id: "claude", title: "Claude", logo: "claude", family: "claude", familyTitle: "Claude", agent: true, models: [
        { id: "claude-fable-5-2", name: "Claude Fable 5.2", favorite: true },
        { id: "claude-opus-5-5", name: "Claude Opus 5.5", favorite: true },
        { id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5" }] },
      { id: "claude-work", title: "Claude (仕事)", logo: "claude", family: "claude", familyTitle: "Claude", agent: true, models: [
        { id: "claude-opus-5-5", name: "Claude Opus 5.5", favorite: true },
        { id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5" }] },
      { id: "codex", title: "Codex", logo: "openai", family: "codex", familyTitle: "Codex", agent: true, models: [
        { id: "gpt-6.2-sol-mini", name: "GPT-6.2 Sol mini" },
        { id: "gpt-6.2-sol", name: "GPT-6.2 Sol", favorite: true },
        { id: "gpt-5.5-codex", name: "GPT-5.5 Codex", unavailable: "このモデルは Codex のプランに含まれていません。" }] },
      { id: "copilot", title: "GitHub Copilot", logo: "github", agent: true, setup: "GitHub Copilot にサインインしていません。", models: [
        { id: "auto", name: "Auto", favorite: true }] },
      { id: "openrouter-key", title: "OpenRouter (API キー)", initial: "O", models: [
        { id: "moonshotai/kimi-k3", name: "Kimi K3" }, { id: "z-ai/glm-5", name: "GLM 5" }] },
    ],
    choice: { account: "claude", model: "claude-fable-5-2", level: "xhigh" },
    name: "Claude Fable 5.2",
    chip: { provider: "claude", name: "Fable 5.2", effort: "xhigh", logo: "claude", speed: "fast", context: "1M" },
    effort: { levels: [{ id: "low", label: "Low" }, { id: "high", label: "High" }, { id: "xhigh", label: "xhigh" }], selected: "xhigh", defaultLevel: "high" },
    options: [{ id: "contextWindow", label: "コンテキストウィンドウ", value: "1m", valueLabel: "1M",
      choices: [{ id: "200k", label: "200k", isDefault: true }, { id: "1m", label: "1M" }] },
      { id: "webSearch", label: "Web 検索", value: true, valueLabel: "オン" }],
    speed: { option: "fastMode", selected: "fast", tiers: [{ id: "standard", label: "Standard", value: false }, { id: "fast", label: "Fast", mark: "fast", value: true }] },
    ultracode: { id: "ultracode", label: "Ultracode", value: false, valueLabel: "オフ" },
  };
  /** The same accounts for a thread on a model whose effort is Thinking on or off. */
  const haiku: ModelPicker = { ...picker, choice: { account: "claude", model: "claude-sonnet-5-5" }, name: "Claude Sonnet 5.5",
    chip: { provider: "claude", name: "Sonnet 5.5" }, effort: undefined, options: undefined, speed: undefined, ultracode: undefined,
    thinking: { id: "thinking", label: "思考", value: false, valueLabel: "オフ" } };
  const sheet = { failure: "", busy: false, change: () => {}, close: () => {}, t: japanese };
  const names = (rows: PickerRow[]) => rows.map((row) => `${row.provider.id}/${row.model.id}`);
  const account = (id: string): PickerTab => ({ account: id });
  const on = (id: string) => {
    const found = picker.providers.find((provider) => provider.id === id);
    if (!found) throw new Error(`The picker has no account ${id}.`);
    return found;
  };

  test("opens on the starred models, unless none can be picked or the model in use waits for its account", () => {
    expect(openingTab(picker)).toBe("favorites");
    expect(openingTab({ ...picker, choice: { account: "copilot", model: "auto" } })).toEqual(account("copilot"));
    // A star on an account that cannot run is nothing to pick.
    const unstarred = { ...picker, providers: picker.providers.map((provider) => (provider.setup ? provider
      : { ...provider, models: provider.models.map((model) => ({ id: model.id, name: model.name })) })) };
    expect(openingTab(unstarred)).toEqual(account("claude"));
  });

  test("lists a tab's models in the order the Mac's picker lists them", () => {
    expect(names(pickerRows(picker, "favorites", ""))).toEqual(
      ["claude/claude-fable-5-2", "claude/claude-opus-5-5", "claude-work/claude-opus-5-5", "codex/gpt-6.2-sol"]);
    // An account lists its starred models first, and keeps the ones it cannot run, which say why.
    expect(names(pickerRows(picker, account("codex"), ""))).toEqual(["codex/gpt-6.2-sol", "codex/gpt-6.2-sol-mini", "codex/gpt-5.5-codex"]);
    // An account that still needs setup lists only the model the thread already runs on.
    expect(pickerRows(picker, account("copilot"), "")).toEqual([]);
    expect(names(pickerRows({ ...picker, choice: { account: "copilot", model: "auto" } }, account("copilot"), ""))).toEqual(["copilot/auto"]);
    expect(pickerRows(picker, account("gone"), "")).toEqual([]);
    // A search looks through every account, whichever tab shows: each word in the name, the ID or the account.
    expect(names(pickerRows(picker, account("codex"), " Opus  仕事 "))).toEqual(["claude-work/claude-opus-5-5"]);
    expect(names(pickerRows(picker, "favorites", "z-ai"))).toEqual(["openrouter-key/z-ai/glm-5"]);
    expect(names(pickerRows(picker, "favorites", "openrouter"))).toEqual(["openrouter-key/moonshotai/kimi-k3", "openrouter-key/z-ai/glm-5"]);
    expect(pickerRows(picker, "favorites", "auto")).toEqual([]);
    expect(pickerRows(picker, "favorites", "opus haiku")).toEqual([]);
  });

  test("gives an agent's accounts one button in the rail, before the other accounts", () => {
    const ids = (tab: PickerTab, from = picker) => railGroups(from, tab).map((group) => group.map((entry) => entry.id));
    expect(ids("favorites")).toEqual([["claude", "codex", "copilot"], ["openrouter-key"]]);
    // The agent's button opens the account shown, else the one the model in use is on, else the first that is ready.
    expect(ids(account("claude-work"))).toEqual([["claude-work", "codex", "copilot"], ["openrouter-key"]]);
    expect(ids("favorites", { ...picker, choice: { account: "claude-work", model: "claude-opus-5-5" } })[0]).toEqual(["claude-work", "codex", "copilot"]);
    const waiting = { ...picker, choice: { account: "codex", model: "gpt-6.2-sol" },
      providers: picker.providers.map((provider) => (provider.id === "claude" ? { ...provider, setup: "Claude にサインインしていません。" } : provider)) };
    expect(ids("favorites", waiting)[0]).toEqual(["claude-work", "codex", "copilot"]);
    expect(ids("favorites", { ...picker, providers: picker.providers.filter((provider) => provider.agent) })).toEqual([["claude", "codex", "copilot"]]);

    expect(railSelected(picker, account("claude-work"), on("claude"))).toBe(true);
    expect(railSelected(picker, account("claude-work"), on("codex"))).toBe(false);
    expect(railSelected(picker, account("openrouter-key"), on("openrouter-key"))).toBe(true);
    expect(railSelected(picker, "favorites", on("claude"))).toBe(false);
    // The button of an agent with several accounts carries the agent's name; a model listed across accounts says
    // which of them it is on.
    expect(railName(picker, on("claude-work"))).toBe("Claude");
    expect(railName(picker, on("openrouter-key"))).toBe("OpenRouter (API キー)");
    const opus = { provider: on("claude-work"), model: on("claude-work").models[0]! };
    expect(accountName(picker, opus, "favorites", "")).toBe("Claude (仕事)");
    expect(accountName(picker, opus, account("claude-work"), "opus")).toBe("Claude (仕事)");
    expect(accountName(picker, opus, account("claude-work"), "")).toBeUndefined();
    expect(accountName(picker, { provider: on("codex"), model: on("codex").models[0]! }, "favorites", "")).toBeUndefined();
  });

  test("heads what the model offers with its effort, with Thinking, or with Options", () => {
    expect(effortHeading(picker)).toBe("effort");
    expect(effortHeading(haiku)).toEqual({ label: "思考" });
    expect(effortHeading({ ...haiku, thinking: undefined, options: picker.options })).toBe("options");
    expect(effortHeading({ ...haiku, thinking: undefined })).toBe("effort");
  });

  test("counts as a pick only what changes the model or how it runs", () => {
    const choice = { account: "claude", model: "claude-opus-5-5", level: "high", options: { fastMode: true, contextWindow: "1m" } };
    // Tapping the model in use, or the level it runs at, hands back the same choice.
    expect(sameChoice(choice, { ...choice, options: { contextWindow: "1m", fastMode: true } })).toBe(true);
    expect(sameChoice({ account: "claude", model: "m" }, { account: "claude", model: "m", options: {} })).toBe(true);
    expect(sameChoice(choice, { ...choice, level: "low" })).toBe(false);
    expect(sameChoice(choice, { ...choice, level: undefined })).toBe(false);
    expect(sameChoice(choice, { ...choice, options: { fastMode: false, contextWindow: "1m" } })).toBe(false);
    expect(sameChoice(choice, { ...choice, options: { fastMode: true } })).toBe(false);
    expect(sameChoice(choice, { ...choice, account: "claude-work" })).toBe(false);
    expect(sameChoice(choice, { ...choice, model: "claude-fable-5-2" })).toBe(false);
    // Nothing was shown before the first picker arrived.
    expect(sameChoice(undefined, choice)).toBe(false);
  });

  test("shows the starred models with a check on the one in use, then what that model offers", async () => {
    const html = await render(<ModelSheet picker={picker} {...sheet} />);
    expect(html).toContain('role="dialog" aria-modal="true" aria-label="モデルを選択"');
    expect(html).toContain('placeholder="モデルを検索…"');
    expect(html).toMatch(/<button type="button" role="tab" aria-selected="true" aria-label="お気に入り">/);
    expect(html).toMatch(/<button type="button" role="tab" aria-selected="false" aria-label="Claude">/);
    expect(html).toMatch(/role="tab" aria-selected="false" aria-label="GitHub Copilot: 準備ができていません。GitHub Copilot にサインインしていません。"/);
    // A provider without a logo has a tile with its initial.
    expect(html).toMatch(/aria-label="OpenRouter \(API キー\)"><svg class="logo lettered"[^>]*><rect[^>]*><\/rect><text[^>]*>O<\/text><\/svg>/);
    expect(html).toMatch(/role="menuitemradio" aria-checked="true">(<svg.*?<\/svg>)<span class="option-name">Claude Fable 5\.2<small>Claude<\/small><\/span><span class="option-check">/);
    expect(html).toMatch(/role="menuitemradio" aria-checked="false">(<svg.*?<\/svg>)<span class="option-name">Claude Opus 5\.5<small>Claude \(仕事\)<\/small><\/span><\/button>/);
    // An agent with one account has no account to name.
    expect(html).toMatch(/<span class="option-name">GPT-6\.2 Sol<\/span><\/button><button type="button" class="star on" aria-pressed="true" aria-label="お気に入りから削除">/);
    expect(html).not.toContain("Sol mini");
    expect(html).not.toContain(">Auto<");

    expect(html).toContain('<div class="model-head"><span>Effort</span><span class="model-current">Claude Fable 5.2</span></div>');
    expect(html).toContain('<button type="button" role="radio" aria-checked="true">xhigh</button>');
    // The default level is marked while another one is chosen.
    expect(html).toContain('<button type="button" role="radio" aria-checked="false">High<small>デフォルト</small></button>');
    // A select names its value and keeps its choices folded; a switch flips where it stands.
    expect(html).toMatch(/<button type="button" class="model-option" aria-expanded="false"><span class="model-option-text"><small>コンテキストウィンドウ<\/small>1M<\/span>/);
    expect(html).not.toContain("200k");
    expect(html).toMatch(/<button type="button" class="model-option" role="switch" aria-checked="true"><span class="model-option-text"><small>Web 検索<\/small>オン<\/span><span class="switch on" aria-hidden="true"><\/span><\/button>/);
    expect(html).toMatch(/<div class="segments" role="radiogroup" aria-label="Speed"><button type="button" role="radio" aria-checked="false">Standard<\/button><button type="button" role="radio" aria-checked="true"><svg.*?<\/svg>Fast<\/button><\/div>/);
    expect(html).toMatch(/<button type="button" aria-pressed="false"><svg.*?<\/svg>Ultracode<\/button>/);
    expect(html).not.toMatch(/\sstyle="/);
  });

  test("lists an account's models, names its other accounts, and says why a model cannot be picked", async () => {
    const claude = await render(<ModelSheet picker={picker} tab={account("claude-work")} {...sheet} />);
    expect(claude).toMatch(/<button type="button" role="tab" aria-selected="true" aria-label="Claude">/);
    expect(claude).toMatch(/<label class="model-account"><span>アカウント<\/span><select><option value="claude">Claude<\/option><option value="claude-work" selected="">Claude \(仕事\)<\/option><\/select><\/label>/);
    expect(claude).toMatch(/<span class="option-name">Claude Opus 5\.5<\/span><\/button>/);
    expect(claude).toMatch(/<span class="option-name">Claude Sonnet 5\.5<\/span><\/button><button type="button" class="star" aria-pressed="false" aria-label="お気に入りに追加">/);
    expect(claude).not.toContain("option-check");

    const codex = await render(<ModelSheet picker={haiku} tab={account("codex")} {...sheet} />);
    expect(codex).not.toContain("model-account");
    expect(codex).toMatch(/<div class="model-row dim"><button type="button" class="option" role="menuitemradio" aria-checked="false" disabled="">(<svg.*?<\/svg>)<span class="option-name">GPT-5\.5 Codex<small>このモデルは Codex のプランに含まれていません。<\/small><\/span><span class="badge">利用不可<\/span><\/button><button type="button" class="star" aria-pressed="false" disabled=""/);
    // A model without effort levels turns Thinking on or off.
    expect(codex).toContain('<div class="model-head"><span>思考</span><span class="model-current">Claude Sonnet 5.5</span></div>');
    expect(codex).toMatch(/<button type="button" role="radio" aria-checked="false">オン<\/button><button type="button" role="radio" aria-checked="true">オフ<\/button>/);
    expect(codex).not.toContain("model-foot");
  });

  test("says what an account still needs, and takes no pick while the Mac takes none", async () => {
    const setup = await render(<ModelSheet picker={picker} tab={account("copilot")} {...sheet} />);
    expect(setup).toContain('<div class="model-setup"><p>GitHub Copilot にサインインしていません。</p><p class="muted">Mac の「設定 › プロバイダー」で設定してください。</p></div>');
    expect(setup).not.toContain("モデルが見つかりません");
    expect(await render(<ModelSheet picker={picker} tab={account("copilot")} {...sheet} t={english} />, false))
      .toContain("Set it up in Settings › Providers on your Mac.");

    const locked = await render(<ModelSheet picker={{ ...picker, disabled: "モデルの選択は無効になっています" }} {...sheet} />);
    expect(locked).toContain('<p class="muted model-note" role="status">モデルの選択は無効になっています</p>');
    expect(locked).toMatch(/role="menuitemradio" aria-checked="true" disabled="">/);
    expect(locked).toContain('<button type="button" role="radio" aria-checked="true" disabled="">xhigh</button>');
    expect(locked).not.toMatch(/role="(menuitemradio|radio|switch)" aria-checked="(true|false)">/);
    // Nothing is picked twice while the Mac still answers the pick before.
    expect(await render(<ModelSheet picker={picker} {...sheet} busy />)).not.toMatch(/role="(menuitemradio|radio|switch)" aria-checked="(true|false)">/);

    // The starred models, where none is starred yet, and a search that finds nothing.
    const plain = { ...picker, providers: [on("openrouter-key")], choice: { account: "openrouter-key", model: "z-ai/glm-5" } };
    expect(openingTab(plain)).toEqual(account("openrouter-key"));
    expect(await render(<ModelSheet picker={plain} tab="favorites" {...sheet} />)).toContain('<p class="notice">お気に入りはまだありません</p>');
    expect(await render(<ModelSheet picker={plain} tab={account("gone")} {...sheet} />)).toContain('<p class="notice">モデルが見つかりません</p>');
  });

  test("waits for the Mac's picker, and says why none came or why a pick was not made", async () => {
    expect(await render(<ModelSheet picker={null} {...sheet} />)).toContain('<p class="notice">読み込み中…</p>');
    const failed = await render(<ModelSheet picker={null} {...sheet} failure="このスレッドは利用できなくなりました。" />);
    expect(failed).toContain('<p class="error" role="alert">このスレッドは利用できなくなりました。</p>');
    expect(failed).not.toContain("読み込み中…");
    const refused = await render(<ModelSheet picker={picker} {...sheet} failure="このモデルは利用できなくなりました。" />);
    expect(refused).toContain('<p class="error" role="alert">このモデルは利用できなくなりました。</p>');
    expect(refused).toContain("Claude Fable 5.2");
  });
});

describe("an agent's text", () => {
  const html = (text: string) => renderToStaticMarkup(<Markdown text={text} />);

  test("keeps HTML, scripts, and unsafe image destinations out of the rendered markup", () => {
    const hostile = html('<script>alert(1)</script>\n\n<img src=x onerror="alert(1)">\n\n' +
      '[x](javascript:alert(1)) ![data](data:image/svg+xml,bad) ![script](javascript:alert(1)) ' +
      '![credentials](https://a:secret@example.com/pic.png) ![file host](file://other.example/pic.png)');
    expect(hostile).not.toContain("<script");
    expect(hostile).not.toContain("<img");
    expect(hostile).toContain("&lt;img src=x onerror=&quot;alert(1)&quot;&gt;");
    expect(hostile).not.toMatch(/(?:javascript:|data:image|secret|other\.example)/);
  });

  test("offers a host-labeled reveal button for HTTPS images and a link for HTTP images", () => {
    const external = html("![Cloud plot](https://example.com/plot.png?q=1) ![Legacy plot](http://example.net/plot.png)");
    expect(external).not.toMatch(/<img|https:\/\/example\.com|<link/);
    expect(external).toMatch(/<button[^>]*>.*?Cloud plot.*?Show image from example\.com.*?<\/button>/);
    expect(external).toContain('<a href="http://example.net/plot.png" target="_blank" rel="noreferrer noopener">Legacy plot</a>');
  });

  test("renders three local images in their table cells, decoding paths and discarding query strings and fragments", () => {
    const table = renderToStaticMarkup(<Markdown imageMessage={{ threadID, messageID: "m1" }} text={
      "| A | B | C |\n|---|---|---|\n| ![①](./plot%20one.png?ignored#fragment) | ![②](/tmp/plot%23two.png) | ![③](file:///tmp/plot%20three.png) |"
    } />);
    const images = [...table.matchAll(/<td>.*?<img([^>]+)>.*?<\/td>/g)].map((match) => match[1]);
    expect(images).toHaveLength(3);
    const endpoint = `src="/api/image?threadID=${threadID}&amp;messageID=m1&amp;size=thumb&amp;path=`;
    expect(images[0]).toContain(`${endpoint}.%2Fplot+one.png"`);
    expect(images[0]).toContain('alt="①"');
    expect(images[1]).toContain(`${endpoint}%2Ftmp%2Fplot%23two.png"`);
    expect(images[1]).toContain('alt="②"');
    expect(images[2]).toContain(`${endpoint}%2Ftmp%2Fplot+three.png"`);
    expect(images[2]).toContain('alt="③"');
    expect(images.every((image) => image?.includes('loading="lazy"'))).toBe(true);
    expect(table).not.toMatch(/size=full|ignored|fragment|<p>.*?<dialog/);
  });

  test("renders ordinary local image links as previews with the original link labels", () => {
    const links = renderToStaticMarkup(<Markdown imageMessage={{ threadID, messageID: "m1" }}
      text="[①](plot.PNG) [図](file:///tmp/drawing.svg) [PDF](draft.pdf) [Remote](https://example.com/pic.png)" />);
    expect(links).toMatch(/<button[^>]*>.*?<img[^>]*path=plot.PNG".*?>.*?①.*?<\/button>/);
    expect(links).toMatch(/<button[^>]*>.*?<img[^>]*path=%2Ftmp%2Fdrawing.svg".*?>.*?図.*?<\/button>/);
    expect(links).toContain('<a href="draft.pdf" target="_blank" rel="noreferrer noopener">PDF</a>');
    expect(links).toContain('<a href="https://example.com/pic.png" target="_blank" rel="noreferrer noopener">Remote</a>');
    expect(links).not.toContain('href="file:');
  });

  test("keeps a linked image's destination available without wrapping its controls in a link", () => {
    const local = renderToStaticMarkup(<Markdown imageMessage={{ threadID, messageID: "m1" }}
      text="[![Thumbnail](thumb.png)](picture.png)" />);
    expect(local.match(/<img\b/g)).toHaveLength(1);
    expect(local).toContain("path=picture.png");
    expect(local).not.toContain("thumb.png");
    const linked = renderToStaticMarkup(<Markdown imageMessage={{ threadID, messageID: "m1" }}
      text="[**![Plot](plot.png)**](https://example.com/) and [a text link](https://example.net/)" />);
    expect(linked).toMatch(/<button[^>]*>.*?<img[^>]*alt="Plot".*?<\/button>/);
    expect(linked).toContain('href="https://example.com/"');
    expect(linked).toMatch(/<a[^>]*href="https:\/\/example\.net\/"[^>]*>a text link<\/a>/);
    expect(linked.match(/<a\b[^>]*>.*?<\/a>/g)?.every((anchor) => !/<img|<button|<a\b.*?<a\b/.test(anchor))).toBe(true);
  });

  test("draws tables and task lists without inline styles", () => {
    const table = html("| a | b |\n|:--|--:|\n| 1 | 2 |\n\n- [x] done\n- [ ] todo");
    expect(table).toContain('<div class="table"><table>');
    expect(table).toContain('<td class="align-right">2</td>');
    expect(table).toContain('<span class="task" data-checked="true" aria-hidden="true"></span>');
    expect(table).not.toMatch(/\sstyle="/);
  });

  test("tells a code block from code in a sentence", () => {
    expect(html("run `swift build` now")).toContain("<code>swift build</code>");
    expect(html("```\nplain\n```")).toContain('<div class="code-head"><span>text</span>');
  });
});

describe("what the Mac sends", () => {
  test("is applied a change at a time, leaving earlier messages as they were", () => {
    const first = applyThread(emptyThread(threadID), { phase: "running", from: 0, partialFrom: 0, partial: "Wor",
      messages: [{ id: "a", role: "user", text: "Go" }, { id: "b", role: "assistant", text: "One", progress: true }] });
    expect(first.loaded).toBe(true);
    const second = applyThread(first, { phase: "running", activity: "bash", from: 2, messages: [], partialFrom: 3, partial: "king" });
    expect(second.messages).toBe(first.messages);
    expect(second.partial).toBe("Working");
    expect(second.state).toEqual({ phase: "running", activity: "bash" });
    const third = applyThread(second, { phase: "ready", from: 1, partialFrom: 0, partial: "",
      messages: [{ id: "c", role: "assistant", text: "Done" }] });
    expect(third.messages.map((message) => message.id)).toEqual(["a", "c"]);
    expect(third.messages[0]).toBe(first.messages[0]);
    expect(third.partial).toBe("");
  });
});

describe("times", () => {
  const english = (text: string) => text;
  const japanese = (_: string, text: string) => text;

  test("read as the Mac app writes them", () => {
    expect(compactAge(now - 20_000, now, english)).toBe("now");
    expect(compactAge(now - 5 * 60_000, now, english)).toBe("5m");
    expect(compactAge(now - 3 * 3_600_000, now, japanese)).toBe("3時間");
    expect(compactAge(now - 50 * 3_600_000, now, japanese)).toBe("2日");
    expect(compactAge(now + 5_000, now, japanese)).toBe("たった今");
    expect(elapsed(12_900, english)).toBe("12s");
    expect(elapsed(185_000, english)).toBe("3m 05s");
    expect(elapsed(3_725_000, english)).toBe("1h 02m");
    expect(elapsed(72_000, japanese)).toBe("1分12秒");
  });
});
