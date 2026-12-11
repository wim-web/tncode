import type { ModelChoice, ModelPicker, PickerModel, PickerProvider } from "../shared/protocol";

// What the Mac's model picker (ComposerModelPicker.swift) works out from its list before it draws: which models a
// tab lists and in what order, what the rail shows, and where the picker opens. The Mac sends the accounts and what
// the chosen model offers; these decide the same way the Mac's picker does.

/** What the rail shows: the starred models of every account, or one account's. */
export type PickerTab = "favorites" | { account: string };

export interface PickerRow {
  provider: PickerProvider;
  model: PickerModel;
}

export const isChosen = (choice: ModelChoice, row: PickerRow) => row.provider.id === choice.account && row.model.id === choice.model;

/** Whether two choices are the same model, run the same way. */
export function sameChoice(one: ModelChoice | undefined, other: ModelChoice | undefined) {
  if (!one || !other) return one === other;
  const options = (choice: ModelChoice) =>
    JSON.stringify(Object.entries(choice.options ?? {}).sort(([left], [right]) => (left < right ? -1 : left > right ? 1 : 0)));
  return one.account === other.account && one.model === other.model && (one.level ?? null) === (other.level ?? null)
    && options(one) === options(other);
}

/** An account that still needs setup lists only the model the thread already uses. */
function listed(picker: ModelPicker, provider: PickerProvider): PickerRow[] {
  const rows = provider.models.map((model) => ({ provider, model }));
  return provider.setup === undefined ? rows : rows.filter((row) => isChosen(picker.choice, row));
}

/** Every word typed is in the model's name, its ID or its account's name. */
export function matches(row: PickerRow, query: string) {
  const fields = [row.model.name, row.model.id, row.provider.title].map((field) => field.toLowerCase());
  return query.toLowerCase().split(/\s+/).filter(Boolean).every((term) => fields.some((field) => field.includes(term)));
}

/** The models a tab lists: a search looks through every account, an account lists its starred models first. */
export function pickerRows(picker: ModelPicker, tab: PickerTab, query: string): PickerRow[] {
  const all = picker.providers.flatMap((provider) => listed(picker, provider));
  if (query.trim() !== "") return all.filter((row) => matches(row, query));
  if (tab === "favorites") return all.filter((row) => row.model.favorite);
  const provider = picker.providers.find((candidate) => candidate.id === tab.account);
  if (!provider) return [];
  const own = listed(picker, provider);
  return [...own.filter((row) => row.model.favorite), ...own.filter((row) => !row.model.favorite)];
}

/** The account a tab shows, when it shows one. */
export function shownProvider(picker: ModelPicker, tab: PickerTab) {
  return tab === "favorites" ? undefined : picker.providers.find((provider) => provider.id === tab.account);
}

/** The picker opens on the starred models, unless none can be picked or the chosen model's account needs setup. */
export function openingTab(picker: ModelPicker): PickerTab {
  const active = picker.providers.find((provider) => provider.id === picker.choice.account);
  const pickable = picker.providers.some((provider) => provider.setup === undefined && provider.models.some((model) => model.favorite));
  return active?.setup !== undefined || !pickable ? { account: picker.choice.account } : "favorites";
}

/** The accounts of one agent: its own and the ones added in Settings › Providers. */
export function accountsOf(picker: ModelPicker, family: string) {
  return picker.providers.filter((provider) => provider.family === family);
}

/**
 * The rail's buttons: the agents, then the other accounts. An agent with several accounts has one button, which
 * opens the account shown, else the chosen model's, else the first that is ready.
 */
export function railGroups(picker: ModelPicker, tab: PickerTab): PickerProvider[][] {
  const shown = shownProvider(picker, tab);
  const entries = picker.providers.flatMap((provider) => {
    if (!provider.family) return [provider];
    const accounts = accountsOf(picker, provider.family);
    if (provider.id !== accounts[0]?.id) return [];
    const target = (shown?.family === provider.family ? shown : undefined)
      ?? accounts.find((account) => account.id === picker.choice.account)
      ?? accounts.find((account) => account.setup === undefined) ?? accounts[0];
    return target ? [target] : [];
  });
  return [entries.filter((provider) => provider.agent), entries.filter((provider) => !provider.agent)].filter((group) => group.length > 0);
}

/** Whether a rail button is the one lit for the tab: an agent's button stands for whichever of its accounts shows. */
export function railSelected(picker: ModelPicker, tab: PickerTab, entry: PickerProvider) {
  const shown = shownProvider(picker, tab);
  if (!shown) return false;
  return entry.family ? shown.family === entry.family : shown.id === entry.id;
}

/** A rail button's name: the agent's own where it has several accounts, else the account's. */
export function railName(picker: ModelPicker, entry: PickerProvider) {
  return entry.family && accountsOf(picker, entry.family).length > 1 ? entry.familyTitle ?? entry.title : entry.title;
}

/** In a list across accounts, a model of an agent with several accounts says which account it is on. */
export function accountName(picker: ModelPicker, row: PickerRow, tab: PickerTab, query: string) {
  const across = query.trim() !== "" || tab === "favorites";
  const family = row.provider.family;
  return across && family && accountsOf(picker, family).length > 1 ? row.provider.title : undefined;
}

/** What heads the effort: the effort's own name, or Options for a model with only other options. */
export function effortHeading(picker: ModelPicker): "effort" | "options" | { label: string } {
  if (picker.effort) return "effort";
  if (picker.thinking) return { label: picker.thinking.label };
  return (picker.options ?? []).length > 0 ? "options" : "effort";
}
