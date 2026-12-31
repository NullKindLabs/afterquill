import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdtempSync,
  mkdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  createHash,
  createPrivateKey,
  createPublicKey,
  generateKeyPairSync,
  sign as cryptoSign,
} from "node:crypto";
import {
  UPDATE_METADATA_FILES,
  buildChecksumFile,
  expectedAssets,
  updateMetadataFilesInDir,
  verifyReleaseDir,
} from "./release-contract.mjs";
import {
  ENV,
  OFFICIAL_REPO,
  generateUpdateMetadata,
  parseSparklePrivateKey,
  parseSparklePublicKey,
  parseTauriPublicKey,
  redactSecrets,
  resolveSigningConfig,
  verifyUpdateMetadata,
} from "./update-signing.mjs";

const SCRIPT_DIR = resolve(fileURLToPath(new URL(".", import.meta.url)));
const REPO_ROOT = resolve(SCRIPT_DIR, "..");
const PKCS8_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");
const SPKI_PREFIX = Buffer.from("302a300506032b6570032100", "hex");
const VERSION = "0.1.0-alpha.15";
const TAG = `v${VERSION}`;
const FIXED_NOW = new Date("2026-12-28T14:15:16Z");

function makeTempDir(prefix) {
  return mkdtempSync(join(tmpdir(), `afterquill-${prefix}-`));
}

function sparkleKeyPair() {
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  const pkcs8 = privateKey.export({ format: "der", type: "pkcs8" });
  const spki = publicKey.export({ format: "der", type: "spki" });
  const seed = Buffer.from(pkcs8.subarray(pkcs8.length - 32));
  const rawPublic = Buffer.from(spki.subarray(spki.length - 32));
  return {
    seed,
    rawPublic,
    privateEnv: seed.toString("base64"),
    publicEnv: rawPublic.toString("base64"),
  };
}

function tauriPublicBox({ keynum, rawPublic }) {
  const raw = Buffer.concat([Buffer.from("Ed"), keynum, rawPublic]);
  const text = `untrusted comment: minisign public key\n${raw.toString("base64")}\n`;
  return Buffer.from(text, "utf8").toString("base64");
}

function tauriSecretBox({ keynum }) {
  const raw = Buffer.alloc(158);
  raw.write("EdScB2", 0, "latin1");
  keynum.copy(raw, 54);
  // The shape is validated locally; the test stub uses TEST_TAURI_SIGNING_SEED.
  const text = `untrusted comment: rsign encrypted secret key\n${raw.toString("base64")}\n`;
  return Buffer.from(text, "utf8").toString("base64");
}

function tauriKeyPair(keynumHex = "0102030405060708") {
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  const pkcs8 = privateKey.export({ format: "der", type: "pkcs8" });
  const spki = publicKey.export({ format: "der", type: "spki" });
  const seed = Buffer.from(pkcs8.subarray(pkcs8.length - 32));
  const rawPublic = Buffer.from(spki.subarray(spki.length - 32));
  const keynum = Buffer.from(keynumHex, "hex");
  return {
    seed,
    rawPublic,
    keynum,
    seedEnv: seed.toString("base64"),
    keynumHex,
    publicEnv: tauriPublicBox({ keynum, rawPublic }),
    privateEnv: tauriSecretBox({ keynum }),
  };
}

function writeExecutable(path, contents) {
  writeFileSync(path, contents, { mode: 0o755 });
  chmodSync(path, 0o755);
}

const SPARKLE_STUB = `#!/usr/bin/env node
import { createPrivateKey, sign } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { basename } from "node:path";

const args = process.argv.slice(2);
const keyIndex = args.indexOf("--ed-key-file");
const target = args[args.length - 1];
const keyText = args[keyIndex + 1] === "-"
  ? readFileSync(0, "utf8").trim()
  : readFileSync(args[keyIndex + 1], "utf8").trim();
if (process.env.SPARKLE_STUB_FAIL === "1") {
  console.error("stub failure with key " + keyText);
  process.exit(1);
}
const prefix = Buffer.from("302e020100300506032b657004220420", "hex");
const seed = Buffer.from(keyText, "base64");
const privateKey = createPrivateKey({ key: Buffer.concat([prefix, seed]), format: "der", type: "pkcs8" });
const data = readFileSync(target);
if (target.endsWith(".xml")) {
  const original = data.toString("utf8");
  const warning = "<!-- sparkle-sign-warning:\\nStub signed feed.\\n-->\\n";
  const content = original.startsWith("<!-- sparkle-sign-warning:") ? original : warning + original;
  const sig = sign(null, Buffer.from(content, "utf8"), privateKey).toString("base64");
  writeFileSync(target, content + "<!-- sparkle-signatures:\\nedSignature: " + sig + "\\nlength: " + Buffer.byteLength(content) + "\\n-->\\n");
  console.log("<!-- Updated signature inside " + basename(target) + " -->");
} else {
  const sig = sign(null, data, privateKey).toString("base64");
  console.log('sparkle:edSignature="' + sig + '" length="' + data.length + '"');
}
`;

const TAURI_STUB = `#!/usr/bin/env node
import { createHash, createPrivateKey, sign } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { basename } from "node:path";

const args = process.argv.slice(2);
if (args[0] !== "signer" || args[1] !== "sign") process.exit(2);
let version;
let target;
for (let i = 2; i < args.length; i += 1) {
  if (args[i] === "--app-version") {
    version = args[++i];
  } else {
    target = args[i];
  }
}
const keyBox = process.env.TAURI_SIGNING_PRIVATE_KEY;
if (!keyBox) {
  console.error("missing TAURI_SIGNING_PRIVATE_KEY");
  process.exit(1);
}
if (process.env.TAURI_STUB_FAIL === "1") {
  console.error("stub failure with key " + keyBox + " password " + (process.env.TAURI_SIGNING_PRIVATE_KEY_PASSWORD ?? ""));
  process.exit(1);
}
const seed = Buffer.from(process.env.TEST_TAURI_SIGNING_SEED, "base64");
const keynum = Buffer.from(process.env.TEST_TAURI_KEYNUM, "hex");
const prefix = Buffer.from("302e020100300506032b657004220420", "hex");
const privateKey = createPrivateKey({ key: Buffer.concat([prefix, seed]), format: "der", type: "pkcs8" });
const data = readFileSync(target);
const digest = createHash("blake2b512").update(data).digest();
const signature = sign(null, digest, privateKey);
const signatureBytes = Buffer.concat([Buffer.from("ED"), keynum, signature]);
const trustedComment = "timestamp:1798447560\\tfile:" + basename(target) + "\\tversion:" + version;
const globalSignature = sign(null, Buffer.concat([signature, Buffer.from(trustedComment)]), privateKey);
const box = "untrusted comment: signature from tauri secret key\\n" +
  signatureBytes.toString("base64") + "\\n" +
  "trusted comment: " + trustedComment + "\\n" +
  globalSignature.toString("base64") + "\\n";
writeFileSync(target + ".sig", Buffer.from(box, "utf8").toString("base64"));
console.log("Your file was signed successfully, You can find the signature here:\\n" + target + ".sig");
`;

function fixtureRelease(root, version = VERSION) {
  const dir = join(root, "release");
  mkdirSync(dir, { recursive: true });
  for (const asset of expectedAssets(version)) {
    writeFileSync(join(dir, asset.file), Buffer.from(`synthetic ${asset.file} bytes for release ${version}`));
  }
  return dir;
}

function writeAppZip(dir, info, mode = "xml") {
  const zip = expectedAssets(VERSION).find((asset) => asset.kind === "app-zip");
  const result = spawnSync("python3", ["-I", "-c", `
import json, plistlib, sys, zipfile
path, info, mode = sys.argv[1:]
fmt = plistlib.FMT_BINARY if mode == "binary" else plistlib.FMT_XML
data = plistlib.dumps(json.loads(info), fmt=fmt)
with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
    archive.writestr("Afterquill.app/Contents/Frameworks/Sparkle.framework/Resources/Info.plist", data)
    for _ in range({"missing": 0, "duplicate": 2}.get(mode, 1)):
        archive.writestr("Afterquill.app/Contents/Info.plist", b"invalid" if mode == "invalid" else data)
`, join(dir, zip.file), JSON.stringify(info), mode], { encoding: "utf8" });
  assert.equal(result.status, 0, result.error?.message ?? result.stderr);
}

function setupToolStubs(root) {
  const tools = join(root, "tools");
  mkdirSync(tools, { recursive: true });
  const sparkle = join(tools, "sparkle-sign-update.mjs");
  const tauri = join(tools, "tauri-stub.mjs");
  writeExecutable(sparkle, SPARKLE_STUB);
  writeExecutable(tauri, TAURI_STUB);
  return { sparkle, tauri };
}

function baseTestEnv(extra = {}) {
  return { ...process.env, ...extra };
}

function cliEnv(env) {
  const out = { ...env };
  delete out.NODE_TEST_CONTEXT;
  return out;
}

test("no-key configuration is a successful disabled/manual-fallback path", () => {
  const root = makeTempDir("no-keys");
  try {
    const dir = fixtureRelease(root);
    // Stale metadata from an earlier run must not survive an unsigned release.
    for (const file of UPDATE_METADATA_FILES) writeFileSync(join(dir, file), "stale");
    const result = generateUpdateMetadata({ dir, version: VERSION, tag: TAG, now: FIXED_NOW, env: {} });
    assert.deepEqual(result, { sparkle: false, tauri: false, metadata: [] });
    assert.deepEqual(updateMetadataFilesInDir(dir), []);

    const env = { ...process.env };
    for (const name of Object.values(ENV)) delete env[name];
    const cli = spawnSync(
      process.execPath,
      [
        join(SCRIPT_DIR, "generate-update-metadata.mjs"),
        "--dir",
        dir,
        "--version",
        VERSION,
        "--tag",
        TAG,
      ],
      { encoding: "utf8", env },
    );
    assert.equal(cli.status, 0, cli.stderr);
    assert.match(cli.stdout, /manual-download/);
    assert.deepEqual(updateMetadataFilesInDir(dir), []);

    const verify = spawnSync(
      process.execPath,
      [join(SCRIPT_DIR, "verify-update-metadata.mjs"), "--dir", dir, "--version", VERSION, "--tag", TAG],
      { encoding: "utf8", env },
    );
    assert.equal(verify.status, 0, verify.stderr);
    assert.match(verify.stdout, /manual\/unsigned/);
  } finally {
    rmSync(root, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test("half-configured, mismatched, and malformed signing keys fail safely", () => {
  const root = makeTempDir("bad-keys");
  try {
    const sparkleA = sparkleKeyPair();
    const sparkleB = sparkleKeyPair();
    const tauri = tauriKeyPair();
    assert.equal(resolveSigningConfig({}).sparkle, null);
    assert.equal(resolveSigningConfig({}).tauri, null);

    assert.throws(
      () => resolveSigningConfig({ [ENV.sparklePublicKey]: sparkleA.publicEnv }),
      /both be set or both be unset/,
    );
    assert.throws(
      () => resolveSigningConfig({ [ENV.tauriPrivateKey]: tauri.privateEnv }),
      /both be set or both be unset/,
    );
    assert.throws(
      () => resolveSigningConfig({ [ENV.tauriPrivateKeyPassword]: "password-only" }),
      /Tauri signing key pair is not configured/,
    );
    assert.throws(
      () =>
        resolveSigningConfig({
          [ENV.sparklePublicKey]: sparkleA.publicEnv,
          [ENV.sparklePrivateKey]: sparkleB.privateEnv,
        }),
      /does not match/,
    );
    assert.throws(
      () =>
        resolveSigningConfig({
          [ENV.tauriPublicKey]: tauri.publicEnv,
          [ENV.tauriPrivateKey]: "not-base64!",
        }),
      /not valid base64/,
    );
    assert.equal(parseSparklePublicKey(sparkleA.publicEnv).raw.length, 32);
    assert.equal(parseSparklePrivateKey(sparkleA.privateEnv, parseSparklePublicKey(sparkleA.publicEnv)).format, "seed");
    assert.equal(parseTauriPublicKey(tauri.publicEnv).publicKeyRaw.length, 32);

    const dir = fixtureRelease(root);
    const env = baseTestEnv({
      [ENV.sparklePublicKey]: sparkleB.publicEnv,
      [ENV.sparklePrivateKey]: sparkleA.privateEnv,
    });
    const cli = spawnSync(
      process.execPath,
      [
        join(SCRIPT_DIR, "generate-update-metadata.mjs"),
        "--dir",
        dir,
        "--version",
        VERSION,
        "--tag",
        TAG,
      ],
      { encoding: "utf8", env },
    );
    assert.equal(cli.status, 1);
    assert.match(cli.stderr, /does not match/);
    assert.ok(!cli.stderr.includes(sparkleA.privateEnv));
    assert.ok(!cli.stdout.includes(sparkleA.privateEnv));
    assert.deepEqual(updateMetadataFilesInDir(dir), []);
  } finally {
    rmSync(root, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test("partial key configuration fails closed before invoking any signing tool", () => {
  const root = makeTempDir("partial-keys");
  try {
    const dir = fixtureRelease(root);
    const sparkle = sparkleKeyPair();
    const tauri = tauriKeyPair();
    const partials = [
      { [ENV.sparklePublicKey]: sparkle.publicEnv },
      { [ENV.sparklePrivateKey]: sparkle.privateEnv },
      { [ENV.tauriPublicKey]: tauri.publicEnv },
      { [ENV.tauriPrivateKey]: tauri.privateEnv },
      { [ENV.tauriPrivateKeyPassword]: "wrong-only-password" },
    ];
    for (const partial of partials) {
      const env = baseTestEnv({
        ...partial,
        SPARKLE_SIGN_UPDATE: "/nonexistent/sparkle-sign-update",
        TAURI_CLI: "/nonexistent/tauri",
      });
      assert.throws(
        () => generateUpdateMetadata({ dir, version: VERSION, tag: TAG, env }),
        /both be set or both be unset|Tauri signing key pair is not configured/,
      );
      assert.deepEqual(updateMetadataFilesInDir(dir), []);
    }

    for (const [partial, secret] of [
      [{ [ENV.sparklePrivateKey]: sparkle.privateEnv }, sparkle.privateEnv],
      [{ [ENV.tauriPrivateKey]: tauri.privateEnv }, tauri.privateEnv],
      [{ [ENV.sparklePublicKey]: sparkle.publicEnv }, undefined],
      [{ [ENV.tauriPublicKey]: tauri.publicEnv }, undefined],
    ]) {
      const env = baseTestEnv({
        ...partial,
        SPARKLE_SIGN_UPDATE: "/nonexistent/sparkle-sign-update",
        TAURI_CLI: "/nonexistent/tauri",
      });
      const cli = spawnSync(
        process.execPath,
        [
          join(SCRIPT_DIR, "generate-update-metadata.mjs"),
          "--dir",
          dir,
          "--version",
          VERSION,
          "--tag",
          TAG,
        ],
        { encoding: "utf8", env: cliEnv(env) },
      );
      assert.equal(cli.status, 1);
      assert.match(cli.stderr, /both be set or both be unset/);
      if (secret) {
        assert.ok(!cli.stdout.includes(secret));
        assert.ok(!cli.stderr.includes(secret));
      }
      assert.deepEqual(updateMetadataFilesInDir(dir), []);
    }
  } finally {
    rmSync(root, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test("Sparkle rejects mismatched or unreadable packaged metadata before signing", { skip: process.platform === "win32" }, () => {
  const root = makeTempDir("bundle");
  try {
    const dir = fixtureRelease(root);
    const sparkle = sparkleKeyPair();
    const env = baseTestEnv({
      [ENV.sparklePublicKey]: sparkle.publicEnv,
      [ENV.sparklePrivateKey]: sparkle.privateEnv,
      SPARKLE_SIGN_UPDATE: "/nonexistent/sign_update",
    });
    const valid = { SUPublicEDKey: sparkle.publicEnv, CFBundleVersion: VERSION };
    for (const [info, mode, expected] of [
      [null, "not a ZIP", /Info\.plist/],
      [valid, "missing", /Info\.plist/],
      [valid, "duplicate", /Info\.plist/],
      [valid, "invalid", /Info\.plist/],
      [{ CFBundleVersion: VERSION }, "xml", /SUPublicEDKey/],
      [{ ...valid, SUPublicEDKey: sparkleKeyPair().publicEnv }, "binary", /SUPublicEDKey/],
      [{ SUPublicEDKey: sparkle.publicEnv }, "xml", /CFBundleVersion/],
      [{ ...valid, CFBundleVersion: "0.1.0" }, "binary", /CFBundleVersion/],
    ]) {
      if (info) writeAppZip(dir, info, mode);
      writeFileSync(join(dir, "appcast.xml"), "stale");
      assert.throws(() => generateUpdateMetadata({ dir, version: VERSION, tag: TAG, env }), expected);
      assert.deepEqual(updateMetadataFilesInDir(dir), []);
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("signed Sparkle appcast and Tauri latest.json generation, verification, and checksums", { skip: process.platform === "win32" }, async () => {
  const root = makeTempDir("signed");
  try {
    const dir = fixtureRelease(root);
    const tools = setupToolStubs(root);
    const sparkle = sparkleKeyPair();
    writeAppZip(dir, { SUPublicEDKey: sparkle.publicEnv, CFBundleVersion: VERSION });
    const tauri = tauriKeyPair();
    const password = "test-updater-password-not-for-release";
    const env = baseTestEnv({
      [ENV.sparklePublicKey]: sparkle.publicEnv,
      [ENV.sparklePrivateKey]: sparkle.privateEnv,
      [ENV.tauriPublicKey]: tauri.publicEnv,
      [ENV.tauriPrivateKey]: tauri.privateEnv,
      [ENV.tauriPrivateKeyPassword]: password,
      SPARKLE_SIGN_UPDATE: tools.sparkle,
      TAURI_CLI: tools.tauri,
      TEST_TAURI_SIGNING_SEED: tauri.seedEnv,
      TEST_TAURI_KEYNUM: tauri.keynumHex,
    });

    const notesBody = "## Afterquill v0.1.0-alpha.15\n\nPlain notes with <markup> & check `code`.\n";
    const notesPath = join(root, "notes-body.md");
    writeFileSync(notesPath, notesBody);
    const cli = spawnSync(
      process.execPath,
      [
        join(SCRIPT_DIR, "generate-update-metadata.mjs"),
        "--dir",
        dir,
        "--version",
        VERSION,
        "--tag",
        TAG,
        "--notes-file",
        notesPath,
      ],
      { encoding: "utf8", env: cliEnv(env) },
    );
    assert.equal(cli.status, 0, cli.stderr);
    for (const secret of [sparkle.privateEnv, tauri.privateEnv, tauri.seedEnv, password]) {
      assert.ok(!cli.stdout.includes(secret));
      assert.ok(!cli.stderr.includes(secret));
    }
    assert.deepEqual(updateMetadataFilesInDir(dir), ["appcast.xml", "latest.json"]);
    assert.ok(!existsSync(join(dir, "Afterquill_0.1.0-alpha.15_x64-setup.exe.sig")));

    const appcast = readFileSync(join(dir, "appcast.xml"), "utf8");
    assert.match(appcast, new RegExp(`<sparkle:version>${VERSION.replaceAll(".", "\\.")}</sparkle:version>`));
    assert.ok(appcast.includes(`https://github.com/${OFFICIAL_REPO}/releases/download/${TAG}/Afterquill_${VERSION}_aarch64.app.zip`));
    assert.ok(appcast.includes("sparkle:edSignature="));
    assert.ok(appcast.includes("<!-- sparkle-signatures:"));
    assert.ok(appcast.includes("<sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>"));
    assert.ok(appcast.includes("Plain notes with &lt;markup&gt; &amp; check"));
    assert.ok(!appcast.includes("Plain notes with <markup>"));

    const latest = JSON.parse(readFileSync(join(dir, "latest.json"), "utf8"));
    assert.equal(latest.version, VERSION);
    assert.equal(latest.notes, notesBody);
    assert.match(latest.pub_date, /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/);
    assert.deepEqual(Object.keys(latest.platforms).sort(), ["linux-x86_64", "windows-x86_64"]);
    assert.equal(
      latest.platforms["windows-x86_64"].url,
      `https://github.com/${OFFICIAL_REPO}/releases/download/${TAG}/Afterquill_${VERSION}_x64-setup.exe`,
    );
    assert.equal(
      latest.platforms["linux-x86_64"].url,
      `https://github.com/${OFFICIAL_REPO}/releases/download/${TAG}/Afterquill_${VERSION}_amd64.AppImage`,
    );
    for (const value of [appcast, JSON.stringify(latest)]) {
      for (const secret of [sparkle.privateEnv, tauri.privateEnv, password]) {
        assert.ok(!value.includes(secret));
      }
    }

    const verify = verifyUpdateMetadata({
      dir,
      version: VERSION,
      tag: TAG,
      env: {
        [ENV.sparklePublicKey]: sparkle.publicEnv,
        [ENV.tauriPublicKey]: tauri.publicEnv,
      },
    });
    assert.equal(verify.ok, true, verify.errors.join("\n"));
    assert.deepEqual(verify.verified, { sparkle: true, tauri: true });

    // Metadata is covered by SHA256SUMS.txt and the release verifier.
    const files = [...expectedAssets(VERSION).map((a) => a.file), ...updateMetadataFilesInDir(dir)];
    writeFileSync(join(dir, "SHA256SUMS.txt"), await buildChecksumFile(dir, files));
    const checked = await verifyReleaseDir(dir, VERSION);
    assert.equal(checked.ok, true, checked.errors.join("\n"));
    assert.equal(checked.assets.length, 5);
    assert.deepEqual(checked.metadata.map((m) => m.file), ["appcast.xml", "latest.json"]);

    // Tampered metadata is rejected by both checkers.
    writeFileSync(join(dir, "appcast.xml"), `${appcast}\n<!-- tampered -->\n`);
    const badChecksum = await verifyReleaseDir(dir, VERSION);
    assert.equal(badChecksum.ok, false);
    assert.ok(badChecksum.errors.some((e) => e.includes("checksum mismatch") && e.includes("appcast.xml")));
    const badSignature = verifyUpdateMetadata({
      dir,
      version: VERSION,
      tag: TAG,
      env: {
        [ENV.sparklePublicKey]: sparkle.publicEnv,
        [ENV.tauriPublicKey]: tauri.publicEnv,
      },
    });
    assert.equal(badSignature.ok, false);
    assert.ok(badSignature.errors.some((e) => e.includes("appcast.xml")));
  } finally {
    rmSync(root, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test("configured signing failures redact secrets and leave no metadata or signature files", { skip: process.platform === "win32" }, () => {
  const root = makeTempDir("sign-fail");
  try {
    const dir = fixtureRelease(root);
    const tools = setupToolStubs(root);
    const sparkle = sparkleKeyPair();
    writeAppZip(dir, { SUPublicEDKey: sparkle.publicEnv, CFBundleVersion: VERSION });
    const tauri = tauriKeyPair();
    const otherTauri = tauriKeyPair("1112131415161718");
    const password = "super-secret-password-value";

    // Sparkle tool failure that echoes the private key must be redacted.
    const sparkleEnv = baseTestEnv({
      [ENV.sparklePublicKey]: sparkle.publicEnv,
      [ENV.sparklePrivateKey]: sparkle.privateEnv,
      SPARKLE_SIGN_UPDATE: tools.sparkle,
      SPARKLE_STUB_FAIL: "1",
    });
    assert.throws(
      () => generateUpdateMetadata({ dir, version: VERSION, tag: TAG, env: sparkleEnv }),
      (error) => {
        assert.match(error.message, /\[redacted\]/);
        assert.ok(!error.message.includes(sparkle.privateEnv));
        return true;
      },
    );
    assert.deepEqual(updateMetadataFilesInDir(dir), []);

    // Tauri key mismatch: private key signs with a different key id than the configured public key.
    const mismatchEnv = baseTestEnv({
      [ENV.tauriPublicKey]: tauri.publicEnv,
      [ENV.tauriPrivateKey]: tauri.privateEnv,
      [ENV.tauriPrivateKeyPassword]: password,
      TAURI_CLI: tools.tauri,
      TEST_TAURI_SIGNING_SEED: otherTauri.seedEnv,
      TEST_TAURI_KEYNUM: otherTauri.keynumHex,
    });
    assert.throws(
      () => generateUpdateMetadata({ dir, version: VERSION, tag: TAG, env: mismatchEnv }),
      (error) => {
        assert.ok(!error.message.includes(tauri.privateEnv));
        assert.ok(!error.message.includes(password));
        assert.match(error.message, /key id|does not match|does not verify/);
        return true;
      },
    );
    assert.deepEqual(updateMetadataFilesInDir(dir), []);
    assert.ok(!existsSync(join(dir, `Afterquill_${VERSION}_x64-setup.exe.sig`)));
    assert.ok(!existsSync(join(dir, `Afterquill_${VERSION}_amd64.AppImage.sig`)));

    // Tool failure that echoes both key and password is redacted.
    const toolFailEnv = baseTestEnv({
      [ENV.tauriPublicKey]: tauri.publicEnv,
      [ENV.tauriPrivateKey]: tauri.privateEnv,
      [ENV.tauriPrivateKeyPassword]: password,
      TAURI_CLI: tools.tauri,
      TEST_TAURI_SIGNING_SEED: tauri.seedEnv,
      TEST_TAURI_KEYNUM: tauri.keynumHex,
      TAURI_STUB_FAIL: "1",
    });
    const cli = spawnSync(
      process.execPath,
      [
        join(SCRIPT_DIR, "generate-update-metadata.mjs"),
        "--dir",
        dir,
        "--version",
        VERSION,
        "--tag",
        TAG,
      ],
      { encoding: "utf8", env: cliEnv(toolFailEnv) },
    );
    assert.equal(cli.status, 1);
    assert.match(cli.stderr, /\[redacted\]/);
    assert.ok(!cli.stderr.includes(tauri.privateEnv));
    assert.ok(!cli.stderr.includes(password));
    assert.ok(!cli.stdout.includes(tauri.privateEnv));
    assert.ok(!existsSync(join(dir, `Afterquill_${VERSION}_x64-setup.exe.sig`)));
    assert.deepEqual(updateMetadataFilesInDir(dir), []);

    assert.equal(redactSecrets("a secret-b b", ["secret-b"]), "a [redacted] b");
  } finally {
    rmSync(root, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test("release workflow keeps keys out of build jobs and injects public vars at package steps", () => {
  const workflow = readFileSync(join(REPO_ROOT, ".github/workflows/release.yml"), "utf8").replace(/\r\n/g, "\n");
  const section = (start, end) => {
    const from = workflow.indexOf(`\n${start}\n`);
    assert.ok(from >= 0, `missing workflow marker ${start}`);
    const to = end ? workflow.indexOf(`\n${end}\n`, from + 1) : workflow.length;
    if (end) assert.ok(to > from, `missing workflow end marker ${end}`);
    return workflow.slice(from + 1, to > 0 ? to : workflow.length);
  };
  const macos = section("  build-macos:", "  build-linux:");
  const linux = section("  build-linux:", "  build-windows:");
  const windows = section("  build-windows:", "  sign-windows:");
  const signWindows = section("  sign-windows:", "  publish:");
  const publish = section("  publish:");

  assert.match(macos, /AFTERQUILL_SPARKLE_PUBLIC_KEY: \$\{\{ vars\.AFTERQUILL_SPARKLE_PUBLIC_KEY \}\}/);
  assert.ok(macos.includes("Build ad-hoc signed Afterquill.app"));
  assert.match(linux, /AFTERQUILL_TAURI_PUBLIC_KEY: \$\{\{ vars\.AFTERQUILL_TAURI_PUBLIC_KEY \}\}/);
  assert.ok(linux.includes("Package Linux AppImage and .deb"));
  assert.match(windows, /AFTERQUILL_TAURI_PUBLIC_KEY: \$\{\{ vars\.AFTERQUILL_TAURI_PUBLIC_KEY \}\}/);
  assert.ok(windows.includes("Package Windows NSIS installer"));
  for (const [name, block] of [["macos", macos], ["linux", linux], ["windows", windows]]) {
    assert.ok(!block.includes("secrets.AFTERQUILL_"), `${name} build job must not receive signing secrets`);
    assert.ok(!/\bsecrets\./.test(block), `${name} build job must not receive repository secrets`);
  }

  assert.ok(publish.includes("if: ${{ needs.meta.outputs.publish == 'true' }}"));
  assert.match(
    publish,
    /\n    runs-on: \$\{\{ vars\.AFTERQUILL_SPARKLE_PUBLIC_KEY != '' && 'macos-26' \|\| 'ubuntu-latest' \}\}/,
  );
  assert.match(
    publish,
    /cache: \$\{\{ vars\.AFTERQUILL_TAURI_PUBLIC_KEY != '' && 'npm' \|\| '' \}\}/,
  );
  assert.match(
    publish,
    /- name: Install pinned Tauri signing CLI\n\s+if: \$\{\{ vars\.AFTERQUILL_TAURI_PUBLIC_KEY != '' \}\}\n\s+run: npm ci --ignore-scripts/,
  );
  assert.ok(!/\bnpm ci(?! --ignore-scripts)/.test(publish), "publish must not run lifecycle scripts for signing");
  assert.match(
    publish,
    /- name: Install pinned Sparkle sign_update\n\s+if: \$\{\{ vars\.AFTERQUILL_SPARKLE_PUBLIC_KEY != '' \}\}/,
  );
  assert.ok(publish.includes('tar -xf "$archive" -C "$tools_dir" ./bin/sign_update'));
  assert.ok(publish.includes('test -f "$tools_dir/bin/sign_update"'));
  assert.ok(publish.includes('test -x "$tools_dir/bin/sign_update"'));
  const signingStart = publish.indexOf("- name: Generate signed update metadata");
  assert.ok(signingStart >= 0);
  const signingEnd = publish.indexOf("\n      - name:", signingStart + 1);
  const signingStep = publish.slice(signingStart, signingEnd > 0 ? signingEnd : undefined);
  assert.ok(!/\n\s+if:/.test(signingStep), "metadata signing step must run so partial key configs fail closed");
  assert.match(publish, /AFTERQUILL_SPARKLE_PRIVATE_KEY: \$\{\{ secrets\.AFTERQUILL_SPARKLE_PRIVATE_KEY \}\}/);
  assert.match(publish, /AFTERQUILL_TAURI_PRIVATE_KEY: \$\{\{ secrets\.AFTERQUILL_TAURI_PRIVATE_KEY \}\}/);
  assert.match(publish, /AFTERQUILL_TAURI_PRIVATE_KEY_PASSWORD: \$\{\{ secrets\.AFTERQUILL_TAURI_PRIVATE_KEY_PASSWORD \}\}/);
  assert.ok(publish.includes("Generate signed update metadata"));
  assert.ok(publish.includes("node scripts/generate-update-metadata.mjs"));
  assert.ok(publish.includes('version="2.11.1"'));
  assert.ok(publish.includes("d1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98"));
  assert.ok(publish.includes("--write-checksums"));
  assert.ok(publish.includes("node scripts/verify-release.mjs"));
  assert.ok(publish.includes("node scripts/verify-update-metadata.mjs"));
  assert.ok(
    publish.indexOf("Generate signed update metadata") < publish.indexOf("--write-checksums"),
    "metadata must be signed before checksums are written",
  );
  assert.ok(
    publish.indexOf("--write-checksums") < publish.indexOf("node scripts/verify-update-metadata.mjs"),
    "metadata verification must follow checksum verification",
  );
  assert.ok(!publish.includes("set -x"));
  assert.ok(windows.includes("id: upload-windows"));
  assert.ok(windows.includes("artifact-id: ${{ steps.upload-windows.outputs.artifact-id }}"));
  // SignPath Windows signing is tag-only, fails closed on partial config, and never gets updater keys.
  assert.ok(signWindows.includes("if: ${{ needs.meta.outputs.publish == 'true' }}"));
  assert.ok(signWindows.includes("signpath/github-action-submit-signing-request@ced31329c0317e779dad2eec2a7c3bb46ea1343e # v1"));
  assert.ok(signWindows.includes("scripts/verify-windows-signing.ps1"));
  assert.ok(!signWindows.includes("secrets.AFTERQUILL_"), "sign-windows must not receive updater secrets");
  assert.doesNotMatch(signWindows, /id-token:\s*write/, "sign-windows must not request an OIDC token");
  assert.match(signWindows, /permissions:\n\s+contents: read\n\s+actions: read/);
  assert.ok(signWindows.includes("enabled=false"));
  assert.ok(signWindows.includes("enabled=true"));
  assert.ok(signWindows.includes("signed: ${{ steps.check.outputs.enabled }}"));
  for (const input of [
    "api-token: ${{ secrets.SIGNPATH_API_TOKEN }}",
    "organization-id: ${{ vars.SIGNPATH_ORGANIZATION_ID }}",
    "project-slug: ${{ vars.SIGNPATH_PROJECT_SLUG }}",
    "signing-policy-slug: ${{ vars.SIGNPATH_SIGNING_POLICY_SLUG }}",
    "artifact-configuration-slug: ${{ vars.SIGNPATH_ARTIFACT_CONFIGURATION_SLUG }}",
    "github-artifact-id: ${{ needs.build-windows.outputs.artifact-id }}",
    "wait-for-completion: true",
    "wait-for-completion-timeout-in-seconds: 1800",
    "output-artifact-directory: signed-windows",
  ]) {
    assert.ok(signWindows.includes(input), `sign-windows missing SignPath input: ${input}`);
  }
  assert.equal((workflow.match(/\$\{\{\s*secrets\.SIGNPATH_API_TOKEN\b/g) ?? []).length, 2);
  assert.ok(
    ![macos, linux, windows, publish].join("\n").includes("SIGNPATH"),
    "SignPath settings must be scoped to sign-windows",
  );
  assert.ok(
    signWindows.indexOf("Validate SignPath configuration") < signWindows.indexOf("signpath/github-action-submit-signing-request"),
    "SignPath config validation must run before submission",
  );
  assert.ok(
    signWindows.indexOf("signpath/github-action-submit-signing-request") < signWindows.indexOf("scripts/verify-windows-signing.ps1"),
    "signature verification must follow SignPath submission",
  );
  // Publish consumes the signed installer only for explicit signed == 'true' and unsigned only for 'false'.
  assert.ok(publish.includes("needs: [meta, build-macos, build-linux, build-windows, sign-windows]"));
  assert.ok(publish.includes("Validate Windows signing output"));
  assert.ok(publish.includes("if: ${{ needs.sign-windows.outputs.signed == 'true' }}"));
  assert.ok(publish.includes("if: ${{ needs.sign-windows.outputs.signed == 'false' }}"));
  assert.ok(!publish.includes("needs.sign-windows.outputs.signed != 'true'"));
  assert.ok(publish.includes("name: windows-x64-signed"));
  assert.ok(publish.includes("name: windows-x64-assets"));
  // Keyless Sigstore & GitHub build provenance permissions are scoped strictly to publish.
  assert.match(publish, /id-token: write/);
  assert.match(publish, /attestations: write/);
  assert.ok(publish.includes("sigstore/cosign-installer@398d4b0eeef1380460a10c8013a76f728fb906ac # v3"));
  assert.ok(publish.includes("cosign sign-blob"));
  assert.ok(publish.includes("cosign verify-blob"));
  assert.ok(publish.includes("https://token.actions.githubusercontent.com"));
  assert.ok(publish.includes('--certificate-identity "$cert_identity"'));
  assert.ok(!publish.includes("--certificate-identity-regexp"));
  assert.ok(publish.includes("actions/attest-build-provenance@e8998f949152b193b063cb0ec769d69d929409be # v2"));
  assert.ok(publish.includes("subject-path: 'release/*'"));
  assert.ok(
    publish.indexOf("Generate signed update metadata") < publish.indexOf("Sign and verify Linux and Windows installers"),
    "Sigstore signing must run after metadata generation",
  );
  assert.ok(
    publish.indexOf("Sign and verify Linux and Windows installers") < publish.indexOf("--write-checksums"),
    "Sigstore bundles must exist before checksums are written",
  );
  assert.ok(
    publish.indexOf("cosign verify-blob") < publish.indexOf("--write-checksums"),
    "Sigstore bundles must be verified before checksums are written",
  );
  assert.ok(
    publish.indexOf("--write-checksums") < publish.indexOf("actions/attest-build-provenance@"),
    "build provenance attestations must cover final verified checksums and artifacts",
  );
  assert.ok(
    publish.indexOf("node scripts/verify-update-metadata.mjs") < publish.indexOf("actions/attest-build-provenance@"),
    "build provenance attestations must follow update metadata verification",
  );
  assert.ok(
    publish.indexOf("actions/attest-build-provenance@") < publish.indexOf("gh release create"),
    "build provenance attestations must run before publishing",
  );
  // No secret values or literal key material are embedded in the workflow.
  // Strip pinned 40-hex commit SHAs and 64-hex SHA-256 digests so base64 checks stay strict.
  const withoutDigests = workflow
    .replace(/[ \t]+#.*$/gm, "")
    .replace(/\b[0-9a-f]{64}\b/g, "")
    .replace(/\b[0-9a-f]{40}\b/g, "");
  assert.ok(!/\b[A-Za-z0-9+/]{40,}={0,2}\b/.test(withoutDigests));
  assert.equal((workflow.match(/secrets\.AFTERQUILL_SPARKLE_PRIVATE_KEY/g) ?? []).length, 1);
  assert.equal((workflow.match(/secrets\.AFTERQUILL_TAURI_PRIVATE_KEY(?!_PASSWORD)/g) ?? []).length, 1);
  assert.equal((workflow.match(/secrets\.AFTERQUILL_TAURI_PRIVATE_KEY_PASSWORD/g) ?? []).length, 1);
});

test("SignPath validation shell handles empty, subject-only, whitespace, partial, and complete configs", { skip: process.platform === "win32" }, () => {
  const workflow = readFileSync(join(REPO_ROOT, ".github/workflows/release.yml"), "utf8").replace(/\r\n/g, "\n");
  const match = /- name: Validate SignPath configuration[\s\S]*?run: \|\n([\s\S]*?)\n\n/.exec(workflow);
  assert.ok(match, "missing Validate SignPath configuration run block");
  const script = match[1].replace(/^ {10}/gm, "");

  const runCase = (overrides = {}) => {
    const outDir = makeTempDir("signpath-check");
    try {
      const githubOutput = join(outDir, "github_output");
      writeFileSync(githubOutput, "");
      const env = {
        PATH: process.env.PATH,
        GITHUB_OUTPUT: githubOutput,
        RAW_ORG: "",
        RAW_PROJECT: "",
        RAW_POLICY: "",
        RAW_ARTIFACT_CFG: "",
        RAW_EXPECTED_SUBJECT: "",
        RAW_TOKEN: "",
        ...overrides,
      };
      const res = spawnSync("bash", ["-c", script], { encoding: "utf8", env });
      return { status: res.status, output: readFileSync(githubOutput, "utf8"), stdout: res.stdout, stderr: res.stderr };
    } finally {
      rmSync(outDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
    }
  };

  // All empty -> disabled cleanly.
  const none = runCase();
  assert.equal(none.status, 0, none.stdout + none.stderr);
  assert.equal(none.output.trim(), "enabled=false");

  // Optional subject alone -> fail closed.
  const subjectOnly = runCase({ RAW_EXPECTED_SUBJECT: "SignPath Foundation" });
  assert.equal(subjectOnly.status, 1);
  assert.match(subjectOnly.stdout + subjectOnly.stderr, /Partial SignPath configuration/);

  // Whitespace-only required or optional field -> fail closed.
  const allSet = {
    RAW_ORG: "org-id",
    RAW_PROJECT: "afterquill",
    RAW_POLICY: "release-signing",
    RAW_ARTIFACT_CFG: "nsis",
    RAW_TOKEN: "tok",
  };
  for (const key of ["RAW_ORG", "RAW_PROJECT", "RAW_POLICY", "RAW_ARTIFACT_CFG", "RAW_TOKEN", "RAW_EXPECTED_SUBJECT"]) {
    const ws = runCase({ ...allSet, [key]: "   " });
    assert.equal(ws.status, 1, `expected failure for whitespace-only ${key}`);
    assert.match(ws.stdout + ws.stderr, /whitespace-only/);
  }

  // Missing one required setting -> fail closed.
  for (const key of ["RAW_ORG", "RAW_PROJECT", "RAW_POLICY", "RAW_ARTIFACT_CFG", "RAW_TOKEN"]) {
    const partial = runCase({ ...allSet, [key]: "" });
    assert.equal(partial.status, 1, `expected failure when ${key} is empty`);
    assert.match(partial.stdout + partial.stderr, /Partial SignPath configuration/);
  }

  // All 5 required (with and without optional subject) -> enabled.
  const enabled = runCase(allSet);
  assert.equal(enabled.status, 0, enabled.stdout + enabled.stderr);
  assert.equal(enabled.output.trim(), "enabled=true");

  const enabledWithSubject = runCase({ ...allSet, RAW_EXPECTED_SUBJECT: "SignPath Foundation" });
  assert.equal(enabledWithSubject.status, 0, enabledWithSubject.stdout + enabledWithSubject.stderr);
  assert.equal(enabledWithSubject.output.trim(), "enabled=true");
});

test("publish validates sign-windows output strictly", { skip: process.platform === "win32" }, () => {
  const workflow = readFileSync(join(REPO_ROOT, ".github/workflows/release.yml"), "utf8").replace(/\r\n/g, "\n");
  const match = /- name: Validate Windows signing output[\s\S]*?run: \|\n([\s\S]*?)\n\n/.exec(workflow);
  assert.ok(match, "missing Validate Windows signing output run block");
  const script = match[1].replace(/^ {10}/gm, "");
  for (const valid of ["true", "false"]) {
    const res = spawnSync("bash", ["-c", script], { encoding: "utf8", env: { PATH: process.env.PATH, WINDOWS_SIGNED: valid } });
    assert.equal(res.status, 0, res.stdout + res.stderr);
  }
  for (const invalid of ["", "yes", "TRUE", "skipped"]) {
    const res = spawnSync("bash", ["-c", script], { encoding: "utf8", env: { PATH: process.env.PATH, WINDOWS_SIGNED: invalid } });
    assert.equal(res.status, 1, `expected failure for WINDOWS_SIGNED=${JSON.stringify(invalid)}`);
  }
});

test("Windows signing verification script validates status, signer subject, and timestamp", () => {
  const script = readFileSync(join(REPO_ROOT, "scripts/verify-windows-signing.ps1"), "utf8");
  assert.match(script, /Get-AuthenticodeSignature/);
  assert.match(script, /Status -ne "Valid"/);
  assert.match(script, /SignerCertificate/);
  assert.match(script, /ExpectedSubject/);
  assert.match(script, /TimeStamperCertificate/);
  assert.match(script, /exit 1/);
});

test("SignPath artifact configuration only targets the outer NSIS installer", () => {
  const xml = readFileSync(join(REPO_ROOT, ".signpath/artifact-configuration.xml"), "utf8");
  const withoutComments = xml.replace(/<!--[\s\S]*?-->/g, "");
  assert.match(withoutComments, /<artifact-configuration xmlns="http:\/\/signpath\.io\/artifact-configuration\/v1">/);
  assert.match(withoutComments, /<zip-file>/);
  assert.match(withoutComments, /<pe-file path="Afterquill_\*_x64-setup\.exe">/);
  assert.match(withoutComments, /<authenticode-sign\/>/);
  for (const worker of ["whisper-cli.exe", "llama-completion.exe", "hewn-whisper-helper.exe"]) {
    assert.ok(!withoutComments.includes(worker), `SignPath config must not target bundled worker ${worker}`);
  }
});

test("workflow verifies metadata without exposing secrets to the build steps", () => {
  const ci = readFileSync(join(REPO_ROOT, ".github/workflows/ci.yml"), "utf8");
  assert.ok(ci.includes("verify-release.test.mjs"));
  assert.ok(ci.includes("update-release.test.mjs"));
  assert.ok(!ci.includes("AFTERQUILL_SPARKLE_PRIVATE_KEY"));
  assert.ok(!ci.includes("AFTERQUILL_TAURI_PRIVATE_KEY"));
});
