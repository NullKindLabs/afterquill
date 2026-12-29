# Code signing policy and verification

Afterquill is open-source software under the MIT License, Copyright (c) 2026 [NullKind Labs](https://github.com/NullKindLabs). This document describes how official release artifacts are signed, how OS-level code signing differs from in-app updater signing, and how users can verify downloads.

## Status at a glance

| Platform / layer | Mechanism | Cost | Current status |
| --- | --- | --- | --- |
| **Linux installers** (`AppImage`, `.deb`) | Keyless **Sigstore `cosign`** bundles (`*.sigstore.json`) + **GitHub Build Provenance** (`actions/attest-build-provenance`) + `SHA256SUMS.txt` | Free (public GitHub repo) | Wired in `.github/workflows/release.yml` for tag releases; takes effect on the next `v*` tag published from this branch after merge. This proves CI origin and integrity, not distro repository signing. |
| **Windows installer** (`x64-setup.exe`) — provenance | Keyless **Sigstore `cosign`** bundle (`*.sigstore.json`) + GitHub Build Provenance + `SHA256SUMS.txt` | Free (public GitHub repo) | Wired in `.github/workflows/release.yml` for tag releases. **Does not satisfy Windows SmartScreen or Authenticode.** |
| **Windows installer** (`x64-setup.exe`) — Authenticode | **SignPath Foundation** free open-source code signing (planned) | Free if approved | **Not configured yet; releases remain Authenticode-unsigned.** Repository hooks, `.signpath/artifact-configuration.xml`, and `scripts/verify-windows-signing.ps1` are ready and fail closed on partial config. Signing also cannot activate until SignPath approves the project and the GitHub variables/secret below are configured. |
| **macOS** (`dmg`, `app.zip`) | Ad-hoc signed today (Sparkle 2 feed optional) | Apple Developer ID required for notarization | Unchanged by this policy update; not Developer ID signed or notarized. |
| **In-app updater signatures** (`latest.json`, `appcast.xml`) | Tauri updater v2 Ed25519 signatures (Windows/Linux) and Sparkle 2 EdDSA (macOS) | Free (self-managed keys) | Separate from OS code signing; see [`docs/UPDATES.md`](UPDATES.md). |

> **Important distinction:** Sigstore bundles and GitHub build provenance attestations prove CI origin and tamper-evidence, and Tauri/Sparkle updater signatures protect the in-app update path. None of these is a Windows Authenticode signature and none removes Windows SmartScreen prompts. Windows OS trust requires an Authenticode signature from SignPath (or another trusted CA); SmartScreen reputation still accrues over time.

## Signing policy

Afterquill applies the following rules to official releases built from `https://github.com/NullKindLabs/afterquill`:

1. **Source-only trusted builds:** Release binaries are built directly from tagged commits by `.github/workflows/release.yml` on GitHub-hosted runners. Pull requests and manual `workflow_dispatch` runs never receive release signing secrets; the `sign-windows` and `publish` jobs are gated on `meta.outputs.publish == 'true'` (tag push only).
2. **Separation of keys and jobs:**
   - `build-macos`, `build-linux`, and `build-windows` receive **no** signing secrets (`secrets.*`). They receive only the public updater public-key variables at their package steps.
   - `sign-windows` is tag-only, requests only `contents: read` and `actions: read`, and does **not** request `id-token: write`. It validates all five SignPath settings before doing anything:
     - all absent: emits a notice, sets output `signed=false`, and skips submission cleanly so the release publishes the unsigned installer with Sigstore/provenance attestations;
     - partially present: fails closed, blocking publication;
     - all present: submits the `build-windows` artifact ID to SignPath, verifies the returned installer with `scripts/verify-windows-signing.ps1`, and uploads the `windows-x64-signed` artifact.
   - `publish` runs only after the build jobs and `sign-windows` succeed. It downloads `windows-x64-signed` when `signed == 'true'` and `windows-x64-assets` otherwise. It scopes `contents: write` for the release plus `id-token: write` and `attestations: write` strictly for keyless Sigstore blob signing and GitHub build provenance. Updater private keys are exposed only to the update-metadata generation step, never to build or `sign-windows` jobs.
3. **Ordering in `publish`:** generate optional signed updater metadata -> keyless `cosign sign-blob` and `cosign verify-blob` for the AppImage, `.deb`, and NSIS installer -> write and verify `SHA256SUMS.txt` (including present Sigstore bundles) -> verify update metadata -> create GitHub build provenance attestations for `release/*` -> create the GitHub Release. The existing release is never overwritten.
4. **Third-party bundled binaries:** The Windows installer bundles static workers (`whisper-cli.exe`, `llama-completion.exe`, and `hewn-whisper-helper.exe`) compiled from pinned, SHA-256-verified upstream sources by `scripts/bundle-workers-windows.ps1`. Afterquill does **not** assume these third-party or modified-upstream binaries are eligible for SignPath Foundation signing. `.signpath/artifact-configuration.xml` signs only the outer NSIS installer PE and intentionally does not list the worker executables; do not add them without explicit confirmation from SignPath.
   - NSIS is treated as a single PE file by SignPath, so the outer installer Authenticode signature does not recursively sign embedded executables (`afterquill.exe` or the workers).
   - Both worker bundle scripts already write `resources/worker/LICENSES.txt` with pinned upstream commits and MIT references. Embedding or confirming the full upstream whisper.cpp/llama.cpp license texts remains a follow-up tracked in [`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md); do not edit the bundle scripts for this policy change because their hashes key the CI worker caches.
5. **Governance and release approval:**
   - **Team / roles:** _Pending owner confirmation before SignPath submission._ At minimum, name SignPath organization admins, signing-policy authors, and release approvers, with two-factor authentication required on both GitHub and SignPath.
   - **Manual approval gate:** Configure the SignPath production signing policy with manual reviewer approval. Optionally add a GitHub Environment with required reviewers on the `sign-windows` job.
   - **Privacy:** Afterquill does not transfer information to other networked systems unless specifically requested by the user. See [`docs/PRIVACY.md`](PRIVACY.md) for the full privacy boundary.

## SignPath Foundation prerequisites

Before the first signed Windows release:

- The repository is public under `NullKindLabs/afterquill` and has an OSI-approved license (`LICENSE`, MIT) and a privacy policy ([`docs/PRIVACY.md`](PRIVACY.md)).
- The release is built from source in GitHub Actions on GitHub-hosted runners. SignPath's OSS check requires all jobs leading up to the signing request to run on GitHub-hosted agents; every job in `release.yml` uses GitHub-hosted runners.
- The SignPath GitHub trusted build system is linked to the SignPath organization/project (and the SignPath GitHub App is installed if required by SignPath).
- Maintainers have MFA enabled on GitHub and SignPath, with a named team and documented roles (pending owner confirmation above).
- A SignPath project exists with a production signing policy (manual approval recommended/required) and an artifact configuration matching `.signpath/artifact-configuration.xml`.

## How to verify downloads

### Checksums (all platforms)

Download the installer and `SHA256SUMS.txt` from the same GitHub Release page, then run:

```bash
# Linux (GNU coreutils); download all listed files or add --ignore-missing
sha256sum -c SHA256SUMS.txt
```

```bash
# macOS; download all listed files into the same directory
shasum -a 256 -c SHA256SUMS.txt
```

```powershell
# Windows (PowerShell): compare the file hash with its line in SHA256SUMS.txt
$version = "0.1.0-beta.1"
$installer = "Afterquill_${version}_x64-setup.exe"
(Get-FileHash ".\$installer" -Algorithm SHA256).Hash
Select-String -Path .\SHA256SUMS.txt -Pattern ("  " + [regex]::Escape($installer) + "$")
```

### Linux and Windows keyless Sigstore bundles (`.sigstore.json`)

Install [`cosign`](https://docs.sigstore.dev/cosign/system_config/installation/), download the installer and its matching `.sigstore.json` bundle from the same release, set `VERSION` to the exact release version you downloaded, and verify:

```bash
VERSION="0.1.0-beta.1"
FILE="Afterquill_${VERSION}_amd64.AppImage"
cosign verify-blob \
  --bundle "${FILE}.sigstore.json" \
  --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
  --certificate-identity "https://github.com/NullKindLabs/afterquill/.github/workflows/release.yml@refs/tags/v${VERSION}" \
  "${FILE}"
```

Repeat with `FILE="Afterquill_${VERSION}_amd64.deb"` or `FILE="Afterquill_${VERSION}_x64-setup.exe"`.

Using the exact `--certificate-identity` ensures the bundle matches the requested release tag (not an older release renamed to a newer version). The bundles prove the blob was signed keylessly by the official `NullKindLabs/afterquill` release workflow on that tag push. They do not replace Windows Authenticode.

### GitHub build provenance attestations

With the [GitHub CLI](https://cli.github.com/) and a public repository, verify each installer against the exact release tag and workflow:

```bash
VERSION="0.1.0-beta.1"
for FILE in \
  "Afterquill_${VERSION}_amd64.AppImage" \
  "Afterquill_${VERSION}_amd64.deb" \
  "Afterquill_${VERSION}_x64-setup.exe"; do
  gh attestation verify "${FILE}" \
    --repo "NullKindLabs/afterquill" \
    --source-ref "refs/tags/v${VERSION}" \
    --signer-workflow "NullKindLabs/afterquill/.github/workflows/release.yml"
done
```

### Windows Authenticode (once SignPath Foundation onboarding is active)

```powershell
# From a clone of this repository; set $version to the downloaded release version.
$version = "0.1.0-beta.1"
$installer = ".\Afterquill_${version}_x64-setup.exe"
.\scripts\verify-windows-signing.ps1 -Path $installer

# Once SignPath issues the certificate, optionally require a signer subject substring.
# "SignPath Foundation" is illustrative; confirm the exact issued subject first.
.\scripts\verify-windows-signing.ps1 -Path $installer -ExpectedSubject "SignPath Foundation"
```

The script requires `Get-AuthenticodeSignature` status `Valid`, a signer certificate, and a timestamp counter-signature by default; `-ExpectedSubject` is an optional case-insensitive substring match (not a wildcard pattern). `-AllowMissingTimestamp` exists for local diagnostics only and must not be used to accept a release artifact. The script exits non-zero on any missing, empty, unsigned, untrusted, untimestamped, or subject-mismatched file.

Alternatively, with the Windows SDK `signtool`:

```powershell
$version = "0.1.0-beta.1"
signtool verify /pa /all /v ".\Afterquill_${version}_x64-setup.exe"
```

Until SignPath onboarding is complete, `verify-windows-signing.ps1` will report a non-`Valid` status for the unsigned installer; that is expected today. Verify the Sigstore bundle and GitHub attestation instead.

## Remaining external steps (SignPath Foundation onboarding)

Repository files alone cannot issue a Windows certificate. After merging this branch:

1. Confirm `main` and `v*` tag protection/rulesets and enable MFA for all maintainers.
2. Fill in the named team/roles above (SignPath organization admins, signing-policy authors, release approvers) and submit the project application to [SignPath Foundation](https://signpath.org/terms).
3. Clarify with SignPath whether `hewn-whisper-helper.exe` (locally modified `whisper.cpp` source) and the bundled upstream `whisper-cli.exe` / `llama-completion.exe` may be signed, should remain unsigned inside a signed installer, or need a separate artifact configuration. Do not add them to `.signpath/artifact-configuration.xml` without written confirmation.
4. Create the SignPath project, production signing policy (with manual approval), and artifact configuration matching `.signpath/artifact-configuration.xml`; upload a sample `windows-x64-assets` GitHub artifact to confirm the ZIP layout.
5. Configure GitHub repository variables and secret:
   - Variable `SIGNPATH_ORGANIZATION_ID`
   - Variable `SIGNPATH_PROJECT_SLUG`
   - Variable `SIGNPATH_SIGNING_POLICY_SLUG`
   - Variable `SIGNPATH_ARTIFACT_CONFIGURATION_SLUG`
   - Secret `SIGNPATH_API_TOKEN`
   - Optional variable `SIGNPATH_EXPECTED_SIGNER_SUBJECT` (checked by `scripts/verify-windows-signing.ps1`; confirm the actual subject from a signed sample)
6. To also sign `afterquill.exe` **inside** the NSIS installer, split `build-windows` into `build-app -> sign-app -> bundle-nsis -> sign-installer` after onboarding approves the artifact layout and scope. SignPath treats the NSIS installer as a single PE file and does not recursively sign embedded binaries.
7. Test on a new `v*` prerelease tag: verify `Afterquill_<v>_x64-setup.exe` with `verify-windows-signing.ps1` and `signtool`, install it on Windows 11, and check the installed `afterquill.exe` and workers (expected to remain unsigned until step 3/6).
8. Follow up on worker license notices: `resources/worker/LICENSES.txt` currently summarizes pinned upstream commits and MIT licensing but references rather than embeds the full upstream license texts. Confirm and include full notices per [`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md) without changing the worker bundle scripts' cache hashes.
