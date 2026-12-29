// Release asset naming and verification contract (modeled on Keyriven's release workflow).
// Shared by the local CLI checker, tests, and the tag-driven GitHub Actions publish job.
import { createHash } from "node:crypto";
import { createReadStream, lstatSync, readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

export const CHECKSUM_FILE = "SHA256SUMS.txt";

/** Optional signed update metadata generated only in the trusted tag publish job. */
export const UPDATE_METADATA_FILES = ["appcast.xml", "latest.json"];

/**
 * Optional keyless Sigstore cosign bundles emitted in the tag publish job for Linux & Windows
 * installers. These prove CI provenance and tamper-evidence (not Windows Authenticode).
 */
export function sigstoreBundleFiles(version) {
  const v = String(version).replace(/^v/, "");
  return [
    `Afterquill_${v}_amd64.AppImage.sigstore.json`,
    `Afterquill_${v}_amd64.deb.sigstore.json`,
    `Afterquill_${v}_x64-setup.exe.sigstore.json`,
  ];
}

/** Alpha asset families per PLAN.md. Stable gates (universal macOS, installer EXE, etc.) are separate. */
export function expectedAssets(version) {
  const v = String(version).replace(/^v/, "");
  return [
    { os: "macos", arch: "arm64", kind: "dmg", file: `Afterquill_${v}_aarch64.dmg` },
    { os: "macos", arch: "arm64", kind: "app-zip", file: `Afterquill_${v}_aarch64.app.zip` },
    { os: "windows", arch: "x64", kind: "nsis-setup", file: `Afterquill_${v}_x64-setup.exe` },
    { os: "linux", arch: "amd64", kind: "appimage", file: `Afterquill_${v}_amd64.AppImage` },
    { os: "linux", arch: "amd64", kind: "deb", file: `Afterquill_${v}_amd64.deb` },
  ];
}

export function sha256File(path) {
  return new Promise((resolve, reject) => {
    const hash = createHash("sha256");
    const stream = createReadStream(path);
    stream.on("data", (chunk) => hash.update(chunk));
    stream.on("error", reject);
    stream.on("end", () => resolve(hash.digest("hex")));
  });
}

export function parseChecksums(text) {
  const entries = new Map();
  const errors = [];
  const lines = text.replace(/\r\n/g, "\n").split("\n").filter((line) => line.trim() !== "");
  for (const line of lines) {
    const match = /^([0-9a-f]{64})  (.+)$/.exec(line);
    if (!match) {
      errors.push(`malformed checksum line: ${JSON.stringify(line)}`);
      continue;
    }
    const [, digest, file] = match;
    if (entries.has(file)) {
      errors.push(`duplicate checksum entry for ${file}`);
      continue;
    }
    entries.set(file, digest);
  }
  return { entries, errors };
}

/** Render a SHA256SUMS.txt compatible with `sha256sum -c` / `shasum -a 256 -c`. */
export async function buildChecksumFile(dir, files) {
  const dirStats = lstatOrNull(dir);
  if (!dirStats || !dirStats.isDirectory()) {
    throw new Error(`release directory does not exist: ${dir}`);
  }
  const lines = [];
  for (const file of [...files].sort()) {
    const path = join(dir, file);
    const stats = lstatOrNull(path);
    if (!stats) {
      throw new Error(`missing checksum input: ${file}`);
    }
    if (!stats.isFile()) {
      throw new Error(`checksum input is not a regular file: ${file}`);
    }
    lines.push(`${await sha256File(path)}  ${file}`);
  }
  return `${lines.join("\n")}\n`;
}

function lstatOrNull(path) {
  try {
    return lstatSync(path);
  } catch (err) {
    if (err && err.code === "ENOENT") return null;
    throw err;
  }
}

export function updateMetadataFilesInDir(dir) {
  const dirStats = lstatOrNull(dir);
  if (!dirStats || !dirStats.isDirectory()) return [];
  return UPDATE_METADATA_FILES.filter((file) => {
    const stats = lstatOrNull(join(dir, file));
    return stats !== null && stats.isFile();
  });
}

export function sigstoreBundleFilesInDir(dir, version) {
  const dirStats = lstatOrNull(dir);
  if (!dirStats || !dirStats.isDirectory()) return [];
  return sigstoreBundleFiles(version).filter((file) => {
    const stats = lstatOrNull(join(dir, file));
    return stats !== null && stats.isFile();
  });
}

export async function verifyReleaseDir(dir, version) {
  const errors = [];
  const assets = [];
  const metadata = [];
  const sigstoreBundles = [];
  const expected = expectedAssets(version);
  const expectedNames = new Set(expected.map((a) => a.file));
  const metadataNames = new Set(UPDATE_METADATA_FILES);
  const bundleNames = new Set(sigstoreBundleFiles(version));
  const allowedNames = new Set([...expectedNames, ...metadataNames, ...bundleNames]);
  const dirStats = lstatOrNull(dir);
  if (!dirStats || !dirStats.isDirectory()) {
    return {
      ok: false,
      errors: [`release directory does not exist: ${dir}`],
      assets: [],
      metadata: [],
      sigstoreBundles: [],
    };
  }
  const present = readdirSync(dir);
  const checksumPath = join(dir, CHECKSUM_FILE);
  const checksumStats = lstatOrNull(checksumPath);
  if (!checksumStats) {
    errors.push(`missing ${CHECKSUM_FILE}`);
  } else if (!checksumStats.isFile()) {
    errors.push(`${CHECKSUM_FILE} is not a regular file`);
  }
  let checksums = new Map();
  if (checksumStats && checksumStats.isFile()) {
    const parsed = parseChecksums(readFileSync(checksumPath, "utf8"));
    errors.push(...parsed.errors);
    checksums = parsed.entries;
    for (const listed of checksums.keys()) {
      if (!allowedNames.has(listed)) errors.push(`checksum file lists unexpected asset: ${listed}`);
    }
  }
  for (const asset of expected) {
    const path = join(dir, asset.file);
    const stats = lstatOrNull(path);
    if (!stats) {
      errors.push(`missing expected asset: ${asset.file}`);
      continue;
    }
    if (!stats.isFile()) {
      errors.push(`expected asset is not a regular file: ${asset.file}`);
      continue;
    }
    const size = stats.size;
    if (size <= 0) {
      errors.push(`expected asset is empty: ${asset.file}`);
      continue;
    }
    const digest = await sha256File(path);
    if (!checksums.has(asset.file)) {
      errors.push(`expected asset is not listed in ${CHECKSUM_FILE}: ${asset.file}`);
    } else if (checksums.get(asset.file) !== digest) {
      errors.push(`checksum mismatch for ${asset.file}: ${CHECKSUM_FILE} has ${checksums.get(asset.file)}, actual ${digest}`);
    }
    assets.push({ ...asset, size, sha256: digest });
  }
  for (const file of UPDATE_METADATA_FILES) {
    const path = join(dir, file);
    const stats = lstatOrNull(path);
    if (!stats) {
      if (checksums.has(file)) errors.push(`missing listed update metadata: ${file}`);
      continue;
    }
    if (!stats.isFile()) {
      errors.push(`update metadata is not a regular file: ${file}`);
      continue;
    }
    const size = stats.size;
    if (size <= 0) {
      errors.push(`update metadata is empty: ${file}`);
      continue;
    }
    const digest = await sha256File(path);
    if (!checksums.has(file)) {
      errors.push(`update metadata is not listed in ${CHECKSUM_FILE}: ${file}`);
    } else if (checksums.get(file) !== digest) {
      errors.push(`checksum mismatch for ${file}: ${CHECKSUM_FILE} has ${checksums.get(file)}, actual ${digest}`);
    }
    metadata.push({ file, size, sha256: digest });
  }
  for (const file of bundleNames) {
    const path = join(dir, file);
    const stats = lstatOrNull(path);
    if (!stats) {
      if (checksums.has(file)) errors.push(`missing listed Sigstore bundle: ${file}`);
      continue;
    }
    if (!stats.isFile()) {
      errors.push(`Sigstore bundle is not a regular file: ${file}`);
      continue;
    }
    const size = stats.size;
    if (size <= 0) {
      errors.push(`Sigstore bundle is empty: ${file}`);
      continue;
    }
    const digest = await sha256File(path);
    if (!checksums.has(file)) {
      errors.push(`Sigstore bundle is not listed in ${CHECKSUM_FILE}: ${file}`);
    } else if (checksums.get(file) !== digest) {
      errors.push(`checksum mismatch for ${file}: ${CHECKSUM_FILE} has ${checksums.get(file)}, actual ${digest}`);
    }
    sigstoreBundles.push({ file, size, sha256: digest });
  }
  for (const file of present) {
    if (file !== CHECKSUM_FILE && !allowedNames.has(file)) {
      errors.push(`unexpected asset in release directory: ${file}`);
    }
  }
  return { ok: errors.length === 0, errors, assets, metadata, sigstoreBundles };
}
