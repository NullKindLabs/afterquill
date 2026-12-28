#!/usr/bin/env node
// Sign existing staged release assets and generate optional update metadata.
// Never prints private keys, passwords, or signing tool output containing them.
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import {
  ENV,
  generateUpdateMetadata,
  redactSecrets,
} from "./update-signing.mjs";

function arg(name) {
  const idx = process.argv.indexOf(`--${name}`);
  if (idx < 0) return undefined;
  const value = process.argv[idx + 1];
  return value === undefined || value.startsWith("--") ? undefined : value;
}

const env = process.env;
const secrets = [
  env[ENV.sparklePrivateKey],
  env[ENV.tauriPrivateKey],
  env[ENV.tauriPrivateKeyPassword],
].filter((value) => typeof value === "string" && value !== "");

try {
  const dir = resolve(arg("dir") ?? "release");
  const version = arg("version");
  const tag = arg("tag") ?? (version ? `v${version}` : undefined);
  if (!version) {
    console.error("Usage: generate-update-metadata.mjs --dir DIR --version 0.1.0 --tag v0.1.0 [--notes-file FILE]");
    process.exit(2);
  }
  const notesFile = arg("notes-file");
  const notesText = notesFile === undefined ? undefined : readFileSync(resolve(notesFile), "utf8");
  const result = generateUpdateMetadata({
    dir,
    version,
    tag,
    notesText,
    env,
  });
  if (!result.sparkle && !result.tauri) {
    console.log(
      "Update metadata: signing keys are not configured; keeping manual-download release assets only (no appcast.xml or latest.json).",
    );
  } else {
    if (result.sparkle) console.log("Update metadata: generated and verified signed appcast.xml (Sparkle EdDSA).");
    if (result.tauri) console.log("Update metadata: generated and verified signed latest.json (Tauri updater v2).");
  }
} catch (error) {
  const message = redactSecrets(error?.message ?? String(error), secrets);
  console.error(`Update metadata FAILED: ${message}`);
  process.exit(1);
}
