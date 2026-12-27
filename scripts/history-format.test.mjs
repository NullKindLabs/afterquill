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

function loadTsCjs(ts, filePath, customRequire) {
  const source = readFileSync(filePath, "utf8");
  const { outputText } = ts.transpileModule(source, {
    compilerOptions: {
      module: ts.ModuleKind.CommonJS,
      target: ts.ScriptTarget.ES2021,
      jsx: ts.JsxEmit.ReactJSX,
      esModuleInterop: true,
    },
    fileName: filePath,
  });
  const mod = { exports: {} };
  const fn = new Function("require", "exports", "module", outputText);
  fn(customRequire, mod.exports, mod);
  return mod.exports;
}

function collectText(node) {
  if (node == null || typeof node === "boolean") return "";
  if (typeof node === "string" || typeof node === "number") return String(node);
  if (Array.isArray(node)) return node.map(collectText).join("");
  return collectText(node.props?.children);
}

function findElements(node, predicate, out = []) {
  if (node == null || typeof node !== "object") return out;
  if (Array.isArray(node)) {
    for (const child of node) findElements(child, predicate, out);
    return out;
  }
  if (predicate(node)) out.push(node);
  findElements(node.props?.children, predicate, out);
  return out;
}

test("History re-renders updated day headings and clocks across midnight and TZ changes with unchanged entries", (t) => {
  const require = createRequire(import.meta.url);
  let ts;
  try {
    ts = require("typescript");
  } catch {
    t.skip("typescript is not installed");
    return;
  }

  // Minimal persistent hook store so any stale useMemo(..., [filtered]) stays cached across renders.
  let hooks = [];
  let cursor = 0;
  const reactStub = {
    useState(initial) {
      const idx = cursor++;
      if (!(idx in hooks)) {
        hooks[idx] = { value: typeof initial === "function" ? initial() : initial };
      }
      return [hooks[idx].value, (next) => {
        hooks[idx].value = typeof next === "function" ? next(hooks[idx].value) : next;
      }];
    },
    useMemo(factory, deps) {
      const idx = cursor++;
      const prev = hooks[idx];
      if (prev && deps && prev.deps && deps.length === prev.deps.length && deps.every((d, i) => Object.is(d, prev.deps[i]))) {
        return prev.value;
      }
      const value = factory();
      hooks[idx] = { value, deps };
      return value;
    },
  };
  const jsxStub = {
    jsx: (type, props) => ({ type, props: props ?? {} }),
    jsxs: (type, props) => ({ type, props: props ?? {} }),
    Fragment: Symbol("Fragment"),
  };

  const formatMod = loadTsCjs(ts, formatPath, () => {
    throw new Error("Unexpected import from format.ts");
  });
  const platformMod = loadTsCjs(ts, join(root, "apps/desktop/src/lib/platform.ts"), () => {
    throw new Error("Unexpected import from platform.ts");
  });
  const historyMod = loadTsCjs(ts, join(root, "apps/desktop/src/components/History.tsx"), (id) => {
    if (id === "react") return reactStub;
    if (id === "react/jsx-runtime") return jsxStub;
    if (id === "../lib/format") return formatMod;
    if (id === "../lib/platform") return platformMod;
    if (id === "../lib/bridge") return { errorMessage: String, invoke: async () => undefined };
    throw new Error(`Unexpected import from History.tsx: ${id}`);
  });

  const History = historyMod.default;
  const renderOnce = (props) => {
    cursor = 0;
    return History(props);
  };
  const getHeadingsAndClocks = (tree) => ({
    headings: findElements(tree, (el) => el.type === "h2" && el.props.className === "history-day-title").map(collectText),
    clocks: findElements(tree, (el) => el.type === "span" && el.props.className === "history-meta").map(collectText),
  });

  const originalTZ = process.env.TZ;
  const RealDate = globalThis.Date;
  let fakeNowMs = Date.parse("2026-12-27T23:59:00Z");
  class FakeDate extends RealDate {
    constructor(...args) {
      if (args.length === 0) super(fakeNowMs);
      else super(...args);
    }
    static now() {
      return fakeNowMs;
    }
  }
  globalThis.Date = FakeDate;

  try {
    // 1. Midnight rollover with the exact same boot/history array reference.
    hooks = [];
    process.env.TZ = "UTC";
    const midnightEntries = [
      { id: "m1", createdAtUnix: Math.floor(Date.parse("2026-12-27T12:00:00Z") / 1000), appName: "Notes", text: "lunch note" },
    ];
    const midnightProps = {
      boot: {
        app: { name: "Afterquill", version: "0.1.0", os: "macos", arch: "arm64", bundleId: "test", dataRoot: "/tmp" },
        settings: { schemaVersion: 1, theme: "dark", accent: "graphite", onboardingComplete: true, rewriteEnabled: false, saveHistory: true, historyRetention: "sevenDays", shortcut: "Option", warmSpeechHelper: true, latencyDiagnostics: false },
        history: midnightEntries,
      },
      onBootChange() {},
      onOpenDictation() {},
      onOpenSettings() {},
      onToast() {},
    };
    assert.deepEqual(getHeadingsAndClocks(renderOnce(midnightProps)).headings, ["Today"]);
    fakeNowMs = Date.parse("2026-12-28T00:01:00Z");
    assert.deepEqual(getHeadingsAndClocks(renderOnce(midnightProps)).headings, ["Yesterday"]);

    // 2. Timezone change with the exact same boot/history array reference updates both headings and clocks.
    hooks = [];
    const boundaryTs = 1_700_013_600; // 2023-11-15T02:00:00Z (Nov 15 UTC, Nov 14 America/New_York)
    const tzProps = {
      ...midnightProps,
      boot: {
        ...midnightProps.boot,
        history: [{ id: "tz1", createdAtUnix: boundaryTs, appName: "Notes", text: "boundary" }],
      },
    };
    process.env.TZ = "UTC";
    const utcView = getHeadingsAndClocks(renderOnce(tzProps));
    const expectedUtcHeading = new RealDate(boundaryTs * 1000).toLocaleDateString(undefined, { year: "numeric", month: "long", day: "numeric" });
    const expectedUtcClock = new RealDate(boundaryTs * 1000).toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" });
    assert.deepEqual(utcView.headings, [expectedUtcHeading]);
    assert.ok(utcView.clocks[0].includes(expectedUtcClock), `Expected UTC clock ${expectedUtcClock} in ${utcView.clocks[0]}`);

    process.env.TZ = "America/New_York";
    const nyView = getHeadingsAndClocks(renderOnce(tzProps));
    const expectedNyHeading = new RealDate(boundaryTs * 1000).toLocaleDateString(undefined, { year: "numeric", month: "long", day: "numeric" });
    const expectedNyClock = new RealDate(boundaryTs * 1000).toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" });
    assert.notEqual(expectedNyHeading, expectedUtcHeading);
    assert.notEqual(expectedNyClock, expectedUtcClock);
    assert.deepEqual(nyView.headings, [expectedNyHeading]);
    assert.ok(nyView.clocks[0].includes(expectedNyClock), `Expected NY clock ${expectedNyClock} in ${nyView.clocks[0]}`);
  } finally {
    globalThis.Date = RealDate;
    if (originalTZ === undefined) delete process.env.TZ;
    else process.env.TZ = originalTZ;
  }
});
