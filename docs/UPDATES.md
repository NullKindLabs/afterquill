# Signed updates, release metadata and admin setup

Afterquill's update path is split by platform:

- **macOS (Apple silicon, Sparkle 2):** `appcast.xml` is a signed Sparkle feed with a signed EdDSA ZIP enclosure.
- **Windows (x64 NSIS) and Linux (amd64 AppImage):** `latest.json` is a standard Tauri updater v2 manifest. **`latest.json` itself is not signed**; its platform entries carry Tauri updater signatures over the exact Windows NSIS and Linux AppImage binaries.

These binary/enclosure signatures prove that an update came from the Afterquill release key. They are independent of Apple Developer ID and Windows Authenticode signing. Existing release asset names, `SHA256SUMS.txt`, and `scripts/verify-release.mjs` remain in place. Update metadata is optional so a release with no signing keys configured still publishes the same manual-download assets, without `appcast.xml`/`latest.json` and without any unsigned update metadata.

## Release metadata contract

The tag-driven publish job in `.github/workflows/release.yml` stages the five existing assets and then, only when the matching key pair is configured, adds:

| File | Platform | Signing tool | Contents |
| --- | --- | --- | --- |
| `appcast.xml` | macOS | Sparkle 2 `sign_update` | One Sparkle RSS item for `Afterquill_<v>_aarch64.app.zip`, signed enclosure (`sparkle:edSignature` + `length`) and a signed feed block (`<!-- sparkle-signatures: ... -->`). |
| `latest.json` | Windows + Linux | Tauri updater v2 `tauri signer sign` (signs the binaries, not the JSON) | Unsigned standard Tauri v2 manifest with `version`, `notes`, `pub_date`, and exactly two `platforms` entries carrying signatures/URLs for `windows-x86_64` (NSIS `x64-setup.exe`) and `linux-x86_64` (AppImage). |

Both metadata files are included in `SHA256SUMS.txt` and verified before upload. The original five assets stay unchanged:

- `Afterquill_<v>_aarch64.dmg`
- `Afterquill_<v>_aarch64.app.zip`
- `Afterquill_<v>_x64-setup.exe`
- `Afterquill_<v>_amd64.AppImage`
- `Afterquill_<v>_amd64.deb`

### `appcast.xml` details

Signing and verification require Python 3 on the release runner. Both steps read the main app’s Info.plist inside the ZIP and require its SUPublicEDKey and CFBundleVersion to match the configured Sparkle key and release version.

- `sparkle:version` and `sparkle:shortVersionString` use the full packaged SemVer version from the tag (without leading `v`), including prereleases such as `0.1.0-alpha.15`.
- `sparkle:minimumSystemVersion` is `13.0`.
- The enclosure URL is exactly the trusted release asset:
  `https://github.com/NullKindLabs/afterquill/releases/download/<tag>/Afterquill_<v>_aarch64.app.zip`.
- The enclosure `length` is the exact ZIP byte length and `sparkle:edSignature` is the Sparkle EdDSA signature over that ZIP.
- The feed ends with Sparkle's signed-feed block; any modification invalidates the feed signature. The publish job verifies both the ZIP enclosure signature and the feed signature against the configured Sparkle public key before writing checksums.
- The publish job downloads Sparkle 2.11.1's `bin/sign_update` from the official Sparkle GitHub release, checks its pinned SHA-256 (`d1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98`), and runs it on the staged ZIP and generated XML. No delta updates are generated.

The macOS app bundle and appcast must agree on the packaged version. The macOS owner is responsible for embedding the Sparkle public key and the real packaged version through `apps/macos/scripts/build-dmg.sh` and the app bundle; release metadata does not replace that.

### `latest.json` details

`latest.json` is an unsigned manifest, not a signed file. Its `platforms.*.signature` fields contain Tauri updater signatures over the exact staged binaries; clients verify the downloaded `.exe`/AppImage (including the signed trusted comment binding file name and version) and enforce official GitHub release URLs and the announced version. Edits to the manifest cannot make a tampered binary verify.

```json
{
  "version": "0.1.0-alpha.15",
  "notes": "Release notes: https://github.com/NullKindLabs/afterquill/releases/tag/v0.1.0-alpha.15",
  "pub_date": "2026-12-28T14:15:16Z",
  "platforms": {
    "windows-x86_64": {
      "signature": "<contents of the Tauri .sig file>",
      "url": "https://github.com/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.15/Afterquill_0.1.0-alpha.15_x64-setup.exe"
    },
    "linux-x86_64": {
      "signature": "<contents of the Tauri .sig file>",
      "url": "https://github.com/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.15/Afterquill_0.1.0-alpha.15_amd64.AppImage"
    }
  }
}
```

- Tauri signs the exact staged NSIS `.exe` and AppImage with `tauri signer sign --app-version <version>` (Tauri CLI 2.13.1 in the publish job). The signature's trusted comment binds the file name and app version, and the publish job verifies the minisign prehashed file signature and trusted-comment signature against the configured Tauri public key.
- The temporary `.sig` files written by the Tauri CLI are deleted after the signature is read; they are not release assets.
- The publish job writes `notes-body.md` before signing metadata and passes it via `--notes-file`, so `latest.json` `notes` and the appcast item `description` contain the plain release notes. When no notes file is passed during a local run, `notes` defaults to the official release page URL. The full release body (including checksums) remains available from `release.json` on the Worker/GitHub release object.
- `.deb`, `.dmg`, old unsigned releases, and any release missing metadata are manual-download/fallback cases and are never listed as automatic update targets.

### Trusted assets and Worker proxy

Update metadata links only to official release assets under `https://github.com/NullKindLabs/afterquill/releases/download/<tag>/...` for the exact staged asset names. It never points at mirrors, PR artifacts, or user-supplied URLs.

The optional Worker base is `https://nullkindlabs.nullkindlabs-team.workers.dev/api/afterquill/`:

- `GET release.json` returns the original GitHub release object (`tag_name`, `html_url`, `body`, `assets[].name`, `assets[].browser_download_url`, etc.) for the newest published release, including prereleases.
- `GET appcast.xml` and `GET latest.json` proxy the matching metadata assets from that same newest published release.
- Worker cache is 300 seconds. If the Worker is not deployed or unavailable, clients fall back to `https://api.github.com/repos/NullKindLabs/afterquill/releases` (including prereleases) with conditional requests at a conservative 15-minute cadence.
- If the updater is not configured, metadata is missing, the release is an old/unsigned build, or the platform is `.deb`, the client opens the official GitHub release page only after a user action. Nothing installs automatically.

Deploying the Worker is an external admin step; this repository documents and tests the release-side contract. The Worker must only proxy official `NullKindLabs/afterquill` release data and assets, must not store user data, and needs no signing secrets.

## Admin setup

Before enabling Sparkle, test an upgrade between two packaged builds on a Mac with microphone and Accessibility access enabled. An ad-hoc signature can change the app identity across builds. Warn alpha users in the release notes that they may need to grant access again in System Settings → Privacy & Security. Use a consistent Developer ID signing identity for permission continuity.

Repository admins configure public keys as **GitHub Actions repository variables** and private keys as **repository secrets**:

| GitHub setting | Kind | Purpose |
| --- | --- | --- |
| `AFTERQUILL_SPARKLE_PUBLIC_KEY` | Variable (public) | Base64 32-byte Sparkle EdDSA public key (`SUPublicEDKey`). Injected into the macOS package build as an environment variable of the same name. |
| `AFTERQUILL_TAURI_PUBLIC_KEY` | Variable (public) | Contents of the Tauri updater `.key.pub` file. Injected into the Linux and Windows Tauri package builds as an environment variable of the same name so Rust can embed it at compile time (`option_env!`). |
| `AFTERQUILL_SPARKLE_PRIVATE_KEY` | Secret | Base64 Sparkle EdDSA private key (32-byte seed or legacy 96-byte key). Used only by the tag-only publish signing step. |
| `AFTERQUILL_TAURI_PRIVATE_KEY` | Secret | Contents of the Tauri updater `.key` file. Used only by the tag-only publish signing step. |
| `AFTERQUILL_TAURI_PRIVATE_KEY_PASSWORD` | Secret (optional) | Password for the Tauri private key, if it was generated with one. Omit or leave empty for an empty-password key. |

### Generate the Sparkle key pair (macOS admin machine)

Use the official Sparkle 2 tools (for example from the Sparkle 2.x release `bin/` directory):

```sh
# Stores the private key in the macOS Keychain and prints the public key.
./bin/generate_keys

# Export the private key string for the GitHub secret, then delete the file.
./bin/generate_keys -x /tmp/afterquill-sparkle-private.key
# Copy the single base64 line into AFTERQUILL_SPARKLE_PRIVATE_KEY.
rm -f /tmp/afterquill-sparkle-private.key
```

Set the printed public key as `AFTERQUILL_SPARKLE_PUBLIC_KEY`. Keep an offline backup of the private key in secure storage. The private key cannot be recovered if lost; losing it prevents existing installs from verifying future updates.

### Generate the Tauri key pair

Run from a trusted admin machine, outside the repository or with output paths outside this checkout:

```sh
cd apps/desktop
npx tauri signer generate -w ~/.tauri/afterquill-updater.key
```

- Set `AFTERQUILL_TAURI_PUBLIC_KEY` to the literal contents of `~/.tauri/afterquill-updater.key.pub`.
- Set `AFTERQUILL_TAURI_PRIVATE_KEY` to the literal contents of `~/.tauri/afterquill-updater.key` (the base64 key box, not a file path).
- If a password was chosen, set `AFTERQUILL_TAURI_PRIVATE_KEY_PASSWORD`; otherwise leave it unset.
- Never commit either file. Back up the private key and password offline.

### Configuration validation and failure behavior

`scripts/generate-update-metadata.mjs` runs in the trusted `publish` job only on tag pushes (`v*`), after all three build jobs succeed. Build jobs receive only the two public repository variables at their package steps; they never receive release secrets.

- **Both keys of a platform absent:** signing for that platform is skipped, any stale `appcast.xml`/`latest.json` is removed, and the release is published with the normal five assets, the three keyless Sigstore `.sigstore.json` bundles (Linux AppImage, Linux `.deb`, and Windows NSIS installer), and `SHA256SUMS.txt` (covering all present files). Existing apps treat this as unsigned/manual fallback and open the official GitHub release page.
- **One platform configured, the other absent:** the configured platform's metadata is generated and verified; the other is omitted with the same manual fallback.
- **Any half-configured pair** (public key without private secret, or private secret without public key), a password without the Tauri key pair, malformed base64/key boxes, a private key that does not match the configured public key, a wrong Tauri key password, a missing tool/asset, or a signing/verification failure **fails the publish job** before release upload. No partial metadata is written and secrets are never printed. Signing tool error output is redacted for all configured secret values and passwords.
- The publish job runs `scripts/generate-update-metadata.mjs` with secrets only in that step's environment. `scripts/verify-update-metadata.mjs` and checksum verification use only public variables.
- All private-key handling uses stdin (Sparkle) or the child process environment (Tauri). No private key is passed on a command line, written to a key file, included in artifacts, or intentionally logged.

### Key rotation and migration

Public keys are embedded in installed apps, so rotation is a release process, not just a secret edit. **The current pipeline has one key pair per platform and cannot do an overlapping rotation.** The build jobs embed the same `AFTERQUILL_*_PUBLIC_KEY` variable that the publish job checks the private key against, so a build that embeds a new key cannot be signed with the old one.

Until the workflow supports separate embedded and signing keys, a rotation needs a manual upgrade:

1. Generate the new key pair and replace the variable and secret together. A mismatched pair fails the publish job.
2. Publish the release. Installs that embed the old key reject it, so ask those users to install it manually from the official release page. In-app updates work again from that release.
3. If a private key is lost or compromised, use the same steps and treat releases signed with the old key as untrusted.

Back up the private keys: losing one forces every user through a manual upgrade.

Old releases (`v0.1.0-alpha.*` and other releases published before update metadata signing) have no `appcast.xml`/`latest.json` and no embedded updater public key in old builds. They are never auto-updated: users on those builds download and install the first updater-capable release manually from the official GitHub release page. `.deb` packages remain manual-only on every release. If signing is temporarily unavailable, cutting a no-key release keeps the manual path working; do not hand-edit metadata or publish unsigned binaries.

### Migration of the release workflow

- Existing release asset names, `SHA256SUMS.txt` generation, and `scripts/verify-release.mjs` behavior are preserved. `verify-release` now recognizes optional `appcast.xml`/`latest.json` metadata and optional keyless Sigstore `.sigstore.json` bundles for the AppImage, `.deb`, and `x64-setup.exe`; each is allowed only for the matching versioned filename, must be listed and hash-verified when present, and any unexpected file is still rejected. Five-asset releases remain valid when the optional files are absent.
- The `publish` job defaults to `ubuntu-latest`; it selects `macos-26` only when `AFTERQUILL_SPARKLE_PUBLIC_KEY` is set because Sparkle's `sign_update` is a macOS tool. The Sparkle tool download runs only when that variable is set. `npm ci --ignore-scripts` (and the npm cache) runs only when `AFTERQUILL_TAURI_PUBLIC_KEY` is set; lifecycle scripts are skipped during signing setup. The metadata signing step itself always runs so any half-configured key pair still fails closed. The job has `contents: write` for release publication plus `id-token: write` and `attestations: write` scoped to keyless Sigstore blob signing and GitHub build provenance, depends on all three build jobs and the tag-only `sign-windows` job (which never receives updater secrets), and still only publishes when `meta.publish == 'true'` (tag push).
- Build `macos` injects `AFTERQUILL_SPARKLE_PUBLIC_KEY` at the `build-dmg.sh` step. Build `linux` and `windows` inject `AFTERQUILL_TAURI_PUBLIC_KEY` at the `tauri build` package steps.
- A manual `workflow_dispatch` run still builds and checks everything but does not publish, does not receive secrets, and does not create metadata.
- `appcast.xml` and `latest.json` include the plain release notes body (without the checksum block, which is appended after metadata generation to avoid a checksum self-reference). For `latest.json`, only the platform binaries are signed; the JSON manifest itself is unsigned.
- Release notes are written before metadata signing as `notes-body.md` (so the appcast and `latest.json` carry the plain notes), then the publish job appends the final `### Checksums` block from `SHA256SUMS.txt` to create `notes.md` for the GitHub release body and `release.json`.

## Local verification and tests

```sh
# Release signing/metadata tests (including no-key path, redaction, key mismatch,
# appcast/latest.json verification, checksum integration, and workflow guards)
node --test scripts/update-release.test.mjs scripts/verify-release.test.mjs

# Full existing script suite
npm run test:ui

# Verify a staged local release directory (after optionally generating metadata)
node scripts/verify-release.mjs --dir release --version <version> --write-checksums
node scripts/verify-release.mjs --dir release --version <version>
AFTERQUILL_SPARKLE_PUBLIC_KEY=... AFTERQUILL_TAURI_PUBLIC_KEY=... \
  node scripts/verify-update-metadata.mjs --dir release --version <version> --tag v<version>
```

The automated suite uses deterministic test signers for Sparkle and Tauri signatures (generating ephemeral keys only in temporary directories), verifies every signature with Node's Ed25519/minisign/BLAKE2b primitives, and checks that secrets echoed by failing tools are redacted. The Tauri signing path was also exercised locally against the real `tauri signer sign` CLI with temporary keys; the macOS `sign_update` path cannot execute on Linux and relies on the pinned official binary in the macOS publish runner selected only when Sparkle signing is configured. This pass's handoff notes and limitations are recorded in the external `hewn-proposal/update-ROLE.md` workspace handoff file.

## Privacy boundary for update checks

Update checks are release-metadata networking, not dictation or inference networking:

- Background checks fetch only static release metadata (`release.json`, `appcast.xml`, `latest.json`) from the Worker base `https://nullkindlabs.nullkindlabs-team.workers.dev/api/afterquill/`, or fall back to the GitHub releases API `https://api.github.com/repos/NullKindLabs/afterquill/releases` (conditional requests at most every 15 minutes).
- Checks are silent at launch, repeating every 5 minutes while awake with overdue-wake catch-up, deduplication, backoff, and network-error handling. They never nag and can be turned off in Settings; manual checks and manual fallback remain available.
- Update metadata and asset requests never include dictation audio, transcripts, prompts, clipboard contents, glossaries, history, app content, or telemetry. The Worker/GitHub still see normal HTTPS connection metadata as any network request does.
- Update binaries are downloaded only after the user chooses Update, only from trusted official GitHub release assets, and only installed after signature verification. There is no automatic installation and updates never interrupt recording, transcription, or active work.
- This is separate from the model download service in `crates/hewn-runtime/src/download.rs`, which is used only for explicit model downloads from allowlisted Hugging Face hosts. Inference workers remain OS-network-denied and never perform update checks or receive network access. See `docs/PRIVACY.md` and `README.md` for the full boundary.
