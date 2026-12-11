import { useEffect, useRef, useState } from "react";
import type { Outcome, PermissionChange, PermissionMode, PermissionName, PermissionPicker, WorkspaceChoice, WorkspacePicker } from "../shared/protocol";
import { attempt, problem } from "./Composer";
import { Icon, type IconName } from "./icons";
import { Sheet } from "./Sheet";
import type { Text } from "./text";

// The strip under the Mac's composer on a phone: where a thread about to start runs, at the left, and the mode its
// tools run in, at the right. Each opens a sheet where the Mac opens a menu.

/** The Mac's icons for a thread's place: the checkout, a new worktree, the worktree used before. */
const workspaceIcons: Record<WorkspaceChoice, IconName> = { local: "folder", worktree: "folderGit", previous: "history" };

/** The Mac's icons for the modes (T3 Code's runtimeModeConfig). */
const permissionIcons: Record<PermissionMode, IconName> = {
  supervised: "lock", autoAcceptEdits: "penLine", auto: "shieldCheck", fullAccess: "shieldOff",
};

export interface StripWorkspace {
  picker: WorkspacePicker;
  chosen: WorkspaceChoice;
  /** Opens the choices. Left out where the project has one place alone. */
  choose?: () => void;
}

export function ContextStrip({ workspace, permission, choosePermission, t }: {
  workspace?: StripWorkspace; permission?: PermissionName; choosePermission?: () => void; t: Text;
}) {
  const place = workspace?.picker.choices.find((choice) => choice.id === workspace.chosen) ?? workspace?.picker.choices[0];
  if (!place && !permission) return null;
  return (
    <div className="strip">
      {place && workspace?.choose ? (
        <button type="button" className="strip-chip" aria-haspopup="dialog" onClick={workspace.choose}
          aria-label={t(`Thread workspace, ${place.label}`, `スレッドのワークスペース、${place.label}`)}>
          <Icon name={workspaceIcons[place.id]} size={12} /><span>{place.label}</span>
        </button>
      ) : place ? (
        <span className="strip-chip"><Icon name={workspaceIcons[place.id]} size={12} /><span>{place.label}</span></span>
      ) : null}
      <span className="spacer" />
      {permission && choosePermission ? (
        <button type="button" className="strip-chip" aria-haspopup="dialog" onClick={choosePermission}
          aria-label={t(`Permissions: ${permission.label}`, `権限: ${permission.label}`)}>
          <Icon name={permissionIcons[permission.mode]} size={12} /><span>{permission.label}</span>
        </button>
      ) : permission ? (
        <span className="strip-chip"><Icon name={permissionIcons[permission.mode]} size={12} /><span>{permission.label}</span></span>
      ) : null}
    </div>
  );
}

/** The Mac draft's Workspace menu: the places a thread can start in, the chosen one checked. */
export function WorkspaceSheet({ picker, chosen, pick, close, t }: {
  picker: WorkspacePicker; chosen: WorkspaceChoice; pick: (choice: WorkspaceChoice) => void; close: () => void; t: Text;
}) {
  const label = t("Workspace", "ワークスペース");
  return (
    <Sheet label={label} close={close}>
      <h3 className="sheet-label">{label}</h3>
      <div className="sheet-list" role="radiogroup" aria-label={label}>
        {picker.choices.map((choice) => (
          <button key={choice.id} type="button" className="option" role="radio" aria-checked={choice.id === chosen} onClick={() => pick(choice.id)}>
            <Icon name={workspaceIcons[choice.id]} size={16} />
            <span className="option-name">{choice.label}{choice.detail ? <small>{choice.detail}</small> : null}</span>
            {choice.id === chosen ? <span className="option-check"><Icon name="check" size={16} /></span> : null}
          </button>
        ))}
      </div>
    </Sheet>
  );
}

/**
 * The permissions sheet's picker and what is asked of the Mac for it, as `useModelSheet` does for the model's.
 * `ask` fetches the picker, after `change` when there is one; a new `scope` starts over. `heard` is told of each
 * picker the Mac sent, so that the strip can name the mode it leaves.
 */
export function usePermissionSheet(scope: string, ask: (change?: PermissionChange) => Promise<Outcome>, t: Text,
  heard?: (picker: PermissionPicker) => void) {
  const [open, setOpen] = useState(false);
  const [picker, setPicker] = useState<PermissionPicker | null>(null);
  const [failure, setFailure] = useState("");
  const [busy, setBusy] = useState(false);
  /** Counts what was asked, so an answer that comes after a later ask, or after the sheet closed, is dropped. */
  const asked = useRef(0);
  useEffect(() => {
    asked.current += 1;
    setOpen(false);
    setPicker(null);
    setFailure("");
    setBusy(false);
  }, [scope]);
  const run = async (change?: PermissionChange) => {
    asked.current += 1;
    const mine = asked.current;
    setBusy(true);
    setFailure("");
    const outcome = await attempt(() => ask(change));
    if (mine !== asked.current) return;
    if (outcome.ok && outcome.permission) {
      setPicker(outcome.permission);
      heard?.(outcome.permission);
    } else {
      setFailure(problem(outcome.ok ? "server" : outcome.error, t));
      if (change) {
        // The Mac did not take the pick: the sheet shows what holds now, under why.
        const fresh = await attempt(() => ask());
        if (mine !== asked.current) return;
        if (fresh.ok && fresh.permission) {
          setPicker(fresh.permission);
          heard?.(fresh.permission);
        }
      }
    }
    setBusy(false);
  };
  return {
    open, picker, failure, busy,
    show: () => {
      setOpen(true);
      void run();
    },
    close: () => {
      asked.current += 1;
      setOpen(false);
      setBusy(false);
    },
    change: (change: PermissionChange) => {
      if (!busy) void run(change);
    },
  };
}

/**
 * The modes a thread's tools can run in. On the Mac the composer's button leads to the setting the mode comes
 * from; here a pick changes that setting, and the sheet says which one it is.
 */
export function PermissionSheet({ picker, failure, busy, change, close, t }: {
  picker: PermissionPicker | null; failure: string; busy: boolean; change: (change: PermissionChange) => void; close: () => void; t: Text;
}) {
  const label = t("Permissions", "権限");
  if (!picker) {
    return (
      <Sheet label={label} close={close}>
        {failure ? <p className="error" role="alert">{failure}</p> : <p className="notice">{t("Loading…", "読み込み中…")}</p>}
      </Sheet>
    );
  }
  const sets = picker.scope === "project"
    ? t(`Sets ${picker.provider}’s permissions in ${picker.project ?? ""}, for every thread there.`,
      `${picker.project ?? ""} での ${picker.provider} の権限を変えます。このプロジェクトのすべてのスレッドに効きます。`)
    : picker.scope === "provider"
      ? t(`Sets ${picker.provider}’s permissions in Settings › Providers, for every thread that follows them.`,
        `設定 › プロバイダーの ${picker.provider} の権限を変えます。この設定に従うすべてのスレッドに効きます。`)
      : t("Sets this thread’s permissions.", "このスレッドの権限を変えます。");
  const locked = busy || picker.disabled !== undefined;
  return (
    <Sheet label={label} close={close}>
      <h3 className="sheet-label">{label}</h3>
      <p className="sheet-note">{picker.disabled ?? sets}</p>
      {failure ? <p className="error" role="alert">{failure}</p> : null}
      <div className="sheet-list" role="radiogroup" aria-label={label}>
        {picker.scope === "project" ? (
          <button type="button" className="option wraps" role="radio" aria-checked={picker.selected === undefined} disabled={locked}
            onClick={() => change({ mode: null })}>
            <Icon name="settings" size={16} />
            <span className="option-name">{t("Provider default", "プロバイダーのデフォルト")}{picker.base ? <small>{picker.base}</small> : null}</span>
            {picker.selected === undefined ? <span className="option-check"><Icon name="check" size={16} /></span> : null}
          </button>
        ) : null}
        {picker.modes.map((mode) => (
          <button key={mode.id} type="button" className="option wraps" role="radio" aria-checked={picker.selected === mode.id}
            disabled={locked} onClick={() => change({ mode: mode.id })}>
            <Icon name={permissionIcons[mode.id]} size={16} />
            <span className="option-name">{mode.title}<small>{mode.summary}</small></span>
            {picker.selected === mode.id ? <span className="option-check"><Icon name="check" size={16} /></span> : null}
          </button>
        ))}
      </div>
    </Sheet>
  );
}
