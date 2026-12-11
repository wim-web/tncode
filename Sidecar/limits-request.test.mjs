import assert from "node:assert/strict";
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { getJSON, LimitsError, limitsFailure, waitSeconds } from "./limits-request.mjs";

const url = "https://api.anthropic.com/api/oauth/usage";

function endpoint(t, answer) {
  const directory = mkdtempSync(join(tmpdir(), "tncode-limits-request-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  let clock = Date.parse("2026-12-11T08:50:00Z");
  const asked = [];
  const options = {
    directory,
    now: () => clock,
    fetch: async (_url, init) => {
      asked.push(init.headers.authorization);
      return answer(init.headers.authorization);
    },
  };
  const read = (authorization = "Bearer one") => getJSON(url, { authorization }, undefined, options)
    .catch((error) => limitsFailure(error));
  return { directory, asked, read, advance(ms) { clock += ms; } };
}

const limited = (retryAfter) => () => Response.json({ error: { type: "rate_limit_error" } },
  { status: 429, headers: retryAfter === undefined ? {} : { "retry-after": retryAfter } });

test("Retry-After counts in seconds or as a date, as Claude Code's wait does: 5 minutes without it, an hour at most", () => {
  const now = Date.parse("2026-12-11T08:50:00Z");
  assert.equal(waitSeconds("3479", now), 3479);
  assert.equal(waitSeconds(" 90 ", now), 90);
  assert.equal(waitSeconds(new Date(now + 90_000).toUTCString(), now - 500), 91);
  assert.equal(waitSeconds("86400", now), 3600);
  for (const header of [null, "", "0", "-5", "soon", new Date(now - 1000).toUTCString()]) {
    assert.equal(waitSeconds(header, now), 300);
  }
});

test("a 429 holds that credential's reads back on disk until the wait has passed", async (t) => {
  let answer = limited("3479");
  const usage = endpoint(t, (authorization) => answer(authorization));
  assert.deepEqual(await usage.read(), { error: "rate_limited", retryAfter: 3479 });
  const [file] = readdirSync(usage.directory);
  assert.equal(readFileSync(join(usage.directory, file), "utf8"), String(Date.parse("2026-12-11T08:50:00Z") + 3_479_000));
  assert(!file.includes("one"), "The wait's name hides the credential");

  answer = () => Response.json({ five_hour: { utilization: 1 } });
  usage.advance(79_000);
  assert.deepEqual(await usage.read(), { error: "rate_limited", retryAfter: 3400 });
  // Another sign-in asks for itself.
  assert.deepEqual(await usage.read("Bearer two"), { five_hour: { utilization: 1 } });
  assert.deepEqual(usage.asked, ["Bearer one", "Bearer two"]);

  usage.advance(3_400_000);
  assert.deepEqual(await usage.read(), { five_hour: { utilization: 1 } });
  assert.deepEqual(readdirSync(usage.directory), []);
});

test("other answers map to the limits failures, and a wait that cannot be saved still reports", async (t) => {
  for (const [status, error] of [[401, "sign_in_again"], [403, "sign_in_again"], [500, "unavailable"]]) {
    const usage = endpoint(t, () => new Response("", { status }));
    assert.deepEqual(await usage.read(), { error });
  }
  const offline = endpoint(t, () => { throw new TypeError("fetch failed"); });
  assert.deepEqual(await offline.read(), { error: "unavailable" });
  const garbled = endpoint(t, () => new Response("<html>", { status: 200 }));
  assert.deepEqual(await garbled.read(), { error: "unavailable" });
  assert.deepEqual(limitsFailure(new Error("other")), { error: "unavailable" });
  assert.deepEqual(limitsFailure(new LimitsError("signed_out")), { error: "signed_out" });

  const blocked = endpoint(t, limited());
  const file = join(blocked.directory, "file");
  writeFileSync(file, "");
  const options = { directory: file, fetch: async () => limited()() };
  await assert.rejects(getJSON(url, { authorization: "Bearer one" }, undefined, options),
    { code: "rate_limited", retryAfter: 300 });
  assert(existsSync(file));
});
