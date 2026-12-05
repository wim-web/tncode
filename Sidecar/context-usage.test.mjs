import assert from "node:assert/strict";
import { test } from "node:test";
import {
  contextCompactionEvent, contextUsageEvent, createContextUsageReporter, piCompaction, piContextUsage,
  piLiveContextUsage, tokenCount,
} from "./context-usage.mjs";

test("a reading keeps only real counts, and an unknown one clears the row", () => {
  assert.deepEqual(contextUsageEvent({ usedTokens: 84_213.4, maxTokens: 200_000, autoCompactThreshold: 160_000 }), {
    type: "contextUsage", usage: { usedTokens: 84_213, maxTokens: 200_000, autoCompactThreshold: 160_000 },
  });
  assert.deepEqual(contextUsageEvent({ usedTokens: 0, maxTokens: 0, autoCompactThreshold: -5 }),
    { type: "contextUsage", usage: { usedTokens: 0 } });
  assert.deepEqual(contextUsageEvent({ usedTokens: 12, maxTokens: Number.NaN, autoCompactThreshold: "1" }),
    { type: "contextUsage", usage: { usedTokens: 12 } });
  assert.deepEqual(contextUsageEvent(undefined), { type: "contextUsage", usage: null });
  assert.deepEqual(contextUsageEvent({ usedTokens: -1 }), { type: "contextUsage", usage: null });
  assert.equal(tokenCount(Infinity), undefined);
  assert.deepEqual(contextCompactionEvent(30_000.2), { type: "contextCompaction", afterTokens: 30_000 });
  assert.deepEqual(contextCompactionEvent(undefined), { type: "contextCompaction" });
  assert.deepEqual(contextCompactionEvent(-3), { type: "contextCompaction" });
});

test("a reading carries Claude's prompt cache, and its end only beside a known lifetime", () => {
  assert.deepEqual(contextUsageEvent({ usedTokens: 250_000, promptCacheTtlMs: 3_600_000, promptCacheExpiresAt: 1_700_003_600_000 }),
    { type: "contextUsage", usage: { usedTokens: 250_000, promptCacheTtlMs: 3_600_000, promptCacheExpiresAt: 1_700_003_600_000 } });
  assert.deepEqual(contextUsageEvent({ usedTokens: 250_000, promptCacheTtlMs: 300_000 }),
    { type: "contextUsage", usage: { usedTokens: 250_000, promptCacheTtlMs: 300_000 } });
  assert.deepEqual(contextUsageEvent({ usedTokens: 250_000, promptCacheTtlMs: 0, promptCacheExpiresAt: 1_700_000_000_000 }),
    { type: "contextUsage", usage: { usedTokens: 250_000 } });
});

test("the reporter sends each reading once, and the same reading again after a compaction", () => {
  const sent = [];
  const report = createContextUsageReporter((event) =>
    sent.push(event.type === "contextCompaction" ? { compacted: event.afterTokens } : event.usage));
  report.usage({ usedTokens: 10, maxTokens: 100 });
  report.usage({ usedTokens: 10, maxTokens: 100 });
  report.usage({ usedTokens: 10.2, maxTokens: 100 });
  report.usage({ usedTokens: 20, maxTokens: 100 });
  report.compaction(undefined);
  report.usage({ usedTokens: 20, maxTokens: 100 });
  report.usage(undefined);
  report.usage(undefined);
  report.usage({ usedTokens: 20, maxTokens: 100 });
  assert.deepEqual(sent, [{ usedTokens: 10, maxTokens: 100 }, { usedTokens: 20, maxTokens: 100 }, { compacted: undefined },
    { usedTokens: 20, maxTokens: 100 }, null, { usedTokens: 20, maxTokens: 100 }]);
});

test("Pi's readings are T3 Code's: the turn's reading against the model window, never a threshold", () => {
  const session = (usage) => ({
    model: { id: "m", contextWindow: 200_000 },
    getContextUsage: () => usage,
    settingsManager: { getCompactionSettings: () => ({ enabled: true, reserveTokens: 16_384 }) },
  });
  assert.deepEqual(piContextUsage(session({ tokens: 84_213, contextWindow: 200_000, percent: 42.1 })),
    { usedTokens: 84_213, maxTokens: 200_000 });
  // Right after a compaction Pi does not know the count: the turn's compaction stands in for it.
  assert.equal(piContextUsage(session({ tokens: null, contextWindow: 200_000, percent: null })), undefined);
  assert.deepEqual(piContextUsage(session({ tokens: null, contextWindow: 200_000, percent: null }),
    { fallbackUsedTokens: 31_000 }), { usedTokens: 31_000, maxTokens: 200_000 });
  assert.deepEqual(piContextUsage(session({ tokens: 0, contextWindow: 200_000, percent: 0 })),
    { usedTokens: 0, maxTokens: 200_000 });
  assert.equal(piContextUsage(session({ tokens: 0, contextWindow: 200_000, percent: 0 }), { minimum: 1 }), undefined);
  assert.equal(piContextUsage(session({ tokens: 10, contextWindow: 0 })), undefined);
  assert.equal(piContextUsage(session(undefined)), undefined);
  assert.equal(piContextUsage({ getContextUsage: () => { throw new Error("no model"); } }), undefined);

  const update = (usage, role = "assistant") => ({ type: "message_update", message: { role, usage } });
  assert.deepEqual(piLiveContextUsage(update({ input: 10, output: 5, totalTokens: 52_000 }), session()),
    { usedTokens: 52_000, maxTokens: 200_000 });
  assert.equal(piLiveContextUsage(update({ totalTokens: 0 }), session()), undefined);
  assert.equal(piLiveContextUsage(update({ totalTokens: 9 }, "user"), session()), undefined);
  assert.equal(piLiveContextUsage(update({ totalTokens: 9 }), { model: { contextWindow: 0 } }), undefined);
  assert.equal(piLiveContextUsage({ type: "message_end", message: { role: "assistant", usage: { totalTokens: 9 } } },
    session()), undefined);

  assert.deepEqual(piCompaction({ type: "compaction_end", result: { tokensBefore: 190_000, estimatedTokensAfter: 31_000 } }),
    { afterTokens: 31_000 });
  assert.deepEqual(piCompaction({ type: "compaction_end", result: { tokensBefore: 190_000 } }), { afterTokens: undefined });
  assert.equal(piCompaction({ type: "compaction_end", result: undefined, aborted: true }), undefined);
  assert.equal(piCompaction({ type: "compaction_end", result: null, errorMessage: "failed" }), undefined);
  assert.equal(piCompaction({ type: "compaction_start" }), undefined);
});
