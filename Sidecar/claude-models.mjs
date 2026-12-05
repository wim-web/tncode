// Claude's models as T3 Code lists them, and what Claude Code is sent for a model and the options chosen for it. Both
// threads (claude-agent.mjs) and commit messages (agent-text.mjs) use them.

const claudeEfforts = ["low", "medium", "high", "xhigh", "max"];

// T3 Code's Claude model profiles (model-manifest.json, providers.claudeAgent.profiles). Ultracode leaves the efforts
// for a switch of its own, as T3's withUltracodeToggle splits it. Ultrathink is left out of the efforts, as T3's picker
// leaves it out: typing "ultrathink" in a message asks for it, and Claude Code reads that itself. `effortMap` is what
// Claude Code is sent for an effort the model lists; `contextWindow` is the default of the 200k/1M choice. `window`
// is the model's context window in tokens (the adapter's fixedContextWindowTokens), and `windows` the window each
// 200k/1M choice gives (contextWindowTokens).
const fullEfforts = claudeEfforts;
const noXhigh = ["low", "medium", "high", "max"];
const choiceWindows = { "200k": 200_000, "1m": 1_000_000 };
const profiles = {
  "fable-5-2": { efforts: fullEfforts, defaultEffort: "medium", ultracode: true, fastMode: true, window: 1_000_000 },
  "fable-5": { efforts: fullEfforts, defaultEffort: "medium", ultracode: true, window: 1_000_000 },
  "opus-5-5": { efforts: fullEfforts, defaultEffort: "medium", ultracode: true, fastMode: true, window: 1_000_000 },
  "opus-5": { efforts: fullEfforts, defaultEffort: "high", ultracode: true, fastMode: true, window: 1_000_000 },
  "opus-4-8": { efforts: fullEfforts, defaultEffort: "high", ultracode: true, fastMode: true, window: 1_000_000 },
  "opus-4-7": { efforts: fullEfforts, defaultEffort: "xhigh", fastMode: true, effortMap: { xhigh: "max" },
    window: 1_000_000 },
  "opus-4-6": { efforts: noXhigh, defaultEffort: "high", fastMode: true, contextWindow: "1m", windows: choiceWindows },
  "opus-4-5": { efforts: noXhigh, defaultEffort: "high", fastMode: true, window: 200_000 },
  "sonnet-5": { efforts: fullEfforts, defaultEffort: "high", window: 1_000_000 },
  "sonnet-5-5": { efforts: fullEfforts, defaultEffort: "high", ultracode: true, window: 1_000_000 },
  "sonnet-4-6": { efforts: noXhigh, defaultEffort: "high", contextWindow: "200k", effortMap: { max: "high" },
    windows: choiceWindows },
  "haiku-5-5": { efforts: fullEfforts, defaultEffort: "medium", ultracode: true, window: 1_000_000 },
  "haiku-4-5": { thinking: true, window: 200_000 },
};

// T3 Code's Claude models (model-manifest.json, providers.claudeAgent.models) in its order, with the Claude Code
// version each needs and its profile.
const catalog = [
  ["claude-opus-5-5", "Claude Opus 5.5", "2.1.280", "opus-5-5", ["opus", "opus-5.5", "claude-opus-5.5"]],
  ["claude-sonnet-5-5", "Claude Sonnet 5.5", "2.1.284", "sonnet-5-5", ["sonnet", "sonnet-5.5", "claude-sonnet-5.5"]],
  ["claude-fable-5-2", "Claude Fable 5.2", "2.1.321", "fable-5-2", ["fable", "fable-5.2", "claude-fable-5.2"]],
  ["claude-fable-5-1", "Claude Fable 5.1", "2.1.257", "fable-5", ["fable-5.1", "claude-fable-5.1"], true],
  ["claude-fable-5", "Claude Fable 5", "2.1.169", "fable-5", [], true],
  ["claude-opus-5", "Claude Opus 5", "2.1.219", "opus-5", ["opus-5", "claude-opus-5.0", "claude-opus-5-0"], true],
  ["claude-opus-4-8", "Claude Opus 4.8", "2.1.154", "opus-4-8", ["opus-4.8", "claude-opus-4.8"], true],
  ["claude-opus-4-7", "Claude Opus 4.7", "2.1.111", "opus-4-7", ["opus-4.7", "claude-opus-4.7"], true],
  ["claude-opus-4-6", "Claude Opus 4.6", undefined, "opus-4-6",
    ["opus-4.6", "claude-opus-4.6", "claude-opus-4-6-20251117"], true],
  ["claude-opus-4-5", "Claude Opus 4.5", undefined, "opus-4-5", [], true],
  ["claude-sonnet-5", "Claude Sonnet 5", undefined, "sonnet-5", ["sonnet-5", "claude-sonnet-5.0", "claude-sonnet-5-0"],
    true],
  ["claude-sonnet-4-6", "Claude Sonnet 4.6", undefined, "sonnet-4-6",
    ["sonnet-4.6", "claude-sonnet-4.6", "claude-sonnet-4-6-20251117"], true],
  ["claude-haiku-5-5", "Claude Haiku 5.5", "2.1.293", "haiku-5-5", ["haiku", "haiku-5.5", "claude-haiku-5.5"]],
  ["claude-haiku-4-5", "Claude Haiku 4.5", undefined, "haiku-4-5",
    ["haiku-4.5", "claude-haiku-4.5", "claude-haiku-4-5-20251001"], true],
].map(([id, name, minVersion, profile, aliases, legacy]) =>
  ({ id, name, minVersion, profile: profiles[profile], aliases, legacy: legacy === true }));

/** The options a Claude profile offers besides its effort, in T3 Code's order and words. */
function profileOptions(profile) {
  return [
    ...(profile.ultracode ? [{ id: "ultracode", label: "Ultracode", type: "boolean" }] : []),
    ...(profile.fastMode ? [{ id: "fastMode", label: "Fast Mode", type: "boolean" }] : []),
    ...(profile.contextWindow ? [{
      id: "contextWindow", label: "Context Window", type: "select",
      options: [{ id: "200k", label: "200k" }, { id: "1m", label: "1M" }], currentValue: profile.contextWindow,
    }] : []),
    ...(profile.thinking !== undefined ? [{ id: "thinking", label: "Thinking", type: "boolean", currentValue: profile.thinking }]
      : []),
  ];
}

function catalogEntry(model) {
  const key = typeof model === "string" ? model.trim().toLowerCase() : "";
  return catalog.find(({ id }) => id === key) ?? catalog.find(({ aliases }) => aliases.includes(key));
}

/** The value chosen for one of a profile's options, when it is one the option offers. */
function chosenOption(profile, modelOptions, id) {
  const option = profileOptions(profile).find((candidate) => candidate.id === id);
  const value = modelOptions?.[id];
  if (option?.type === "boolean") return typeof value === "boolean" ? value : undefined;
  return option?.options.some((candidate) => candidate.id === value) ? value : undefined;
}

/** The 200k/1M choice a selection runs with: the one chosen, else the profile's default. */
function chosenContextWindow(profile, modelOptions) {
  return profile.contextWindow && (chosenOption(profile, modelOptions, "contextWindow") ?? profile.contextWindow);
}

/**
 * The model's context window in tokens from T3 Code's catalog (resolveClaudeCatalogContextWindowTokens): its fixed
 * window, or the window of the 200k/1M choice the selection runs with. Undefined for a model outside the catalog.
 */
export function claudeCatalogContextWindow({ model, modelOptions = {} }) {
  const entry = catalogEntry(model);
  if (!entry) return undefined;
  const { profile } = entry;
  if (profile.window) return profile.window;
  const choice = chosenContextWindow(profile, modelOptions);
  return choice ? profile.windows?.[choice] : undefined;
}

/** A model's catalog id for an alias such as "sonnet" (T3 Code's resolveClaudeModelSlug), or the model as given. */
export function claudeModelID(model) {
  return catalogEntry(typeof model === "string" ? model.replace(/\[[^\]]*\]$/, "") : undefined)?.id ?? model;
}

/**
 * What Claude Code is sent for a model, its effort and the options chosen for it, as T3 Code's
 * compileClaudeModelSelection works it out: the model id (with `[1m]` for the 1M context window), the effort Claude
 * Code takes for it (a catalog model runs at its default effort without a choice), and the settings for Fast Mode,
 * Ultracode and Thinking. Fast Mode stays off unless chosen.
 */
export function compileClaudeSelection({ model, effort, modelOptions = {} }) {
  const entry = catalogEntry(model);
  if (!entry) return { model, ...(claudeEfforts.includes(effort) && { effort }), settings: {} };
  const { profile } = entry;
  const chosen = (id) => chosenOption(profile, modelOptions, id);
  const picked = profile.efforts?.includes(effort) ? effort : profile.defaultEffort;
  const sent = picked && profile.effortMap && Object.hasOwn(profile.effortMap, picked) ? profile.effortMap[picked] : picked;
  const thinking = chosen("thinking");
  const ultracode = chosen("ultracode");
  const contextWindow = chosenContextWindow(profile, modelOptions);
  return {
    model: entry.id + (contextWindow === "1m" ? "[1m]" : ""),
    ...(sent && { effort: sent }),
    settings: {
      ...(typeof thinking === "boolean" && { alwaysThinkingEnabled: thinking }),
      ...(profile.fastMode && { fastMode: chosen("fastMode") ?? false }),
      ...(typeof ultracode === "boolean" && { ultracode }),
    },
  };
}

const defaultModel = "claude-opus-5-5";

function compareVersions(left, right) {
  const a = left.split(/[.-]/).map(Number);
  const b = right.split(/[.-]/).map(Number);
  for (let index = 0; index < 3; index += 1) {
    if ((a[index] || 0) !== (b[index] || 0)) return (a[index] || 0) - (b[index] || 0);
  }
  return 0;
}

const modelKey = (id) => id.replace(/\[[^\]]*\]$/, "").trim().toLowerCase();

/** T3 Code's Claude models this Claude Code can run, then any other model it reports. */
export function modelList(version, reported = []) {
  const listed = catalog.filter(({ minVersion }) => !minVersion || !version || compareVersions(version, minVersion) >= 0);
  const known = new Set(catalog.flatMap(({ id, aliases }) => [id, ...aliases]).map(modelKey));
  const models = listed.map(({ id, name, profile, legacy }) => {
    const options = profileOptions(profile);
    return {
      id, name, ...(profile.efforts && { efforts: [...profile.efforts], defaultEffort: profile.defaultEffort }),
      ...(options.length && { options }), ...(legacy && { isLegacy: true }),
    };
  });
  for (const info of Array.isArray(reported) ? reported : []) {
    const id = typeof info?.value === "string" ? info.value.trim() : "";
    // `default` points at Claude Code's own default model; it is not a model.
    if (!id || id === "default") continue;
    const keys = [id, typeof info.resolvedModel === "string" ? info.resolvedModel : ""].filter(Boolean).map(modelKey);
    if (keys.some((key) => known.has(key))) continue;
    for (const key of keys) known.add(key);
    const efforts = info.supportsEffort && Array.isArray(info.supportedEffortLevels)
      ? info.supportedEffortLevels.filter((level) => claudeEfforts.includes(level)) : [];
    const name = (typeof info.displayName === "string" && info.displayName.trim()) || id;
    models.push({ id, name, ...(efforts.length && { efforts }) });
  }
  const preferred = models.find(({ id }) => id === defaultModel) ?? models[0];
  if (preferred) preferred.isDefault = true;
  return models;
}
