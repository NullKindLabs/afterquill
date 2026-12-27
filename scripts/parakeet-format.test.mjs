import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import test from "node:test";

const ts = createRequire(import.meta.url)("typescript");
const source = readFileSync(new URL("../apps/desktop/src/lib/format.ts", import.meta.url), "utf8");
const { outputText } = ts.transpileModule(source, {
  compilerOptions: { module: ts.ModuleKind.ESNext, target: ts.ScriptTarget.ES2021 },
});
const fmt = await import(`data:text/javascript;base64,${Buffer.from(outputText, "utf8").toString("base64")}`);

const model = (id, runtime = "whisper-cli") => ({ id, runtime, kind: "speech", source: "curated", installedAtUnix: 1 });
const imported = (id, installedAtUnix, runtime) => ({ ...model(id, runtime), source: "imported", installedAtUnix });
const parakeet = model("parakeet", "parakeet");
const small = model("whisper-small-q5_1");
const large = model("whisper-large-v3-q5_0");
const mine = imported("imported-speech-1", 5);
const byDefault = { useParakeet: false };
const chosen = { useParakeet: true };
const english = { spokenLanguage: "en", outputMode: "plain" };
const allWorkers = { whisperAvailable: true, speechHelperAvailable: true };
const active = (installed, settings = byDefault, prefs = english, workers = allWorkers) =>
  fmt.activeSpeechModel(installed, settings, prefs, workers);

// The same cases as the macOS app checks in DeliveryPolicyTests.
test("the desktop UI agrees with the backend on when Parakeet is in use", () => {
  assert.equal(fmt.parakeetInUse([parakeet, small], byDefault), undefined, "an install does not replace Whisper");
  assert.equal(fmt.parakeetInUse([parakeet, small], chosen), parakeet);
  assert.equal(fmt.parakeetInUse([parakeet], byDefault), parakeet, "the only model");
  assert.equal(fmt.parakeetInUse([small], chosen), undefined, "a choice without its file");
  assert.equal(fmt.parakeetInUse([{ ...small, kind: "rewrite" }, parakeet], byDefault), parakeet);
  assert.equal(active([parakeet, small]), small);
  assert.equal(active([], chosen), undefined);
});

test("Parakeet is never taken for Whisper", () => {
  assert.equal(fmt.whisperModel([parakeet, large, small]), small);
  assert.equal(fmt.whisperModel([parakeet, large, mine]), mine);
  assert.equal(fmt.whisperModel([parakeet, large]), large);
  assert.equal(fmt.whisperModel([parakeet]), undefined);
});

// The same rules as select_active_model and select_speech_model in models.rs.
test("the UI names the Whisper model that the backend uses", () => {
  for (const spokenLanguage of ["hi", "ta", "kn", "bn", "ne"]) {
    assert.equal(active([small, large], byDefault, { ...english, spokenLanguage }), large, spokenLanguage);
    assert.equal(active([small], byDefault, { ...english, spokenLanguage }), small, spokenLanguage);
  }
  for (const spokenLanguage of ["auto", "en", "fr", "ja"]) {
    assert.equal(active([large, small], byDefault, { ...english, spokenLanguage }), small, spokenLanguage);
  }

  const translate = { spokenLanguage: "fr", outputMode: "translateToEnglish" };
  assert.equal(active([mine, large], byDefault, translate), large, "an import cannot translate");
  assert.equal(active([mine, large], byDefault, { ...translate, outputMode: "plain" }), mine);
  assert.equal(active([small, large], byDefault, translate), small);
  assert.equal(active([mine], byDefault, translate), mine);

  // The backend lists models by name, but the import that was installed first is the active one.
  const [early, late] = [imported("z", 10), imported("a", 20)];
  assert.equal(active([late, early]), early);
  assert.equal(active([imported("b", 10), imported("a", 10)]).id, "a", "a tie");
  assert.equal(active([early, small]), small);
  const [older, newer] = [{ ...model("a"), manifestSequence: 1 }, { ...model("b"), manifestSequence: 2 }];
  assert.equal(active([older, newer]), newer);
});

test("Whisper stands in for Parakeet only when the helper is missing and Whisper can run", () => {
  const noHelper = { whisperAvailable: true, speechHelperAvailable: false };
  const hindi = { ...english, spokenLanguage: "hi" };
  assert.equal(active([parakeet, small, large], chosen, hindi), parakeet);
  assert.equal(active([parakeet, small, large], chosen, hindi, noHelper), small, "the dictation is English");
  assert.equal(active([parakeet], chosen, hindi, noHelper), parakeet);
  assert.equal(active([parakeet, small], chosen, hindi, { ...noHelper, whisperAvailable: false }), parakeet);
});

test("a removal that changes the engine is explained", () => {
  assert.match(fmt.engineChangeNote([small, parakeet], [parakeet], byDefault), /English only/);
  assert.match(fmt.engineChangeNote([small, parakeet], [small], chosen), /saved languages/);
  assert.equal(fmt.engineChangeNote([small, large, parakeet], [large, parakeet], byDefault), null);
  assert.equal(fmt.engineChangeNote([small, parakeet], [parakeet], chosen), null, "English already");
  assert.equal(fmt.engineChangeNote([small, parakeet], [small], byDefault), null);
  assert.equal(fmt.engineChangeNote([small], [], byDefault), null);
});

test("each speech model needs its own worker", () => {
  const workers = { whisperAvailable: true, speechHelperAvailable: false, llamaAvailable: false };
  assert.equal(fmt.speechWorkerReady(small, workers), true);
  assert.equal(fmt.speechWorkerReady(parakeet, workers), false);
});

test("English only hides the saved preferences without changing them", () => {
  const saved = { schemaVersion: 1, spokenLanguage: "hi", hiScript: "romanized", knScript: "romanized", outputMode: "hinglish" };
  const before = structuredClone(saved);
  assert.deepEqual(fmt.activePreferences(saved, true),
    { schemaVersion: 1, spokenLanguage: "en", hiScript: "native", knScript: "native", outputMode: "plain" });
  assert.deepEqual(saved, before);
  assert.equal(fmt.activePreferences(saved, false), saved);
});

test("the preview shows the signed catalog", () => {
  const read = (path) => JSON.parse(readFileSync(new URL(path, import.meta.url), "utf8"));
  const { payload, keyId } = read("../catalog/catalog.json");
  const { catalog, installed } = read("../apps/desktop/src/preview/fixtures.json");
  assert.deepEqual(catalog.catalog, payload);
  assert.equal(catalog.keyId, keyId);
  // Rust hashes the payload as compact JSON with sorted keys.
  const sorted = (value) => {
    if (Array.isArray(value)) return value.map(sorted);
    if (value === null || typeof value !== "object") return value;
    return Object.fromEntries(Object.keys(value).sort().map((key) => [key, sorted(value[key])]));
  };
  const sha256 = createHash("sha256").update(JSON.stringify(sorted(payload))).digest("hex");
  assert.equal(catalog.payloadSha256, sha256);
  assert.equal(installed.find((m) => m.runtime === "parakeet").manifestSequence, payload.sequence);
});
