import { useEffect, useState } from "react";
import type { Outcome, RowAction, SnoozeOption, ThreadRow } from "../shared/protocol";
import { attempt, problem } from "./Composer";
import { Icon, type IconName } from "./icons";
import { Sheet } from "./Sheet";
import type { Text } from "./text";
import type { RowKind } from "./ThreadRows";

// What the Mac's sidebar offers on a row under the pointer and in its menu, as a sheet: settle, snooze, pin, and
// their ways back.

/** What the list asks the Mac to do to a thread from its row. */
export interface RowActions {
  run: (threadID: string, action: RowAction) => Promise<Outcome>;
  /** The Mac's Snooze menu for the thread. */
  snoozes: (threadID: string) => Promise<Outcome>;
  snooze: (threadID: string, preset: string) => Promise<Outcome>;
}

interface Item {
  icon: IconName;
  label: string;
  /** Left out for Snooze, which opens its presets. */
  action?: RowAction;
}

/** The row's choices, in the order the Mac's row shows its controls: Woke first, then Snooze, Settle and the pin. */
export function rowMenuItems(row: ThreadRow, kind: RowKind, t: Text): Item[] {
  const settle: Item = { icon: "check", label: t("Settle thread", "スレッドを対応済みにする"), action: "settle" };
  if (kind === "settled") return [{ icon: "undo", label: t("Un-settle thread", "スレッドの対応済みを解除"), action: "unsettle" }];
  if (kind === "snoozed") return [{ icon: "alarm", label: t("Wake thread now", "スレッドを今すぐ再開"), action: "wake" }, settle];
  return [
    ...(row.status === "woke" ? [{ icon: "alarm", label: t("Dismiss Woke notification", "再開の通知を閉じる"), action: "dismissWoke" } satisfies Item] : []),
    ...(row.canSnooze ? [{ icon: "clock", label: t("Snooze thread", "スレッドをスヌーズ") } satisfies Item] : []),
    settle,
    row.pinned ? { icon: "pinOff", label: t("Unpin thread", "スレッドのピン留めを解除"), action: "unpin" }
      : { icon: "pin", label: t("Pin thread", "スレッドをピン留め"), action: "pin" },
  ];
}

export function RowMenu({ row, kind, actions, close, t, snooze = false, presets: fixed }: {
  row: ThreadRow; kind: RowKind; actions: RowActions; close: () => void; t: Text;
  /** Opens on the Snooze menu, which the row's Snooze button asks for. */
  snooze?: boolean;
  /** The Snooze menu open on these presets, for a preview or a test. */
  presets?: SnoozeOption[];
}) {
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState("");
  /** The Snooze step: null while the Mac's presets are on their way. */
  const [snoozing, setSnoozing] = useState(snooze || fixed !== undefined);
  const [presets, setPresets] = useState<SnoozeOption[] | null>(fixed ?? null);
  const run = async (work: () => Promise<Outcome>) => {
    setBusy(true);
    setFailure("");
    const outcome = await attempt(work);
    setBusy(false);
    if (outcome.ok) close();
    else setFailure(problem(outcome.error, t));
  };
  const openSnooze = async () => {
    setSnoozing(true);
    setFailure("");
    const outcome = await attempt(() => actions.snoozes(row.id));
    if (outcome.ok && outcome.snoozes) return setPresets(outcome.snoozes);
    // Asked for from the row's Snooze button, the sheet has nothing else to fall back to: it stays, saying why.
    if (!snooze) setSnoozing(false);
    setPresets([]);
    setFailure(problem(outcome.ok ? "server" : outcome.error, t));
  };
  useEffect(() => {
    if (snooze && !fixed) void openSnooze();
  }, []);
  return (
    <Sheet label={row.title} close={close}>
      <h3 className="sheet-label sheet-heading">{snoozing ? t("Snooze thread", "スレッドをスヌーズ") : row.title}</h3>
      {failure ? <p className="error" role="alert">{failure}</p> : null}
      <div className="sheet-list" role="menu">
        {snoozing ? (
          presets === null ? <p className="notice">{t("Loading…", "読み込み中…")}</p> : presets.map((preset) => (
            <button key={preset.id} type="button" className="option" role="menuitem" disabled={busy}
              onClick={() => void run(() => actions.snooze(row.id, preset.id))}>
              <Icon name="clock" size={16} />
              <span className="option-name">{preset.label}</span>
              <span className="option-detail">{preset.detail}</span>
            </button>
          ))
        ) : rowMenuItems(row, kind, t).map((item) => (
          <button key={item.label} type="button" className="option" role="menuitem" disabled={busy}
            onClick={() => (item.action ? void run(() => actions.run(row.id, item.action as RowAction)) : void openSnooze())}>
            <Icon name={item.icon} size={16} />
            <span className="option-name">{item.label}</span>
          </button>
        ))}
      </div>
    </Sheet>
  );
}
