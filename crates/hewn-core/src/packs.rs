//! Signed catalogs, model metadata, language packs and integrity helpers.
//! No downloads happen here: this module only validates local data and signatures.

use std::path::Path;

use base64::Engine as _;
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use rand_core::OsRng;
use serde::{Deserialize, Serialize};
use thiserror::Error;

pub const CATALOG_ENVELOPE_SCHEMA: u32 = 1;
pub const SUPPORTED_CATALOG_PAYLOAD_VERSION: u32 = 1;
/// Release contract: the only host suffixes the download service may contact. Catalog entries
/// must request a subset of these, and redirects are checked against the same list.
pub const APPROVED_ASSET_HOSTS: [&str; 3] = ["huggingface.co", "*.hf.co", "*.huggingface.co"];
/// Marketing/version floor for curated runtime compatibility checks.
pub const MIN_APP_VERSION: &str = "0.1.0";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CatalogEnvelope {
    pub schema_version: u32,
    pub key_id: String,
    pub payload: serde_json::Value,
    pub signature: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Catalog {
    pub schema_version: u32,
    pub sequence: u64,
    pub issued_at: String,
    pub language_packs: Vec<LanguagePack>,
    pub models: Vec<ModelEntry>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CapabilityStatus {
    Preview,
    Experimental,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LanguagePack {
    pub id: String,
    pub bcp47: String,
    pub display_name: String,
    pub native_script: String,
    pub native_label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub optional_script: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub optional_label: Option<String>,
    pub default_output_script: String,
    pub status: CapabilityStatus,
    pub status_reason: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub renderer_pack: Option<String>,
    pub asr_model_ids: Vec<String>,
    #[serde(default)]
    pub rewrite_model_ids: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ModelKind {
    Speech,
    Rewrite,
    Translate,
}

impl ModelKind {
    pub fn label(self) -> &'static str {
        match self {
            ModelKind::Speech => "Speech recognition",
            ModelKind::Rewrite => "Local rewrite",
            ModelKind::Translate => "Local translation",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LicenseInfo {
    pub name: String,
    pub url: String,
    pub notice: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProvenanceInfo {
    pub publisher: String,
    pub upstream: String,
    pub source_url: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelFile {
    pub name: String,
    pub url: String,
    pub size_bytes: u64,
    pub sha256: String,
    pub install_name: String,
}

/// Runtime of speech models that only the speech helper can run, and only for English.
pub const PARAKEET_RUNTIME: &str = "parakeet";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelEntry {
    pub id: String,
    pub kind: ModelKind,
    pub display_name: String,
    pub description: String,
    pub model_version: String,
    pub license: LicenseInfo,
    pub provenance: ProvenanceInfo,
    /// Worker binary name, `whisper-cli` or `llama-cli`, or [`PARAKEET_RUNTIME`].
    pub runtime: String,
    /// Rewrite only: `chatml`, `llama3`, or `auto` (sniff GGUF chat template).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt_template: Option<String>,
    #[serde(default)]
    pub is_default: bool,
    #[serde(default)]
    pub experimental: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status_note: Option<String>,
    pub languages: Vec<String>,
    pub files: Vec<ModelFile>,
    pub download_size_bytes: u64,
    pub required_storage_bytes: u64,
    pub recommended_ram_bytes: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_tokens: Option<u32>,
    pub platforms: Vec<String>,
    pub architectures: Vec<String>,
    pub allowed_hosts: Vec<String>,
    pub min_app_version: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VerifiedCatalog {
    pub key_id: String,
    pub payload_sha256: String,
    pub catalog: Catalog,
}

#[derive(Debug, Error, PartialEq, Eq)]
pub enum CatalogError {
    #[error("catalog JSON is invalid: {0}")]
    InvalidJson(String),
    #[error("unsupported catalog envelope schema {0}")]
    UnsupportedSchema(u32),
    #[error("catalog signing key \"{0}\" is not trusted by this build")]
    UntrustedKey(String),
    #[error("catalog key material is malformed: {0}")]
    BadKey(String),
    #[error("catalog signature is malformed")]
    BadSignature,
    #[error("catalog signature verification failed")]
    SignatureInvalid,
    #[error("catalog failed validation: {0}")]
    Invalid(String),
}

/// Generate a development signing keypair (hex-encoded 32-byte secret, 32-byte public).
pub fn generate_signing_keypair_hex() -> (String, String) {
    let signing = SigningKey::generate(&mut OsRng);
    let public = signing.verifying_key();
    (hex::encode(signing.to_bytes()), hex::encode(public.to_bytes()))
}

/// Sign a catalog payload into a verifiable envelope. Signing is a developer/release-tooling
/// operation; runtime builds only embed the public key.
pub fn sign_catalog(
    catalog: &Catalog,
    key_id: &str,
    secret_key_hex: &str,
) -> Result<CatalogEnvelope, CatalogError> {
    let secret_bytes = hex::decode(secret_key_hex.trim()).map_err(|e| CatalogError::BadKey(e.to_string()))?;
    let secret: [u8; 32] = secret_bytes
        .try_into()
        .map_err(|_| CatalogError::BadKey("secret key must be 32 bytes".into()))?;
    let signing = SigningKey::from_bytes(&secret);
    let payload = serde_json::to_value(catalog).map_err(|e| CatalogError::InvalidJson(e.to_string()))?;
    let canonical = serde_json::to_vec(&payload).map_err(|e| CatalogError::InvalidJson(e.to_string()))?;
    let signature = signing.sign(&canonical);
    Ok(CatalogEnvelope {
        schema_version: CATALOG_ENVELOPE_SCHEMA,
        key_id: key_id.to_string(),
        payload,
        signature: base64::engine::general_purpose::STANDARD.encode(signature.to_bytes()),
    })
}

/// Verify a signed catalog envelope against trusted `(key_id, public_key_hex)` entries and
/// validate its semantic invariants.
pub fn verify_catalog_envelope(
    raw_json: &str,
    trusted_keys: &[(String, String)],
) -> Result<VerifiedCatalog, CatalogError> {
    let envelope: CatalogEnvelope =
        serde_json::from_str(raw_json).map_err(|e| CatalogError::InvalidJson(e.to_string()))?;
    if envelope.schema_version != CATALOG_ENVELOPE_SCHEMA {
        return Err(CatalogError::UnsupportedSchema(envelope.schema_version));
    }
    verify_envelope(&envelope, trusted_keys)
}

pub fn verify_envelope(
    envelope: &CatalogEnvelope,
    trusted_keys: &[(String, String)],
) -> Result<VerifiedCatalog, CatalogError> {
    if envelope.schema_version != CATALOG_ENVELOPE_SCHEMA {
        return Err(CatalogError::UnsupportedSchema(envelope.schema_version));
    }
    let (_, public_hex) = trusted_keys
        .iter()
        .find(|(id, _)| id == &envelope.key_id)
        .ok_or_else(|| CatalogError::UntrustedKey(envelope.key_id.clone()))?;
    let public_bytes = hex::decode(public_hex.trim()).map_err(|e| CatalogError::BadKey(e.to_string()))?;
    let public: [u8; 32] = public_bytes
        .try_into()
        .map_err(|_| CatalogError::BadKey("public key must be 32 bytes".into()))?;
    let verifying = VerifyingKey::from_bytes(&public).map_err(|e| CatalogError::BadKey(e.to_string()))?;
    let sig_bytes = base64::engine::general_purpose::STANDARD
        .decode(envelope.signature.trim())
        .map_err(|_| CatalogError::BadSignature)?;
    let sig_array: [u8; 64] = sig_bytes.try_into().map_err(|_| CatalogError::BadSignature)?;
    let signature = Signature::from_bytes(&sig_array);
    // Default serde_json map ordering is sorted keys, so reserializing the parsed payload gives a
    // canonical byte sequence independent of whitespace in the source file.
    let canonical = serde_json::to_vec(&envelope.payload).map_err(|e| CatalogError::InvalidJson(e.to_string()))?;
    // Strict verification only: rejects non-canonical encodings and small-order component
    // signatures instead of accepting cofactored (malleable) verification.
    verifying
        .verify_strict(&canonical, &signature)
        .map_err(|_| CatalogError::SignatureInvalid)?;
    let catalog: Catalog = serde_json::from_value(envelope.payload.clone())
        .map_err(|e| CatalogError::Invalid(format!("payload does not match catalog schema: {e}")))?;
    validate_catalog(&catalog)?;
    let payload_sha256 = sha256_hex(&canonical);
    Ok(VerifiedCatalog {
        key_id: envelope.key_id.clone(),
        payload_sha256,
        catalog,
    })
}

/// `*.example.com` matches subdomains only; exact entries match exactly.
pub fn host_matches(host: &str, patterns: &[String]) -> bool {
    let host = host.trim().trim_end_matches('.').to_ascii_lowercase();
    if host.is_empty() {
        return false;
    }
    patterns.iter().any(|pattern| {
        let p = pattern.trim().to_ascii_lowercase();
        if let Some(suffix) = p.strip_prefix("*.") {
            host.len() > suffix.len() + 1 && host.ends_with(suffix) && host.as_bytes()[host.len() - suffix.len() - 1] == b'.'
        } else {
            host == p
        }
    })
}

pub fn url_host(url: &str) -> Option<String> {
    let rest = url.strip_prefix("https://")?;
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    if authority.is_empty() || authority.contains('@') {
        return None;
    }
    // Strip port if present.
    let host = if authority.starts_with('[') {
        authority.split(']').next()?.trim_start_matches('[')
    } else {
        authority.split(':').next().unwrap_or("")
    };
    let host = host.trim().trim_end_matches('.').to_ascii_lowercase();
    if host.is_empty() || host.contains('/') || host.chars().any(|c| c.is_whitespace()) {
        return None;
    }
    Some(host)
}

fn valid_sha256_hex(s: &str) -> bool {
    s.len() == 64 && s.chars().all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
}

fn version_at_least(app_version: &str, minimum: &str) -> bool {
    fn parts(v: &str) -> Vec<u64> {
        v.split(['.', '-', '+'])
            .take(3)
            .map(|p| p.parse::<u64>().unwrap_or(0))
            .collect()
    }
    let a = parts(app_version);
    let b = parts(minimum);
    for i in 0..3 {
        let x = a.get(i).copied().unwrap_or(0);
        let y = b.get(i).copied().unwrap_or(0);
        if x != y {
            return x > y;
        }
    }
    true
}

/// Validate catalog invariants. `app_version` is checked against each model's `minAppVersion`.
pub fn validate_catalog(catalog: &Catalog) -> Result<(), CatalogError> {
    if catalog.schema_version != SUPPORTED_CATALOG_PAYLOAD_VERSION {
        return Err(CatalogError::Invalid(format!(
            "unsupported catalog payload version {}",
            catalog.schema_version
        )));
    }
    if catalog.sequence == 0 {
        return Err(CatalogError::Invalid("catalog sequence must be >= 1".into()));
    }
    // The language catalog exposes exactly the five launch languages, never more.
    let mut packs: Vec<String> = catalog
        .language_packs
        .iter()
        .map(|p| {
            p.bcp47
                .split('-')
                .next()
                .unwrap_or("")
                .to_ascii_lowercase()
        })
        .collect();
    packs.sort();
    let mut expected = vec!["en", "es", "fr", "hi", "kn"];
    expected.sort();
    if packs != expected {
        return Err(CatalogError::Invalid(format!(
            "language packs must be exactly en, es, fr, hi, kn; found {packs:?}"
        )));
    }
    for p in &catalog.language_packs {
        let busy = p.native_script != "Latn" && p.optional_script.is_some();
        let has_optional_resource = p.renderer_pack.is_some();
        if (p.optional_script.is_some()) != has_optional_resource {
            return Err(CatalogError::Invalid(format!(
                "language pack {} optional script and rendererPack must be declared together",
                p.id
            )));
        }
        let _ = busy;
        if p.asr_model_ids.is_empty() {
            return Err(CatalogError::Invalid(format!(
                "language pack {} must reference at least one speech model",
                p.id
            )));
        }
    }
    let mut tiny_languages = std::collections::BTreeSet::new();
    let mut ids = std::collections::BTreeSet::new();
    for m in &catalog.models {
        if m.id.trim().is_empty() || !ids.insert(m.id.clone()) {
            return Err(CatalogError::Invalid(format!("duplicate or empty model id {}", m.id)));
        }
        if m.files.is_empty() {
            return Err(CatalogError::Invalid(format!("model {} has no files", m.id)));
        }
        if m.allowed_hosts.is_empty() {
            return Err(CatalogError::Invalid(format!("model {} has no allowed hosts", m.id)));
        }
        for host in &m.allowed_hosts {
            let pattern = host.trim().to_ascii_lowercase();
            let approved: Vec<String> = APPROVED_ASSET_HOSTS.iter().map(|s| s.to_string()).collect();
            let ok = if let Some(base) = pattern.strip_prefix("*.") {
                // A wildcard must either be one of the approved wildcard patterns or name a
                // domain that itself matches an approved wildcard (e.g. *.huggingface.co).
                APPROVED_ASSET_HOSTS.contains(&pattern.as_str()) || host_matches(base, &approved)
            } else {
                host_matches(&pattern, &approved)
            };
            if !ok {
                return Err(CatalogError::Invalid(format!(
                    "model {} requests host {host} outside the approved asset hosts",
                    m.id
                )));
            }
        }
        let mut sum = 0u64;
        for f in &m.files {
            let Some(host) = url_host(&f.url) else {
                return Err(CatalogError::Invalid(format!(
                    "model {} file {} must be an https URL without credentials",
                    m.id, f.name
                )));
            };
            if !host_matches(&host, &m.allowed_hosts) {
                return Err(CatalogError::Invalid(format!(
                    "model {} file {} host {host} is not in allowedHosts",
                    m.id, f.name
                )));
            }
            if !valid_sha256_hex(&f.sha256) {
                return Err(CatalogError::Invalid(format!(
                    "model {} file {} has invalid sha256",
                    m.id, f.name
                )));
            }
            if f.size_bytes == 0 || f.install_name.contains('/') || f.install_name.contains("..") {
                return Err(CatalogError::Invalid(format!(
                    "model {} file {} has invalid size or install name",
                    m.id, f.name
                )));
            }
            sum = sum.saturating_add(f.size_bytes);
        }
        if sum != m.download_size_bytes {
            return Err(CatalogError::Invalid(format!(
                "model {} downloadSizeBytes {} does not match file sum {sum}",
                m.id, m.download_size_bytes
            )));
        }
        if m.required_storage_bytes < m.download_size_bytes {
            return Err(CatalogError::Invalid(format!(
                "model {} requiredStorageBytes is smaller than its download",
                m.id
            )));
        }
        match m.kind {
            ModelKind::Speech => {
                if m.runtime == "tinyasr" && (!m.id.starts_with("tinyasr-")
                    || m.files.len() != 2 || !m.files[0].name.ends_with(".tzf.gz")
                    || m.files[1].name != "silero_vad.onnx.gz" || m.languages.is_empty()
                    || m.languages.iter().any(|code| code == "auto" || !tiny_languages.insert(code))) {
                    return Err(CatalogError::Invalid(format!("invalid TinyASR pack {}", m.id)));
                }
                if !matches!(m.runtime.as_str(), "whisper-cli" | PARAKEET_RUNTIME | "tinyasr") {
                    return Err(CatalogError::Invalid(format!(
                        "speech model {} must use runtime whisper-cli or {PARAKEET_RUNTIME} or tinyasr",
                        m.id
                    )));
                }
            }
            ModelKind::Translate => {
                if m.runtime != "llama-cli" {
                    return Err(CatalogError::Invalid(format!(
                        "translation model {} must use runtime llama-cli",
                        m.id
                    )));
                }
                let ctx = m.context_tokens.unwrap_or(0);
                if ctx < crate::translate::TRANSLATE_CONTEXT_TOKENS as u32 {
                    return Err(CatalogError::Invalid(format!(
                        "translation model {} context is below {} tokens",
                        m.id,
                        crate::translate::TRANSLATE_CONTEXT_TOKENS
                    )));
                }
            }
            ModelKind::Rewrite => {
                if m.runtime != "llama-cli" {
                    return Err(CatalogError::Invalid(format!(
                        "rewrite model {} must use runtime llama-cli",
                        m.id
                    )));
                }
                let template = m.prompt_template.as_deref().unwrap_or("auto");
                if !matches!(template, "chatml" | "llama3" | "auto") {
                    return Err(CatalogError::Invalid(format!(
                        "rewrite model {} has unsupported promptTemplate {template}",
                        m.id
                    )));
                }
                let ctx = m.context_tokens.unwrap_or(2048);
                if ctx < crate::rewrite::REWRITE_CONTEXT_CAP_TOKENS as u32 {
                    return Err(CatalogError::Invalid(format!(
                        "rewrite model {} context is below the 2,048-token cap",
                        m.id
                    )));
                }
            }
        }
        for arch in &m.architectures {
            if !matches!(arch.as_str(), "arm64" | "x86_64") {
                return Err(CatalogError::Invalid(format!(
                    "model {} has unknown architecture {arch}",
                    m.id
                )));
            }
        }
        if m.languages.is_empty() {
            return Err(CatalogError::Invalid(format!("model {} lists no languages", m.id)));
        }
    }
    Ok(())
}

/// True when the current app version satisfies `minimum`.
pub fn app_version_supports(app_version: &str, minimum: &str) -> bool {
    version_at_least(app_version, minimum)
}

/// Incremental SHA-256 hasher backed by Apple's CommonCrypto (`libSystem`) on Apple platforms and
/// RustCrypto's `sha2` crate elsewhere. Both paths produce identical SHA-256 digests.
pub struct Sha256Hasher(sha256_backend::Inner);

impl Default for Sha256Hasher {
    fn default() -> Self {
        Self::new()
    }
}

impl Sha256Hasher {
    pub fn new() -> Self {
        Self(sha256_backend::Inner::new())
    }

    pub fn update(&mut self, bytes: &[u8]) {
        self.0.update(bytes);
    }

    pub fn finalize(self) -> [u8; 32] {
        self.0.finalize()
    }
}

#[cfg(target_vendor = "apple")]
mod sha256_backend {
    use core::ffi::c_void;

    // Matches `CC_SHA256_CTX` (`CC_SHA256state_st`) in `<CommonCrypto/CommonDigest.h>`,
    // where `CC_LONG` is `uint32_t` (API available since macOS 10.4 / iOS 2.0).
    #[repr(C)]
    struct CcSha256Ctx {
        count: [u32; 2],
        hash: [u32; 8],
        wbuf: [u32; 16],
    }

    const _: () = assert!(core::mem::size_of::<CcSha256Ctx>() == 104);
    const _: () = assert!(core::mem::align_of::<CcSha256Ctx>() == 4);

    extern "C" {
        fn CC_SHA256_Init(c: *mut CcSha256Ctx) -> i32;
        fn CC_SHA256_Update(c: *mut CcSha256Ctx, data: *const c_void, len: u32) -> i32;
        fn CC_SHA256_Final(md: *mut u8, c: *mut CcSha256Ctx) -> i32;
    }

    pub(super) struct Inner(CcSha256Ctx);

    impl Inner {
        pub(super) fn new() -> Self {
            let mut ctx = CcSha256Ctx {
                count: [0; 2],
                hash: [0; 8],
                wbuf: [0; 16],
            };
            // SAFETY: `ctx` is a valid, properly aligned, exclusively owned `CC_SHA256_CTX`.
            let rc = unsafe { CC_SHA256_Init(&mut ctx) };
            assert_eq!(rc, 1, "CC_SHA256_Init failed");
            Self(ctx)
        }

        pub(super) fn update(&mut self, bytes: &[u8]) {
            for chunk in bytes.chunks(u32::MAX as usize) {
                // SAFETY: `self.0` was initialized by `CC_SHA256_Init`, `chunk` is valid for
                // reading `chunk.len()` bytes, and `chunk.len() <= u32::MAX`.
                let rc = unsafe {
                    CC_SHA256_Update(&mut self.0, chunk.as_ptr().cast::<c_void>(), chunk.len() as u32)
                };
                assert_eq!(rc, 1, "CC_SHA256_Update failed");
            }
        }

        pub(super) fn finalize(mut self) -> [u8; 32] {
            let mut out = [0u8; 32];
            // SAFETY: `self.0` was initialized by `CC_SHA256_Init` and `out` holds
            // `CC_SHA256_DIGEST_LENGTH` (32) writable bytes.
            let rc = unsafe { CC_SHA256_Final(out.as_mut_ptr(), &mut self.0) };
            assert_eq!(rc, 1, "CC_SHA256_Final failed");
            out
        }
    }
}

#[cfg(not(target_vendor = "apple"))]
use sha256_portable as sha256_backend;

#[cfg(any(not(target_vendor = "apple"), test))]
mod sha256_portable {
    use sha2::{Digest, Sha256};

    pub(super) struct Inner(Sha256);

    impl Inner {
        pub(super) fn new() -> Self {
            Self(Sha256::new())
        }

        pub(super) fn update(&mut self, bytes: &[u8]) {
            self.0.update(bytes);
        }

        pub(super) fn finalize(self) -> [u8; 32] {
            self.0.finalize().into()
        }
    }
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    let mut hasher = Sha256Hasher::new();
    hasher.update(bytes);
    hex::encode(hasher.finalize())
}

pub fn file_sha256_hex(path: &Path) -> std::io::Result<String> {
    use std::io::Read;
    let mut file = std::fs::File::open(path)?;
    let mut hasher = Sha256Hasher::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex::encode(hasher.finalize()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_catalog() -> Catalog {
        let names = [
            ("en", "English", "Latn", "English", None, CapabilityStatus::Preview),
            ("es", "Spanish", "Latn", "Español", None, CapabilityStatus::Preview),
            ("fr", "French", "Latn", "Français", None, CapabilityStatus::Preview),
            ("hi", "Hindi", "Deva", "हिन्दी", Some(("Latn", "Hinglish")), CapabilityStatus::Experimental),
            ("kn", "Kannada", "Knda", "ಕನ್ನಡ", Some(("Latn", "Kanglish")), CapabilityStatus::Experimental),
        ];
        Catalog {
            schema_version: 1,
            sequence: 1,
            issued_at: "2026-12-23T00:00:00Z".into(),
            language_packs: names
                .into_iter()
                .map(|(code, name, script, native, optional, status)| LanguagePack {
                    id: format!("{code}-in"),
                    bcp47: code.to_string(),
                    display_name: name.to_string(),
                    native_script: script.to_string(),
                    native_label: native.to_string(),
                    optional_script: optional.map(|o| o.0.to_string()),
                    optional_label: optional.map(|o| o.1.to_string()),
                    default_output_script: script.to_string(),
                    status,
                    status_reason: "test".into(),
                    renderer_pack: optional.map(|_| format!("{code}-renderer-1.0.0")),
                    asr_model_ids: vec!["speech-1".into()],
                    rewrite_model_ids: vec![],
                })
                .collect(),
            models: vec![ModelEntry {
                id: "speech-1".into(),
                kind: ModelKind::Speech,
                display_name: "Speech".into(),
                description: "test".into(),
                model_version: "1".into(),
                license: LicenseInfo { name: "MIT".into(), url: "https://example.com/license".into(), notice: "test".into() },
                provenance: ProvenanceInfo { publisher: "p".into(), upstream: "u".into(), source_url: "https://huggingface.co/p/u".into() },
                runtime: "whisper-cli".into(),
                prompt_template: None,
                is_default: true,
                experimental: false,
                status_note: None,
                languages: vec!["en".into(), "hi".into()],
                files: vec![ModelFile {
                    name: "model.bin".into(),
                    url: "https://huggingface.co/p/u/resolve/main/model.bin".into(),
                    size_bytes: 100,
                    sha256: "a".repeat(64),
                    install_name: "model.bin".into(),
                }],
                download_size_bytes: 100,
                required_storage_bytes: 200,
                recommended_ram_bytes: 1_000_000,
                context_tokens: None,
                platforms: vec!["macos".into()],
                architectures: vec!["arm64".into()],
                allowed_hosts: vec!["huggingface.co".into(), "*.hf.co".into()],
                min_app_version: "0.1.0".into(),
            }],
        }
    }

    #[test]
    fn signed_catalog_roundtrip_and_tamper_detection() {
        let (secret, public) = generate_signing_keypair_hex();
        let catalog = sample_catalog();
        let envelope = sign_catalog(&catalog, "test-key", &secret).unwrap();
        let raw = serde_json::to_string_pretty(&envelope).unwrap();
        let trusted = vec![("test-key".to_string(), public.clone())];
        let verified = verify_catalog_envelope(&raw, &trusted).unwrap();
        assert_eq!(verified.catalog, catalog);
        assert_eq!(verified.key_id, "test-key");

        // Tampering with payload fails.
        let mut tampered_value: serde_json::Value = serde_json::from_str(&raw).unwrap();
        tampered_value["payload"]["sequence"] = serde_json::json!(2);
        let tampered = serde_json::to_string(&tampered_value).unwrap();
        assert_eq!(verify_catalog_envelope(&tampered, &trusted), Err(CatalogError::SignatureInvalid));

        // Wrong key id / untrusted key fails.
        let other_trusted = vec![("other-key".to_string(), public)];
        assert!(matches!(
            verify_catalog_envelope(&raw, &other_trusted),
            Err(CatalogError::UntrustedKey(_))
        ));
        // Bad signature does not verify with another key.
        let (_, public2) = generate_signing_keypair_hex();
        let trusted2 = vec![("test-key".to_string(), public2)];
        assert_eq!(verify_catalog_envelope(&raw, &trusted2), Err(CatalogError::SignatureInvalid));
    }

    #[test]
    fn host_matching_rules() {
        let patterns: Vec<String> = APPROVED_ASSET_HOSTS.iter().map(|s| s.to_string()).collect();
        assert!(host_matches("huggingface.co", &patterns));
        assert!(host_matches("cdn-lfs.huggingface.co", &patterns));
        assert!(host_matches("cas-bridge.xethub.hf.co", &patterns));
        assert!(!host_matches("hf.co", &patterns));
        assert!(!host_matches("evil-huggingface.co", &patterns));
        assert!(!host_matches("huggingface.co.evil.com", &patterns));
        assert!(!host_matches("127.0.0.1", &patterns));
        assert_eq!(url_host("https://huggingface.co/a/b?x=1").as_deref(), Some("huggingface.co"));
        assert_eq!(url_host("http://huggingface.co/a"), None);
        assert_eq!(url_host("https://user:pass@huggingface.co/a"), None);
    }

    #[test]
    fn validation_rejects_unapproved_hosts_bad_sizes_and_extra_languages() {
        let mut c = sample_catalog();
        c.models[0].files[0].url = "https://evil.example/model.bin".into();
        assert!(matches!(validate_catalog(&c), Err(CatalogError::Invalid(_))));

        let mut c = sample_catalog();
        c.models[0].download_size_bytes = 999;
        assert!(matches!(validate_catalog(&c), Err(CatalogError::Invalid(_))));

        let mut c = sample_catalog();
        c.language_packs.push(LanguagePack {
            id: "de-de".into(),
            bcp47: "de".into(),
            ..c.language_packs[0].clone()
        });
        assert!(matches!(validate_catalog(&c), Err(CatalogError::Invalid(_))));

        let mut c = sample_catalog();
        c.models[0].allowed_hosts = vec!["huggingface.co".into(), "*.hf.co".into(), "evil.example".into()];
        assert!(matches!(validate_catalog(&c), Err(CatalogError::Invalid(_))));
    }

    #[test]
    fn version_comparison() {
        assert!(app_version_supports("0.1.0", "0.1.0"));
        assert!(app_version_supports("0.2.0", "0.1.0"));
        assert!(!app_version_supports("0.1.0", "0.2.0"));
        assert!(!app_version_supports("0.0.9", "0.1.0"));
    }

    #[test]
    fn sha256_hasher_matches_vectors_and_portable_fallback() {
        fn assert_send_sync<T: Send + Sync>() {}
        assert_send_sync::<Sha256Hasher>();

        let vectors = [
            (
                b"".as_slice(),
                "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            ),
            (
                b"abc".as_slice(),
                "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            ),
            (
                b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".as_slice(),
                "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
            ),
        ];
        for (input, expected) in vectors {
            assert_eq!(sha256_hex(input), expected);
            let mut portable = sha256_portable::Inner::new();
            portable.update(input);
            assert_eq!(hex::encode(portable.finalize()), expected);
        }

        // Cross-check one-shot and incremental chunk boundaries against the portable sha2 backend.
        for len in [0usize, 1, 55, 56, 63, 64, 65, 119, 120, 128, 1000, 65_535, 65_536, 65_537, 200_000] {
            let data: Vec<u8> = (0..len)
                .map(|i| (i.wrapping_mul(131).wrapping_add(17) ^ (i >> 8)) as u8)
                .collect();
            let mut portable = sha256_portable::Inner::new();
            portable.update(&data);
            let expected = hex::encode(portable.finalize());
            assert_eq!(sha256_hex(&data), expected, "one-shot mismatch for len={len}");

            for chunk_size in [1usize, 7, 55, 64, 1024, 65_536] {
                let mut h = Sha256Hasher::new();
                for chunk in data.chunks(chunk_size) {
                    h.update(chunk);
                }
                assert_eq!(
                    hex::encode(h.finalize()),
                    expected,
                    "streaming mismatch for len={len} chunk_size={chunk_size}"
                );
            }
        }

        // Verify file hashing across empty, small, and multi-buffer inputs plus missing-file error.
        let dir = std::env::temp_dir().join(format!(
            "hewn-sha256-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        for len in [0usize, 13, 65_536, 200_000] {
            let data: Vec<u8> = (0..len).map(|i| (i.wrapping_mul(37) ^ (i >> 5)) as u8).collect();
            let path = dir.join(format!("sample-{len}.bin"));
            std::fs::write(&path, &data).unwrap();
            assert_eq!(file_sha256_hex(&path).unwrap(), sha256_hex(&data), "file mismatch for len={len}");
        }
        let missing = dir.join("does-not-exist.bin");
        assert_eq!(
            file_sha256_hex(&missing).unwrap_err().kind(),
            std::io::ErrorKind::NotFound
        );
        let _ = std::fs::remove_dir_all(&dir);
    }
}
