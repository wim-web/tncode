import { Fragment, useEffect, useRef, useState } from "react";
import type { ModelChange, ModelPicker, Outcome, PickerOption, PickerProvider } from "../shared/protocol";
import { attempt, problem } from "./Composer";
import { Icon, SpeedMark, Star } from "./icons";
import { ProviderLogo } from "./logos";
import {
  accountName, accountsOf, effortHeading, isChosen, openingTab, pickerRows, railGroups, railName, railSelected, sameChoice,
  shownProvider, type PickerRow, type PickerTab,
} from "./models";
import { Sheet } from "./Sheet";
import type { Text } from "./text";

// The Mac composer's model picker (ComposerModelPicker.swift) on a phone, in one sheet: the search, the rail of
// accounts laid on its side, the models, then what the chosen model offers: its effort, its other options, its
// speeds and Ultracode. A pick stays in the sheet, as on the Mac; tapping beside the sheet closes it.

/**
 * The sheet's picker and what is asked of the Mac for it. `ask` fetches the picker, after `change` when there is
 * one; `scope` names what the picker is for, and a new scope starts over. `changed` hears of a pick that changed
 * what is chosen: tapping the model in use, or the level it runs at, picks nothing, as on the Mac.
 */
export function useModelSheet(scope: string, ask: (change?: ModelChange) => Promise<Outcome>, t: Text,
  changed?: (picker: ModelPicker, change: ModelChange) => void) {
  const [open, setOpen] = useState(false);
  const [picker, setPicker] = useState<ModelPicker | null>(null);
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
  const run = async (change?: ModelChange) => {
    asked.current += 1;
    const mine = asked.current;
    setBusy(true);
    setFailure("");
    const before = picker?.choice;
    const outcome = await attempt(() => ask(change));
    if (mine !== asked.current) return;
    if (outcome.ok && outcome.picker) {
      setPicker(outcome.picker);
      if (change && !sameChoice(before, outcome.picker.choice)) changed?.(outcome.picker, change);
    } else {
      setFailure(problem(outcome.ok ? "server" : outcome.error, t));
      if (change) {
        // The Mac did not take the pick: what it offers, or whether it takes a pick at all, may have changed
        // since the sheet opened. The sheet shows what holds now, under why the pick was not made.
        const fresh = await attempt(() => ask());
        if (mine !== asked.current) return;
        if (fresh.ok && fresh.picker) setPicker(fresh.picker);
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
    change: (change: ModelChange) => {
      if (!busy) void run(change);
    },
    /** Asks again while the sheet shows, when what the Mac takes may have changed. An answer on its way brings it too. */
    refresh: () => {
      if (open && !busy) void run();
    },
  };
}

export type ModelSheetState = ReturnType<typeof useModelSheet>;

export function ModelSheet({ picker, failure, busy, change, close, t, tab: fixed }: {
  picker: ModelPicker | null;
  failure: string;
  busy: boolean;
  change: (change: ModelChange) => void;
  close: () => void;
  t: Text;
  /** The tab to open on, for a preview or a test. */
  tab?: PickerTab;
}) {
  const [query, setQuery] = useState("");
  /** Chosen once the picker arrived, and kept from then on: starring a model does not move the sheet elsewhere. */
  const [tab, setTab] = useState<PickerTab | null>(fixed ?? (picker ? openingTab(picker) : null));
  const [expanded, setExpanded] = useState<string | null>(null);
  useEffect(() => {
    if (tab === null && picker) setTab(openingTab(picker));
  }, [picker, tab]);
  const label = t("Choose model", "モデルを選択");
  if (!picker) {
    return (
      <Sheet label={label} close={close} className="model-sheet">
        {failure ? <p className="error" role="alert">{failure}</p> : <p className="notice">{t("Loading…", "読み込み中…")}</p>}
      </Sheet>
    );
  }

  const shownTab = tab ?? openingTab(picker);
  const searching = query.trim() !== "";
  const rows = pickerRows(picker, shownTab, query);
  const provider = searching ? undefined : shownProvider(picker, shownTab);
  const accounts = provider?.family ? accountsOf(picker, provider.family) : [];
  const locked = Boolean(picker.disabled) || busy;
  const heading = effortHeading(picker);
  const options = picker.options ?? [];
  return (
    <Sheet label={label} close={close} className="model-sheet">
      <label className="sheet-search">
        <Icon name="search" size={16} />
        <input type="search" value={query} placeholder={t("Search models…", "モデルを検索…")}
          aria-label={t("Search models", "モデルを検索")} onChange={(event) => setQuery(event.target.value)} />
      </label>
      {picker.disabled ? <p className="muted model-note" role="status">{picker.disabled}</p> : null}
      {searching || picker.providers.length === 0 ? null : (
        <div className="model-rail" role="tablist" aria-label={t("Providers", "プロバイダー")}>
          <button type="button" role="tab" aria-selected={shownTab === "favorites"} aria-label={t("Favorites", "お気に入り")}
            onClick={() => setTab("favorites")}>
            <Star filled size={16} />
          </button>
          {railGroups(picker, shownTab).map((group, index) => (
            <Fragment key={index}>
              <i className="rail-rule" aria-hidden="true" />
              {group.map((entry) => {
                const name = railName(picker, entry);
                return (
                  <button key={entry.family ?? entry.id} type="button" role="tab" aria-selected={railSelected(picker, shownTab, entry)}
                    aria-label={entry.setup ? t(`${name}: Not ready. ${entry.setup}`, `${name}: 準備ができていません。${entry.setup}`) : name}
                    onClick={() => setTab({ account: entry.id })}>
                    <ProviderMark provider={entry} size={20} />
                  </button>
                );
              })}
            </Fragment>
          ))}
        </div>
      )}
      {provider && accounts.length > 1 ? (
        <label className="model-account">
          <span>{t("Account", "アカウント")}</span>
          <select value={provider.id} onChange={(event) => setTab({ account: event.target.value })}>
            {accounts.map((account) => <option key={account.id} value={account.id}>{account.title}</option>)}
          </select>
        </label>
      ) : null}
      <div className="sheet-list model-list">
        {rows.map((row) => (
          <ModelRow key={`${row.provider.id} ${row.model.id}`} row={row} chosen={isChosen(picker.choice, row)}
            account={accountName(picker, row, shownTab, query)} locked={locked} change={change} t={t} />
        ))}
        {rows.length === 0 && !provider?.setup ? (
          <p className="notice">{shownTab === "favorites" && !searching
            ? t("No favorites yet", "お気に入りはまだありません") : t("No models found", "モデルが見つかりません")}</p>
        ) : null}
        {provider?.setup ? (
          <div className="model-setup">
            <p>{provider.setup}</p>
            <p className="muted">{t("Set it up in Settings › Providers on your Mac.", "Mac の「設定 › プロバイダー」で設定してください。")}</p>
          </div>
        ) : null}
      </div>
      <section className="model-effort" aria-label={t("Effort", "Effort")}>
        <div className="model-head">
          <span>{heading === "effort" ? t("Effort", "Effort") : heading === "options" ? t("Options", "オプション") : heading.label}</span>
          <span className="model-current">{picker.name}</span>
        </div>
        {picker.effort ? (
          <div className="pills" role="radiogroup">
            {picker.effort.levels.map((level) => {
              const selected = level.id === picker.effort?.selected;
              return (
                <button key={level.id} type="button" role="radio" aria-checked={selected} disabled={locked}
                  onClick={() => change({ kind: "level", level: level.id })}>
                  {level.label}
                  {/* The default level is marked only while another one is chosen. */}
                  {!selected && level.id === picker.effort?.defaultLevel ? <small>{t("Default", "デフォルト")}</small> : null}
                </button>
              );
            })}
          </div>
        ) : picker.thinking ? (
          <div className="pills" role="radiogroup">
            {[true, false].map((on) => (
              <button key={String(on)} type="button" role="radio" aria-checked={(picker.thinking?.value === true) === on} disabled={locked}
                onClick={() => picker.thinking && change({ kind: "option", id: picker.thinking.id, value: on })}>
                {on ? t("On", "オン") : t("Off", "オフ")}
              </button>
            ))}
          </div>
        ) : options.length === 0 ? <p className="muted model-none">{t("No effort levels", "No effort levels")}</p> : null}
        {options.map((option) => (
          <OptionRow key={option.id} option={option} locked={locked} open={expanded === option.id}
            toggle={() => setExpanded(expanded === option.id ? null : option.id)} change={change} t={t} />
        ))}
      </section>
      {failure ? <p className="error" role="alert">{failure}</p> : null}
      {picker.speed || picker.ultracode ? (
        <footer className="model-foot">
          {picker.speed ? (
            <div className="segments" role="radiogroup" aria-label={t("Speed", "Speed")}>
              {picker.speed.tiers.map((tier) => (
                <button key={tier.id} type="button" role="radio" aria-checked={tier.id === picker.speed?.selected} disabled={locked}
                  title={tier.detail} onClick={() => picker.speed && change({ kind: "option", id: picker.speed.option, value: tier.value })}>
                  {tier.mark ? <SpeedMark mark={tier.mark} /> : null}
                  {tier.label}
                </button>
              ))}
            </div>
          ) : null}
          {picker.ultracode ? (
            <div className="segments">
              <button type="button" aria-pressed={picker.ultracode.value === true} disabled={locked}
                onClick={() => picker.ultracode && change({ kind: "option", id: picker.ultracode.id, value: picker.ultracode.value !== true })}>
                <Icon name="workflow" size={12} />
                {picker.ultracode.label}
              </button>
            </div>
          ) : null}
        </footer>
      ) : null}
    </Sheet>
  );
}

function ModelRow({ row, chosen, account, locked, change, t }: {
  row: PickerRow; chosen: boolean; account: string | undefined; locked: boolean; change: (change: ModelChange) => void; t: Text;
}) {
  const { provider, model } = row;
  const off = locked || model.unavailable !== undefined;
  // A phone has no pointer to hold over a row: why a model cannot be chosen stands under its name.
  const detail = model.unavailable ?? account;
  return (
    <div className={model.unavailable !== undefined ? "model-row dim" : "model-row"}>
      <button type="button" className="option" role="menuitemradio" aria-checked={chosen} disabled={off}
        onClick={() => change({ kind: "model", account: provider.id, model: model.id })}>
        <ProviderMark provider={provider} size={16} />
        <span className="option-name">{model.name}{detail ? <small>{detail}</small> : null}</span>
        {chosen ? <span className="option-check"><Icon name="check" size={14} /></span> : null}
        {model.unavailable !== undefined ? <span className="badge">{t("Unavailable", "利用不可")}</span> : null}
      </button>
      <button type="button" className={model.favorite ? "star on" : "star"} aria-pressed={model.favorite === true} disabled={off}
        aria-label={model.favorite ? t("Remove from favorites", "お気に入りから削除") : t("Add to favorites", "お気に入りに追加")}
        onClick={() => change({ kind: "favorite", account: provider.id, model: model.id })}>
        <Star filled={model.favorite === true} size={16} />
      </button>
    </div>
  );
}

/**
 * An option under the effort: its name over its value. A switch flips when its row is tapped; a select opens its
 * choices under the row, where the Mac opens them beside the picker.
 */
function OptionRow({ option, locked, open, toggle, change, t }: {
  option: PickerOption; locked: boolean; open: boolean; toggle: () => void; change: (change: ModelChange) => void; t: Text;
}) {
  const text = <span className="model-option-text"><small>{option.label}</small>{option.valueLabel}</span>;
  if (!option.choices) {
    const on = option.value === true;
    return (
      <button type="button" className="model-option" role="switch" aria-checked={on} disabled={locked} title={option.detail}
        onClick={() => change({ kind: "option", id: option.id, value: !on })}>
        {text}
        <span className={on ? "switch on" : "switch"} aria-hidden="true" />
      </button>
    );
  }
  return (
    <>
      <button type="button" className="model-option" aria-expanded={open} disabled={locked} title={option.detail} onClick={toggle}>
        {text}
        <Icon name={open ? "down" : "right"} size={14} />
      </button>
      {open ? (
        <div className="model-choices" role="radiogroup" aria-label={option.label}>
          {option.choices.map((choice) => (
            <button key={choice.id} type="button" className="option" role="radio" aria-checked={option.value === choice.id} disabled={locked}
              onClick={() => change({ kind: "option", id: option.id, value: choice.id })}>
              <span className="option-name">{choice.label}{choice.detail ? <small>{choice.detail}</small> : null}</span>
              {choice.isDefault ? <span className="badge quiet">{t("Default", "デフォルト")}</span> : null}
              {option.value === choice.id ? <span className="option-check"><Icon name="check" size={14} /></span> : null}
            </button>
          ))}
        </div>
      ) : null}
    </>
  );
}

/**
 * An account's mark, as the Mac draws it: its provider's logo, else a bordered tile with the provider's initial. The
 * local endpoint has neither, and its tile holds the mark of the protocol it speaks, OpenAI's.
 */
export function ProviderMark({ provider, size }: { provider: Pick<PickerProvider, "logo" | "initial">; size: number }) {
  if (provider.logo) return <ProviderLogo name={provider.logo} size={size * 0.8} />;
  return (
    <svg className="logo lettered" width={size} height={size} viewBox="0 0 20 20" aria-hidden="true">
      <rect x="1.5" y="1.5" width="17" height="17" rx="4" />
      {provider.initial ? <text x="10" y="14" textAnchor="middle">{provider.initial}</text> : <ProviderLogo name="openai" size={11} x={4.5} y={4.5} />}
    </svg>
  );
}
