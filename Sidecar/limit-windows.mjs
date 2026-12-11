const SESSION_MINUTES = 5 * 60;
const WEEK_MINUTES = 7 * 24 * 60;
const MONTH_MINUTES = 30 * 24 * 60;

function percent(value) {
  const number = typeof value === "string" ? Number(value) : value;
  return typeof number === "number" && Number.isFinite(number) ? Math.max(0, Math.min(100, number)) : undefined;
}

function isoDate(value) {
  if (typeof value === "number" && Number.isFinite(value) && value > 0) return new Date(value * 1000).toISOString();
  if (typeof value !== "string" || !value) return undefined;
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? undefined : date.toISOString();
}

function window(id, kind, usedPercent, { resetsAt, windowMinutes, model } = {}) {
  return { id, kind, usedPercent, ...(resetsAt && { resetsAt }), ...(windowMinutes && { windowMinutes }), ...(model && { model }) };
}

/**
 * Claude's /usage endpoint reports 0–100 utilization for its 5-hour and weekly windows, plus weekly allowances for
 * some models. Opus and Sonnet have their own keys. The other models' allowances, such as Fable's, are `weekly_scoped`
 * rows of `limits` under the name the server gives the model.
 */
export function claudeWindows(data) {
  const windows = [];
  const fixed = [["five_hour", "session", SESSION_MINUTES], ["seven_day", "weekly", WEEK_MINUTES]];
  for (const [key, kind, windowMinutes] of fixed) {
    const used = percent(data?.[key]?.utilization);
    if (used !== undefined) windows.push(window(key, kind, used, { resetsAt: isoDate(data[key].resets_at), windowMinutes }));
  }
  const models = new Set();
  for (const [key, model] of [["seven_day_opus", "Opus"], ["seven_day_sonnet", "Sonnet"]]) {
    const used = percent(data?.[key]?.utilization);
    if (used !== undefined) {
      models.add(model.toLowerCase());
      windows.push(window(key, "weekly", used, { resetsAt: isoDate(data[key].resets_at), windowMinutes: WEEK_MINUTES, model }));
    }
  }
  for (const row of Array.isArray(data?.limits) ? data.limits : []) {
    const name = row?.kind === "weekly_scoped" && !row.scope?.surface ? row.scope?.model?.display_name : undefined;
    const model = typeof name === "string" ? name.trim() : "";
    const used = percent(row?.percent);
    if (!model || used === undefined || models.has(model.toLowerCase())) continue;
    models.add(model.toLowerCase());
    windows.push(window(`seven_day_model:${model}`, "weekly", used,
      { resetsAt: isoDate(row.resets_at), windowMinutes: WEEK_MINUTES, model }));
  }
  return windows;
}

/** ChatGPT's primary and secondary windows are positions. Their length says which is the 5-hour, weekly or monthly one. */
export function codexWindows(data) {
  const limits = data?.rate_limit;
  const monthlyPlan = data?.plan_type === "free" || data?.plan_type === "go";
  const windows = [];
  for (const [id, fallback] of [["primary", monthlyPlan ? MONTH_MINUTES : SESSION_MINUTES], ["secondary", WEEK_MINUTES]]) {
    const entry = limits?.[`${id}_window`];
    const used = percent(entry?.used_percent);
    if (used === undefined) continue;
    const seconds = entry.limit_window_seconds;
    const windowMinutes = typeof seconds === "number" && seconds > 0 ? Math.round(seconds / 60) : fallback;
    const kind = windowMinutes >= MONTH_MINUTES ? "monthly" : windowMinutes >= WEEK_MINUTES ? "weekly" : "session";
    const resetsAt = isoDate(entry.reset_at) ??
      (typeof entry.reset_after_seconds === "number" ? new Date(Date.now() + entry.reset_after_seconds * 1000).toISOString() : undefined);
    windows.push(window(id, kind, used, { resetsAt, windowMinutes }));
  }
  return windows;
}

/** Copilot reports monthly premium requests, and chat for plans that limit it, as a share remaining. */
export function copilotWindows(data) {
  const windows = [];
  const resetsAt = isoDate(data?.quota_reset_date_utc ?? data?.quota_reset_date);
  for (const [key, id] of [["premium_interactions", "premium"], ["chat", "chat"]]) {
    const snapshot = data?.quota_snapshots?.[key];
    const remaining = percent(snapshot?.percent_remaining);
    if (!snapshot || snapshot.unlimited === true || remaining === undefined) continue;
    windows.push(window(id, "monthly", 100 - remaining, { resetsAt }));
  }
  return windows;
}
