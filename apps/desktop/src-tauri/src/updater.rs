//! Native signed updater for the desktop shell (Windows NSIS and Linux AppImage).
//!
//! The updater is backed by `tauri-plugin-updater` (the same Rust plugin that powers Tauri 2's
//! JavaScript API), but all orchestration lives in Rust so the UI cannot bypass the idle
//! safeguards, signature verification or the manual fallbacks:
//!
//! - Checks and downloads go through Tauri's updater plugin, which validates the downloaded
//!   artifact against the minisign/Ed25519 public key compiled in from
//!   `AFTERQUILL_TAURI_PUBLIC_KEY` (`option_env!`). No private key or signing command lives in
//!   this application.
//! - The worker endpoint (`/api/afterquill/latest.json`) is tried first. When it is not deployed
//!   or unreachable, the GitHub releases API is queried with conditional requests (ETag) at a
//!   conservative 15-minute background cadence.
//! - Every download URL must be an official `github.com/NullKindLabs/afterquill/releases/download/...`
//!   asset for the exact announced version and expected bundle filename. Anything else, a missing
//!   manifest, an unsigned/old release, a `.deb` install or a build without the public key moves
//!   to a manual fallback that only opens the official GitHub releases page on user action.
//! - Background checks are silent (no popover, no spinner) and run at launch, every 5 minutes
//!   while awake and idle, and immediately after an overdue wake (wall-clock scheduler). They back
//!   off on network errors, deduplicate in-flight checks, and never run during recording,
//!   transcribing, an active shortcut, an uncommitted review draft, a model download, or when the
//!   user opted out.
//! - Downloading and verifying never installs anything. Installing/restarting happens only after
//!   the explicit Restart action, only while idle, and re-verifies the signed bytes in the plugin.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, Once};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use base64::Engine as _;
use semver::Version;
use serde::{Deserialize, Serialize};
use tauri::{AppHandle, Emitter};
use tauri_plugin_updater::{Error as UpdaterError, Update, UpdaterExt};
use url::Url;

use crate::AppState;

pub const EVENT_UPDATER: &str = "hewn://updater";
pub const OFFICIAL_RELEASES_URL: &str = "https://github.com/NullKindLabs/afterquill/releases";
pub const WORKER_LATEST_URL: &str =
    "https://nullkindlabs.nullkindlabs-team.workers.dev/api/afterquill/latest.json";
pub const GITHUB_RELEASES_API_URL: &str =
    "https://api.github.com/repos/NullKindLabs/afterquill/releases?per_page=20";
pub const GITHUB_REPO_OWNER: &str = "NullKindLabs";
pub const GITHUB_REPO_NAME: &str = "afterquill";

const CHECK_TIMEOUT: Duration = Duration::from_secs(15);
const SCHEDULER_TICK_MS: u64 = 15_000;
pub const BASE_INTERVAL_MS: u64 = 5 * 60 * 1000;
pub const FALLBACK_INTERVAL_MS: u64 = 15 * 60 * 1000;
pub const MAX_BACKOFF_MS: u64 = 60 * 60 * 1000;
const MAX_NOTES_CHARS: usize = 6000;
const PROGRESS_EMIT_INTERVAL: Duration = Duration::from_millis(120);

const FRIENDLY_CHECK_ERROR: &str =
    "Couldn't check for updates. Check your connection and try again.";
const FRIENDLY_DOWNLOAD_ERROR: &str =
    "The update could not be downloaded safely. Nothing was installed. Check your connection and try again.";
const FRIENDLY_VERIFY_ERROR: &str =
    "The update signature could not be verified, so nothing was installed. Open GitHub releases to download manually.";
const FRIENDLY_INSTALL_ERROR: &str =
    "Could not install the update. Nothing was installed. Retry or open GitHub releases to download manually.";

fn parse_version(value: &str) -> Option<Version> {
    Version::parse(value.trim().trim_start_matches('v')).ok()
}

fn decode_base64_text(value: &str) -> Option<String> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return None;
    }
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(trimmed)
        .ok()?;
    String::from_utf8(bytes).ok()
}

/// The public key is compiled in from the build-step environment variable; no key is committed
/// to the repository. Missing, empty or malformed values disable in-app updates and keep the
/// manual GitHub Releases fallback available.
pub fn compiled_pubkey() -> Option<String> {
    let raw = option_env!("AFTERQUILL_TAURI_PUBLIC_KEY")?;
    validate_pubkey(raw)
}

pub fn validate_pubkey(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let decoded = decode_base64_text(trimmed)?;
    let mut lines = decoded.lines().map(str::trim).filter(|line| !line.is_empty());
    let first = lines.next()?;
    if !first.starts_with("untrusted comment:") {
        return None;
    }
    let key_line = lines.next()?;
    let key_bytes = base64::engine::general_purpose::STANDARD.decode(key_line).ok()?;
    if key_bytes.len() != 42 || !matches!(&key_bytes[0..2], b"Ed" | b"ED" | b"SL") {
        return None;
    }
    Some(trimmed.to_string())
}

fn signature_trusted_comment(decoded: &str) -> Option<&str> {
    decoded
        .lines()
        .map(str::trim)
        .find_map(|line| line.strip_prefix("trusted comment:"))
        .map(str::trim)
        .filter(|comment| !comment.is_empty())
}

fn signature_field<'a>(trusted_comment: &'a str, name: &str) -> Option<&'a str> {
    let prefix = format!("{name}:");
    trusted_comment
        .split('\t')
        .find_map(|field| field.trim().strip_prefix(&prefix))
        .map(str::trim)
        .filter(|value| !value.is_empty())
}

fn signature_version_field(trusted_comment: &str) -> Option<&str> {
    signature_field(trusted_comment, "version")
}

fn signature_file_field(trusted_comment: &str) -> Option<&str> {
    signature_field(trusted_comment, "file")
}

fn versions_match(left: &str, right: &str) -> bool {
    match (parse_version(left), parse_version(right)) {
        (Some(a), Some(b)) => a == b,
        _ => left.trim().trim_start_matches('v') == right.trim().trim_start_matches('v'),
    }
}

/// Preflight check for Tauri updater signatures (base64 of a minisign signature file). The
/// plugin still performs the cryptographic verification on download and again on install; this
/// rejects unsigned/old-style manifests and catches a signed-version mismatch before downloading.
/// The release pipeline signs with `--app-version`, so the trusted comment must bind both version
/// and file name.
pub fn signature_is_acceptable(signature: &str, announced_version: &str) -> bool {
    let Some(decoded) = decode_base64_text(signature) else {
        return false;
    };
    let lines: Vec<&str> = decoded
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect();
    if lines.len() < 4 || !lines[0].starts_with("untrusted comment:") {
        return false;
    }
    let Some(trusted) = signature_trusted_comment(&decoded) else {
        return false;
    };
    let Some(signed_version) = signature_version_field(trusted) else {
        return false;
    };
    if !versions_match(signed_version, announced_version) {
        return false;
    }
    signature_file_field(trusted).is_some()
}

fn signature_file_matches(signature: &str, expected_file: &str) -> bool {
    let Some(decoded) = decode_base64_text(signature) else {
        return false;
    };
    let Some(trusted) = signature_trusted_comment(&decoded) else {
        return false;
    };
    signature_file_field(trusted).is_some_and(|file| file == expected_file)
}

fn expected_asset_filename(kind: InstallKind, version: &str) -> Option<String> {
    let version = parse_version(version)?;
    match kind {
        InstallKind::Nsis => Some(format!("Afterquill_{version}_x64-setup.exe")),
        InstallKind::AppImage => Some(format!("Afterquill_{version}_amd64.AppImage")),
        InstallKind::Deb | InstallKind::Unsupported => None,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(dead_code)]
pub enum InstallKind {
    Nsis,
    AppImage,
    Deb,
    Unsupported,
}

impl InstallKind {
    pub fn as_str(self) -> &'static str {
        match self {
            InstallKind::Nsis => "nsis",
            InstallKind::AppImage => "appimage",
            InstallKind::Deb => "deb",
            InstallKind::Unsupported => "unsupported",
        }
    }

    pub fn detect() -> Self {
        #[cfg(target_os = "windows")]
        {
            match tauri::utils::platform::bundle_type() {
                Some(tauri::utils::config::BundleType::Nsis) => InstallKind::Nsis,
                _ => InstallKind::Unsupported,
            }
        }
        #[cfg(all(unix, not(target_os = "macos")))]
        {
            match tauri::utils::platform::bundle_type() {
                Some(tauri::utils::config::BundleType::AppImage) => InstallKind::AppImage,
                Some(tauri::utils::config::BundleType::Deb) => InstallKind::Deb,
                _ => {
                    if std::env::var_os("APPIMAGE").is_some_and(|value| !value.is_empty()) {
                        InstallKind::AppImage
                    } else if std::env::current_exe()
                        .ok()
                        .is_some_and(|path| path.starts_with("/usr/bin") || path.starts_with("/usr/lib"))
                    {
                        // Unpatched or older Debian package installs still get the safe manual path.
                        InstallKind::Deb
                    } else {
                        InstallKind::Unsupported
                    }
                }
            }
        }
        #[cfg(not(any(target_os = "windows", all(unix, not(target_os = "macos")))))]
        {
            InstallKind::Unsupported
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum UpdaterPhase {
    Idle,
    Checking,
    Available,
    Downloading,
    Ready,
    UpToDate,
    Error,
    Manual,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ManualReason {
    NotConfigured,
    Deb,
    MissingManifest,
    UnverifiedManifest,
    Unsupported,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RetryAction {
    Check,
    Download,
    Restart,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateInfo {
    pub version: String,
    pub notes: Option<String>,
    pub release_url: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdaterProgress {
    pub downloaded: u64,
    pub total: Option<u64>,
    pub percent: Option<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdaterView {
    pub revision: u64,
    pub current_version: String,
    pub phase: UpdaterPhase,
    pub checking_manual: bool,
    pub manual_reason: Option<ManualReason>,
    pub update: Option<UpdateInfo>,
    pub progress: Option<UpdaterProgress>,
    pub error: Option<String>,
    pub retry: Option<RetryAction>,
    pub release_url: String,
    pub background_enabled: bool,
    pub busy_reason: Option<String>,
    pub platform: String,
    pub install_kind: String,
    pub can_check: bool,
    pub can_download: bool,
    pub can_restart: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", default)]
struct UpdaterPrefs {
    schema_version: u32,
    background_checks: bool,
}

impl Default for UpdaterPrefs {
    fn default() -> Self {
        Self {
            schema_version: 1,
            background_checks: true,
        }
    }
}

fn load_prefs(path: &Path) -> UpdaterPrefs {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|raw| serde_json::from_str::<UpdaterPrefs>(&raw).ok())
        .map(|mut prefs| {
            prefs.schema_version = 1;
            prefs
        })
        .unwrap_or_default()
}

fn save_prefs(path: &Path, prefs: &UpdaterPrefs) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("Could not create settings folder: {e}"))?;
    }
    let raw = serde_json::to_string_pretty(prefs).map_err(|e| e.to_string())?;
    std::fs::write(path, format!("{raw}\n")).map_err(|e| format!("Could not save update preferences: {e}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
    }
    Ok(())
}

pub fn manual_reason_for(kind: InstallKind, has_pubkey: bool) -> Option<ManualReason> {
    match kind {
        InstallKind::Nsis | InstallKind::AppImage => {
            if has_pubkey {
                None
            } else {
                Some(ManualReason::NotConfigured)
            }
        }
        InstallKind::Deb => Some(ManualReason::Deb),
        InstallKind::Unsupported => Some(ManualReason::Unsupported),
    }
}

fn static_manual_reason() -> Option<ManualReason> {
    manual_reason_for(InstallKind::detect(), compiled_pubkey().is_some())
}

fn official_releases_url() -> String {
    OFFICIAL_RELEASES_URL.to_string()
}

fn tag_page_url(version: &str) -> String {
    match parse_version(version) {
        Some(v) => format!("{OFFICIAL_RELEASES_URL}/tag/v{v}"),
        None => official_releases_url(),
    }
}

pub fn asset_url_is_trusted(url: &Url, version: &str, kind: InstallKind) -> bool {
    if url.scheme() != "https"
        || url.host_str() != Some("github.com")
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return false;
    }
    let Some(version) = parse_version(version) else {
        return false;
    };
    let Some(expected_file) = expected_asset_filename(kind, &version.to_string()) else {
        return false;
    };
    let expected_tag = format!("v{version}");
    let Some(mut segments) = url.path_segments() else {
        return false;
    };
    let segments: Vec<&str> = segments.by_ref().collect();
    segments.len() == 6
        && segments[0] == GITHUB_REPO_OWNER
        && segments[1] == GITHUB_REPO_NAME
        && segments[2] == "releases"
        && segments[3] == "download"
        && segments[4] == expected_tag
        && segments[5] == expected_file
}

fn trusted_release_tag_url(url: &Url, tag: &str) -> bool {
    if url.scheme() != "https"
        || url.host_str() != Some("github.com")
        || url.query().is_some()
        || url.fragment().is_some()
        || !tag.starts_with('v')
    {
        return false;
    }
    let Some(segments) = url.path_segments() else {
        return false;
    };
    let segments: Vec<&str> = segments.collect();
    segments.len() == 5
        && segments[0] == GITHUB_REPO_OWNER
        && segments[1] == GITHUB_REPO_NAME
        && segments[2] == "releases"
        && segments[3] == "tag"
        && segments[4] == tag
}

fn is_trusted_latest_json_url(url: &Url, version: &str) -> bool {
    if url.scheme() != "https"
        || url.host_str() != Some("github.com")
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return false;
    }
    let Some(version) = parse_version(version) else {
        return false;
    };
    let expected_tag = format!("v{version}");
    let Some(segments) = url.path_segments() else {
        return false;
    };
    let segments: Vec<&str> = segments.collect();
    segments.len() == 6
        && segments[0] == GITHUB_REPO_OWNER
        && segments[1] == GITHUB_REPO_NAME
        && segments[2] == "releases"
        && segments[3] == "download"
        && segments[4] == expected_tag
        && segments[5] == "latest.json"
}

pub fn plain_notes(body: Option<&str>) -> Option<String> {
    let body = body?;
    let mut cleaned = String::new();
    for ch in body.chars() {
        match ch {
            '\r' => {}
            '\n' | '\t' => cleaned.push(ch),
            c if c.is_control() => {}
            c => cleaned.push(c),
        }
    }
    let trimmed = cleaned.trim();
    if trimmed.is_empty() {
        return None;
    }
    let mut out = String::new();
    let mut blank_lines = 0usize;
    for line in trimmed.lines() {
        let line = line.trim_end();
        if line.is_empty() {
            blank_lines += 1;
            if blank_lines > 1 {
                continue;
            }
        } else {
            blank_lines = 0;
        }
        if !out.is_empty() {
            out.push('\n');
        }
        out.push_str(line);
    }
    let out = out.trim();
    if out.is_empty() {
        return None;
    }
    Some(out.chars().take(MAX_NOTES_CHARS).collect())
}

fn progress_from(downloaded: u64, total: Option<u64>) -> UpdaterProgress {
    let total = total.filter(|value| *value > 0);
    let percent = total.map(|total| {
        let value = downloaded.saturating_mul(100) / total;
        value.min(100) as u8
    });
    UpdaterProgress {
        downloaded,
        total,
        percent,
    }
}

pub fn backoff_delay_ms(consecutive_failures: u32, base_ms: u64) -> u64 {
    let exponent = consecutive_failures.saturating_sub(1).min(4);
    base_ms
        .saturating_mul(1u64 << exponent)
        .min(MAX_BACKOFF_MS)
}

pub fn is_check_due(now_ms: u64, next_check_at_ms: u64) -> bool {
    now_ms >= next_check_at_ms
}

fn next_due_after_success(now_ms: u64, via_fallback: bool) -> u64 {
    now_ms.saturating_add(if via_fallback {
        FALLBACK_INTERVAL_MS
    } else {
        BASE_INTERVAL_MS
    })
}

pub fn wall_clock_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_millis().min(u64::MAX as u128) as u64)
        .unwrap_or(0)
}

#[derive(Debug, Deserialize)]
struct GithubAsset {
    name: String,
    browser_download_url: String,
}

#[derive(Debug, Deserialize)]
struct GithubRelease {
    #[serde(default)]
    tag_name: String,
    #[serde(default)]
    html_url: String,
    #[serde(default)]
    published_at: String,
    #[serde(default)]
    draft: bool,
    #[serde(default)]
    assets: Vec<GithubAsset>,
}

fn select_newest_release(releases: &[GithubRelease]) -> Option<(Version, &GithubRelease)> {
    // Match the Worker selection: newest non-draft published release (prereleases included) by
    // published_at, with a numeric tag tie-break. Drafts and non-v tags are ignored.
    releases
        .iter()
        .filter(|release| !release.draft)
        .filter_map(|release| {
            let tag = release.tag_name.trim();
            let tag = tag.strip_prefix('v')?;
            let version = Version::parse(tag).ok()?;
            let published = time::OffsetDateTime::parse(
                release.published_at.trim(),
                &time::format_description::well_known::Rfc3339,
            )
            .ok()?;
            Some((published, version, release))
        })
        .max_by(|(left_time, left_version, _), (right_time, right_version, _)| {
            left_time
                .cmp(right_time)
                .then_with(|| left_version.cmp(right_version))
        })
        .map(|(_, version, release)| (version, release))
}

struct UpdaterInner {
    revision: u64,
    phase: UpdaterPhase,
    checking_manual: bool,
    manual_reason: Option<ManualReason>,
    update: Option<UpdateInfo>,
    pending_update: Option<Update>,
    /// Shared immutable verified installer bytes; restart takes an Arc clone (no full-buffer copy).
    verified_bytes: Option<Arc<Vec<u8>>>,
    progress: Option<UpdaterProgress>,
    error: Option<String>,
    retry: Option<RetryAction>,
    release_url: Option<String>,
    next_check_at_ms: u64,
    consecutive_failures: u32,
    use_fallback_cadence: bool,
    github_etag: Option<String>,
}

impl Default for UpdaterInner {
    fn default() -> Self {
        Self {
            revision: 0,
            phase: UpdaterPhase::Idle,
            checking_manual: false,
            manual_reason: None,
            update: None,
            pending_update: None,
            verified_bytes: None,
            progress: None,
            error: None,
            retry: None,
            release_url: None,
            // Launch is due immediately (silent background check when the app is configured and
            // idle at startup).
            next_check_at_ms: 0,
            consecutive_failures: 0,
            use_fallback_cadence: false,
            github_etag: None,
        }
    }
}

pub struct UpdaterManager {
    prefs_path: PathBuf,
    prefs: Mutex<UpdaterPrefs>,
    inner: Mutex<UpdaterInner>,
    check_in_flight: AtomicBool,
    download_in_flight: AtomicBool,
    restart_in_flight: AtomicBool,
}

impl UpdaterManager {
    pub fn new(prefs_path: PathBuf) -> Self {
        let prefs = load_prefs(&prefs_path);
        Self {
            prefs_path,
            prefs: Mutex::new(prefs),
            inner: Mutex::new(UpdaterInner::default()),
            check_in_flight: AtomicBool::new(false),
            download_in_flight: AtomicBool::new(false),
            restart_in_flight: AtomicBool::new(false),
        }
    }

    fn lock_prefs(&self) -> MutexGuard<'_, UpdaterPrefs> {
        self.prefs.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn lock(&self) -> MutexGuard<'_, UpdaterInner> {
        self.inner.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn background_enabled(&self) -> bool {
        self.lock_prefs().background_checks
    }

    /// True while an update restart owns the process. A successful restart keeps this set until
    /// process exit; only the owner of a failed install clears it.
    pub(crate) fn restart_reserved(&self) -> bool {
        self.restart_in_flight.load(Ordering::SeqCst)
    }

    fn try_reserve_restart(&self) -> bool {
        self.restart_in_flight
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_ok()
    }

    fn release_restart_after_failure(&self) -> bool {
        self.restart_in_flight
            .compare_exchange(true, false, Ordering::SeqCst, Ordering::SeqCst)
            .is_ok()
    }

    fn set_background_checks(&self, enabled: bool) -> Result<(), String> {
        let next = UpdaterPrefs {
            schema_version: 1,
            background_checks: enabled,
        };
        save_prefs(&self.prefs_path, &next)?;
        *self.lock_prefs() = next;
        Ok(())
    }

    fn set_progress(&self, progress: Option<UpdaterProgress>) {
        let mut inner = self.lock();
        inner.progress = progress;
        inner.revision = inner.revision.wrapping_add(1);
    }
}

pub fn view(app: &AppHandle, state: &AppState) -> UpdaterView {
    let manager = &state.updater;
    let current_version = app.package_info().version.to_string();
    let install_kind = InstallKind::detect();
    let static_reason = static_manual_reason();
    let background_enabled = manager.background_enabled();
    let snapshot = {
        let inner = manager.lock();
        (
            inner.revision,
            inner.phase,
            inner.checking_manual,
            inner.manual_reason,
            inner.update.clone(),
            inner.progress.clone(),
            inner.error.clone(),
            inner.retry,
            inner.release_url.clone(),
            inner.pending_update.is_some(),
            inner.verified_bytes.is_some(),
        )
    };
    let (
        revision,
        inner_phase,
        checking_manual,
        inner_manual_reason,
        update,
        progress,
        error,
        retry,
        inner_release_url,
        has_pending_update,
        has_verified_bytes,
    ) = snapshot;

    let phase = if static_reason.is_some() {
        UpdaterPhase::Manual
    } else {
        inner_phase
    };
    let manual_reason = static_reason.or(if phase == UpdaterPhase::Manual {
        inner_manual_reason
    } else {
        None
    });
    let busy_reason = state.update_block_reason().map(str::to_owned);
    let release_url = inner_release_url
        .filter(|url| {
            Url::parse(url)
                .ok()
                .is_some_and(|url| url_is_trusted_release_page(&url))
        })
        .unwrap_or_else(official_releases_url);

    let show_update = matches!(
        phase,
        UpdaterPhase::Available
            | UpdaterPhase::Downloading
            | UpdaterPhase::Ready
            | UpdaterPhase::Error
    );
    let update = if show_update { update } else { None };
    let progress = if phase == UpdaterPhase::Downloading { progress } else { None };
    let error = if phase == UpdaterPhase::Error { error } else { None };
    let retry = if phase == UpdaterPhase::Error { retry } else { None };

    let can_check = static_reason.is_none()
        && busy_reason.is_none()
        && !matches!(
            phase,
            UpdaterPhase::Checking | UpdaterPhase::Downloading
        );
    let can_download = static_reason.is_none()
        && busy_reason.is_none()
        && has_pending_update
        && (phase == UpdaterPhase::Available
            || (phase == UpdaterPhase::Error && retry == Some(RetryAction::Download)));
    let can_restart = static_reason.is_none()
        && busy_reason.is_none()
        && has_verified_bytes
        && (phase == UpdaterPhase::Ready
            || (phase == UpdaterPhase::Error && retry == Some(RetryAction::Restart)));

    UpdaterView {
        revision,
        current_version,
        phase,
        checking_manual: phase == UpdaterPhase::Checking && checking_manual,
        manual_reason,
        update,
        progress,
        error,
        retry,
        release_url,
        background_enabled,
        busy_reason,
        platform: std::env::consts::OS.to_string(),
        install_kind: install_kind.as_str().to_string(),
        can_check,
        can_download,
        can_restart,
    }
}

pub fn emit(app: &AppHandle, state: &AppState) {
    let current = view(app, state);
    let _ = app.emit(EVENT_UPDATER, current);
}

fn busy_message(reason: &str) -> String {
    match reason {
        "recording" => "Finish or cancel the recording before updating Afterquill.".into(),
        "transcribing" => "Wait for the current dictation to finish before updating Afterquill.".into(),
        "shortcut" => "Release the dictation shortcut before updating Afterquill.".into(),
        "review" => "Finish or dismiss the current review draft before updating Afterquill.".into(),
        "download" => "Wait for the local model download to finish before updating Afterquill.".into(),
        "updating" => "Afterquill is installing the update and restarting.".into(),
        _ => "Afterquill is busy. Try updating again when the current task is finished.".into(),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CheckOrigin {
    Background,
    Manual,
}

enum CheckResult {
    Update {
        update: Update,
        info: UpdateInfo,
        via_fallback: bool,
    },
    UpToDate {
        via_fallback: bool,
    },
    Manual {
        reason: ManualReason,
        release_url: String,
    },
    NetworkError {
        via_fallback: bool,
    },
}

fn is_missing_target(error: &UpdaterError) -> bool {
    matches!(
        error,
        UpdaterError::TargetsNotFound(_) | UpdaterError::TargetNotFound(_)
    )
}

/// A Linux shortcut can launch the app and start recording. Never replay that one-shot
/// request on restart. Keep argv[0], unrelated arguments and AppImage metadata intact.
#[cfg(any(test, all(unix, not(target_os = "macos"))))]
pub(crate) fn restart_env(mut env: tauri::Env) -> tauri::Env {
    let mut args = env.args_os.into_iter();
    env.args_os = args
        .next()
        .into_iter()
        .chain(args.filter(|arg| arg != "--toggle"))
        .collect();
    env
}

async fn check_manifest_url(
    app: &AppHandle,
    pubkey: &str,
    endpoint: Url,
) -> Result<Option<Update>, UpdaterError> {
    let updater = app
        .updater_builder()
        // On Windows the default hook hides windows and drops the tray BEFORE ShellExecuteW
        // can fail. Keep the UI alive for retry. On success the plugin exits immediately.
        // The plugin ignores this hook on other platforms.
        .on_before_exit(|| {})
        .pubkey(pubkey.to_owned())
        .endpoints(vec![endpoint])?
        .timeout(CHECK_TIMEOUT)
        .build()?;
    updater.check().await
}

fn validate_update_metadata(update: &Update, kind: InstallKind) -> Result<UpdateInfo, ManualReason> {
    if !asset_url_is_trusted(&update.download_url, &update.version, kind) {
        return Err(ManualReason::UnverifiedManifest);
    }
    if !signature_is_acceptable(&update.signature, &update.version) {
        return Err(ManualReason::UnverifiedManifest);
    }
    let Some(expected_file) = expected_asset_filename(kind, &update.version) else {
        return Err(ManualReason::UnverifiedManifest);
    };
    if !signature_file_matches(&update.signature, &expected_file) {
        return Err(ManualReason::UnverifiedManifest);
    }
    Ok(UpdateInfo {
        version: update.version.clone(),
        notes: plain_notes(update.body.as_deref()),
        release_url: tag_page_url(&update.version),
    })
}

#[allow(deprecated)] // Same ring provider used by tauri-plugin-updater's rustls-tls feature.
fn ensure_tls_provider() {
    static INSTALL: Once = Once::new();
    INSTALL.call_once(|| {
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

fn github_client(current_version: &str) -> Result<reqwest::Client, String> {
    ensure_tls_provider();
    reqwest::Client::builder()
        .user_agent(format!("Afterquill/{current_version} updater"))
        .timeout(CHECK_TIMEOUT)
        .build()
        .map_err(|error| error.to_string())
}

enum GithubFetch {
    NotModified,
    Releases {
        items: Vec<GithubRelease>,
        etag: Option<String>,
    },
}

async fn fetch_github_releases(
    client: &reqwest::Client,
    etag: Option<&str>,
) -> Result<GithubFetch, String> {
    let mut request = client
        .get(GITHUB_RELEASES_API_URL)
        .header("Accept", "application/vnd.github+json")
        .header("X-GitHub-Api-Version", "2022-11-28");
    if let Some(etag) = etag {
        request = request.header("If-None-Match", etag);
    }
    let response = request.send().await.map_err(|error| error.to_string())?;
    if response.status() == reqwest::StatusCode::NOT_MODIFIED {
        return Ok(GithubFetch::NotModified);
    }
    if !response.status().is_success() {
        return Err(format!("GitHub releases returned HTTP {}", response.status()));
    }
    let etag = response
        .headers()
        .get("etag")
        .and_then(|value| value.to_str().ok())
        .map(str::to_owned);
    let items: Vec<GithubRelease> = response.json().await.map_err(|error| error.to_string())?;
    Ok(GithubFetch::Releases { items, etag })
}

async fn check_github_fallback(
    app: &AppHandle,
    state: &Arc<AppState>,
    pubkey: &str,
    kind: InstallKind,
    current: &Version,
) -> CheckResult {
    let current_version = current.to_string();
    let Ok(client) = github_client(&current_version) else {
        return CheckResult::NetworkError { via_fallback: true };
    };
    let etag = state.updater.lock().github_etag.clone();
    let fetched = match fetch_github_releases(&client, etag.as_deref()).await {
        Ok(fetched) => fetched,
        Err(_) => return CheckResult::NetworkError { via_fallback: true },
    };
    let (items, new_etag) = match fetched {
        // The ETag is stored only for a release list without a newer version (see below).
        GithubFetch::NotModified => {
            return CheckResult::UpToDate { via_fallback: true };
        }
        GithubFetch::Releases { items, etag } => (items, etag),
    };
    let newest = select_newest_release(&items).filter(|(version, _)| version > current);
    // Remember the ETag only when this list has nothing newer. Otherwise a failed manifest request
    // would be followed by "304 Not Modified", which would hide the update.
    state.updater.lock().github_etag = if newest.is_none() { new_etag } else { None };
    let Some((version, release)) = newest else {
        return CheckResult::UpToDate { via_fallback: true };
    };
    let tag = release.tag_name.trim().to_string();
    let release_url = match Url::parse(release.html_url.trim()) {
        Ok(url) if trusted_release_tag_url(&url, &tag) => release.html_url.trim().to_string(),
        _ => {
            return CheckResult::Manual {
                reason: ManualReason::UnverifiedManifest,
                release_url: official_releases_url(),
            };
        }
    };
    let Some(asset) = release.assets.iter().find(|asset| asset.name == "latest.json") else {
        return CheckResult::Manual {
            reason: ManualReason::MissingManifest,
            release_url,
        };
    };
    let asset_url = match Url::parse(asset.browser_download_url.trim()) {
        Ok(url) if is_trusted_latest_json_url(&url, &version.to_string()) => url,
        _ => {
            return CheckResult::Manual {
                reason: ManualReason::UnverifiedManifest,
                release_url,
            };
        }
    };
    match check_manifest_url(app, pubkey, asset_url).await {
        Ok(Some(update)) => match validate_update_metadata(&update, kind) {
            Ok(info) => CheckResult::Update {
                update,
                info,
                via_fallback: true,
            },
            Err(reason) => CheckResult::Manual {
                reason,
                release_url: tag_page_url(&update.version),
            },
        },
        Ok(None) => CheckResult::UpToDate { via_fallback: true },
        Err(error) if is_missing_target(&error) || matches!(error, UpdaterError::ReleaseNotFound | UpdaterError::Serialization(_)) => {
            CheckResult::Manual {
                reason: ManualReason::MissingManifest,
                release_url,
            }
        }
        Err(_) => CheckResult::NetworkError { via_fallback: true },
    }
}

async fn perform_check(
    app: &AppHandle,
    state: &Arc<AppState>,
    pubkey: &str,
    kind: InstallKind,
    current: &Version,
) -> CheckResult {
    let worker_url = match Url::parse(WORKER_LATEST_URL) {
        Ok(url) => url,
        Err(_) => return CheckResult::NetworkError { via_fallback: false },
    };
    match check_manifest_url(app, pubkey, worker_url).await {
        Ok(Some(update)) => match validate_update_metadata(&update, kind) {
            Ok(info) => CheckResult::Update {
                update,
                info,
                via_fallback: false,
            },
            Err(reason) => CheckResult::Manual {
                reason,
                release_url: tag_page_url(&update.version),
            },
        },
        Ok(None) => CheckResult::UpToDate { via_fallback: false },
        Err(error) if is_missing_target(&error) => CheckResult::Manual {
            reason: ManualReason::MissingManifest,
            release_url: official_releases_url(),
        },
        Err(_) => check_github_fallback(app, state, pubkey, kind, current).await,
    }
}

/// States a silent check may replace. A running download, a verified update waiting for Restart
/// and a failed install must stay as they are.
fn background_check_allowed(inner: &UpdaterInner) -> bool {
    match inner.phase {
        UpdaterPhase::Idle
        | UpdaterPhase::UpToDate
        | UpdaterPhase::Available
        | UpdaterPhase::Manual => true,
        UpdaterPhase::Error => inner.retry != Some(RetryAction::Restart),
        UpdaterPhase::Checking | UpdaterPhase::Downloading | UpdaterPhase::Ready => false,
    }
}

fn clear_update_state(inner: &mut UpdaterInner) {
    inner.manual_reason = None;
    inner.update = None;
    inner.pending_update = None;
    inner.verified_bytes = None;
    inner.progress = None;
    inner.error = None;
    inner.retry = None;
}

impl UpdaterManager {
    /// Claims the single check slot. The slot changes only while `inner` is locked, so a manual
    /// request either starts a check or joins one whose result has not been applied yet. A manual
    /// request shows the check; a background check leaves the visible state untouched. A manual
    /// request does nothing once an update was found, because the user already sees it.
    fn begin_check(&self, origin: CheckOrigin) -> bool {
        let mut inner = self.lock();
        if origin == CheckOrigin::Manual
            && matches!(
                inner.phase,
                UpdaterPhase::Available | UpdaterPhase::Downloading | UpdaterPhase::Ready
            )
        {
            return false;
        }
        let started = self
            .check_in_flight
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_ok();
        if origin == CheckOrigin::Manual {
            clear_update_state(&mut inner);
            inner.phase = UpdaterPhase::Checking;
            inner.checking_manual = true;
            inner.revision = inner.revision.wrapping_add(1);
        }
        started
    }

    fn finish_check(&self, result: CheckResult, now: u64) {
        let mut inner = self.lock();
        apply_check_result(&mut inner, result, now);
        inner.revision = inner.revision.wrapping_add(1);
        self.check_in_flight.store(false, Ordering::SeqCst);
    }
}

fn apply_check_result(inner: &mut UpdaterInner, result: CheckResult, now: u64) {
    // A user who asked while a background check was running gets that check's result.
    let manual = inner.phase == UpdaterPhase::Checking && inner.checking_manual;
    inner.checking_manual = false;
    // The user may have started a download while a background check was running.
    let applies = manual || background_check_allowed(inner);
    match result {
        CheckResult::Update {
            update,
            info,
            via_fallback,
        } => {
            if applies {
                clear_update_state(inner);
                inner.phase = UpdaterPhase::Available;
                inner.release_url = Some(info.release_url.clone());
                inner.pending_update = Some(update);
                inner.update = Some(info);
            }
            inner.consecutive_failures = 0;
            inner.use_fallback_cadence = via_fallback;
            inner.next_check_at_ms = next_due_after_success(now, via_fallback);
        }
        CheckResult::UpToDate { via_fallback } => {
            if applies {
                // Keep an "up to date" answer the user may still be reading.
                let keep_answer = manual || inner.phase == UpdaterPhase::UpToDate;
                clear_update_state(inner);
                inner.phase = if keep_answer {
                    UpdaterPhase::UpToDate
                } else {
                    UpdaterPhase::Idle
                };
            }
            inner.consecutive_failures = 0;
            inner.use_fallback_cadence = via_fallback;
            inner.next_check_at_ms = next_due_after_success(now, via_fallback);
        }
        CheckResult::Manual {
            reason,
            release_url,
        } => {
            if applies {
                clear_update_state(inner);
                inner.phase = UpdaterPhase::Manual;
                inner.manual_reason = Some(reason);
                inner.release_url = Some(release_url);
            }
            inner.consecutive_failures = 0;
            // The manifest may still be published later, so keep looking at the slower cadence.
            inner.next_check_at_ms = next_due_after_success(now, true);
        }
        CheckResult::NetworkError { via_fallback } => {
            if via_fallback {
                inner.use_fallback_cadence = true;
            }
            // Background failures are silent and keep what the user already sees.
            if manual {
                clear_update_state(inner);
                inner.phase = UpdaterPhase::Error;
                inner.error = Some(FRIENDLY_CHECK_ERROR.to_string());
                inner.retry = Some(RetryAction::Check);
            }
            inner.consecutive_failures = inner.consecutive_failures.saturating_add(1);
            let base = if inner.use_fallback_cadence {
                FALLBACK_INTERVAL_MS
            } else {
                BASE_INTERVAL_MS
            };
            inner.next_check_at_ms =
                now.saturating_add(backoff_delay_ms(inner.consecutive_failures, base));
        }
    }
}

async fn run_check(app: &AppHandle, state: &Arc<AppState>, origin: CheckOrigin) {
    let manager = &state.updater;
    let started = manager.begin_check(origin);
    if origin == CheckOrigin::Manual {
        emit(app, state);
    }
    if !started {
        return;
    }

    let result = match compiled_pubkey() {
        Some(pubkey) => {
            let current = app.package_info().version.clone();
            let kind = InstallKind::detect();
            perform_check(app, state, &pubkey, kind, &current).await
        }
        None => CheckResult::Manual {
            reason: ManualReason::NotConfigured,
            release_url: official_releases_url(),
        },
    };
    manager.finish_check(result, wall_clock_ms());
    emit(app, state);
}

fn friendly_download_error(error: &UpdaterError) -> String {
    match error {
        UpdaterError::Minisign(_)
        | UpdaterError::Base64(_)
        | UpdaterError::SignatureUtf8(_)
        | UpdaterError::SignedVersionMismatch { .. }
        | UpdaterError::MissingSignedVersion => FRIENDLY_VERIFY_ERROR.to_string(),
        UpdaterError::InvalidUpdaterFormat | UpdaterError::BinaryNotFoundInArchive => {
            "The update package format is not valid for this install. Nothing was installed. Open GitHub releases to download manually.".to_string()
        }
        _ => FRIENDLY_DOWNLOAD_ERROR.to_string(),
    }
}

async fn download_with_progress(
    app: &AppHandle,
    state: &Arc<AppState>,
    update: &Update,
) -> Result<Vec<u8>, UpdaterError> {
    let progress_state = state.clone();
    let progress_app = app.clone();
    let mut downloaded: u64 = 0;
    let mut total: Option<u64> = None;
    let mut last_emit = Instant::now() - PROGRESS_EMIT_INTERVAL;
    let mut last_percent: Option<u8> = None;
    update
        .download(
            move |chunk_length, content_length| {
                downloaded = downloaded.saturating_add(chunk_length as u64);
                if total.is_none() {
                    total = content_length;
                }
                let progress = progress_from(downloaded, total);
                let now = Instant::now();
                let should_emit = progress.percent != last_percent
                    || now.duration_since(last_emit) >= PROGRESS_EMIT_INTERVAL;
                if should_emit {
                    last_emit = now;
                    last_percent = progress.percent;
                    progress_state.updater.set_progress(Some(progress));
                    emit(&progress_app, &progress_state);
                }
            },
            || {},
        )
        .await
}

fn apply_download_error(state: &AppState, message: String, retry: RetryAction) {
    let mut inner = state.updater.lock();
    inner.phase = UpdaterPhase::Error;
    inner.error = Some(message);
    inner.retry = Some(retry);
    inner.progress = None;
    inner.checking_manual = false;
    inner.revision = inner.revision.wrapping_add(1);
}

#[tauri::command]
pub fn updater_status(app: AppHandle, state: tauri::State<'_, Arc<AppState>>) -> UpdaterView {
    view(&app, &state)
}

#[tauri::command]
pub async fn updater_check(
    app: AppHandle,
    state: tauri::State<'_, Arc<AppState>>,
    manual: bool,
) -> Result<UpdaterView, String> {
    let s = state.inner().clone();
    if !manual {
        return Err("Background checks run on the updater schedule.".into());
    }
    if static_manual_reason().is_some() {
        return Ok(view(&app, &s));
    }
    if let Some(reason) = s.update_block_reason() {
        return Err(busy_message(reason));
    }
    run_check(&app, &s, CheckOrigin::Manual).await;
    Ok(view(&app, &s))
}

#[tauri::command]
pub async fn updater_download(
    app: AppHandle,
    state: tauri::State<'_, Arc<AppState>>,
) -> Result<UpdaterView, String> {
    let s = state.inner().clone();
    if static_manual_reason().is_some() {
        return Ok(view(&app, &s));
    }
    if let Some(reason) = s.update_block_reason() {
        return Err(busy_message(reason));
    }
    if s.updater
        .download_in_flight
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return Ok(view(&app, &s));
    }
    // Take the update and enter Downloading under one lock, so that a background check cannot
    // replace the pending update in between.
    let update = {
        let mut inner = s.updater.lock();
        let allowed = inner.phase == UpdaterPhase::Available
            || (inner.phase == UpdaterPhase::Error && inner.retry == Some(RetryAction::Download));
        let update = inner.pending_update.clone().filter(|_| allowed);
        if update.is_some() {
            inner.phase = UpdaterPhase::Downloading;
            inner.checking_manual = false;
            inner.error = None;
            inner.retry = None;
            inner.verified_bytes = None;
            inner.progress = Some(progress_from(0, None));
            inner.revision = inner.revision.wrapping_add(1);
        }
        update
    };
    let Some(update) = update else {
        s.updater.download_in_flight.store(false, Ordering::SeqCst);
        return Err("No update is ready to download.".into());
    };
    emit(&app, &s);

    let result = download_with_progress(&app, &s, &update).await;
    s.updater.download_in_flight.store(false, Ordering::SeqCst);
    match result {
        Ok(bytes) => {
            let version_ok = signature_version_ok_after_verification(&update.signature, &update.version);
            if version_ok {
                let mut inner = s.updater.lock();
                inner.verified_bytes = Some(Arc::new(bytes));
                inner.phase = UpdaterPhase::Ready;
                inner.progress = None;
                inner.error = None;
                inner.retry = None;
                inner.revision = inner.revision.wrapping_add(1);
            } else {
                let mut inner = s.updater.lock();
                inner.pending_update = None;
                inner.update = None;
                inner.verified_bytes = None;
                inner.phase = UpdaterPhase::Error;
                inner.error = Some(
                    "The update signature does not match the advertised version. Nothing was installed."
                        .to_string(),
                );
                inner.retry = Some(RetryAction::Check);
                inner.progress = None;
                inner.revision = inner.revision.wrapping_add(1);
            }
        }
        Err(error) => {
            let message = friendly_download_error(&error);
            apply_download_error(&s, message, RetryAction::Download);
        }
    }
    emit(&app, &s);
    Ok(view(&app, &s))
}

fn signature_version_ok_after_verification(signature: &str, announced_version: &str) -> bool {
    let Some(decoded) = decode_base64_text(signature) else {
        return false;
    };
    let Some(trusted) = signature_trusted_comment(&decoded) else {
        return false;
    };
    match signature_version_field(trusted) {
        Some(signed_version) => versions_match(signed_version, announced_version),
        None => true,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RestartReservation {
    AlreadyReserved,
    Reserved,
}

/// Atomically admit an update restart against capture startup and pipeline handoff.
///
/// `dictation_admission` serializes this check/reservation with `begin_dictation` (hotkey and
/// click/tray/socket/startup capture startups) and with `stop_recording_and_transcribe_at`
/// (recording -> busiest pipeline handoff). The dedicated restart reservation is separate from
/// `pipeline_busy`, so restart never steals or clears the pipeline owner's flag. Once reserved it
/// stays set on success until process exit; only a failed install owned by this restart releases
/// it. A concurrent duplicate restart returns `AlreadyReserved` without starting another install.
fn reserve_restart_slot(state: &AppState) -> Result<RestartReservation, String> {
    let _admission = state.dictation_admission();
    if state.updater.restart_reserved() {
        return Ok(RestartReservation::AlreadyReserved);
    }
    if let Some(reason) = state.update_block_reason() {
        return Err(busy_message(reason));
    }
    let ready = {
        let inner = state.updater.lock();
        (matches!(inner.phase, UpdaterPhase::Ready)
            || (inner.phase == UpdaterPhase::Error && inner.retry == Some(RetryAction::Restart)))
            && inner.verified_bytes.is_some()
    };
    if !ready {
        return Err("No verified update is ready to restart.".into());
    }
    if !state.updater.try_reserve_restart() {
        return Ok(RestartReservation::AlreadyReserved);
    }
    Ok(RestartReservation::Reserved)
}

/// Bookkeeping for a failed install while the caller owns the restart reservation. Keeps the
/// same shared verified-buffer allocation (no full-buffer copy), restores Ready-for-retry error
/// state, and releases only this owner's dedicated restart reservation. Caller emits the view.
fn restore_failed_install_state(state: &AppState, bytes: Arc<Vec<u8>>) -> String {
    {
        let mut inner = state.updater.lock();
        inner.verified_bytes = Some(bytes);
        inner.phase = UpdaterPhase::Error;
        inner.error = Some(FRIENDLY_INSTALL_ERROR.to_string());
        inner.retry = Some(RetryAction::Restart);
        inner.progress = None;
        inner.revision = inner.revision.wrapping_add(1);
    }
    let released = state.updater.release_restart_after_failure();
    debug_assert!(released, "failed-install recovery must own the restart reservation");
    FRIENDLY_INSTALL_ERROR.to_string()
}

#[tauri::command]
pub async fn updater_restart(
    app: AppHandle,
    state: tauri::State<'_, Arc<AppState>>,
) -> Result<(), String> {
    let s = state.inner().clone();
    if static_manual_reason().is_some() {
        return Err("This install updates manually from GitHub Releases.".into());
    }
    let s_gate = s.clone();
    let reservation = tauri::async_runtime::spawn_blocking(move || reserve_restart_slot(&s_gate))
        .await
        .map_err(|error| format!("restart admission task failed: {error}"))??;
    if reservation == RestartReservation::AlreadyReserved {
        return Ok(());
    }

    // Reservation is held: move only cheap clones (Update metadata and Arc to verified bytes).
    let (update, bytes) = {
        let inner = s.updater.lock();
        (inner.pending_update.clone(), inner.verified_bytes.clone())
    };
    let (Some(update), Some(bytes)) = (update, bytes) else {
        let message = "No verified update is ready to restart.".to_string();
        s.updater.release_restart_after_failure();
        return Err(message);
    };
    let bytes_for_join_error = bytes.clone();

    let install_result = tauri::async_runtime::spawn_blocking(move || {
        let result = update.install(bytes.as_slice());
        (bytes, result)
    })
    .await;
    match install_result {
        Ok((_, Ok(()))) => {
            // Keep the restart reservation set until process exit: no capture/pipeline/duplicate
            // restart may start while the process is restarting. Windows exits inside the plugin
            // after launching the NSIS installer; Linux/macOS replaced the binary on disk.
            app.request_restart();
            Ok(())
        }
        Ok((bytes, Err(_))) => {
            let message = restore_failed_install_state(&s, bytes);
            emit(&app, &s);
            Err(message)
        }
        Err(_) => {
            let message = restore_failed_install_state(&s, bytes_for_join_error);
            emit(&app, &s);
            Err(message)
        }
    }
}

#[tauri::command]
pub fn updater_dismiss(app: AppHandle, state: tauri::State<'_, Arc<AppState>>) -> UpdaterView {
    let s = state.inner().clone();
    {
        let mut inner = s.updater.lock();
        match inner.phase {
            UpdaterPhase::UpToDate => {
                inner.phase = UpdaterPhase::Idle;
                inner.error = None;
                inner.retry = None;
                inner.revision = inner.revision.wrapping_add(1);
            }
            UpdaterPhase::Error => {
                inner.error = None;
                inner.retry = None;
                inner.progress = None;
                if inner.verified_bytes.is_some() {
                    inner.phase = UpdaterPhase::Ready;
                } else if inner.pending_update.is_some() {
                    inner.phase = UpdaterPhase::Available;
                } else {
                    inner.phase = UpdaterPhase::Idle;
                }
                inner.revision = inner.revision.wrapping_add(1);
            }
            _ => {}
        }
    }
    emit(&app, &s);
    view(&app, &s)
}

#[tauri::command]
pub fn updater_set_background_checks(
    app: AppHandle,
    state: tauri::State<'_, Arc<AppState>>,
    enabled: bool,
) -> Result<UpdaterView, String> {
    let s = state.inner().clone();
    s.updater.set_background_checks(enabled)?;
    {
        let mut inner = s.updater.lock();
        if enabled && background_check_allowed(&inner) {
            inner.next_check_at_ms = 0;
        }
        inner.revision = inner.revision.wrapping_add(1);
    }
    emit(&app, &s);
    Ok(view(&app, &s))
}

#[tauri::command]
pub fn open_update_release_page(
    app: AppHandle,
    state: tauri::State<'_, Arc<AppState>>,
) -> Result<(), String> {
    let s = state.inner().clone();
    let current = view(&app, &s);
    let url = if Url::parse(&current.release_url)
        .ok()
        .is_some_and(|url| url.as_str() == OFFICIAL_RELEASES_URL || url_is_trusted_release_page(&url))
    {
        current.release_url
    } else {
        official_releases_url()
    };
    open_external_url(&url)
}

fn url_is_trusted_release_page(url: &Url) -> bool {
    if url.as_str() == OFFICIAL_RELEASES_URL {
        return true;
    }
    let Some(segments) = url.path_segments() else {
        return false;
    };
    let segments: Vec<&str> = segments.collect();
    segments.len() == 5
        && segments[0] == GITHUB_REPO_OWNER
        && segments[1] == GITHUB_REPO_NAME
        && segments[2] == "releases"
        && segments[3] == "tag"
        && segments[4].starts_with('v')
        && trusted_release_tag_url(url, segments[4])
}

#[cfg(all(unix, not(target_os = "macos")))]
fn open_external_url(url: &str) -> Result<(), String> {
    use std::process::{Command, Stdio};
    Command::new("xdg-open")
        .arg(url)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map(|_| ())
        .map_err(|error| format!("Could not open the GitHub release page: {error}"))
}

#[cfg(target_os = "macos")]
fn open_external_url(url: &str) -> Result<(), String> {
    use std::process::{Command, Stdio};
    Command::new("/usr/bin/open")
        .arg(url)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map(|_| ())
        .map_err(|error| format!("Could not open the GitHub release page: {error}"))
}

#[cfg(target_os = "windows")]
fn open_external_url(url: &str) -> Result<(), String> {
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::UI::Shell::ShellExecuteW;
    use windows_sys::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;

    let wide = |value: &str| -> Vec<u16> {
        OsStr::new(value).encode_wide().chain(std::iter::once(0)).collect()
    };
    let operation = wide("open");
    let target = wide(url);
    let result = unsafe {
        ShellExecuteW(
            std::ptr::null_mut(),
            operation.as_ptr(),
            target.as_ptr(),
            std::ptr::null(),
            std::ptr::null(),
            SW_SHOWNORMAL,
        )
    } as isize;
    if result > 32 {
        Ok(())
    } else {
        Err("Could not open the GitHub release page.".into())
    }
}

pub fn spawn_scheduler(app: AppHandle, state: Arc<AppState>) {
    tauri::async_runtime::spawn(async move {
        let mut ticker = tokio::time::interval(Duration::from_millis(SCHEDULER_TICK_MS));
        ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            ticker.tick().await;
            scheduler_tick(&app, &state).await;
        }
    });
}

async fn scheduler_tick(app: &AppHandle, state: &Arc<AppState>) {
    let manager = &state.updater;
    if !manager.background_enabled() || static_manual_reason().is_some() {
        return;
    }
    let due = {
        let inner = manager.lock();
        if !background_check_allowed(&inner) {
            return;
        }
        inner.next_check_at_ms
    };
    let now = wall_clock_ms();
    // Wall-clock due check: after OS suspend the timer tick resumes and sees the overdue
    // deadline, checks once, then advances next_check_at_ms from the current time. Skipping while
    // busy leaves the due time untouched so the check happens as soon as dictation ends.
    if !is_check_due(now, due) {
        return;
    }
    if state.update_block_reason().is_some() {
        return;
    }
    if manager.check_in_flight.load(Ordering::SeqCst) {
        return;
    }
    run_check(app, state, CheckOrigin::Background).await;
}

#[cfg(test)]
mod tests {
    use super::*;

    fn b64(value: &str) -> String {
        base64::engine::general_purpose::STANDARD.encode(value.as_bytes())
    }

    fn signature_for(version: &str) -> String {
        b64(&format!(
            "untrusted comment: signature from tauri secret key\nRUTestSignatureLine\ntrusted comment: timestamp:1\tfile:Afterquill.exe\tversion:{version}\nGlobalSignatureLine"
        ))
    }

    #[test]
    fn restart_does_not_replay_one_shot_dictation() {
        let mut env = tauri::Env::default();
        env.args_os = ["afterquill", "--toggle", "--other", "--toggle", "--toggle-extra"]
            .map(std::ffi::OsString::from)
            .into();
        let saved = restart_env(env);
        assert_eq!(
            saved.args_os,
            ["afterquill", "--other", "--toggle-extra"].map(std::ffi::OsString::from)
        );
    }

    #[test]
    fn windows_installer_launch_cannot_run_default_ui_cleanup() {
        // The plugin exposes no hook getter, and running a successful installer exits the
        // test process. Guard the builder wiring used by both manifest sources directly.
        let builder = include_str!("updater.rs")
            .split_once("async fn check_manifest_url(")
            .unwrap()
            .1
            .split_once(".build()?")
            .unwrap()
            .0;
        assert!(builder.contains(".on_before_exit(|| {})"));
    }

    #[test]
    fn manual_reason_matrix_keeps_deb_and_unconfigured_safe() {
        assert_eq!(manual_reason_for(InstallKind::Nsis, true), None);
        assert_eq!(manual_reason_for(InstallKind::AppImage, true), None);
        assert_eq!(
            manual_reason_for(InstallKind::Nsis, false),
            Some(ManualReason::NotConfigured)
        );
        assert_eq!(
            manual_reason_for(InstallKind::AppImage, false),
            Some(ManualReason::NotConfigured)
        );
        assert_eq!(manual_reason_for(InstallKind::Deb, true), Some(ManualReason::Deb));
        assert_eq!(manual_reason_for(InstallKind::Deb, false), Some(ManualReason::Deb));
        assert_eq!(
            manual_reason_for(InstallKind::Unsupported, true),
            Some(ManualReason::Unsupported)
        );
    }

    #[test]
    fn pubkey_validation_matches_tauri_base64_minisign_format() {
        let mut raw = vec![0u8; 42];
        raw[0] = b'E';
        raw[1] = b'd';
        for (index, byte) in raw.iter_mut().enumerate().skip(2) {
            *byte = index as u8;
        }
        let key_line = base64::engine::general_purpose::STANDARD.encode(&raw);
        let valid = b64(&format!("untrusted comment: minisign public key: TEST\n{key_line}\n"));
        assert_eq!(validate_pubkey(&valid), Some(valid.clone()));
        assert_eq!(validate_pubkey(&format!(" \n{valid}\n ")), Some(valid.clone()));
        assert_eq!(validate_pubkey(""), None);
        assert_eq!(validate_pubkey("not base64!"), None);
        assert_eq!(validate_pubkey(&b64("plain text")), None);
        assert_eq!(
            validate_pubkey(&b64("untrusted comment: minisign public key\nnot-a-key")),
            None
        );
        let short = base64::engine::general_purpose::STANDARD.encode([b'E', b'd', 0, 0]);
        assert_eq!(
            validate_pubkey(&b64(&format!("untrusted comment: minisign public key\n{short}"))),
            None
        );
        let wrong_algorithm = base64::engine::general_purpose::STANDARD.encode([b'X', b'X', 0, 0]);
        assert_eq!(
            validate_pubkey(&b64(&format!("untrusted comment: minisign public key\n{wrong_algorithm}"))),
            None
        );
    }

    #[test]
    fn signature_preflight_rejects_unsigned_and_mismatched_versions() {
        let good = signature_for("0.1.0-alpha.15");
        assert!(signature_is_acceptable(&good, "0.1.0-alpha.15"));
        assert!(signature_is_acceptable(&good, "v0.1.0-alpha.15"));
        assert!(!signature_is_acceptable(&good, "0.1.0-alpha.16"));
        assert!(!signature_is_acceptable("", "0.1.0-alpha.15"));
        assert!(!signature_is_acceptable("not base64!", "0.1.0-alpha.15"));
        assert!(!signature_is_acceptable(
            &b64("untrusted comment: signature from tauri secret key\nRUTest\ntrusted comment:   \nGlobal"),
            "0.1.0-alpha.15"
        ));
        assert!(!signature_is_acceptable(
            &b64("trusted comment: no untrusted header\nline\nline\nline"),
            "0.1.0-alpha.15"
        ));
        // Signatures without a trusted-comment version (old-style metadata) are not accepted for
        // automatic updates, matching the release contract's `--app-version` signatures.
        assert!(!signature_is_acceptable(
            &b64("untrusted comment: signature from tauri secret key\nRUTest\ntrusted comment: timestamp:1\tfile:Afterquill.exe\nGlobal"),
            "0.1.0-alpha.15"
        ));
        assert!(!signature_is_acceptable(
            &b64("untrusted comment: signature from tauri secret key\nRUTest\ntrusted comment: timestamp:1\nGlobal"),
            "0.1.0-alpha.15"
        ));
        assert!(!signature_is_acceptable(
            &b64("untrusted comment: signature from tauri secret key\nRUTest\nnot a trusted comment\nGlobal"),
            "0.1.0-alpha.15"
        ));
        assert!(signature_file_matches(&good, "Afterquill.exe"));
        assert!(!signature_file_matches(&good, "Other.exe"));
    }

    #[test]
    fn trusted_asset_urls_only_allow_exact_release_assets() {
        let nsis = Url::parse("https://github.com/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.15/Afterquill_0.1.0-alpha.15_x64-setup.exe").unwrap();
        assert!(asset_url_is_trusted(&nsis, "0.1.0-alpha.15", InstallKind::Nsis));
        assert!(!asset_url_is_trusted(&nsis, "0.1.0-alpha.15", InstallKind::AppImage));
        assert!(!asset_url_is_trusted(&nsis, "0.1.0-alpha.9", InstallKind::Nsis));
        let appimage = Url::parse("https://github.com/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.15/Afterquill_0.1.0-alpha.15_amd64.AppImage").unwrap();
        assert!(asset_url_is_trusted(&appimage, "0.1.0-alpha.15", InstallKind::AppImage));
        // .deb and arbitrary files are never auto-installable.
        let deb = Url::parse("https://github.com/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.15/Afterquill_0.1.0-alpha.15_amd64.deb").unwrap();
        assert!(!asset_url_is_trusted(&deb, "0.1.0-alpha.15", InstallKind::AppImage));
        assert!(!asset_url_is_trusted(&deb, "0.1.0-alpha.15", InstallKind::Deb));
        // Wrong repo, scheme, host, tag, filename, query or fragment are rejected.
        for bad in [
            "https://github.com/Other/afterquill/releases/download/v0.1.0-alpha.15/Afterquill_0.1.0-alpha.15_amd64.AppImage",
            "https://github.com/NullKindLabs/other/releases/download/v0.1.0-alpha.15/Afterquill_0.1.0-alpha.15_amd64.AppImage",
            "http://github.com/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.15/Afterquill_0.1.0-alpha.15_amd64.AppImage",
            "https://evil.example/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.15/Afterquill_0.1.0-alpha.15_amd64.AppImage",
            "https://github.com/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.14/Afterquill_0.1.0-alpha.15_amd64.AppImage",
            "https://github.com/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.15/Afterquill_0.1.0-alpha.15_amd64.AppImage?x=1",
            "https://github.com/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.15/Afterquill_0.1.0-alpha.15_amd64.AppImage#frag",
            "https://github.com/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.15/../Afterquill_0.1.0-alpha.15_amd64.AppImage",
        ] {
            let url = Url::parse(bad).unwrap();
            assert!(
                !asset_url_is_trusted(&url, "0.1.0-alpha.15", InstallKind::AppImage),
                "must reject {bad}"
            );
        }
    }

    #[test]
    fn trusted_release_pages_and_manifest_urls_are_strict() {
        let page = Url::parse("https://github.com/NullKindLabs/afterquill/releases/tag/v0.1.0-alpha.15").unwrap();
        assert!(trusted_release_tag_url(&page, "v0.1.0-alpha.15"));
        assert!(url_is_trusted_release_page(&page));
        assert!(url_is_trusted_release_page(&Url::parse(OFFICIAL_RELEASES_URL).unwrap()));
        assert!(!trusted_release_tag_url(&page, "v0.1.0-alpha.14"));
        let latest = Url::parse("https://github.com/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.15/latest.json").unwrap();
        assert!(is_trusted_latest_json_url(&latest, "0.1.0-alpha.15"));
        assert!(!is_trusted_latest_json_url(&latest, "0.1.0-alpha.14"));
        let evil = Url::parse("https://github.com/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.15/other.json").unwrap();
        assert!(!is_trusted_latest_json_url(&evil, "0.1.0-alpha.15"));
    }

    #[test]
    fn newest_release_selection_includes_prereleases_and_compares_semver_numerically() {
        let releases = vec![
            GithubRelease {
                tag_name: "v0.1.0-alpha.9".into(),
                html_url: "https://github.com/NullKindLabs/afterquill/releases/tag/v0.1.0-alpha.9".into(),
                published_at: "2026-12-20T10:00:00Z".into(),
                draft: false,
                assets: vec![],
            },
            GithubRelease {
                tag_name: "v0.1.0-alpha.15".into(),
                html_url: "https://github.com/NullKindLabs/afterquill/releases/tag/v0.1.0-alpha.15".into(),
                published_at: "2026-12-21T10:00:00Z".into(),
                draft: false,
                assets: vec![],
            },
            GithubRelease {
                tag_name: "v0.1.0-alpha.2".into(),
                html_url: "https://github.com/NullKindLabs/afterquill/releases/tag/v0.1.0-alpha.2".into(),
                published_at: "2026-12-19T10:00:00Z".into(),
                draft: false,
                assets: vec![],
            },
            GithubRelease {
                tag_name: "v9.0.0".into(),
                html_url: "https://github.com/NullKindLabs/afterquill/releases/tag/v9.0.0".into(),
                published_at: "2026-12-22T10:00:00Z".into(),
                draft: true,
                assets: vec![],
            },
            GithubRelease {
                tag_name: "0.2.0".into(),
                html_url: "https://github.com/NullKindLabs/afterquill/releases/tag/0.2.0".into(),
                published_at: "2026-12-22T10:00:00Z".into(),
                draft: false,
                assets: vec![],
            },
        ];
        let (version, release) = select_newest_release(&releases).unwrap();
        assert_eq!(version, Version::parse("0.1.0-alpha.15").unwrap());
        assert_eq!(release.tag_name, "v0.1.0-alpha.15");
        // Numeric semver: alpha.15 is newer than alpha.9, not a string comparison.
        assert!(version > Version::parse("0.1.0-alpha.9").unwrap());
        assert!(Version::parse("0.1.0").unwrap() > version);
        assert!(!(version > Version::parse("0.1.0-alpha.15").unwrap()));
        // The newest published release follows published_at (matching the Worker), even when an
        // older semver tag is published afterwards, and ignores invalid/draft entries.
        let later_older = vec![
            GithubRelease {
                tag_name: "v0.1.0-alpha.15".into(),
                html_url: "https://github.com/NullKindLabs/afterquill/releases/tag/v0.1.0-alpha.15".into(),
                published_at: "2026-12-21T10:00:00Z".into(),
                draft: false,
                assets: vec![],
            },
            GithubRelease {
                tag_name: "v0.1.0-alpha.9".into(),
                html_url: "https://github.com/NullKindLabs/afterquill/releases/tag/v0.1.0-alpha.9".into(),
                published_at: "2026-12-22T10:00:00Z".into(),
                draft: false,
                assets: vec![],
            },
            GithubRelease {
                tag_name: "v0.1.0-alpha.20".into(),
                html_url: "https://github.com/NullKindLabs/afterquill/releases/tag/v0.1.0-alpha.20".into(),
                published_at: "not-a-date".into(),
                draft: false,
                assets: vec![],
            },
        ];
        let (published_version, _) = select_newest_release(&later_older).unwrap();
        assert_eq!(published_version, Version::parse("0.1.0-alpha.9").unwrap());
        assert!(select_newest_release(&[]).is_none());
    }

    #[test]
    fn notes_are_plain_text_bounded_and_control_free() {
        assert_eq!(plain_notes(None), None);
        assert_eq!(plain_notes(Some("   \r\n ")), None);
        assert_eq!(
            plain_notes(Some("  Line one\r\n\r\n\r\n<script>alert(1)</script>\u{0007}\nLine two  ")),
            Some("Line one\n\n<script>alert(1)</script>\nLine two".to_string())
        );
        let long = "x".repeat(MAX_NOTES_CHARS + 50);
        assert_eq!(plain_notes(Some(&long)).unwrap().chars().count(), MAX_NOTES_CHARS);
    }

    #[test]
    fn scheduler_backoff_launch_overdue_and_cadence() {
        assert!(is_check_due(0, 0), "launch background check is due immediately");
        assert!(!is_check_due(999, 1000));
        assert!(is_check_due(1000, 1000));
        assert!(is_check_due(10_000, 1000), "overdue wake after sleep is due");
        assert_eq!(next_due_after_success(10_000, false), 10_000 + BASE_INTERVAL_MS);
        assert_eq!(next_due_after_success(10_000, true), 10_000 + FALLBACK_INTERVAL_MS);
        assert!(!is_check_due(10_000 + BASE_INTERVAL_MS - 1, next_due_after_success(10_000, false)));
        assert!(is_check_due(10_000 + BASE_INTERVAL_MS, next_due_after_success(10_000, false)));
        assert_eq!(backoff_delay_ms(1, BASE_INTERVAL_MS), BASE_INTERVAL_MS);
        assert_eq!(backoff_delay_ms(2, BASE_INTERVAL_MS), 10 * 60 * 1000);
        assert_eq!(backoff_delay_ms(3, BASE_INTERVAL_MS), 20 * 60 * 1000);
        assert_eq!(backoff_delay_ms(4, BASE_INTERVAL_MS), 40 * 60 * 1000);
        assert_eq!(backoff_delay_ms(5, BASE_INTERVAL_MS), MAX_BACKOFF_MS);
        assert_eq!(backoff_delay_ms(50, BASE_INTERVAL_MS), MAX_BACKOFF_MS);
        assert_eq!(backoff_delay_ms(1, FALLBACK_INTERVAL_MS), FALLBACK_INTERVAL_MS);
        assert_eq!(backoff_delay_ms(2, FALLBACK_INTERVAL_MS), 30 * 60 * 1000);
        assert_eq!(backoff_delay_ms(3, FALLBACK_INTERVAL_MS), MAX_BACKOFF_MS);
    }

    fn test_manager(name: &str) -> UpdaterManager {
        UpdaterManager::new(std::env::temp_dir().join(format!(
            "afterquill-updater-{name}-{}-missing.json",
            std::process::id()
        )))
    }

    #[test]
    fn background_checks_continue_except_during_download_and_restart() {
        let manager = test_manager("allowed");
        let mut inner = manager.lock();
        for (phase, retry, allowed) in [
            (UpdaterPhase::Idle, None, true),
            (UpdaterPhase::UpToDate, None, true),
            (UpdaterPhase::Available, None, true),
            (UpdaterPhase::Manual, None, true),
            (UpdaterPhase::Error, Some(RetryAction::Check), true),
            (UpdaterPhase::Error, Some(RetryAction::Download), true),
            (UpdaterPhase::Error, Some(RetryAction::Restart), false),
            (UpdaterPhase::Checking, None, false),
            (UpdaterPhase::Downloading, None, false),
            (UpdaterPhase::Ready, None, false),
        ] {
            inner.phase = phase;
            inner.retry = retry;
            assert_eq!(background_check_allowed(&inner), allowed, "{phase:?} {retry:?}");
        }
    }

    #[test]
    fn background_results_are_silent_and_never_replace_a_download() {
        let manager = test_manager("background");
        assert!(manager.begin_check(CheckOrigin::Background));
        assert_eq!(manager.lock().phase, UpdaterPhase::Idle, "background checks are not shown");
        assert!(!manager.begin_check(CheckOrigin::Background), "only one check at a time");

        // The user starts a download before the background check returns.
        manager.lock().phase = UpdaterPhase::Downloading;
        manager.finish_check(CheckResult::UpToDate { via_fallback: false }, 1_000);
        assert_eq!(manager.lock().phase, UpdaterPhase::Downloading);
        assert_eq!(manager.lock().next_check_at_ms, 1_000 + BASE_INTERVAL_MS);

        // A silent failure keeps an available update; a silent success keeps "up to date" open.
        manager.lock().phase = UpdaterPhase::Available;
        assert!(manager.begin_check(CheckOrigin::Background));
        manager.finish_check(CheckResult::NetworkError { via_fallback: true }, 1_000);
        assert_eq!(manager.lock().phase, UpdaterPhase::Available);
        manager.lock().phase = UpdaterPhase::UpToDate;
        assert!(manager.begin_check(CheckOrigin::Background));
        manager.finish_check(CheckResult::UpToDate { via_fallback: false }, 1_000);
        assert_eq!(manager.lock().phase, UpdaterPhase::UpToDate);
    }

    #[test]
    fn manual_request_during_a_background_check_gets_a_visible_result() {
        for (result, phase) in [
            (CheckResult::UpToDate { via_fallback: false }, UpdaterPhase::UpToDate),
            (CheckResult::NetworkError { via_fallback: true }, UpdaterPhase::Error),
        ] {
            let manager = test_manager("joined");
            assert!(manager.begin_check(CheckOrigin::Background));
            assert!(!manager.begin_check(CheckOrigin::Manual), "joins the running check");
            assert_eq!(manager.lock().phase, UpdaterPhase::Checking);
            assert!(manager.lock().checking_manual);
            manager.finish_check(result, 1_000);
            assert_eq!(manager.lock().phase, phase);
            assert!(!manager.lock().checking_manual);
            assert!(manager.begin_check(CheckOrigin::Manual), "the check slot is free again");
        }
    }

    #[test]
    fn manual_request_keeps_an_update_that_was_already_found() {
        for phase in [UpdaterPhase::Available, UpdaterPhase::Downloading, UpdaterPhase::Ready] {
            let manager = test_manager("found");
            manager.lock().phase = phase;
            assert!(!manager.begin_check(CheckOrigin::Manual));
            assert_eq!(manager.lock().phase, phase);
            assert!(!manager.check_in_flight.load(Ordering::SeqCst));
        }
    }

    #[test]
    fn missing_manifest_is_checked_again_and_can_recover() {
        let manager = test_manager("manifest");
        assert!(manager.begin_check(CheckOrigin::Background));
        manager.finish_check(
            CheckResult::Manual {
                reason: ManualReason::MissingManifest,
                release_url: official_releases_url(),
            },
            1_000,
        );
        assert_eq!(manager.lock().phase, UpdaterPhase::Manual);
        assert_eq!(manager.lock().next_check_at_ms, 1_000 + FALLBACK_INTERVAL_MS);
        assert!(background_check_allowed(&manager.lock()));
        assert!(manager.begin_check(CheckOrigin::Background));
        manager.finish_check(CheckResult::UpToDate { via_fallback: false }, 2_000);
        assert_eq!(manager.lock().phase, UpdaterPhase::Idle);
        assert_eq!(manager.lock().manual_reason, None);
    }

    #[test]
    fn progress_is_bounded_and_handles_unknown_totals() {
        assert_eq!(
            progress_from(0, None),
            UpdaterProgress { downloaded: 0, total: None, percent: None }
        );
        assert_eq!(
            progress_from(0, Some(0)),
            UpdaterProgress { downloaded: 0, total: None, percent: None }
        );
        assert_eq!(
            progress_from(50, Some(200)),
            UpdaterProgress { downloaded: 50, total: Some(200), percent: Some(25) }
        );
        assert_eq!(
            progress_from(250, Some(200)),
            UpdaterProgress { downloaded: 250, total: Some(200), percent: Some(100) }
        );
    }

    #[test]
    fn background_preference_persists_and_corruption_defaults_on() {
        let root = std::env::temp_dir().join(format!(
            "afterquill-updater-test-{}-{}",
            std::process::id(),
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        let path = root.join("settings/updater.json");
        let manager = UpdaterManager::new(path.clone());
        assert!(manager.background_enabled(), "background checks default on");
        manager.set_background_checks(false).unwrap();
        assert!(!manager.background_enabled());
        let reloaded = UpdaterManager::new(path.clone());
        assert!(!reloaded.background_enabled(), "opt-out survives restart");
        std::fs::write(&path, "{ broken").unwrap();
        let corrupted = UpdaterManager::new(path);
        assert!(corrupted.background_enabled(), "unreadable prefs fall back to on");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn friendly_errors_never_claim_installation_or_leak_details() {
        let network = UpdaterError::Network("https://secret.example/token".into());
        let message = friendly_download_error(&network);
        assert!(message.contains("Nothing was installed"));
        assert!(!message.contains("secret.example"));
        let format = UpdaterError::InvalidUpdaterFormat;
        assert!(friendly_download_error(&format).contains("Nothing was installed"));
    }

    fn restart_test_state(name: &str) -> (Arc<AppState>, Arc<Vec<u8>>) {
        let root = std::env::temp_dir().join(format!(
            "afterquill-updater-restart-{name}-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let state = crate::build_state(hewn_runtime::paths::HewnPaths::new(root)).unwrap();
        let bytes = Arc::new(vec![0x41u8, 0x42, 0x43, 0x44]);
        {
            let mut inner = state.updater.lock();
            inner.phase = UpdaterPhase::Ready;
            inner.verified_bytes = Some(bytes.clone());
        }
        (state, bytes)
    }

    fn cleanup_restart_state(state: &AppState) {
        let _ = std::fs::remove_dir_all(&state.paths.root);
    }

    #[test]
    fn restart_admission_serializes_capture_startup_and_never_steals_pipeline_owner_flag() {
        use std::sync::mpsc;
        use std::thread;

        let (state, _bytes) = restart_test_state("collision");

        // Active transcribe pipeline: restart is refused and must leave pipeline_busy untouched.
        state.pipeline_busy.store(true, Ordering::SeqCst);
        let busy = reserve_restart_slot(&state).unwrap_err();
        assert!(busy.contains("dictation"), "{busy}");
        assert!(state.pipeline_busy.load(Ordering::SeqCst), "pipeline owner flag must not be cleared");
        assert!(!state.updater.restart_reserved());
        state.pipeline_busy.store(false, Ordering::SeqCst);

        // Hold the admission lock exactly as begin_dictation does across capture startup. A
        // concurrent restart must wait for the lock instead of racing an idle check/reservation.
        let guard = state.dictation_admission();
        let thread_state = state.clone();
        let (started_tx, started_rx) = mpsc::channel();
        let (done_tx, done_rx) = mpsc::channel();
        let handle = thread::spawn(move || {
            started_tx.send(()).unwrap();
            let result = reserve_restart_slot(&thread_state);
            done_tx.send(()).unwrap();
            result
        });
        started_rx.recv_timeout(Duration::from_secs(1)).unwrap();
        assert!(
            done_rx.recv_timeout(Duration::from_millis(80)).is_err(),
            "restart admission must wait for the capture admission lock"
        );
        assert!(!state.updater.restart_reserved());
        drop(guard);
        assert_eq!(handle.join().unwrap().unwrap(), RestartReservation::Reserved);

        // Reserved restart blocks hotkey/click capture admission and updater actions, without
        // touching the pipeline flag (it remains owned by the dictation pipeline).
        assert!(state.pipeline_busy.load(Ordering::SeqCst) == false);
        assert!(state.acquire_capture_admission().is_err());
        assert!(state.is_pipeline_busy());
        assert_eq!(state.update_block_reason(), Some("updating"));

        // A held capture admission (hotkey/click startup in progress) cannot coexist with an
        // already-reserved restart: even if another thread later tries to reserve, it is a no-op
        // duplicate and the reservation stays owned until exit/failure recovery.
        assert_eq!(
            reserve_restart_slot(&state).unwrap(),
            RestartReservation::AlreadyReserved
        );
        assert!(state.updater.restart_reserved());
        cleanup_restart_state(&state);
    }

    #[test]
    fn duplicate_restart_requests_cannot_start_a_second_install_and_success_keeps_guard() {
        let (state, _bytes) = restart_test_state("duplicate");
        assert_eq!(
            reserve_restart_slot(&state).unwrap(),
            RestartReservation::Reserved
        );
        assert!(state.updater.restart_reserved());
        // Second concurrent/duplicate call returns Ok(AlreadyReserved) from admission; it neither
        // starts another install nor clears the guard.
        assert_eq!(
            reserve_restart_slot(&state).unwrap(),
            RestartReservation::AlreadyReserved
        );
        assert!(state.updater.restart_reserved());
        assert!(state.is_pipeline_busy());
        assert!(state.acquire_capture_admission().is_err());
        // Success keeps the guard reserved until process exit; only failure recovery releases it.
        // (No release call is made here, mirroring the success branch of updater_restart.)
        assert_eq!(
            reserve_restart_slot(&state).unwrap(),
            RestartReservation::AlreadyReserved
        );
        assert!(state.updater.restart_reserved());
        cleanup_restart_state(&state);
    }

    #[test]
    fn failed_install_restores_shared_bytes_and_releases_only_its_restart_guard_for_retry() {
        let (state, bytes) = restart_test_state("failure");
        assert_eq!(
            reserve_restart_slot(&state).unwrap(),
            RestartReservation::Reserved
        );
        // Simulate another owner holding pipeline_busy while failure recovery runs: recovery must
        // not clear that flag, and must reuse the exact shared Arc buffer (no Vec copy).
        state.pipeline_busy.store(true, Ordering::SeqCst);
        let message = restore_failed_install_state(&state, bytes.clone());
        assert!(message.contains("Could not install"));
        assert!(state.pipeline_busy.load(Ordering::SeqCst), "recovery must not clear another owner's pipeline flag");
        state.pipeline_busy.store(false, Ordering::SeqCst);
        assert!(!state.updater.restart_reserved(), "failed install releases its own restart guard");
        {
            let inner = state.updater.lock();
            assert_eq!(inner.phase, UpdaterPhase::Error);
            assert_eq!(inner.retry, Some(RetryAction::Restart));
            assert_eq!(inner.error.as_deref(), Some(FRIENDLY_INSTALL_ERROR));
            let stored = inner.verified_bytes.as_ref().expect("verified bytes restored for retry");
            assert!(Arc::ptr_eq(stored, &bytes), "failure recovery must reuse shared bytes without copying");
            assert_eq!(stored.as_slice(), &[0x41, 0x42, 0x43, 0x44]);
        }
        // After failed-install recovery, the retry can reserve again and capture is not stuck.
        assert_eq!(
            reserve_restart_slot(&state).unwrap(),
            RestartReservation::Reserved
        );
        assert!(state.updater.restart_reserved());
        cleanup_restart_state(&state);
    }
}
