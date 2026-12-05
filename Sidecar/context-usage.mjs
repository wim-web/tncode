// A thread's context window for the thread details card, as T3 Code's provider turn `tokenUsage` and compaction items
// carry it: the tokens in the context now, the model's window when the agent reports one, where the agent compacts on
// its own, and the count a finished compaction left. Both workers (agent-worker.mjs for Codex, Claude and Copilot,
// worker.mjs for Pi) send them as `contextUsage` and `contextCompaction` lines; the app keeps the latest of each per
// thread and shows whichever is newer, as T3 Code's thread context window does.

/** A token count: a finite number of zero or more, rounded. */
export function tokenCount(value) {
  return typeof value === "number" && Number.isFinite(value) && value >= 0 ? Math.round(value) : undefined;
}

/**
 * The line for a reading, or `usage: null` when the thread's agent session starts over without its context (a fresh
 * session), as T3 Code then reads a new provider thread with no usage yet. Only real counts go out: a window or
 * threshold the agent did not report is left out, and so is a prompt cache it did not report: how long Claude keeps
 * the prompt cached (`promptCacheTtlMs`) and when the cache of the model call ends (`promptCacheExpiresAt`, epoch
 * milliseconds), which T3 Code's idle compaction reads.
 */
export function contextUsageEvent(usage) {
  const usedTokens = tokenCount(usage?.usedTokens);
  if (usedTokens === undefined) return { type: "contextUsage", usage: null };
  const maxTokens = tokenCount(usage.maxTokens);
  const threshold = tokenCount(usage.autoCompactThreshold);
  const cacheTtl = tokenCount(usage.promptCacheTtlMs);
  const cacheExpiry = tokenCount(usage.promptCacheExpiresAt);
  return {
    type: "contextUsage",
    usage: {
      usedTokens,
      ...(maxTokens > 0 && { maxTokens }),
      ...(threshold > 0 && { autoCompactThreshold: threshold }),
      ...(cacheTtl > 0 && { promptCacheTtlMs: cacheTtl }),
      ...(cacheTtl > 0 && cacheExpiry > 0 && { promptCacheExpiresAt: cacheExpiry }),
    },
  };
}

/**
 * The line for a finished compaction: T3 Code's completed compaction item, with the tokens it left when the agent
 * counted them. One without a count leaves the context unknown until the agent reads it again.
 */
export function contextCompactionEvent(afterTokens) {
  const count = tokenCount(afterTokens);
  return { type: "contextCompaction", ...(count !== undefined && { afterTokens: count }) };
}

/**
 * Sends each reading once: the same reading again, as agents repeat it while a reply streams, sends nothing. A
 * compaction always goes out, and the reading after it does too, since a reading newer than the compaction wins.
 */
export function createContextUsageReporter(emit) {
  let last;
  return {
    usage(usage) {
      const event = contextUsageEvent(usage);
      const key = JSON.stringify(event.usage);
      if (key === last) return;
      last = key;
      emit(event);
    },
    compaction(afterTokens) {
      last = undefined;
      emit(contextCompactionEvent(afterTokens));
    },
  };
}

/**
 * Pi's own reading (AgentSession.getContextUsage, the figure get_session_stats reports), as T3 Code's Pi adapter
 * reads it when a turn ends: the tokens in the context, or the count of the turn's compaction when Pi does not know it
 * (right after a compaction, until the model answers again), against the model's window. Pi reports no threshold to
 * T3 Code, so none goes out. `minimum` leaves out a count below it.
 */
export function piContextUsage(session, { fallbackUsedTokens, minimum = 0 } = {}) {
  let usage;
  try {
    usage = session?.getContextUsage?.();
  } catch {
    return undefined;
  }
  const maxTokens = tokenCount(usage?.contextWindow);
  const usedTokens = tokenCount(usage?.tokens) ?? tokenCount(fallbackUsedTokens);
  if (usedTokens === undefined || usedTokens < minimum || !maxTokens) return undefined;
  return { usedTokens, maxTokens };
}

/**
 * The reading Pi's streamed reply carries (T3 Code's reportLiveUsage): the message's cumulative usage so far against
 * the model's window, once the reply has counted any tokens.
 */
export function piLiveContextUsage(event, session) {
  if (event?.type !== "message_update" || event.message?.role !== "assistant") return undefined;
  const usedTokens = tokenCount(event.message.usage?.totalTokens);
  const maxTokens = tokenCount(session?.model?.contextWindow);
  if (!usedTokens || !maxTokens) return undefined;
  return { usedTokens, maxTokens };
}

/**
 * A Pi compaction that finished (compaction_end with a result, T3 Code's completed compaction item) and the count it
 * estimated it left; undefined for one that failed or was cancelled.
 */
export function piCompaction(event) {
  if (event?.type !== "compaction_end" || event.result === null || typeof event.result !== "object") return undefined;
  return { afterTokens: tokenCount(event.result.estimatedTokensAfter) };
}
