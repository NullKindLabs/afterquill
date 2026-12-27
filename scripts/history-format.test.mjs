import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import * as moduleApi from "node:module";
import { createRequire } from "node:module";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../", import.meta.url));
const formatPath = join(root, "apps/desktop/src/lib/format.ts");

async function loadFormatModule() {
  const source = readFileSync(formatPath, "utf8");
  const require = createRequire(import.meta.url);
  let js = null;

  try {
    const ts = require("typescript");
    js = ts.transpileModule(source, {
      compilerOptions: {
        module: ts.ModuleKind.ESNext,
        target: ts.ScriptTarget.ES2021,
      },
      fileName: formatPath,
    }).outputText;
  } catch {
    if (typeof moduleApi.stripTypeScriptTypes === "function") {
      js = moduleApi.stripTypeScriptTypes(source);
    }
  }

  if (js === null) {
    return null;
  }
  const encoded = Buffer.from(js, "utf8").toString("base64");
  return import(`data:text/javascript;base64,${encoded}`);
}

test("formatClock reflects timezone changes and matches an explicit reusable formatter", async (t) => {
  const fmt = await loadFormatModule();
  if (!fmt) {
    t.skip("Neither typescript nor module.stripTypeScriptTypes is available");
    return;
  }
  const originalTZ = process.env.TZ;
  try {
    const ts = 1_700_000_000;
    process.env.TZ = "UTC";
    const expectedUtc = new Date(ts * 1000).toLocaleTimeString(undefined, {
      hour: "2-digit",
      minute: "2-digit",
    });
    assert.equal(fmt.formatClock(ts), expectedUtc);
    const utcFormatter = fmt.createClockFormatter();
    assert.equal(fmt.formatClock(ts, utcFormatter), expectedUtc);

    process.env.TZ = "America/New_York";
    const expectedNy = new Date(ts * 1000).toLocaleTimeString(undefined, {
      hour: "2-digit",
      minute: "2-digit",
    });
    assert.notEqual(expectedNy, expectedUtc, "UTC and America/New_York must format differently");
    assert.equal(fmt.formatClock(ts), expectedNy);
    const nyFormatter = fmt.createClockFormatter();
    assert.equal(fmt.formatClock(ts, nyFormatter), expectedNy);

    // Invalid and out-of-range inputs return empty string with or without a formatter.
    for (const bad of [NaN, Infinity, -Infinity, 1e20]) {
      assert.equal(fmt.formatClock(bad), "");
      assert.equal(fmt.formatClock(bad, nyFormatter), "");
    }
  } finally {
    if (originalTZ === undefined) delete process.env.TZ;
    else process.env.TZ = originalTZ;
  }
});

test("groupHistoryByDay reflects timezone changes and preserves grouping/edge semantics", async (t) => {
  const fmt = await loadFormatModule();
  if (!fmt) {
    t.skip("Neither typescript nor module.stripTypeScriptTypes is available");
    return;
  }
  const originalTZ = process.env.TZ;
  try {
    // 2023-11-15T02:00:00Z is Nov 15 in UTC and Nov 14 in America/New_York.
    const boundaryTs = 1_700_013_600;
    const olderTs = 1_690_000_000;
    const now = new Date("2026-12-27T15:30:00Z");
    const entries = [
      { id: "b1", createdAtUnix: boundaryTs, appName: "Notes", text: "boundary" },
      { id: "o1", createdAtUnix: olderTs, appName: null, text: "older 1" },
      { id: "o2", createdAtUnix: olderTs, appName: "Mail", text: "older 2" },
    ];

    process.env.TZ = "UTC";
    const utcGroups = fmt.groupHistoryByDay(entries, now);
    assert.equal(utcGroups[0].key, "2023-11-15");
    assert.equal(
      utcGroups[0].title,
      new Date(boundaryTs * 1000).toLocaleDateString(undefined, {
        year: "numeric",
        month: "long",
        day: "numeric",
      }),
    );
    assert.deepEqual(
      utcGroups[1].entries.map((e) => e.id),
      ["o2", "o1"],
    );

    process.env.TZ = "America/New_York";
    const nyGroups = fmt.groupHistoryByDay(entries, now);
    assert.equal(nyGroups[0].key, "2023-11-14");
    assert.equal(
      nyGroups[0].title,
      new Date(boundaryTs * 1000).toLocaleDateString(undefined, {
        year: "numeric",
        month: "long",
        day: "numeric",
      }),
    );
    assert.notEqual(nyGroups[0].title, utcGroups[0].title);

    // Today, Yesterday, empty, and invalid timestamps.
    assert.deepEqual(fmt.groupHistoryByDay([], now), []);
    const nowUnix = Math.floor(now.getTime() / 1000);
    const specialGroups = fmt.groupHistoryByDay(
      [
        { id: "t", createdAtUnix: nowUnix - 60, appName: "Notes", text: "today" },
        { id: "y", createdAtUnix: nowUnix - 86_400, appName: "Notes", text: "yesterday" },
        { id: "bad", createdAtUnix: NaN, appName: "Notes", text: "bad" },
      ],
      now,
    );
    assert.equal(specialGroups[0].title, "Today");
    assert.equal(specialGroups[1].title, "Yesterday");
    assert.equal(specialGroups[2].title, "Invalid Date");
  } finally {
    if (originalTZ === undefined) delete process.env.TZ;
    else process.env.TZ = originalTZ;
  }
});
