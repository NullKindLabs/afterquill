#!/usr/bin/env node
// Verify signed update metadata against configured public keys (no secrets needed).
import { resolve } from "node:path";
import { verifyUpdateMetadata } from "./update-signing.mjs";

function arg(name) {
  const idx = process.argv.indexOf(`--${name}`);
  if (idx < 0) return undefined;
  const value = process.argv[idx + 1];
  return value === undefined || value.startsWith("--") ? undefined : value;
}

const dir = resolve(arg("dir") ?? "release");
const version = arg("version");
const tag = arg("tag") ?? (version ? `v${version}` : undefined);
if (!version) {
  console.error("Usage: verify-update-metadata.mjs --dir DIR --version 0.1.0 --tag v0.1.0");
  process.exit(2);
}

const result = verifyUpdateMetadata({ dir, version, tag, env: process.env });
if (!result.ok) {
  console.error("Update metadata verification FAILED:");
  for (const error of result.errors) console.error(`  - ${error}`);
  process.exit(1);
}
if (!result.verified.sparkle && !result.verified.tauri) {
  console.log("Update metadata: none present (manual/unsigned release).");
} else {
  if (result.verified.sparkle) console.log("Update metadata verified: appcast.xml (Sparkle EdDSA + ZIP enclosure).");
  if (result.verified.tauri) console.log("Update metadata verified: latest.json (Tauri updater v2 signatures).");
}
