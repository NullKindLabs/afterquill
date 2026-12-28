// Signed update metadata for Afterquill releases.
//
// macOS uses Sparkle 2 EdDSA keys and Sparkle's `sign_update` tool to sign the
// existing app ZIP and the generated appcast.xml feed. Windows and Linux use
// Tauri v2 updater keys and the official `tauri signer sign` command to sign
// the existing NSIS installer and AppImage, then write the standard latest.json
// manifest. No key material is written to disk or logged.
import { spawnSync } from "node:child_process";
import {
  createHash,
  createPrivateKey,
  createPublicKey,
  timingSafeEqual,
  verify as cryptoVerify,
} from "node:crypto";
import {
  existsSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { expectedAssets, UPDATE_METADATA_FILES } from "./release-contract.mjs";

export const OFFICIAL_REPO = "NullKindLabs/afterquill";
export const SPARKLE_TOOL_VERSION = "2.11.1";
export const SPARKLE_TOOL_SHA256 = "d1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98";
export const TAURI_CLI_VERSION = "2.13.1";

export const ENV = Object.freeze({
  sparklePublicKey: "AFTERQUILL_SPARKLE_PUBLIC_KEY",
  sparklePrivateKey: "AFTERQUILL_SPARKLE_PRIVATE_KEY",
  tauriPublicKey: "AFTERQUILL_TAURI_PUBLIC_KEY",
  tauriPrivateKey: "AFTERQUILL_TAURI_PRIVATE_KEY",
  tauriPrivateKeyPassword: "AFTERQUILL_TAURI_PRIVATE_KEY_PASSWORD",
});

const PKCS8_ED25519_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");
const SPKI_ED25519_PREFIX = Buffer.from("302a300506032b6570032100", "hex");
const SEMVER_RE = /^[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?$/;

export class SigningConfigError extends Error {
  constructor(message) {
    super(message);
    this.name = "SigningConfigError";
  }
}

function configuredText(value) {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed === "" ? undefined : trimmed;
}

function rawSecretList(env) {
  return [
    env[ENV.sparklePrivateKey],
    env[ENV.tauriPrivateKey],
    env[ENV.tauriPrivateKeyPassword],
  ].filter((value) => typeof value === "string" && value !== "");
}

export function redactSecrets(text, secrets) {
  let out = String(text ?? "");
  for (const secret of secrets ?? []) {
    if (typeof secret !== "string" || secret === "") continue;
    for (const variant of new Set([secret, secret.trim()])) {
      if (!variant) continue;
      out = out.split(variant).join("[redacted]");
    }
  }
  if (out.length > 4000) out = `${out.slice(0, 4000)}…`;
  return out;
}

function decodeBase64Strict(value, label) {
  if (typeof value !== "string") {
    throw new SigningConfigError(`${label} is missing or not text`);
  }
  const compact = value.trim();
  if (
    compact === "" ||
    !/^[A-Za-z0-9+/]+={0,2}$/.test(compact) ||
    compact.length % 4 === 1 ||
    compact.slice(0, -2).includes("=")
  ) {
    throw new SigningConfigError(`${label} is not valid base64`);
  }
  const padded = compact + "=".repeat((4 - (compact.length % 4)) % 4);
  const decoded = Buffer.from(padded, "base64");
  if (
    decoded.length === 0 ||
    decoded.toString("base64").replace(/=+$/, "") !== compact.replace(/=+$/, "")
  ) {
    throw new SigningConfigError(`${label} is not valid base64`);
  }
  return decoded;
}

function ed25519PrivateKeyFromSeed(seed) {
  return createPrivateKey({
    key: Buffer.concat([PKCS8_ED25519_PREFIX, seed]),
    format: "der",
    type: "pkcs8",
  });
}

function ed25519PublicKeyFromRaw(raw) {
  return createPublicKey({
    key: Buffer.concat([SPKI_ED25519_PREFIX, raw]),
    format: "der",
    type: "spki",
  });
}

function deriveEd25519PublicKey(seed) {
  const spki = createPublicKey(ed25519PrivateKeyFromSeed(seed)).export({
    format: "der",
    type: "spki",
  });
  return Buffer.from(spki.subarray(spki.length - 32));
}

export function parseSparklePublicKey(value) {
  const raw = decodeBase64Strict(value, ENV.sparklePublicKey);
  if (raw.length !== 32) {
    throw new SigningConfigError(`${ENV.sparklePublicKey} must decode to a 32-byte Ed25519 public key`);
  }
  return { raw, base64: raw.toString("base64") };
}

export function parseSparklePrivateKey(value, publicKey) {
  const raw = decodeBase64Strict(value, ENV.sparklePrivateKey);
  let derivedPublic;
  let format;
  if (raw.length === 32) {
    derivedPublic = deriveEd25519PublicKey(raw);
    format = "seed";
  } else if (raw.length === 96) {
    // Sparkle's legacy key file is 64-byte private key material + 32-byte public key.
    derivedPublic = raw.subarray(64);
    format = "legacy";
  } else {
    throw new SigningConfigError(
      `${ENV.sparklePrivateKey} must be a 32-byte Sparkle seed or a 96-byte legacy key`,
    );
  }
  if (!timingSafeEqual(derivedPublic, publicKey.raw)) {
    throw new SigningConfigError(
      `${ENV.sparklePrivateKey} does not match ${ENV.sparklePublicKey}`,
    );
  }
  return { raw, base64: raw.toString("base64"), format };
}

export function parseTauriPublicKey(value) {
  const boxRaw = decodeBase64Strict(value, ENV.tauriPublicKey);
  const text = boxRaw.toString("utf8").replace(/\r\n/g, "\n");
  const lines = text.replace(/\n+$/, "").split("\n");
  if (lines.length < 2 || !lines[0].startsWith("untrusted comment: ")) {
    throw new SigningConfigError(`${ENV.tauriPublicKey} is not a Tauri updater public key (minisign public key box)`);
  }
  const raw = decodeBase64Strict(lines[1], ENV.tauriPublicKey);
  if (raw.length !== 42) {
    throw new SigningConfigError(`${ENV.tauriPublicKey} must decode to an Ed25519 minisign public key`);
  }
  const algorithm = raw.subarray(0, 2).toString("latin1");
  if (algorithm !== "Ed") {
    throw new SigningConfigError(`${ENV.tauriPublicKey} uses an unsupported public key algorithm`);
  }
  return {
    boxBase64: boxRaw.toString("base64"),
    keynum: Buffer.from(raw.subarray(2, 10)),
    publicKeyRaw: Buffer.from(raw.subarray(10)),
    raw,
  };
}

export function parseTauriPrivateKey(value) {
  const boxRaw = decodeBase64Strict(value, `${ENV.tauriPrivateKey}`);
  const text = boxRaw.toString("utf8").replace(/\r\n/g, "\n");
  const lines = text.replace(/\n+$/, "").split("\n");
  if (lines.length < 2 || !lines[0].startsWith("untrusted comment: ")) {
    throw new SigningConfigError(`${ENV.tauriPrivateKey} is not a Tauri updater private key (minisign secret key box)`);
  }
  const raw = decodeBase64Strict(lines[1], ENV.tauriPrivateKey);
  if (raw.length !== 158) {
    throw new SigningConfigError(`${ENV.tauriPrivateKey} has an invalid Tauri secret key length`);
  }
  const sigAlg = raw.subarray(0, 2).toString("latin1");
  const kdfAlg = raw.subarray(2, 4).toString("latin1");
  const chkAlg = raw.subarray(4, 6).toString("latin1");
  if (sigAlg !== "Ed" || chkAlg !== "B2" || (kdfAlg !== "Sc" && kdfAlg !== "\0\0")) {
    throw new SigningConfigError(`${ENV.tauriPrivateKey} is not a supported Tauri Ed25519 secret key`);
  }
  return { boxBase64: boxRaw.toString("base64"), raw };
}

/**
 * Validate the signing configuration without ever including key values in an
 * error. A platform with both keys absent is intentionally disabled. Any
 * half-configured or mismatched platform fails closed.
 */
export function resolveSigningConfig(env = process.env) {
  const sparklePublicText = configuredText(env[ENV.sparklePublicKey]);
  const sparklePrivateText = configuredText(env[ENV.sparklePrivateKey]);
  const tauriPublicText = configuredText(env[ENV.tauriPublicKey]);
  const tauriPrivateText = configuredText(env[ENV.tauriPrivateKey]);
  const rawPassword = env[ENV.tauriPrivateKeyPassword];
  const passwordPresent = typeof rawPassword === "string" && rawPassword !== "";

  if (Boolean(sparklePublicText) !== Boolean(sparklePrivateText)) {
    throw new SigningConfigError(
      `${ENV.sparklePublicKey} and ${ENV.sparklePrivateKey} must both be set or both be unset`,
    );
  }
  if (Boolean(tauriPublicText) !== Boolean(tauriPrivateText)) {
    throw new SigningConfigError(
      `${ENV.tauriPublicKey} and ${ENV.tauriPrivateKey} must both be set or both be unset`,
    );
  }
  if (passwordPresent && !tauriPrivateText) {
    throw new SigningConfigError(
      `${ENV.tauriPrivateKeyPassword} is set but the Tauri signing key pair is not configured`,
    );
  }

  const config = { sparkle: null, tauri: null, secrets: rawSecretList(env) };
  if (sparklePublicText) {
    const publicKey = parseSparklePublicKey(sparklePublicText);
    const privateKey = parseSparklePrivateKey(sparklePrivateText, publicKey);
    config.sparkle = { publicKey, privateKey };
  }
  if (tauriPublicText) {
    const publicKey = parseTauriPublicKey(tauriPublicText);
    const privateKey = parseTauriPrivateKey(tauriPrivateText);
    config.tauri = {
      publicKey,
      privateKey,
      password: passwordPresent ? rawPassword : undefined,
    };
  }
  return config;
}

function cleanChildEnv(env, extra = {}) {
  const child = { ...env };
  for (const name of [
    ENV.sparklePublicKey,
    ENV.sparklePrivateKey,
    ENV.tauriPublicKey,
    ENV.tauriPrivateKey,
    ENV.tauriPrivateKeyPassword,
    "TAURI_SIGNING_PRIVATE_KEY",
    "TAURI_SIGNING_PRIVATE_KEY_PATH",
    "TAURI_SIGNING_PRIVATE_KEY_PASSWORD",
  ]) {
    delete child[name];
  }
  for (const [key, value] of Object.entries(extra)) {
    if (value === undefined) delete child[key];
    else child[key] = value;
  }
  return child;
}

function runTool(command, args, options) {
  const result = spawnSync(command, args, {
    encoding: "utf8",
    maxBuffer: 4 * 1024 * 1024,
    ...options,
  });
  if (result.error) {
    throw new Error(`could not run ${basename(command)}: ${result.error.code ?? result.error.message}`);
  }
  if (result.status !== 0) {
    const detail = `${result.stderr ?? ""}\n${result.stdout ?? ""}`.trim();
    throw new Error(
      `${basename(command)} exited with status ${result.status}${detail ? `: ${detail}` : ""}`,
    );
  }
  return result;
}

function sanitizedToolError(error, secrets) {
  return redactSecrets(error?.message ?? String(error), secrets);
}

function parseSparkleAttributes(output) {
  const match = /sparkle:edSignature="([A-Za-z0-9+/=]+)"\s+length="(\d+)"/.exec(output);
  if (!match) {
    throw new Error("Sparkle sign_update did not return sparkle:edSignature and length attributes");
  }
  const signature = decodeBase64Strict(match[1], "Sparkle signature");
  if (signature.length !== 64) throw new Error("Sparkle sign_update returned an invalid signature length");
  return { signature: match[1], length: Number(match[2]) };
}

// Read only the main bundle's plist. Nested Sparkle helpers have their own
// Info.plists. Python's standard library handles both XML and binary plists.
function verifySparkleBundle(zipPath, publicKey, version, env) {
  const inspect = `
import json, plistlib, stat, sys, zipfile

class UniqueDict(dict):
    def __setitem__(self, key, value):
        if key in self:
            raise ValueError("duplicate plist key")
        super().__setitem__(key, value)

path = "Afterquill.app/Contents/Info.plist"
with zipfile.ZipFile(sys.argv[1]) as archive:
    entries = [e for e in archive.infolist() if e.filename.casefold() == path.casefold()]
    if len(entries) != 1 or entries[0].orig_filename != path:
        raise ValueError("missing or ambiguous bundle plist")
    entry = entries[0]
    if stat.S_IFMT(entry.external_attr >> 16) not in (0, stat.S_IFREG) or entry.file_size > 1024 * 1024:
        raise ValueError("invalid bundle plist entry")
    info = plistlib.loads(archive.read(entry), dict_type=UniqueDict)
    print(json.dumps([info.get("SUPublicEDKey"), info.get("CFBundleVersion")]))
`;
  let embeddedKey, embeddedVersion;
  try {
    const result = runTool("python3", ["-I", "-c", inspect, zipPath], { env: cleanChildEnv(env) });
    [embeddedKey, embeddedVersion] = JSON.parse(result.stdout);
  } catch (error) {
    if (error.message.startsWith("could not run python3")) throw error;
    throw new Error("Sparkle ZIP must contain one valid Afterquill.app/Contents/Info.plist");
  }
  if (embeddedKey !== publicKey.base64) {
    throw new Error("Sparkle ZIP SUPublicEDKey is missing or does not match the configured public key");
  }
  if (embeddedVersion !== version) {
    throw new Error("Sparkle ZIP CFBundleVersion is missing or does not match the release version");
  }
}

function sparkleSign(toolPath, privateKey, targetPath, env, secrets, expectAttributes) {
  try {
    const result = runTool(
      toolPath,
      ["--ed-key-file", "-", targetPath],
      {
        input: `${privateKey}\n`,
        env: cleanChildEnv(env),
      },
    );
    if (expectAttributes) return parseSparkleAttributes(result.stdout);
    return result.stdout;
  } catch (error) {
    throw new Error(sanitizedToolError(error, secrets));
  }
}

function verifyEd25519(data, signatureBase64, publicKeyRaw, label) {
  const signature = decodeBase64Strict(signatureBase64, `${label} signature`);
  if (signature.length !== 64) throw new Error(`${label} signature has an invalid length`);
  const ok = cryptoVerify(null, data, ed25519PublicKeyFromRaw(publicKeyRaw), signature);
  if (!ok) throw new Error(`${label} signature does not verify with the configured public key`);
}

function escapeXml(value) {
  return String(value)
    .replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/g, "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&apos;");
}

function decodeXmlEntities(value) {
  return value
    .replace(/&#x([0-9a-f]+);/gi, (_, hex) => String.fromCodePoint(Number.parseInt(hex, 16)))
    .replace(/&#([0-9]+);/g, (_, dec) => String.fromCodePoint(Number.parseInt(dec, 10)))
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&amp;/g, "&");
}

function parseXmlAttributes(source) {
  const attrs = new Map();
  const re = /([A-Za-z_:][A-Za-z0-9_.:-]*)\s*=\s*"([^"]*)"/g;
  let match;
  while ((match = re.exec(source)) !== null) {
    attrs.set(match[1], decodeXmlEntities(match[2]));
  }
  return attrs;
}

function releaseTagUrl(repo, tag) {
  return `https://github.com/${repo}/releases/tag/${encodeURIComponent(tag)}`;
}

function releaseAssetUrl(repo, tag, file) {
  return `https://github.com/${repo}/releases/download/${encodeURIComponent(tag)}/${encodeURIComponent(file)}`;
}

function rfc2822(date) {
  return date.toUTCString().replace(/ GMT$/, " +0000");
}

function rfc3339(date) {
  return date.toISOString().replace(/\.\d{3}Z$/, "Z");
}

function buildSparkleAppcast({ version, tag, repo, zipFile, zipLength, signature, publishedAt, notesText }) {
  const releaseUrl = releaseTagUrl(repo, tag);
  const zipUrl = releaseAssetUrl(repo, tag, zipFile);
  return [
    '<?xml version="1.0" encoding="utf-8"?>',
    '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">',
    "  <channel>",
    "    <title>Afterquill</title>",
    `    <link>${escapeXml(`https://github.com/${repo}/releases`)}</link>`,
    "    <description>Afterquill updates</description>",
    "    <language>en</language>",
    "    <item>",
    `      <title>${escapeXml(`Afterquill v${version}`)}</title>`,
    `      <link>${escapeXml(releaseUrl)}</link>`,
    `      <sparkle:version>${escapeXml(version)}</sparkle:version>`,
    `      <sparkle:shortVersionString>${escapeXml(version)}</sparkle:shortVersionString>`,
    "      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>",
    `      <pubDate>${escapeXml(rfc2822(publishedAt))}</pubDate>`,
    `      <description>${escapeXml(notesText)}</description>`,
    `      <enclosure url="${escapeXml(zipUrl)}" length="${zipLength}" type="application/octet-stream" sparkle:edSignature="${escapeXml(signature)}"/>`,
    "    </item>",
    "  </channel>",
    "</rss>",
    "",
  ].join("\n");
}

function parseSparkleFeedSignature(xml) {
  const match = /<!-- sparkle-signatures:\r?\nedSignature: ([^\r\n]+)\r?\nlength: (\d+)\r?\n-->\r?\n?\s*$/.exec(xml);
  if (!match) throw new Error("appcast.xml has no trailing Sparkle feed signature block");
  const content = xml.slice(0, match.index);
  const contentBytes = Buffer.from(content, "utf8");
  if (Number(match[2]) !== contentBytes.length) {
    throw new Error("appcast.xml feed signature length does not match its content");
  }
  return { signature: match[1], content, contentBytes };
}

export function verifySparkleAppcastXml(xml, publicKeyRaw, expected) {
  const feed = parseSparkleFeedSignature(xml);
  verifyEd25519(feed.contentBytes, feed.signature, publicKeyRaw, "appcast.xml feed");

  const enclosureMatches = [...feed.content.matchAll(/<enclosure\b([^>]*)\/?>/gi)];
  if (enclosureMatches.length !== 1) {
    throw new Error(`appcast.xml must contain exactly one enclosure (found ${enclosureMatches.length})`);
  }
  const attrs = parseXmlAttributes(enclosureMatches[0][1]);
  const url = attrs.get("url");
  const length = Number(attrs.get("length"));
  const signature = attrs.get("sparkle:edSignature");
  if (!url || !signature || !Number.isFinite(length)) {
    throw new Error("appcast.xml enclosure is missing url, length, or sparkle:edSignature");
  }
  const expectedUrl = releaseAssetUrl(expected.repo, expected.tag, expected.zipFile);
  if (url !== expectedUrl) throw new Error(`appcast.xml enclosure URL is not the trusted GitHub release asset: ${url}`);
  if (length !== expected.zipBytes.length) {
    throw new Error(`appcast.xml enclosure length ${length} does not match ${expected.zipFile} (${expected.zipBytes.length})`);
  }
  verifyEd25519(expected.zipBytes, signature, publicKeyRaw, "appcast.xml ZIP enclosure");

  const version = decodeXmlEntities(
    /<sparkle:version>([^<]*)<\/sparkle:version>/.exec(feed.content)?.[1] ?? "",
  );
  if (version !== expected.version) {
    throw new Error(`appcast.xml sparkle:version ${JSON.stringify(version)} does not match ${expected.version}`);
  }
  const shortVersion = decodeXmlEntities(
    /<sparkle:shortVersionString>([^<]*)<\/sparkle:shortVersionString>/.exec(feed.content)?.[1] ?? "",
  );
  if (shortVersion !== expected.version) {
    throw new Error(
      `appcast.xml sparkle:shortVersionString ${JSON.stringify(shortVersion)} does not match ${expected.version}`,
    );
  }
  const minOs = decodeXmlEntities(
    /<sparkle:minimumSystemVersion>([^<]*)<\/sparkle:minimumSystemVersion>/.exec(feed.content)?.[1] ?? "",
  );
  if (minOs !== "13.0") throw new Error(`appcast.xml minimumSystemVersion ${JSON.stringify(minOs)} is not 13.0`);
  return {
    feedSignature: feed.signature,
    enclosureSignature: signature,
    length,
    url,
  };
}

function parseTauriSignatureBox(signatureBase64, publicKey, expected) {
  const boxRaw = decodeBase64Strict(signatureBase64, "Tauri signature");
  const text = boxRaw.toString("utf8").replace(/\r\n/g, "\n");
  const lines = text.replace(/\n+$/, "").split("\n");
  if (lines.length !== 4) throw new Error("Tauri signature box has an unexpected shape");
  if (!lines[0].startsWith("untrusted comment: ")) throw new Error("Tauri signature box has no untrusted comment");
  if (!lines[2].startsWith("trusted comment: ")) throw new Error("Tauri signature box has no trusted comment");
  const sigRaw = decodeBase64Strict(lines[1], "Tauri signature");
  const globalSig = decodeBase64Strict(lines[3], "Tauri global signature");
  if (sigRaw.length !== 74 || globalSig.length !== 64) {
    throw new Error("Tauri signature box has an invalid signature length");
  }
  const algorithm = sigRaw.subarray(0, 2).toString("latin1");
  if (algorithm !== "ED" && algorithm !== "Ed") {
    throw new Error("Tauri signature uses an unsupported signature algorithm");
  }
  const keynum = sigRaw.subarray(2, 10);
  if (!timingSafeEqual(keynum, publicKey.keynum)) {
    throw new Error("Tauri signature key id does not match the configured public key");
  }
  const trustedComment = lines[2].slice("trusted comment: ".length);
  const fields = new Map();
  for (const part of trustedComment.split("\t")) {
    const separator = part.indexOf(":");
    if (separator > 0) fields.set(part.slice(0, separator), part.slice(separator + 1));
  }
  if (!/^\d+$/.test(fields.get("timestamp") ?? "")) {
    throw new Error("Tauri signature trusted comment is missing a timestamp");
  }
  if (fields.get("file") !== expected.file) {
    throw new Error(`Tauri signature file field ${JSON.stringify(fields.get("file"))} does not match ${expected.file}`);
  }
  if (expected.version !== undefined && fields.get("version") !== expected.version) {
    throw new Error(
      `Tauri signature version field ${JSON.stringify(fields.get("version"))} does not match ${expected.version}`,
    );
  }
  return {
    sigRaw,
    signatureBytes: sigRaw.subarray(10),
    globalSig,
    trustedComment,
    algorithm,
  };
}

export function verifyTauriSignedData(data, signatureBase64, publicKey, expected) {
  const parsed = parseTauriSignatureBox(signatureBase64, publicKey, expected);
  const message =
    parsed.algorithm === "ED" ? createHash("blake2b512").update(data).digest() : data;
  const publicKeyObject = ed25519PublicKeyFromRaw(publicKey.publicKeyRaw);
  if (!cryptoVerify(null, message, publicKeyObject, parsed.signatureBytes)) {
    throw new Error("Tauri file signature does not verify with the configured public key");
  }
  const commentMessage = Buffer.concat([
    parsed.signatureBytes,
    Buffer.from(parsed.trustedComment, "utf8"),
  ]);
  if (!cryptoVerify(null, commentMessage, publicKeyObject, parsed.globalSig)) {
    throw new Error("Tauri trusted comment signature does not verify with the configured public key");
  }
  return {
    signatureBase64,
    trustedComment: parsed.trustedComment,
  };
}

function tauriSign(toolPath, assetPath, version, config, env, fileLabel) {
  const sigPath = `${assetPath}.sig`;
  rmSync(sigPath, { force: true });
  try {
    try {
      runTool(toolPath, ["signer", "sign", "--app-version", version, assetPath], {
        stdio: ["ignore", "pipe", "pipe"],
        env: cleanChildEnv(env, {
          TAURI_SIGNING_PRIVATE_KEY: config.privateKey.boxBase64,
          TAURI_SIGNING_PRIVATE_KEY_PASSWORD: config.password,
          CI: env.CI ?? "true",
        }),
      });
    } catch (error) {
      throw new Error(sanitizedToolError(error, config.secrets));
    }
    if (!existsSync(sigPath)) throw new Error(`Tauri signer did not create a signature for ${fileLabel}`);
    const signature = readFileSync(sigPath, "utf8").trim();
    if (!signature) throw new Error(`Tauri signer created an empty signature for ${fileLabel}`);
    const data = readFileSync(assetPath);
    verifyTauriSignedData(data, signature, config.publicKey, {
      file: basename(assetPath),
      version,
    });
    return { signature, data };
  } finally {
    rmSync(sigPath, { force: true });
  }
}

function buildLatestJson({ version, tag, repo, notesText, publishedAt, windowsSignature, linuxSignature, windowsFile, linuxFile }) {
  const payload = {
    version,
    notes: notesText,
    pub_date: rfc3339(publishedAt),
    platforms: {
      "windows-x86_64": {
        signature: windowsSignature,
        url: releaseAssetUrl(repo, tag, windowsFile),
      },
      "linux-x86_64": {
        signature: linuxSignature,
        url: releaseAssetUrl(repo, tag, linuxFile),
      },
    },
  };
  return `${JSON.stringify(payload, null, 2)}\n`;
}

export function verifyLatestJson(jsonText, publicKey, expected) {
  let payload;
  try {
    payload = JSON.parse(jsonText);
  } catch (error) {
    throw new Error(`latest.json is not valid JSON: ${error.message}`);
  }
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    throw new Error("latest.json must be a JSON object");
  }
  if (payload.version !== expected.version) {
    throw new Error(`latest.json version ${JSON.stringify(payload.version)} does not match ${expected.version}`);
  }
  if (payload.notes !== undefined && typeof payload.notes !== "string") {
    throw new Error("latest.json notes must be a string when present");
  }
  if (
    payload.pub_date !== undefined &&
    (typeof payload.pub_date !== "string" ||
      !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/.test(payload.pub_date))
  ) {
    throw new Error("latest.json pub_date must be an RFC 3339 timestamp");
  }
  const platforms = payload.platforms;
  if (!platforms || typeof platforms !== "object" || Array.isArray(platforms)) {
    throw new Error("latest.json platforms must be an object");
  }
  const keys = Object.keys(platforms).sort();
  const expectedKeys = ["linux-x86_64", "windows-x86_64"];
  if (keys.join(",") !== expectedKeys.join(",")) {
    throw new Error(`latest.json platforms must be exactly ${expectedKeys.join(" and ")} (got ${keys.join(", ")})`);
  }
  const byPlatform = {
    "windows-x86_64": expected.windowsFile,
    "linux-x86_64": expected.linuxFile,
  };
  const verified = {};
  for (const [platform, file] of Object.entries(byPlatform)) {
    const entry = platforms[platform];
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) {
      throw new Error(`latest.json platform ${platform} must be an object`);
    }
    if (typeof entry.url !== "string" || typeof entry.signature !== "string" || entry.signature === "") {
      throw new Error(`latest.json platform ${platform} requires url and signature`);
    }
    const expectedUrl = releaseAssetUrl(expected.repo, expected.tag, file);
    if (entry.url !== expectedUrl) {
      throw new Error(`latest.json platform ${platform} URL is not the trusted GitHub release asset: ${entry.url}`);
    }
    const assetPath = join(expected.dir, file);
    if (!existsSync(assetPath)) throw new Error(`latest.json references missing asset: ${file}`);
    const data = readFileSync(assetPath);
    verifyTauriSignedData(data, entry.signature, publicKey, {
      file,
      version: expected.version,
    });
    verified[platform] = { url: entry.url, file };
  }
  return verified;
}

function expectedAssetMap(version) {
  const assets = expectedAssets(version);
  const byKind = new Map(assets.map((a) => [a.kind, a]));
  return {
    zip: byKind.get("app-zip"),
    exe: byKind.get("nsis-setup"),
    appimage: byKind.get("appimage"),
  };
}

function validateVersionAndTag(version, tag) {
  if (typeof version !== "string" || !SEMVER_RE.test(version)) {
    throw new Error(`invalid release version: ${JSON.stringify(version ?? "")}`);
  }
  if (tag !== `v${version}`) {
    throw new Error(`release tag ${JSON.stringify(tag ?? "")} must be v${version}`);
  }
  return version;
}

function requireNonEmptyFile(path, label) {
  if (!existsSync(path)) throw new Error(`missing ${label}: ${path}`);
  const size = statSync(path).size;
  if (size <= 0) throw new Error(`empty ${label}: ${path}`);
  return size;
}

/**
 * Generate optional signed update metadata in `dir`.
 *
 * - No key pair configured: removes stale metadata and succeeds (manual GitHub
 *   release fallback path).
 * - Both keys for a platform configured: validates the key pair, signs the
 *   exact existing release assets, verifies all signatures locally against the
 *   public key, and writes appcast.xml and/or latest.json.
 * - Half-configured, malformed, mismatched, or failed signing: throws without
 *   writing metadata or exposing key material.
 */
export function generateUpdateMetadata(options = {}) {
  const env = options.env ?? process.env;
  const dir = options.dir;
  if (!dir) throw new Error("generateUpdateMetadata requires a release directory");
  const version = validateVersionAndTag(options.version, options.tag ?? `v${options.version}`);
  const tag = options.tag;
  const repo = options.repo ?? OFFICIAL_REPO;
  if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(repo)) {
    throw new Error("invalid release repository name");
  }
  const publishedAt = options.now instanceof Date ? options.now : new Date();
  const releaseUrl = releaseTagUrl(repo, tag);
  const notesText = typeof options.notesText === "string" ? options.notesText : `Release notes: ${releaseUrl}`;
  const sparkleTool = options.sparkleSignUpdate ?? env.SPARKLE_SIGN_UPDATE ?? "sign_update";
  const tauriTool = options.tauriCli ?? env.TAURI_CLI ?? "tauri";

  const config = resolveSigningConfig(env);
  // Never leave stale or unsigned metadata behind on an unsigned/manual release.
  for (const file of UPDATE_METADATA_FILES) rmSync(join(dir, file), { force: true });
  const result = { sparkle: false, tauri: false, metadata: [] };
  if (!config.sparkle && !config.tauri) return result;
  if (!existsSync(dir) || !statSync(dir).isDirectory()) {
    throw new Error(`release directory does not exist: ${dir}`);
  }

  const assets = expectedAssetMap(version);
  let appcastContent;
  let latestContent;

  if (config.sparkle) {
    const zipPath = join(dir, assets.zip.file);
    requireNonEmptyFile(zipPath, assets.zip.file);
    const zipBytes = readFileSync(zipPath);
    verifySparkleBundle(zipPath, config.sparkle.publicKey, version, env);
    const attributes = sparkleSign(
      sparkleTool,
      config.sparkle.privateKey.base64,
      zipPath,
      env,
      config.secrets,
      true,
    );
    if (attributes.length !== zipBytes.length) {
      throw new Error(
        `Sparkle sign_update reported length ${attributes.length} but ${assets.zip.file} is ${zipBytes.length} bytes`,
      );
    }
    verifyEd25519(zipBytes, attributes.signature, config.sparkle.publicKey.raw, "Sparkle ZIP");
    const xml = buildSparkleAppcast({
      version,
      tag,
      repo,
      zipFile: assets.zip.file,
      zipLength: zipBytes.length,
      signature: attributes.signature,
      publishedAt,
      notesText,
    });
    const tempDir = mkdtempSync(join(tmpdir(), "afterquill-appcast-"));
    try {
      const tempAppcast = join(tempDir, "appcast.xml");
      writeFileSync(tempAppcast, xml);
      sparkleSign(
        sparkleTool,
        config.sparkle.privateKey.base64,
        tempAppcast,
        env,
        config.secrets,
        false,
      );
      appcastContent = readFileSync(tempAppcast, "utf8");
      verifySparkleAppcastXml(appcastContent, config.sparkle.publicKey.raw, {
        version,
        tag,
        repo,
        zipFile: assets.zip.file,
        zipBytes,
      });
    } finally {
      rmSync(tempDir, { recursive: true, force: true });
    }
    result.sparkle = true;
    result.metadata.push("appcast.xml");
  }

  if (config.tauri) {
    const exePath = join(dir, assets.exe.file);
    const appimagePath = join(dir, assets.appimage.file);
    requireNonEmptyFile(exePath, assets.exe.file);
    requireNonEmptyFile(appimagePath, assets.appimage.file);
    const windows = tauriSign(
      tauriTool,
      exePath,
      version,
      { ...config.tauri, secrets: config.secrets },
      env,
      assets.exe.file,
    );
    const linux = tauriSign(
      tauriTool,
      appimagePath,
      version,
      { ...config.tauri, secrets: config.secrets },
      env,
      assets.appimage.file,
    );
    latestContent = buildLatestJson({
      version,
      tag,
      repo,
      notesText,
      publishedAt,
      windowsSignature: windows.signature,
      linuxSignature: linux.signature,
      windowsFile: assets.exe.file,
      linuxFile: assets.appimage.file,
    });
    verifyLatestJson(latestContent, config.tauri.publicKey, {
      dir,
      version,
      tag,
      repo,
      windowsFile: assets.exe.file,
      linuxFile: assets.appimage.file,
    });
    result.tauri = true;
    result.metadata.push("latest.json");
  }

  // Write metadata only after every configured platform has signed and passed
  // local verification, so a failed run never leaves partial metadata.
  if (appcastContent !== undefined) writeFileSync(join(dir, "appcast.xml"), appcastContent);
  if (latestContent !== undefined) writeFileSync(join(dir, "latest.json"), latestContent);
  return result;
}

/**
 * Verify any signed update metadata present in `dir` against the configured
 * public keys. Missing metadata is valid for a manual/unsigned release.
 */
export function verifyUpdateMetadata(options = {}) {
  const env = options.env ?? process.env;
  const errors = [];
  const verified = { sparkle: false, tauri: false };
  const dir = options.dir;
  if (!dir) throw new Error("verifyUpdateMetadata requires a release directory");
  let version;
  try {
    version = validateVersionAndTag(options.version, options.tag ?? `v${options.version}`);
  } catch (error) {
    return { ok: false, errors: [error.message], verified };
  }
  const tag = options.tag;
  const repo = options.repo ?? OFFICIAL_REPO;
  const assets = expectedAssetMap(version);
  const appcastPath = join(dir, "appcast.xml");
  const latestPath = join(dir, "latest.json");

  if (!existsSync(appcastPath) && configuredText(env[ENV.sparklePublicKey])) {
    errors.push(`appcast.xml is missing but ${ENV.sparklePublicKey} is configured`);
  }
  if (!existsSync(latestPath) && configuredText(env[ENV.tauriPublicKey])) {
    errors.push(`latest.json is missing but ${ENV.tauriPublicKey} is configured`);
  }
  if (existsSync(appcastPath)) {
    try {
      const publicText = configuredText(env[ENV.sparklePublicKey]);
      if (!publicText) throw new Error(`${ENV.sparklePublicKey} must be configured when appcast.xml is present`);
      const publicKey = parseSparklePublicKey(publicText);
      const zipPath = join(dir, assets.zip.file);
      if (!existsSync(zipPath)) throw new Error(`missing ${assets.zip.file} for appcast.xml verification`);
      const zipBytes = readFileSync(zipPath);
      const xml = readFileSync(appcastPath, "utf8");
      verifySparkleAppcastXml(xml, publicKey.raw, {
        version,
        tag,
        repo,
        zipFile: assets.zip.file,
        zipBytes,
      });
      verifySparkleBundle(zipPath, publicKey, version, env);
      verified.sparkle = true;
    } catch (error) {
      errors.push(`appcast.xml: ${error.message}`);
    }
  }

  if (existsSync(latestPath)) {
    try {
      const publicText = configuredText(env[ENV.tauriPublicKey]);
      if (!publicText) throw new Error(`${ENV.tauriPublicKey} must be configured when latest.json is present`);
      const publicKey = parseTauriPublicKey(publicText);
      const json = readFileSync(latestPath, "utf8");
      verifyLatestJson(json, publicKey, {
        dir,
        version,
        tag,
        repo,
        windowsFile: assets.exe.file,
        linuxFile: assets.appimage.file,
      });
      verified.tauri = true;
    } catch (error) {
      errors.push(`latest.json: ${error.message}`);
    }
  }

  return { ok: errors.length === 0, errors, verified };
}
