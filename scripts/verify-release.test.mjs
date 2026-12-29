import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, mkdirSync, symlinkSync, writeFileSync, rmSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import {
  buildChecksumFile,
  expectedAssets,
  parseChecksums,
  sigstoreBundleFiles,
  verifyReleaseDir,
} from "./release-contract.mjs";

function fixtureRelease() {
  const dir = mkdtempSync(join(tmpdir(), "hewn-release-test-"));
  const version = "0.2.0-preview.1";
  const assets = expectedAssets(version);
  for (const a of assets) writeFileSync(join(dir, a.file), `synthetic ${a.file} bytes`);
  return { dir, version, assets };
}

test("expected asset list covers the three alpha package families", () => {
  const assets = expectedAssets("0.2.0-preview.1");
  assert.deepEqual(
    assets.map((a) => a.file),
    [
      "Afterquill_0.2.0-preview.1_aarch64.dmg",
      "Afterquill_0.2.0-preview.1_aarch64.app.zip",
      "Afterquill_0.2.0-preview.1_x64-setup.exe",
      "Afterquill_0.2.0-preview.1_amd64.AppImage",
      "Afterquill_0.2.0-preview.1_amd64.deb",
    ],
  );
  // Tag prefix is stripped so `v0.2.0` and `0.2.0` produce identical names.
  assert.deepEqual(expectedAssets("v0.2.0"), expectedAssets("0.2.0"));
});

test("valid aggregate directory passes with matching SHA256SUMS.txt", async () => {
  const { dir, version } = fixtureRelease();
  try {
    const sums = await buildChecksumFile(dir, expectedAssets(version).map((a) => a.file));
    writeFileSync(join(dir, "SHA256SUMS.txt"), sums);
    const result = await verifyReleaseDir(dir, version);
    assert.equal(result.ok, true, result.errors.join("\n"));
    assert.equal(result.assets.length, 5);
    assert.deepEqual(result.sigstoreBundles, []);
    const parsed = parseChecksums(sums);
    assert.equal(parsed.errors.length, 0);
    assert.equal(parsed.entries.size, 5);
  } finally {
    rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test("missing asset blocks the release", async () => {
  const { dir, version } = fixtureRelease();
  try {
    writeFileSync(join(dir, "SHA256SUMS.txt"), await buildChecksumFile(dir, expectedAssets(version).map((a) => a.file)));
    rmSync(join(dir, `Afterquill_${version}_x64-setup.exe`));
    const result = await verifyReleaseDir(dir, version);
    assert.equal(result.ok, false);
    assert.ok(result.errors.some((e) => e.includes("missing expected asset") && e.includes("x64-setup.exe")));
  } finally {
    rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test("tampered asset, extra file, and incomplete checksum list are rejected", async () => {
  const { dir, version, assets } = fixtureRelease();
  try {
    const sums = await buildChecksumFile(dir, assets.map((a) => a.file));
    writeFileSync(join(dir, "SHA256SUMS.txt"), sums);
    // Tamper after checksums are written.
    writeFileSync(join(dir, assets[0].file), "tampered bytes");
    writeFileSync(join(dir, "stray.log"), "should not ship");
    const result = await verifyReleaseDir(dir, version);
    assert.equal(result.ok, false);
    assert.ok(result.errors.some((e) => e.includes("checksum mismatch") && e.includes(assets[0].file)));
    assert.ok(result.errors.some((e) => e.includes("unexpected asset") && e.includes("stray.log")));

    // Remove one asset from the checksum list but keep the file: still a failure.
    const lines = readFileSync(join(dir, "SHA256SUMS.txt"), "utf8").split("\n").filter((l) => !l.includes(assets[4].file));
    writeFileSync(join(dir, "SHA256SUMS.txt"), lines.join("\n"));
    rmSync(join(dir, "stray.log"));
    const second = await verifyReleaseDir(dir, version);
    assert.equal(second.ok, false);
    assert.ok(second.errors.some((e) => e.includes("not listed") && e.includes(assets[4].file)));
  } finally {
    rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test("malformed checksum lines and empty assets are rejected", async () => {
  const { dir, version, assets } = fixtureRelease();
  try {
    writeFileSync(join(dir, assets[1].file), "");
    const bogus = `not-a-checksum  ${assets[0].file}\n`;
    writeFileSync(join(dir, "SHA256SUMS.txt"), bogus);
    const result = await verifyReleaseDir(dir, version);
    assert.equal(result.ok, false);
    assert.ok(result.errors.some((e) => e.includes("malformed checksum line")));
    assert.ok(result.errors.some((e) => e.includes("expected asset is empty")));
  } finally {
    rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test("release notes only expand the version and the checksums", () => {
  const workflow = readFileSync(new URL("../.github/workflows/release.yml", import.meta.url), "utf8").replace(/\r\n/g, "\n");
  const notes = /<<EOF\n([\s\S]*?)\n\s*EOF\n/.exec(workflow)?.[1];
  assert.ok(notes?.includes("### Highlights"));
  // The heredoc is unquoted: any other backtick or dollar sign would run in the publish job.
  const rest = notes
    .replace(/\\[\\`$]/g, "")
    .replaceAll("${VERSION}", "")
    .replace("$(cat release/SHA256SUMS.txt)", "");
  assert.deepEqual(rest.split("\n").filter((line) => /[`$]/.test(line)), []);
});

test("release workflow never replaces published assets", () => {
  const workflow = readFileSync(new URL("../.github/workflows/release.yml", import.meta.url), "utf8");
  assert.doesNotMatch(workflow, /gh release (?:upload|edit|delete)|--clobber/);
  assert.match(workflow, /gh release create "\$TAG" release\/\* --verify-tag/);
});

test("optional Sigstore bundles are accepted only for allowed installer names and verified via checksums", async () => {
  const { dir, version, assets } = fixtureRelease();
  const assetFiles = assets.map((a) => a.file);
  try {
    const bundles = sigstoreBundleFiles(version);
    assert.deepEqual(bundles, [
      `Afterquill_${version}_amd64.AppImage.sigstore.json`,
      `Afterquill_${version}_amd64.deb.sigstore.json`,
      `Afterquill_${version}_x64-setup.exe.sigstore.json`,
    ]);
    const writeBundles = () => {
      for (const bundle of bundles) {
        writeFileSync(join(dir, bundle), `{"bundle":"${bundle}"}\n`);
      }
    };
    writeBundles();
    const allFiles = [...assetFiles, ...bundles];
    writeFileSync(join(dir, "SHA256SUMS.txt"), await buildChecksumFile(dir, allFiles));

    const ok = await verifyReleaseDir(dir, version);
    assert.equal(ok.ok, true, ok.errors.join("\n"));
    assert.deepEqual(ok.sigstoreBundles.map((b) => b.file), bundles);

    // Tampered bundle and stray .sigstore.json must both fail.
    writeFileSync(join(dir, bundles[0]), '{"tampered":true}\n');
    writeFileSync(join(dir, "stray.sigstore.json"), '{"stray":true}\n');
    const bad = await verifyReleaseDir(dir, version);
    assert.equal(bad.ok, false);
    assert.ok(bad.errors.some((e) => e.includes("checksum mismatch") && e.includes(bundles[0])));
    assert.ok(bad.errors.some((e) => e.includes("unexpected asset") && e.includes("stray.sigstore.json")));
    rmSync(join(dir, "stray.sigstore.json"));

    // An allowed bundle name for the wrong version is still a stray asset.
    const wrongVersionBundle = "Afterquill_0.0.0_x64-setup.exe.sigstore.json";
    writeFileSync(join(dir, wrongVersionBundle), '{"wrong":true}\n');
    const wrongVersion = await verifyReleaseDir(dir, version);
    assert.equal(wrongVersion.ok, false);
    assert.ok(wrongVersion.errors.some((e) => e.includes("unexpected asset") && e.includes(wrongVersionBundle)));
    rmSync(join(dir, wrongVersionBundle));

    // Empty bundle must fail even if checksums match.
    writeBundles();
    writeFileSync(join(dir, bundles[1]), "");
    writeFileSync(join(dir, "SHA256SUMS.txt"), await buildChecksumFile(dir, allFiles));
    const empty = await verifyReleaseDir(dir, version);
    assert.equal(empty.ok, false);
    assert.ok(empty.errors.some((e) => e.includes("Sigstore bundle is empty") && e.includes(bundles[1])));

    // Unlisted bundle must fail even when its filename is allowed.
    writeBundles();
    writeFileSync(
      join(dir, "SHA256SUMS.txt"),
      await buildChecksumFile(dir, [...assetFiles, bundles[0], bundles[2]]),
    );
    const unlisted = await verifyReleaseDir(dir, version);
    assert.equal(unlisted.ok, false);
    assert.ok(unlisted.errors.some((e) => e.includes("Sigstore bundle is not listed") && e.includes(bundles[1])));

    // A listed bundle that is missing must fail.
    writeFileSync(join(dir, "SHA256SUMS.txt"), await buildChecksumFile(dir, [...assetFiles, ...bundles]));
    rmSync(join(dir, bundles[2]));
    const missing = await verifyReleaseDir(dir, version);
    assert.equal(missing.ok, false);
    assert.ok(missing.errors.some((e) => e.includes("missing listed Sigstore bundle") && e.includes(bundles[2])));

    // A directory with an allowed bundle name must fail rather than being hashed or ignored.
    mkdirSync(join(dir, bundles[2]));
    const dirBundle = await verifyReleaseDir(dir, version);
    assert.equal(dirBundle.ok, false);
    assert.ok(dirBundle.errors.some((e) => e.includes("not a regular file") && e.includes(bundles[2])));
  } finally {
    rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test("verify-release CLI writes and verifies checksums that include present Sigstore bundles", () => {
  const { dir, version, assets } = fixtureRelease();
  const script = fileURLToPath(new URL("./verify-release.mjs", import.meta.url));
  try {
    const bundles = sigstoreBundleFiles(version);
    for (const bundle of bundles) {
      writeFileSync(join(dir, bundle), `{"bundle":"${bundle}"}\n`);
    }
    const write = spawnSync(
      process.execPath,
      [script, "--dir", dir, "--version", version, "--write-checksums"],
      { encoding: "utf8" },
    );
    assert.equal(write.status, 0, write.stderr);
    const sums = readFileSync(join(dir, "SHA256SUMS.txt"), "utf8");
    for (const file of [...assets.map((a) => a.file), ...bundles]) {
      assert.ok(sums.includes(`  ${file}\n`), `missing checksum line for ${file}`);
    }
    const verify = spawnSync(process.execPath, [script, "--dir", dir, "--version", version], {
      encoding: "utf8",
    });
    assert.equal(verify.status, 0, verify.stderr);
    assert.match(verify.stdout, /Sigstore bundle checksums verified: 3 bundle file\(s\)/);
  } finally {
    rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test("verifyReleaseDir rejects valid-target and dangling symlinks for assets, metadata, bundles, and checksums", { skip: process.platform === "win32" }, async () => {
  const { dir, version, assets } = fixtureRelease();
  const outside = mkdtempSync(join(tmpdir(), "hewn-outside-"));
  const outsideFile = join(outside, "external.bin");
  writeFileSync(outsideFile, "outside payload bytes");
  try {
    const assetFiles = assets.map((a) => a.file);
    const bundles = sigstoreBundleFiles(version);
    const allFiles = [...assetFiles, ...bundles];
    for (const bundle of bundles) {
      writeFileSync(join(dir, bundle), `{"bundle":"${bundle}"}\n`);
    }
    writeFileSync(join(dir, "SHA256SUMS.txt"), await buildChecksumFile(dir, allFiles));

    // Valid-target symlink at an optional Sigstore bundle path must fail.
    rmSync(join(dir, bundles[0]));
    symlinkSync(outsideFile, join(dir, bundles[0]));
    const validBundleLink = await verifyReleaseDir(dir, version);
    assert.equal(validBundleLink.ok, false);
    assert.ok(validBundleLink.errors.some((e) => e.includes("not a regular file") && e.includes(bundles[0])));

    // Dangling symlink at an optional Sigstore bundle path must fail (not be treated as absent).
    rmSync(join(dir, bundles[0]));
    symlinkSync(join(outside, "does-not-exist"), join(dir, bundles[0]));
    const danglingBundleLink = await verifyReleaseDir(dir, version);
    assert.equal(danglingBundleLink.ok, false);
    assert.ok(danglingBundleLink.errors.some((e) => e.includes("not a regular file") && e.includes(bundles[0])));

    // Valid-target symlink at an expected asset path must fail.
    rmSync(join(dir, bundles[0]));
    writeFileSync(join(dir, bundles[0]), `{"bundle":"${bundles[0]}"}\n`);
    rmSync(join(dir, assetFiles[0]));
    symlinkSync(outsideFile, join(dir, assetFiles[0]));
    const assetLink = await verifyReleaseDir(dir, version);
    assert.equal(assetLink.ok, false);
    assert.ok(assetLink.errors.some((e) => e.includes("not a regular file") && e.includes(assetFiles[0])));

    // Symlink at an update metadata path must fail.
    symlinkSync(outsideFile, join(dir, "latest.json"));
    const metaLink = await verifyReleaseDir(dir, version);
    assert.equal(metaLink.ok, false);
    assert.ok(metaLink.errors.some((e) => e.includes("not a regular file") && e.includes("latest.json")));
    rmSync(join(dir, "latest.json"));

    // Symlink at SHA256SUMS.txt must fail.
    rmSync(join(dir, "SHA256SUMS.txt"));
    symlinkSync(outsideFile, join(dir, "SHA256SUMS.txt"));
    const sumsLink = await verifyReleaseDir(dir, version);
    assert.equal(sumsLink.ok, false);
    assert.ok(sumsLink.errors.some((e) => e.includes("SHA256SUMS.txt is not a regular file")));
  } finally {
    rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
    rmSync(outside, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});

test("verify-release --write-checksums rejects symlink inputs and symlink destination", { skip: process.platform === "win32" }, async () => {
  const { dir, version, assets } = fixtureRelease();
  const outside = mkdtempSync(join(tmpdir(), "hewn-outside-write-"));
  const outsideFile = join(outside, "external.bin");
  const sentinel = "outside sentinel bytes";
  writeFileSync(outsideFile, sentinel);
  const script = fileURLToPath(new URL("./verify-release.mjs", import.meta.url));
  try {
    // Refuse to overwrite a symlink SHA256SUMS.txt.
    symlinkSync(outsideFile, join(dir, "SHA256SUMS.txt"));
    const destLink = spawnSync(
      process.execPath,
      [script, "--dir", dir, "--version", version, "--write-checksums"],
      { encoding: "utf8" },
    );
    assert.notEqual(destLink.status, 0);
    assert.match(destLink.stderr, /not a regular file/);
    assert.equal(readFileSync(outsideFile, "utf8"), sentinel);

    // Refuse to hash a symlink expected asset.
    rmSync(join(dir, "SHA256SUMS.txt"));
    rmSync(join(dir, assets[0].file));
    symlinkSync(outsideFile, join(dir, assets[0].file));
    const inputLink = spawnSync(
      process.execPath,
      [script, "--dir", dir, "--version", version, "--write-checksums"],
      { encoding: "utf8" },
    );
    assert.notEqual(inputLink.status, 0);
    assert.match(inputLink.stderr, /not a regular file/);
  } finally {
    rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
    rmSync(outside, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});
