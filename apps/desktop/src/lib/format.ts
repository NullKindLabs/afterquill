import type {
  AppSettings,
  GlobalPreferences,
  HistoryEntry,
  InstalledModel,
  OutputMode,
  ProtectedChange,
  ScriptViolation,
  SpokenLanguage,
  WorkerStatus,
} from "./types";

export function formatBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes <= 0) return "0 MB";
  if (bytes >= 1_000_000_000) return `${(bytes / 1_000_000_000).toFixed(2)} GB`;
  return `${(bytes / 1_000_000).toFixed(1)} MB`;
}

export function formatPercent(done: number, total: number): number {
  if (!total) return 0;
  return Math.max(0, Math.min(100, Math.round((done / total) * 100)));
}

/** Every spoken language, in display order. The Record type makes a missing code a type error. */
const SPOKEN_LANGUAGES: Record<SpokenLanguage, { label: string; native?: string }> = {
  auto: { label: "Auto" },
  en: { label: "English" },
  es: { label: "Spanish", native: "Español" },
  fr: { label: "French", native: "Français" },
  hi: { label: "Hindi", native: "हिन्दी" },
  kn: { label: "Kannada", native: "ಕನ್ನಡ" },
  bn: { label: "Bengali", native: "বাংলা" },
  ta: { label: "Tamil", native: "தமிழ்" },
  te: { label: "Telugu", native: "తెలుగు" },
  ml: { label: "Malayalam", native: "മലയാളം" },
  mr: { label: "Marathi", native: "मराठी" },
  gu: { label: "Gujarati", native: "ગુજરાતી" },
  pa: { label: "Punjabi", native: "ਪੰਜਾਬੀ" },
  ur: { label: "Urdu", native: "اردو" },
  ne: { label: "Nepali", native: "नेपाली" },
  de: { label: "German", native: "Deutsch" },
  it: { label: "Italian", native: "Italiano" },
  pt: { label: "Portuguese", native: "Português" },
  ja: { label: "Japanese", native: "日本語" },
  ko: { label: "Korean", native: "한국어" },
  zh: { label: "Chinese", native: "中文" },
  ar: { label: "Arabic", native: "العربية" },
  ru: { label: "Russian", native: "Русский" },
};

export const DEFAULT_SPEECH_MODEL_ID = "whisper-small-q5_1";
export const LARGE_SPEECH_MODEL_ID = "whisper-large-v3-q5_0";

export const PARAKEET_RUNTIME = "parakeet";

export function isParakeet(model: Pick<InstalledModel, "kind" | "runtime">): boolean {
  return model.kind === "speech" && model.runtime === PARAKEET_RUNTIME;
}

const isCurated = (model: InstalledModel, id: string) => model.id === id && model.source === "curated";

/**
 * The Whisper model for most languages. Mirrors `select_active_model` in models.rs: the curated
 * default, then the newest other curated model, then the import that was installed first. The large
 * model is an addition for some languages, so it is used here only when it is alone.
 */
export function whisperModel(installed: InstalledModel[]): InstalledModel | undefined {
  const whisper = installed.filter((m) => m.kind === "speech" && !isParakeet(m));
  const others = whisper.filter((m) => !isCurated(m, LARGE_SPEECH_MODEL_ID));
  const byId = (a: InstalledModel, b: InstalledModel) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0);
  const [curated] = (others.length > 0 ? others : whisper)
    .filter((m) => m.source === "curated")
    .sort((a, b) =>
      Number(b.id === DEFAULT_SPEECH_MODEL_ID) - Number(a.id === DEFAULT_SPEECH_MODEL_ID) ||
      (b.manifestSequence ?? -1) - (a.manifestSequence ?? -1) ||
      byId(a, b));
  const [imported] = others
    .filter((m) => m.source === "imported")
    .sort((a, b) => a.installedAtUnix - b.installedAtUnix || byId(a, b));
  return curated ?? imported;
}

type SpeechPreferences = Pick<GlobalPreferences, "spokenLanguage" | "outputMode">;

/**
 * The Whisper model for these preferences. Mirrors `select_speech_model` in models.rs: the large
 * model does the languages that need it, and English translation when the usual model cannot.
 */
export function whisperModelFor(installed: InstalledModel[], prefs: SpeechPreferences): InstalledModel | undefined {
  const usual = whisperModel(installed);
  const cannotTranslate =
    prefs.outputMode === "translateToEnglish" &&
    !(usual && [DEFAULT_SPEECH_MODEL_ID, LARGE_SPEECH_MODEL_ID].some((id) => isCurated(usual, id)));
  const needsLarge = [...LARGE_MODEL_LANGUAGES, ...BETA_LANGUAGES].includes(prefs.spokenLanguage);
  const large = installed.find((m) => isCurated(m, LARGE_SPEECH_MODEL_ID));
  return (needsLarge || cannotTranslate ? large : undefined) ?? usual;
}

/**
 * The Parakeet model to dictate with: when the user chose it, or when there is no Whisper model.
 * All dictation is in English then. Keep in step with parakeet_in_use in models.rs. The backend
 * lists damaged models last.
 */
export function parakeetInUse(
  installed: InstalledModel[],
  settings: Pick<AppSettings, "useParakeet">,
): InstalledModel | undefined {
  if (!settings.useParakeet && whisperModel(installed)) return undefined;
  return installed.find(isParakeet);
}

/**
 * The model that answers a dictation with the global preferences. Whisper also writes the English
 * when Parakeet is in use but its helper is missing, as in `speech_ready` in the desktop backend.
 */
export function activeSpeechModel(
  installed: InstalledModel[],
  settings: Pick<AppSettings, "useParakeet">,
  prefs: SpeechPreferences,
  workers: Pick<WorkerStatus, "speechHelperAvailable" | "whisperAvailable">,
): InstalledModel | undefined {
  const parakeet = parakeetInUse(installed, settings);
  if (!parakeet) return whisperModelFor(installed, prefs);
  const whisperStandsIn = !workers.speechHelperAvailable && workers.whisperAvailable;
  return (whisperStandsIn ? whisperModel(installed) : undefined) ?? parakeet;
}

/** What to tell the user when the removal of a model changed the engine for dictation. */
export function engineChangeNote(
  before: InstalledModel[],
  after: InstalledModel[],
  settings: Pick<AppSettings, "useParakeet">,
): string | null {
  const wasParakeet = Boolean(parakeetInUse(before, settings));
  if (!wasParakeet && whisperModel(before) && parakeetInUse(after, settings)) {
    return "No Whisper model is left, so Parakeet is in use and dictation is now English only. Your saved languages return with Whisper.";
  }
  if (wasParakeet && !parakeetInUse(after, settings) && whisperModel(after)) {
    return "Whisper is in use again. Your saved languages, output mode and app overrides apply again.";
  }
  return null;
}

/** Parakeet runs only in the speech helper. Whisper needs whisper-cli. */
export function speechWorkerReady(model: Pick<InstalledModel, "kind" | "runtime">, workers: WorkerStatus): boolean {
  return isParakeet(model) ? workers.speechHelperAvailable : workers.whisperAvailable;
}

export function speechWorkerName(model: Pick<InstalledModel, "kind" | "runtime">): string {
  return isParakeet(model) ? "speech helper (hewn-whisper-helper)" : "whisper-cli worker";
}

/** The language and output that dictation really uses. The saved ones stay, for the return to Whisper. */
export function activePreferences(prefs: GlobalPreferences, englishOnly: boolean): GlobalPreferences {
  return englishOnly
    ? { ...prefs, spokenLanguage: "en", outputMode: "plain", hiScript: "native", knScript: "native" }
    : prefs;
}

/** With BETA_LANGUAGES, mirrors `prefers_large_speech_model` in hewn-core. */
const LARGE_MODEL_LANGUAGES: SpokenLanguage[] = ["hi", "ta"];

/** Mirrors `speech_is_reliable` and `large_speech_is_reliable` in hewn-core. */
const BETA_LANGUAGES: SpokenLanguage[] = ["kn", "bn", "te", "ml", "mr", "gu", "pa", "ur", "ne"];

export function isBetaLanguage(code: SpokenLanguage, installed: InstalledModel[]): boolean {
  const large = installed.some((m) => m.id === LARGE_SPEECH_MODEL_ID);
  return BETA_LANGUAGES.includes(code) && !(large && code === "kn");
}

export const SPOKEN_OPTIONS = (Object.keys(SPOKEN_LANGUAGES) as SpokenLanguage[]).map((value) => ({
  value,
  ...SPOKEN_LANGUAGES[value],
}));

/** Selectable languages, excluding Auto. */
export const SPOKEN_LANGUAGE_COUNT = SPOKEN_OPTIONS.length - 1;

export function languageLabel(code: string): string {
  return SPOKEN_OPTIONS.find((o) => o.value === code)?.label ?? code;
}

export function outputModeLabel(mode: OutputMode): string {
  switch (mode) {
    case "translateToEnglish":
      return "Translate to English";
    case "hinglish":
      return "Hinglish";
    default:
      return "Plain";
  }
}

export function categoryLabel(category: string): string {
  switch (category) {
    case "url":
      return "URL";
    case "email":
      return "Email";
    case "identifier":
      return "Identifier";
    case "dateTime":
      return "Date or time";
    case "number":
      return "Number";
    case "term":
      return "Protected term";
    case "name":
      return "Name";
    default:
      return category;
  }
}

export function describeProtectedChange(change: ProtectedChange): string {
  const label = categoryLabel(change.category);
  switch (change.kind) {
    case "changed":
      return `${label} changed: ${change.renderedValue ?? ""} → ${change.rewriteValue ?? ""}`;
    case "added":
      return `${label} added: ${change.rewriteValue ?? ""}`;
    case "dropped":
      return `${label} dropped: ${change.renderedValue ?? ""}`;
    default:
      return label;
  }
}

export function describeScriptViolation(v: ScriptViolation): string {
  return v.message;
}

export function quoted(text: string): string {
  if (text === "") return "∅";
  return text
    .replace(/ /g, "·")
    .replace(/\n/g, "↵")
    .replace(/\t/g, "⇥");
}

export function formatTime(unixSeconds: number): string {
  try {
    return new Date(unixSeconds * 1000).toLocaleString(undefined, {
      month: "short",
      day: "numeric",
      hour: "2-digit",
      minute: "2-digit",
    });
  } catch {
    return "";
  }
}

export function createClockFormatter(): Intl.DateTimeFormat {
  return new Intl.DateTimeFormat(undefined, {
    hour: "2-digit",
    minute: "2-digit",
  });
}

export function formatClock(unixSeconds: number, formatter?: Intl.DateTimeFormat): string {
  if (!Number.isFinite(unixSeconds)) return "";
  try {
    return (formatter ?? createClockFormatter()).format(unixSeconds * 1000);
  } catch {
    return "";
  }
}

export interface HistoryDayGroup {
  key: string;
  title: string;
  entries: HistoryEntry[];
}

export function filterHistory(entries: HistoryEntry[], search: string): HistoryEntry[] {
  const q = search.trim().toLowerCase();
  if (!q) return entries;
  return entries.filter((entry) => {
    return entry.text.toLowerCase().includes(q) || (entry.appName ?? "").toLowerCase().includes(q);
  });
}

function dayKey(d: Date): string {
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
}

export function groupHistoryByDay(entries: HistoryEntry[], now = new Date()): HistoryDayGroup[] {
  const sorted = [...entries].sort((a, b) => {
    if (a.createdAtUnix !== b.createdAtUnix) return b.createdAtUnix - a.createdAtUnix;
    return b.id.localeCompare(a.id);
  });
  const todayKey = dayKey(now);
  const yesterday = new Date(now);
  yesterday.setDate(now.getDate() - 1);
  const yesterdayKey = dayKey(yesterday);
  // Scoped to this call so locale/timezone changes take effect immediately while still
  // constructing Intl.DateTimeFormat at most once across all day groups.
  let dayFormatter: Intl.DateTimeFormat | null = null;
  const groups = new Map<string, HistoryDayGroup>();
  for (const entry of sorted) {
    const d = new Date(entry.createdAtUnix * 1000);
    const key = dayKey(d);
    let group = groups.get(key);
    if (!group) {
      let title: string;
      if (key === todayKey) {
        title = "Today";
      } else if (key === yesterdayKey) {
        title = "Yesterday";
      } else if (Number.isFinite(d.getTime())) {
        if (!dayFormatter) {
          dayFormatter = new Intl.DateTimeFormat(undefined, {
            year: "numeric",
            month: "long",
            day: "numeric",
          });
        }
        title = dayFormatter.format(d);
      } else {
        title = "Invalid Date";
      }
      group = { key, title, entries: [] };
      groups.set(key, group);
    }
    group.entries.push(entry);
  }
  return Array.from(groups.values());
}

export function shortcutParts(display: string): string[] {
  if (display === "⌥ Option") return [display];
  if (display.includes("+")) return display.split("+").filter(Boolean);
  return display.split(/(?=[A-Z])|(?=⌘|⇧|⌥|⌃)/).filter(Boolean);
}

export function cx(...classes: Array<string | false | null | undefined>): string {
  return classes.filter(Boolean).join(" ");
}
