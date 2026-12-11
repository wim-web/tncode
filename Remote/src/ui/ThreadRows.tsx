import { Link } from "@tanstack/react-router";
import { useEffect, useRef, useState, type ReactNode } from "react";
import type { Machine, PullRequestBadge, RowAction, ShelfRow, ThreadRow, ThreadStatus } from "../shared/protocol";
import { Icon, StatusIcon, type IconName } from "./icons";
import { ProviderLogo } from "./logos";
import { useText, type Text } from "./text";
import { compactAge, useNow, workingDuration } from "./time";

// The Mac sidebar's rows (SidebarThreadRow.swift): a card for a pinned thread and for every thread when they are not
// grouped, a folder's row on one line or two, and the one-line rows of the snoozed and settled shelves. Where the Mac
// shows a row's controls under the pointer, a phone has none: swiping a row to the left uncovers Snooze and Settle
// behind it, and pressing it for a moment asks for its menu.

const statusLabels: Record<ThreadStatus, [string, string]> = {
  preparing: ["Setting up", "セットアップ中"], working: ["Working", "作業中"], waiting: ["Waiting", "待機中"],
  approval: ["Approval", "承認待ち"], input: ["Input", "入力待ち"], failed: ["Failed", "失敗"], woke: ["Woke", "再開"],
  done: ["Done", "完了"],
};

export function StatusLabel({ status, since }: { status: ThreadStatus; since?: number }) {
  const t = useText();
  return (
    <span className={`status-label ${status}`}>
      <StatusIcon status={status} />{t(...statusLabels[status])}
      {since !== undefined ? <Working since={since} t={t} /> : null}
    </span>
  );
}

/** How long a card's thread has worked, counted by the device's own clock once the page runs. */
function Working({ since, t }: { since: number; t: Text }) {
  const now = useNow(1000);
  return now === null ? null : <span className="working-time">{workingDuration(now - since, t)}</span>;
}

export type RowKind = "card" | "folder" | "snoozed" | "settled";

/** What a swipe uncovers: one of the row's actions, or its Snooze menu. */
export type SwipeAction = RowAction | "snooze";

export interface Swipe {
  action: SwipeAction;
  label: string;
  icon: IconName;
  tone: "info" | "success" | "quiet";
}

/** The buttons behind a row, for the kind of row it is: what the Mac's row shows first under the pointer. */
export function swipeActions(row: ThreadRow, kind: RowKind, t: Text): Swipe[] {
  const settle: Swipe = { action: "settle", label: t("Settle", "対応済み"), icon: "check", tone: "success" };
  if (kind === "settled") return [{ action: "unsettle", label: t("Un-settle", "戻す"), icon: "undo", tone: "quiet" }];
  if (kind === "snoozed") return [{ action: "wake", label: t("Wake", "再開"), icon: "alarm", tone: "info" }, settle];
  return [...(row.canSnooze ? [{ action: "snooze", label: t("Snooze", "スヌーズ"), icon: "clock", tone: "info" } satisfies Swipe] : []), settle];
}

/** How wide each uncovered button is. */
export const swipeButtonWidth = 76;

/** Where a row sits while a finger drags it: from where it rested, no further than its buttons and never to the right. */
export function swipeOffset(rest: number, dragged: number, width: number) {
  return Math.max(-width, Math.min(0, rest + dragged));
}

/** Whether a row let go at `offset` stays open: past half of its buttons. */
export function swipeStaysOpen(offset: number, width: number) {
  return width > 0 && offset < -width / 2;
}

export interface RowProps {
  row: ThreadRow;
  kind: RowKind;
  /** A folder's rows take two lines. */
  multiline?: boolean;
  machine?: Machine;
  now: number | null;
  t: Text;
  /** Asks for the row's menu: a long press, or a right click where there is a pointer. */
  menu?: (row: ThreadRow, kind: RowKind) => void;
  /** Does what a button behind the row says. Without it the row does not swipe. */
  act?: (row: ThreadRow, kind: RowKind, action: SwipeAction) => void;
}

const longPressMs = 450;

/**
 * A row that opens its thread on a tap, its menu when it is pressed for a moment, and its buttons when it is swiped
 * to the left. One row is open at a time: a touch anywhere else closes it.
 */
function Pressable({ row, kind, menu, act, t, className, children }: {
  row: ThreadRow; kind: RowKind; menu?: RowProps["menu"]; act?: RowProps["act"]; t: Text; className: string; children: ReactNode;
}) {
  const swipes = act ? swipeActions(row, kind, t) : [];
  const width = swipes.length * swipeButtonWidth;
  const shell = useRef<HTMLDivElement>(null);
  const slider = useRef<HTMLDivElement>(null);
  const [open, setOpen] = useState(false);
  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);
  /** The touch under way: where it began, where the row rested, and whether it turned out a swipe (null: not yet known). */
  const touch = useRef<{ x: number; y: number; rest: number; offset: number; swiping: boolean | null } | null>(null);
  /** A press that opened the menu, or a drag, must not also open the thread. */
  const handled = useRef(false);
  const cancel = () => {
    if (timer.current) clearTimeout(timer.current);
    timer.current = null;
  };
  const slide = (offset: number, animated: boolean) => {
    const element = slider.current;
    if (!element) return;
    element.style.transition = animated ? "transform 0.2s ease-out" : "none";
    element.style.transform = offset === 0 ? "" : `translateX(${offset}px)`;
    // The buttons show only while the row is off them: at rest nothing of them shines through its corners.
    shell.current?.classList.toggle("revealing", offset !== 0);
  };
  const rest = (opened: boolean) => {
    slide(opened ? -width : 0, true);
    setOpen(opened);
  };
  useEffect(() => {
    if (!open) return;
    const elsewhere = (event: Event) => {
      if (!shell.current?.contains(event.target as Node)) rest(false);
    };
    document.addEventListener("touchstart", elsewhere, { passive: true });
    document.addEventListener("mousedown", elsewhere);
    return () => {
      document.removeEventListener("touchstart", elsewhere);
      document.removeEventListener("mousedown", elsewhere);
    };
  }, [open]);
  useEffect(() => cancel, []);

  return (
    <div ref={shell} className={kind === "card" ? "swipe of-card" : "swipe"}>
      {swipes.length > 0 ? (
        <div className="swipe-actions" aria-hidden={!open}>
          {swipes.map((swipe) => (
            <button key={swipe.action} type="button" className={`swipe-action ${swipe.tone}`} tabIndex={open ? 0 : -1}
              onClick={() => {
                rest(false);
                act?.(row, kind, swipe.action);
              }}>
              <Icon name={swipe.icon} size={16} />{swipe.label}
            </button>
          ))}
        </div>
      ) : null}
      <div ref={slider} className="swipe-slider"
        onTouchStart={(event) => {
          const finger = event.touches[0];
          handled.current = false;
          cancel();
          if (!finger || event.touches.length > 1) return void (touch.current = null);
          touch.current = { x: finger.clientX, y: finger.clientY, rest: open ? -width : 0, offset: open ? -width : 0, swiping: null };
          if (!menu || open) return;
          timer.current = setTimeout(() => {
            handled.current = true;
            menu(row, kind);
          }, longPressMs);
        }}
        onTouchMove={(event) => {
          const finger = event.touches[0];
          const began = touch.current;
          if (!finger || !began) return cancel();
          const [dx, dy] = [finger.clientX - began.x, finger.clientY - began.y];
          // A finger that moves is scrolling the list or swiping the row, not pressing it.
          if (Math.hypot(dx, dy) > 10) cancel();
          if (began.swiping === null) {
            if (Math.abs(dx) > 8 && Math.abs(dx) > Math.abs(dy)) began.swiping = width > 0;
            else if (Math.abs(dy) > 8) began.swiping = false;
          }
          if (!began.swiping) return;
          handled.current = true;
          began.offset = swipeOffset(began.rest, dx, width);
          slide(began.offset, false);
        }}
        onTouchEnd={() => {
          cancel();
          if (touch.current?.swiping) rest(swipeStaysOpen(touch.current.offset, width));
          touch.current = null;
        }}
        onTouchCancel={() => {
          cancel();
          if (touch.current?.swiping) rest(open);
          touch.current = null;
        }}>
        <Link to="/t/$threadId" params={{ threadId: row.id }} className={className} draggable={false}
          onContextMenu={(event) => {
            if (!menu) return;
            event.preventDefault();
            cancel();
            if (!handled.current) menu(row, kind);
            handled.current = true;
          }}
          onClick={(event) => {
            // A tap on an open row closes it.
            if (handled.current || open) event.preventDefault();
            if (open && !handled.current) rest(false);
            handled.current = false;
          }}>
          {children}
        </Link>
      </div>
    </div>
  );
}

function age(row: ThreadRow, now: number | null, t: Text) {
  return now !== null && row.updatedAt !== undefined ? compactAge(row.updatedAt, now, t) : "";
}

/** The status at the end of a title line, else how long ago the thread was active. */
function StatusSlot({ row, now, t, timed = false }: { row: ThreadRow; now: number | null; t: Text; timed?: boolean }) {
  if (row.status) {
    const working = row.status === "working" || row.status === "preparing";
    return <StatusLabel status={row.status} since={timed && working ? row.workingSince : undefined} />;
  }
  return <span className="age">{age(row, now, t)}</span>;
}

const UnsentPen = ({ t }: { t: Text }) => (
  <span className="unsent" role="img" aria-label={t("Unsent draft", "未送信の下書き")}><Icon name="squarePen" size={12} /></span>
);

const PinMark = () => <span className="pin-mark" aria-hidden="true"><Icon name="pin" size={12} /></span>;

const pullRequestIcons: Record<NonNullable<PullRequestBadge["state"]>, IconName> = {
  open: "pullRequest", draft: "pullRequestDraft", merged: "merge", closed: "pullRequestClosed",
};
const checkIcons: Record<NonNullable<PullRequestBadge["checks"]>, IconName> = { passed: "circleCheck", pending: "clock", failed: "circleX" };

/** The pull request badge: the state's icon and the number (or `+count`) in the state's color, then CI in its own. */
function PullRequest({ badge }: { badge: PullRequestBadge }) {
  return (
    <span className={`link-badge pr-${badge.state ?? "unknown"}`} role="img" aria-label={badge.label}>
      <Icon name={badge.state ? pullRequestIcons[badge.state] : "pullRequest"} size={12} />{badge.text}
      {badge.checks ? <span className={`checks ${badge.checks}`}><Icon name={checkIcons[badge.checks]} size={12} /></span> : null}
    </span>
  );
}

const Issues = ({ badge }: { badge: NonNullable<ThreadRow["issues"]> }) => (
  <span className="link-badge" role="img" aria-label={badge.label}><Icon name="circleDot" size={12} />{badge.text}</span>
);

const Terminals = ({ count, t }: { count: number; t: Text }) => (
  <span className="terminal-pulse" role="img" aria-label={t(`${count} running in the terminal`, `ターミナルで ${count} 件を実行中`)}>
    <Icon name="terminal" size={14} />
  </span>
);

/** A one-line row's items after the title, as T3 Code's: running terminals and linked issues. */
function InlineItems({ row, t }: { row: ThreadRow; t: Text }) {
  return (
    <>
      {row.terminals ? <Terminals count={row.terminals} t={t} /> : null}
      {row.issues ? <Issues badge={row.issues} /> : null}
    </>
  );
}

/** EnvironmentMachineIcon: Lucide's laptop, monitor and server, and T3 Code's own Mac mini and Mac Studio outlines. */
const machineIcons: Record<Machine["kind"], IconName> = {
  laptop: "laptop", desktop: "monitor", macMini: "macMini", macStudio: "macStudio", server: "server",
};

/** The line under the title: the machine, then what still runs in the thread, its pull requests and issues, and its agent. */
function Details({ row, machine, t }: { row: ThreadRow; machine?: Machine; t: Text }) {
  return (
    <span className="row-details">
      {machine ? <span className="machine"><Icon name={machineIcons[machine.kind]} size={14} /><span>{machine.label}</span></span> : null}
      <span className="spacer" />
      {row.terminals ? <Terminals count={row.terminals} t={t} /> : null}
      {row.subagents ? (
        <span className="link-badge" role="img" aria-label={t(`${row.subagents} subagents working`, `サブエージェント ${row.subagents} 件が作業中`)}>
          <Icon name="bot" size={14} />{row.subagents}
        </span>
      ) : null}
      {row.pullRequest ? <PullRequest badge={row.pullRequest} /> : null}
      {row.issues ? <Issues badge={row.issues} /> : null}
      {row.provider ? <span className="provider-mark"><ProviderLogo name={row.provider} size={14} /></span> : null}
    </span>
  );
}

function wakeTime(at: number, t: Text) {
  const date = new Date(at);
  const sameDay = new Date().toDateString() === date.toDateString();
  return new Intl.DateTimeFormat(t("en", "ja"), sameDay ? { hour: "numeric", minute: "2-digit" }
    : { month: "short", day: "numeric", hour: "numeric" }).format(date);
}

export function ThreadRowView({ row, kind, multiline = false, machine, now, t, menu, act }: RowProps) {
  const shelf = row as Partial<ShelfRow>;
  const receded = row.receded ? " receded" : "";
  const title = <span className="row-title">{row.title}</span>;
  if (kind === "card") {
    return (
      <Pressable row={row} kind={kind} menu={menu} act={act} t={t} className={`card-row${receded}`}>
        <span className="card-line">
          {row.unsent ? <UnsentPen t={t} /> : null}
          {shelf.monogram ? <span className="monogram" aria-hidden="true">{shelf.monogram}</span> : null}
          {row.pinned ? <PinMark /> : null}
          <span className="card-project">{shelf.project ?? ""}</span>
          <StatusSlot row={row} now={now} t={t} timed />
        </span>
        <span className="card-title">{title}</span>
        <Details row={row} machine={machine} t={t} />
      </Pressable>
    );
  }
  if (kind === "folder") {
    const line = (
      <span className="row-line">
        {row.unsent ? <UnsentPen t={t} /> : null}
        {title}
        {row.pinned ? <PinMark /> : null}
        {multiline ? null : <InlineItems row={row} t={t} />}
        <StatusSlot row={row} now={now} t={t} />
      </span>
    );
    return (
      <Pressable row={row} kind={kind} menu={menu} act={act} t={t} className={`row${multiline ? " two-line" : ""}${receded}`}>
        {line}
        {multiline ? <Details row={row} machine={machine} t={t} /> : null}
      </Pressable>
    );
  }
  // The shelves: one line, the project's icon first, dimmed until the thread is opened.
  return (
    <Pressable row={row} kind={kind} menu={menu} act={act} t={t} className={`row shelf-row ${kind}${receded}`}>
      <span className="row-line">
        {shelf.monogram ? <span className="monogram dimmed" aria-hidden="true">{shelf.monogram}</span> : null}
        {row.unsent ? <UnsentPen t={t} /> : null}
        {title}
        {row.pinned ? <PinMark /> : null}
        <InlineItems row={row} t={t} />
        {kind === "snoozed" && row.wakesAt !== undefined
          ? <span className="wakes"><Icon name="alarm" size={12} />{wakeTime(row.wakesAt, t)}</span>
          : <span className="age">{age(row, now, t)}</span>}
      </span>
    </Pressable>
  );
}
