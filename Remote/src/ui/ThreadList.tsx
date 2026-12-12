import { Link, useRouter } from "@tanstack/react-router";
import { useServerFn } from "@tanstack/react-start";
import { useEffect, useState, useSyncExternalStore } from "react";
import { rowAction, snoozeOptions, snoozeThread, unpairDevice, type Session } from "../api";
import type { AccountLimits, ProjectFolder, ShelfRow, SnoozeOption, ThreadList as ThreadListData, ThreadRow,
  ThreadStatus } from "../shared/protocol";
import { Icon } from "./icons";
import { emptyLive, live } from "./live";
import { activeGroup, filtered, useProjectFilter } from "./projects";
import { ProjectSheet } from "./ProjectSheet";
import { RowMenu, type RowActions } from "./RowMenu";
import { Sheet } from "./Sheet";
import { useText, type Text } from "./text";
import { attempt, problem } from "./Composer";
import { ThreadRowView, type RowKind, type RowProps, type SwipeAction } from "./ThreadRows";
import { useNow } from "./time";
import { DoubleRing, summary, UsageSheet } from "./Usage";

// The first screen: the Mac app's sidebar, laid out as the Mac's own is (Settings → Appearance). Its header filters
// the projects and starts a thread. Pinned threads come first, as cards; then each project is a folder of its
// threads, on one line or two, or, when they are not grouped, every thread is a card. Snoozed and settled threads
// wait in shelves at the bottom; the footer has the settings and the accounts' limits. Swiping a row to the left
// uncovers Snooze and Settle, and pressing it for a moment opens the rest of what the Mac's row offers: the pin.

/** The app's name as the sidebar writes it: "tn" bold, the rest quiet. */
export function Wordmark({ appName }: { appName: string }) {
  const split = appName.toLowerCase().startsWith("tn") ? 2 : 0;
  return <h1 className="wordmark">{appName.slice(0, split)}<span>{appName.slice(split)}</span></h1>;
}

const collapsedKey = "tncode.remote.collapsed";

/** The folders and shelves this device keeps closed. */
function useCollapsed() {
  const [collapsed, setCollapsed] = useState<Set<string>>(() => new Set(["snoozed", "settled"]));
  useEffect(() => {
    try {
      const saved = JSON.parse(localStorage.getItem(collapsedKey) ?? "null") as unknown;
      if (Array.isArray(saved)) setCollapsed(new Set(saved.map(String)));
    } catch {
      // Private browsing: the folders open as they come.
    }
  }, []);
  const toggle = (id: string) => {
    const next = new Set(collapsed);
    if (!next.delete(id)) next.add(id);
    setCollapsed(next);
    try {
      localStorage.setItem(collapsedKey, JSON.stringify([...next]));
    } catch {
      // Kept for this visit only.
    }
  };
  return [collapsed, toggle] as const;
}

export function ThreadList({ session }: { session: Session }) {
  const { list, limits, online } = useSyncExternalStore(live.subscribe, live.snapshot, () => emptyLive);
  const now = useNow(30_000);
  useEffect(() => live.connect(null), []);
  const run = useServerFn(rowAction);
  const presets = useServerFn(snoozeOptions);
  const snooze = useServerFn(snoozeThread);
  const actions: RowActions = {
    run: (threadID, action) => run({ data: { threadID, action } }),
    snoozes: (threadID) => presets({ data: { threadID } }),
    snooze: (threadID, preset) => snooze({ data: { threadID, preset } }),
  };
  return <ThreadListView session={session} list={list} limits={limits} online={online} now={now} actions={actions} />;
}

type Panel = "settings" | "projects" | "usage" | null;

/**
 * The list as it looks for what the Mac sent. `open` and `chosen` start it with a sheet up or a filter set, and
 * `menu` with a row's menu open (on its Snooze presets, if given), for a preview or a test.
 */
export function ThreadListView({ session, list, limits = null, online, now, open = null, chosen: initial, actions, menu: shownMenu }: {
  session: Session; list: ThreadListData | null; limits?: AccountLimits[] | null; online: boolean; now: number | null;
  open?: Panel; chosen?: string[];
  /** What a row's menu asks of the Mac. Without it the rows have no menu. */
  actions?: RowActions;
  menu?: { row: ThreadRow; kind: RowKind; snooze?: boolean; presets?: SnoozeOption[] };
}) {
  const t = useText();
  const [collapsed, toggle] = useCollapsed();
  const [panel, setPanel] = useState<Panel>(open);
  const [saved, choose] = useProjectFilter();
  const [menu, setMenu] = useState<{ row: ThreadRow; kind: RowKind; snooze?: boolean } | null>(shownMenu ?? null);
  /** Why a row's button did not do what it says. */
  const [failure, setFailure] = useState("");
  const chosen = initial ?? saved;

  const projects = list?.projects ?? [];
  const narrowed = filtered(projects, chosen);
  const group = activeGroup(list?.groups, projects, chosen);
  const shown = new Set((narrowed.length > 0 ? narrowed : projects).map((project) => project.id));
  // A Mac that says nothing of its layout lists folders.
  const grouped = list?.grouped !== false;
  const folders = grouped ? projects.filter((project) => shown.has(project.id) && project.threads.length > 0) : [];
  // A thread outside its folder follows the filter by its project, where the Mac named it.
  const within = (rows: ShelfRow[]) => (narrowed.length > 0 ? rows.filter((row) => row.projectID === undefined || shown.has(row.projectID)) : rows);
  const cards = [...within(list?.pinned ?? []), ...(grouped ? [] : within(list?.active ?? []))];
  const snoozed = within(list?.snoozed ?? []);
  const settled = within(list?.settled ?? []);
  const empty = list !== null && cards.length === 0 && folders.length === 0 && snoozed.length === 0 && settled.length === 0;
  const act = async (row: ThreadRow, kind: RowKind, action: SwipeAction) => {
    if (!actions) return;
    setFailure("");
    // Snooze has presets to choose from; the others are done as they are tapped, and the Mac's news moves the row.
    if (action === "snooze") return setMenu({ row, kind, snooze: true });
    const outcome = await attempt(() => actions.run(row.id, action));
    if (!outcome.ok) setFailure(problem(outcome.error, t));
  };
  const rows: Rows = { machine: list?.machine, now, t, menu: actions ? (row, kind) => setMenu({ row, kind }) : undefined,
    act: actions ? (row, kind, action) => void act(row, kind, action) : undefined };
  const filterLabel = group ? t(`Group: ${group.name}`, `グループ: ${group.name}`)
    : narrowed.length > 0 ? t(`Projects: ${narrowed.map((project) => project.title).join(", ")}`, `プロジェクト: ${narrowed.map((project) => project.title).join(", ")}`)
    : t("Projects", "プロジェクト");
  const pick = (id: string) => {
    const kept = narrowed.map((project) => project.id);
    choose(kept.includes(id) ? kept.filter((other) => other !== id) : [...kept, id]);
  };
  return (
    <div className="screen">
      <header className="bar">
        <Wordmark appName={session.appName} />
        <button type="button" className={group ? "icon-button named" : "icon-button"} aria-label={filterLabel} aria-haspopup="dialog"
          aria-expanded={panel === "projects"} onClick={() => setPanel("projects")}>
          {group ? <><span className="group-name">{group.name}</span><Icon name="down" size={12} /></>
            : narrowed.length > 0 ? (
              <span className="filter-marks">
                {narrowed.slice(0, 2).map((project) => <span key={project.id} className="monogram" aria-hidden="true">{project.monogram}</span>)}
              </span>
            ) : <Icon name="filter" />}
        </button>
        <Link to="/new" className="icon-button" aria-label={t("New thread", "新しいスレッド")}><Icon name="squarePen" /></Link>
      </header>
      {online ? null : <div className="banner" role="status">{t("Reconnecting…", "再接続中…")}</div>}
      {failure ? <p className="error list-error" role="alert">{failure}</p> : null}
      <main className="list" data-scroll-restoration-id="thread-list">
        {list === null ? <p className="notice">{t("Loading…", "読み込み中…")}</p> : null}
        {empty ? <p className="notice">{t("No threads yet", "スレッドはまだありません")}</p> : null}
        {cards.length > 0 ? (
          <ul className="cards">{cards.map((row) => <li key={row.id}><ThreadRowView row={row} kind="card" {...rows} /></li>)}</ul>
        ) : null}
        {folders.map((project) => (
          <Folder key={project.id} project={project} closed={collapsed.has(project.id)} toggle={() => toggle(project.id)}
            multiline={list?.multiline === true} rows={rows} />
        ))}
        {snoozed.length > 0 ? (
          <Shelf title={t("Snoozed", "スヌーズ中")} kind="snoozed" threads={snoozed} closed={collapsed.has("snoozed")}
            toggle={() => toggle("snoozed")} rows={rows} />
        ) : null}
        {settled.length > 0 ? (
          <Shelf title={t("Settled", "対応済み")} kind="settled" threads={settled} closed={collapsed.has("settled")}
            toggle={() => toggle("settled")} rows={rows} />
        ) : null}
      </main>
      <footer className="footer">
        <button type="button" className="icon-button" aria-label={t("Settings", "設定")} aria-haspopup="dialog"
          aria-expanded={panel === "settings"} onClick={() => setPanel("settings")}>
          <Icon name="settings" />
        </button>
        {limits && limits.length > 0 ? (
          <button type="button" className="limits-button" aria-label={`${t("Usage limits", "使用上限")}: ${summary(limits)}`}
            aria-haspopup="dialog" aria-expanded={panel === "usage"} onClick={() => setPanel("usage")}>
            {limits.map((account) => <DoubleRing key={account.id} account={account} />)}
          </button>
        ) : null}
      </footer>
      {panel === "settings" ? <DeviceSheet session={session} close={() => setPanel(null)} /> : null}
      {panel === "projects" ? (
        <ProjectSheet label={t("Projects", "プロジェクト")} projects={projects} chosen={narrowed.map((project) => project.id)}
          pick={pick} all={() => choose([])} close={() => setPanel(null)} t={t}
          groups={list?.groups ? { list: list.groups, active: group?.id, pick: (picked) => choose(picked.projects) } : undefined} />
      ) : null}
      {panel === "usage" && limits ? <UsageSheet accounts={limits} close={() => setPanel(null)} t={t} now={now ?? undefined} /> : null}
      {menu && actions ? (
        <RowMenu key={`${menu.row.id} ${menu.snooze ? "snooze" : "menu"}`} row={menu.row} kind={menu.kind} actions={actions}
          snooze={menu.snooze} close={() => setMenu(null)} t={t} presets={shownMenu?.presets} />
      ) : null}
    </div>
  );
}

/** What every row of the list is drawn with. */
type Rows = Pick<RowProps, "machine" | "now" | "t" | "menu" | "act">;

function Folder({ project, closed, toggle, multiline, rows }: {
  project: ProjectFolder; closed: boolean; toggle: () => void; multiline: boolean; rows: Rows;
}) {
  // A closed folder shows its most urgent thread's color, as the Mac sidebar does.
  const urgent = closed ? urgency(project.threads) : null;
  const { t } = rows;
  const newThreadLabel = project.scratch ? t("New thread without a project", "プロジェクトなしで新しいスレッドを作成")
    : t(`New thread in ${project.title}`, `${project.title}で新しいスレッドを作成`);
  return (
    <section className="folder">
      <div className="folder-header">
        <button type="button" className="folder-head" aria-expanded={!closed} onClick={toggle}>
          <span className="monogram" aria-hidden="true">{project.monogram}</span>
          <span className="folder-name">{project.title}</span>
          {urgent ? <span className={`dot ${urgent}`} /> : null}
          {closed ? <span className="count">{project.threads.length}</span> : null}
          <span className={closed ? "chevron closed" : "chevron"}><Icon name="down" size={11} /></span>
        </button>
        <Link to="/new" search={{ project: project.scratch ? null : project.id }} className="icon-button" aria-label={newThreadLabel}>
          <Icon name="squarePen" />
        </Link>
      </div>
      {closed ? null : (
        <ul>{project.threads.map((row) => <li key={row.id}><ThreadRowView row={row} kind="folder" multiline={multiline} {...rows} /></li>)}</ul>
      )}
    </section>
  );
}

/** The closed folder's dot: something waits for the user, then a failure, an unread answer, work in progress. */
function urgency(rows: ThreadRow[]) {
  const has = (...statuses: ThreadStatus[]) => rows.some((row) => row.status !== undefined && statuses.includes(row.status));
  if (has("approval", "input", "woke")) return "warning";
  if (has("failed")) return "failed";
  if (has("done")) return "success";
  if (has("preparing", "working", "waiting")) return "info";
  return null;
}

function Shelf({ title, kind, threads, closed, toggle, rows }: {
  title: string; kind: "snoozed" | "settled"; threads: ShelfRow[]; closed: boolean; toggle: () => void; rows: Rows;
}) {
  return (
    <section className="shelf">
      <button type="button" className="shelf-head" aria-expanded={!closed} onClick={toggle}>
        <span className="shelf-title">{title}</span>
        <span className="count">{threads.length}</span>
        <span className={closed ? "chevron closed" : "chevron"}><Icon name="down" size={10} /></span>
      </button>
      {closed ? null : <ul>{threads.map((row) => <li key={row.id}><ThreadRowView row={row} kind={kind} {...rows} /></li>)}</ul>}
    </section>
  );
}

/** What the gear opens: which device this is, and the way to disconnect it. */
function DeviceSheet({ session, close }: { session: Session; close: () => void }) {
  const t = useText();
  const router = useRouter();
  const unpair = useServerFn(unpairDevice);
  const disconnect = async () => {
    if (!window.confirm(t("Disconnect this device? You will need a new pairing code to use it again.",
      "このデバイスの接続を解除しますか？もう一度使うには、新しいペアリングコードが必要です。"))) return;
    try {
      await unpair();
    } catch {
      // The Mac may be gone; the next load finds out.
    }
    live.disconnect();
    await router.invalidate();
  };
  return (
    <Sheet label={t("Settings", "設定")} close={close}>
      <p className="muted">{session.device ?? ""}</p>
      <button type="button" className="destructive" onClick={disconnect}>{t("Disconnect this device", "このデバイスの接続を解除")}</button>
      <button type="button" onClick={close}>{t("Close", "閉じる")}</button>
    </Sheet>
  );
}
