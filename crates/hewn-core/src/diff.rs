//! Rewrite review: token diff, protected-value change detection, script-violation checks and
//! deterministic assembly of accepted hunks. Rewrites always require an explicit commit.

use std::collections::hash_map::{Entry, RandomState};
use std::collections::HashMap;
use std::hash::{BuildHasher, Hash, Hasher};
use std::sync::LazyLock;

use regex::Regex;
use serde::{Deserialize, Serialize};

use crate::lang::{
    is_devanagari_letter, is_devanagari_mark, is_kannada_letter, is_kannada_mark,
    is_other_native_mark, ScriptPreference,
};
use crate::prefs::ResolvedPreferences;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ValueCategory {
    Url,
    Email,
    Identifier,
    DateTime,
    Number,
    Term,
    Name,
}

impl ValueCategory {
    pub fn label(self) -> &'static str {
        match self {
            ValueCategory::Url => "URL",
            ValueCategory::Email => "Email",
            ValueCategory::Identifier => "Identifier",
            ValueCategory::DateTime => "Date or time",
            ValueCategory::Number => "Number",
            ValueCategory::Term => "Protected term",
            ValueCategory::Name => "Name",
        }
    }

    fn priority(self) -> u8 {
        match self {
            ValueCategory::Url => 0,
            ValueCategory::Email => 1,
            ValueCategory::Identifier => 2,
            ValueCategory::DateTime => 3,
            ValueCategory::Number => 4,
            ValueCategory::Term => 5,
            ValueCategory::Name => 6,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ValueSpan {
    pub category: ValueCategory,
    pub value: String,
    /// UTF-8 byte range in the text it was extracted from.
    pub start: usize,
    pub end: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ProtectedChangeKind {
    Changed,
    Added,
    Dropped,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProtectedChange {
    pub category: ValueCategory,
    pub kind: ProtectedChangeKind,
    pub rendered_value: Option<String>,
    pub rewrite_value: Option<String>,
    pub rendered_range: Option<[usize; 2]>,
    pub rewrite_range: Option<[usize; 2]>,
}

impl ProtectedChange {
    pub fn detail(&self) -> String {
        let cat = self.category.label();
        match self.kind {
            ProtectedChangeKind::Changed => format!(
                "{cat} changed: {} \u{2192} {}",
                self.rendered_value.as_deref().unwrap_or(""),
                self.rewrite_value.as_deref().unwrap_or("")
            ),
            ProtectedChangeKind::Added => {
                format!("{cat} added: {}", self.rewrite_value.as_deref().unwrap_or(""))
            }
            ProtectedChangeKind::Dropped => {
                format!("{cat} dropped: {}", self.rendered_value.as_deref().unwrap_or(""))
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScriptViolation {
    pub script: String,
    pub message: String,
    pub rendered_range: Option<[usize; 2]>,
    pub rewrite_range: [usize; 2],
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum FlagKind {
    Changed,
    Added,
    Dropped,
    ScriptViolation,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HunkFlag {
    pub kind: FlagKind,
    pub category: Option<ValueCategory>,
    pub detail: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DiffHunk {
    pub id: usize,
    /// Byte range in the rendered draft replaced (or where an insertion happens) by this hunk.
    pub rendered_start: usize,
    pub rendered_end: usize,
    /// Byte range in the rewrite the hunk corresponds to.
    pub rewrite_start: usize,
    pub rewrite_end: usize,
    pub rendered_text: String,
    pub rewrite_text: String,
    /// Sensitive flags: changed/added/dropped protected values or script violations.
    pub flags: Vec<HunkFlag>,
    /// True when accepting this hunk changes a protected value or violates script preferences.
    pub sensitive: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RewriteStats {
    pub hunks_total: usize,
    pub sensitive_hunks: usize,
    pub protected_changes: usize,
    pub script_violations: usize,
    pub rendered_values: usize,
    pub rewrite_values: usize,
}

/// Complete, previewable rewrite validation. Insertion always requires explicit commit.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RewriteReview {
    pub rendered: String,
    pub rewrite: String,
    pub hunks: Vec<DiffHunk>,
    pub protected_changes: Vec<ProtectedChange>,
    pub script_violations: Vec<ScriptViolation>,
    /// Always true: a rewrite is never inserted automatically.
    pub requires_explicit_commit: bool,
    pub stats: RewriteStats,
}

static URL_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"(?i)\b(?:https?://|www\.)[^\s<>"'\x60]+"#).unwrap());
static EMAIL_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b").unwrap()
});
static SNAKE_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"\b_?[A-Za-z0-9]+(?:_[A-Za-z0-9]+)+\b").unwrap());
static ALNUM_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"\b(?:[A-Za-z]+[0-9]+[A-Za-z0-9]*|[0-9]+[A-Za-z]+[A-Za-z0-9]*)\b").unwrap());
static VERSION_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"\bv?[0-9]+(?:\.[0-9]+){2,}(?:[-+][A-Za-z0-9.\-]+)?\b").unwrap());
static DATETIME_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\b(?:\d{1,4}[-/]\d{1,2}[-/]\d{1,4}|\d{1,2}:\d{2}(?::\d{2})?(?:\s?(?:am|pm))?)\b")
        .unwrap()
});
static NUMBER_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"[₹$€£]?\d+(?:[.,]\d+)*%?").unwrap());
static NAME_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"\b[A-Z][a-z]{1,}\b|\b[A-Z]{2,}(?:[A-Z0-9]*)\b").unwrap()
});

fn trim_url_end(slice: &str) -> usize {
    let mut bytes = slice.len();
    loop {
        let candidate = &slice[..bytes];
        let Some(last) = candidate.chars().last() else {
            break;
        };
        let trim = match last {
            '.' | ',' | ';' | ':' | '!' | '?' | '"' | '\'' => true,
            ')' => candidate.matches('(').count() < candidate.matches(')').count(),
            ']' => candidate.matches('[').count() < candidate.matches(']').count(),
            '}' => candidate.matches('{').count() < candidate.matches('}').count(),
            _ => false,
        };
        if !trim {
            break;
        }
        bytes -= last.len_utf8();
    }
    bytes
}

fn push_matches(
    text: &str,
    re: &Regex,
    category: ValueCategory,
    out: &mut Vec<ValueSpan>,
    trim_url: bool,
) {
    for m in re.find_iter(text) {
        let mut end = m.end();
        if trim_url {
            end = m.start() + trim_url_end(&text[m.start()..m.end()]);
        }
        if end <= m.start() {
            continue;
        }
        let value = &text[m.start()..end];
        out.push(ValueSpan {
            category,
            value: value.to_string(),
            start: m.start(),
            end,
        });
    }
}

fn is_sentence_initial(text: &str, start: usize) -> bool {
    let before = &text[..start];
    match before.chars().rev().find(|c| !c.is_whitespace()) {
        None => true,
        Some(c) => matches!(c, '.' | '?' | '!' | '\n' | '\r'),
    }
}

fn push_name_matches(text: &str, out: &mut Vec<ValueSpan>) {
    for m in NAME_RE.find_iter(text) {
        let value = &text[m.start()..m.end()];
        if matches!(value.to_ascii_uppercase().as_str(), "AM" | "PM") {
            continue;
        }
        if is_sentence_initial(text, m.start()) {
            continue;
        }
        out.push(ValueSpan {
            category: ValueCategory::Name,
            value: value.to_string(),
            start: m.start(),
            end: m.end(),
        });
    }
}

fn push_term_matches(text: &str, terms: &[String], out: &mut Vec<ValueSpan>) {
    crate::protect::for_each_literal_term_match(text, terms, |start, end| {
        out.push(ValueSpan {
            category: ValueCategory::Term,
            value: text[start..end].to_string(),
            start,
            end,
        });
    });
}

/// Extract protected values with non-overlapping, deterministic spans.
pub fn extract_values(text: &str, protected_terms: &[String]) -> Vec<ValueSpan> {
    if text.is_empty() {
        return Vec::new();
    }
    // Single byte scan skips fixed ASCII-anchored regexes when a required literal byte is absent;
    // Unicode `\b` scanning over Indic text otherwise dominates extraction time.
    let mut has_ascii_upper = false;
    let mut has_ascii_lower = false;
    let mut has_ascii_digit = false;
    let mut has_dot = false;
    let mut has_colon = false;
    let mut has_slash_or_dash = false;
    let mut has_at = false;
    let mut has_underscore = false;
    let mut has_non_ascii = false;
    for &b in text.as_bytes() {
        match b {
            b'A'..=b'Z' => has_ascii_upper = true,
            b'a'..=b'z' => has_ascii_lower = true,
            b'0'..=b'9' => has_ascii_digit = true,
            b'.' => has_dot = true,
            b':' => has_colon = true,
            b'/' | b'-' => has_slash_or_dash = true,
            b'@' => has_at = true,
            b'_' => has_underscore = true,
            0x80..=0xFF => has_non_ascii = true,
            _ => {}
        }
    }
    let has_ascii_letter = has_ascii_upper || has_ascii_lower;

    let mut all: Vec<ValueSpan> = Vec::new();
    if has_colon || has_dot {
        push_matches(text, &URL_RE, ValueCategory::Url, &mut all, true);
    }
    if has_at {
        push_matches(text, &EMAIL_RE, ValueCategory::Email, &mut all, false);
    }
    if has_underscore {
        push_matches(text, &SNAKE_RE, ValueCategory::Identifier, &mut all, false);
    }
    if has_ascii_digit && has_ascii_letter {
        push_matches(text, &ALNUM_RE, ValueCategory::Identifier, &mut all, false);
    }
    if has_ascii_digit && has_dot {
        push_matches(text, &VERSION_RE, ValueCategory::Identifier, &mut all, false);
    }
    if has_colon || has_slash_or_dash {
        push_matches(text, &DATETIME_RE, ValueCategory::DateTime, &mut all, false);
    }
    if has_ascii_digit || has_non_ascii {
        push_matches(text, &NUMBER_RE, ValueCategory::Number, &mut all, false);
    }
    push_term_matches(text, protected_terms, &mut all);
    if has_ascii_upper {
        push_name_matches(text, &mut all);
    }

    all.sort_by(|a, b| {
        a.start
            .cmp(&b.start)
            .then(a.category.priority().cmp(&b.category.priority()))
            .then(b.end.cmp(&a.end))
    });
    let mut selected: Vec<ValueSpan> = Vec::new();
    let mut last_end = 0usize;
    for cand in all {
        if cand.start < last_end {
            continue;
        }
        last_end = cand.end;
        selected.push(cand);
    }
    selected
}

fn touches(vs: usize, ve: usize, hs: usize, he: usize) -> bool {
    if hs == he {
        vs <= hs && hs <= ve
    } else {
        vs < he && hs < ve
    }
}

fn compute_protected_changes(
    rendered: &str,
    rewrite: &str,
    rendered_values: &[ValueSpan],
    rewrite_values: &[ValueSpan],
    hunks: &[(usize, usize, usize, usize)],
) -> Vec<ProtectedChange> {
    // Index rewrite values by (category, exact value) so duplicates keep positional order.
    let mut rewrite_buckets: HashMap<(ValueCategory, String), Vec<usize>> = HashMap::new();
    for (i, v) in rewrite_values.iter().enumerate() {
        rewrite_buckets
            .entry((v.category, v.value.clone()))
            .or_default()
            .push(i);
    }
    let mut consumed_rewrite = vec![false; rewrite_values.len()];
    let mut consumed_rendered = vec![false; rendered_values.len()];
    let mut changes = Vec::new();

    // 1. Exact matches cancel out (multiset semantics, preserving duplicates).
    for (ri, rv) in rendered_values.iter().enumerate() {
        if let Some(bucket) = rewrite_buckets.get_mut(&(rv.category, rv.value.clone())) {
            if let Some(wi) = bucket.iter().copied().find(|i| !consumed_rewrite[*i]) {
                consumed_rewrite[wi] = true;
                consumed_rendered[ri] = true;
                let _ = bucket;
            }
        }
    }

    // 2. Replacement hunks: pair unmatched rendered and rewrite values touched by the same
    //    edit, even when the edit changes the value's category (for example 10:30 -> 10.30).
    for &(hr_s, hr_e, hw_s, hw_e) in hunks {
        if hr_s == hr_e || hw_s == hw_e {
            continue;
        }
        let r_indices: Vec<usize> = rendered_values
            .iter()
            .enumerate()
            .filter(|(i, v)| !consumed_rendered[*i] && touches(v.start, v.end, hr_s, hr_e))
            .map(|(i, _)| i)
            .collect();
        let w_indices: Vec<usize> = rewrite_values
            .iter()
            .enumerate()
            .filter(|(i, v)| !consumed_rewrite[*i] && touches(v.start, v.end, hw_s, hw_e))
            .map(|(i, _)| i)
            .collect();
        for (ri, wi) in r_indices.into_iter().zip(w_indices.into_iter()) {
            consumed_rendered[ri] = true;
            consumed_rewrite[wi] = true;
            let rv = &rendered_values[ri];
            let wv = &rewrite_values[wi];
            changes.push(ProtectedChange {
                category: rv.category,
                kind: ProtectedChangeKind::Changed,
                rendered_value: Some(rv.value.clone()),
                rewrite_value: Some(wv.value.clone()),
                rendered_range: Some([rv.start, rv.end]),
                rewrite_range: Some([wv.start, wv.end]),
            });
        }
    }

    // 3. Remaining unmatched rendered values: pair with an unmatched rewrite value of the same
    //    category (Changed), otherwise Dropped.
    for (ri, rv) in rendered_values.iter().enumerate() {
        if consumed_rendered[ri] {
            continue;
        }
        let partner = rewrite_values
            .iter()
            .enumerate()
            .find(|(wi, wv)| !consumed_rewrite[*wi] && wv.category == rv.category);
        if let Some((wi, wv)) = partner {
            consumed_rendered[ri] = true;
            consumed_rewrite[wi] = true;
            changes.push(ProtectedChange {
                category: rv.category,
                kind: ProtectedChangeKind::Changed,
                rendered_value: Some(rv.value.clone()),
                rewrite_value: Some(wv.value.clone()),
                rendered_range: Some([rv.start, rv.end]),
                rewrite_range: Some([wv.start, wv.end]),
            });
        } else {
            consumed_rendered[ri] = true;
            changes.push(ProtectedChange {
                category: rv.category,
                kind: ProtectedChangeKind::Dropped,
                rendered_value: Some(rv.value.clone()),
                rewrite_value: None,
                rendered_range: Some([rv.start, rv.end]),
                rewrite_range: None,
            });
        }
    }

    // 4. Remaining unmatched rewrite values are additions.
    for (wi, wv) in rewrite_values.iter().enumerate() {
        if !consumed_rewrite[wi] {
            changes.push(ProtectedChange {
                category: wv.category,
                kind: ProtectedChangeKind::Added,
                rendered_value: None,
                rewrite_value: Some(wv.value.clone()),
                rendered_range: None,
                rewrite_range: Some([wv.start, wv.end]),
            });
        }
    }

    // Deterministic order: by earliest text position, then category.
    changes.sort_by(|a, b| {
        let ka = a
            .rendered_range
            .map(|r| r[0])
            .or_else(|| a.rewrite_range.map(|r| r[0]))
            .unwrap_or(usize::MAX);
        let kb = b
            .rendered_range
            .map(|r| r[0])
            .or_else(|| b.rewrite_range.map(|r| r[0]))
            .unwrap_or(usize::MAX);
        ka.cmp(&kb)
            .then(a.category.priority().cmp(&b.category.priority()))
            .then(a.kind_label().cmp(b.kind_label()))
    });
    let _ = (rendered, rewrite);
    changes
}

impl ProtectedChange {
    fn kind_label(&self) -> &'static str {
        match self.kind {
            ProtectedChangeKind::Changed => "0-changed",
            ProtectedChangeKind::Added => "1-added",
            ProtectedChangeKind::Dropped => "2-dropped",
        }
    }
}

fn inside_any(ranges: &[(usize, usize)], pos: usize) -> bool {
    ranges.iter().any(|(s, e)| pos >= *s && pos < *e)
}

fn push_script_run_violations(
    rendered: &str,
    rewrite: &str,
    rewrite_values: &[ValueSpan],
    script: &str,
    is_target: fn(char) -> bool,
    message: &str,
    violations: &mut Vec<ScriptViolation>,
) {
    // URLs, emails and explicit protected terms may legitimately contain native script.
    let excluded: Vec<(usize, usize)> = rewrite_values
        .iter()
        .filter(|v| {
            matches!(
                v.category,
                ValueCategory::Url | ValueCategory::Email | ValueCategory::Term
            )
        })
        .map(|v| (v.start, v.end))
        .collect();
    let mut run_start: Option<usize> = None;
    let mut run_end = 0usize;
    let flush = |start: usize, end: usize, violations: &mut Vec<ScriptViolation>| {
        violations.push(ScriptViolation {
            script: script.to_string(),
            message: message.to_string(),
            rendered_range: (!rendered.is_empty()).then_some([0, rendered.len()]),
            rewrite_range: [start, end],
        });
    };
    for (idx, c) in rewrite.char_indices() {
        if is_target(c) && !inside_any(&excluded, idx) {
            if run_start.is_none() {
                run_start = Some(idx);
            }
            run_end = idx + c.len_utf8();
        } else if let Some(start) = run_start.take() {
            flush(start, run_end, violations);
        }
    }
    if let Some(start) = run_start {
        flush(start, run_end, violations);
    }
}

/// Extract native-script words in order, skipping words that sit inside URLs, emails or
/// explicit protected terms. Used to detect partial script drops in native-script drafts.
fn script_words<'a>(
    text: &'a str,
    values: &[ValueSpan],
    is_target: fn(char) -> bool,
) -> Vec<(&'a str, usize, usize)> {
    let excluded: Vec<(usize, usize)> = values
        .iter()
        .filter(|v| {
            matches!(
                v.category,
                ValueCategory::Url | ValueCategory::Email | ValueCategory::Term
            )
        })
        .map(|v| (v.start, v.end))
        .collect();
    let mut words: Vec<(&'a str, usize, usize)> = Vec::new();
    let mut word_start: Option<usize> = None;
    let mut word_end = 0usize;
    let mut has_target = false;
    let flush = |start: usize,
                 end: usize,
                 has_target: bool,
                 words: &mut Vec<(&'a str, usize, usize)>| {
        if has_target
            && (excluded.is_empty() || !excluded.iter().any(|(s, e)| start < *e && *s < end))
        {
            words.push((&text[start..end], start, end));
        }
    };
    for (idx, c) in text.char_indices() {
        let is_word_char = if c.is_ascii() {
            c.is_ascii_alphanumeric() || c == '_'
        } else {
            is_fast_indic_alnum(c)
                || is_devanagari_mark(c)
                || is_kannada_mark(c)
                || matches!(c, '\u{200C}' | '\u{200D}')
                || c.is_alphanumeric()
        };
        if is_word_char {
            if word_start.is_none() {
                word_start = Some(idx);
                has_target = false;
            }
            if !has_target && is_target(c) {
                has_target = true;
            }
            word_end = idx + c.len_utf8();
        } else if let Some(start) = word_start.take() {
            flush(start, word_end, has_target, &mut words);
            has_target = false;
        }
    }
    if let Some(start) = word_start {
        flush(start, word_end, has_target, &mut words);
    }
    words
}

/// Native-script preference: every native-script word present in the rendered draft (outside
/// protected values) must still appear in the rewrite. This catches partial transliteration or
/// word replacement, not only a complete removal of the script.
fn push_native_script_drop_violations(
    rendered: &str,
    rewrite: &str,
    rendered_values: &[ValueSpan],
    rewrite_values: &[ValueSpan],
    script: &str,
    language: &str,
    is_target: fn(char) -> bool,
    violations: &mut Vec<ScriptViolation>,
) {
    let rendered_words = script_words(rendered, rendered_values, is_target);
    if rendered_words.is_empty() {
        return;
    }
    let rewrite_words = script_words(rewrite, rewrite_values, is_target);
    let rewrite_native_count = rewrite_words.len();
    let mut rewrite_counts: HashMap<&str, usize> = HashMap::with_capacity(rewrite_native_count);
    for (word, _, _) in rewrite_words {
        *rewrite_counts.entry(word).or_insert(0) += 1;
    }
    for (word, start, end) in rendered_words {
        if let Some(count) = rewrite_counts.get_mut(word) {
            if *count > 0 {
                *count -= 1;
                continue;
            }
        }
        let message = if rewrite_native_count == 0 {
            format!("{language} script was removed from a native {language} draft.")
        } else {
            format!("Native {language} text was removed or rewritten (partial script drop): \"{word}\".")
        };
        violations.push(ScriptViolation {
            script: script.to_string(),
            message,
            rendered_range: Some([start, end]),
            rewrite_range: [0, rewrite.len()],
        });
    }
}

/// Compute script violations relative to the rendered draft and script preferences.
pub fn check_script_violations(
    rendered: &str,
    rewrite: &str,
    rendered_values: &[ValueSpan],
    rewrite_values: &[ValueSpan],
    preferences: &ResolvedPreferences,
) -> Vec<ScriptViolation> {
    let mut violations = Vec::new();

    // Marathi and Nepali drafts keep Devanagari even when Hinglish is on.
    let non_hindi = preferences.spoken_language.is_non_hindi_devanagari();
    if preferences.hi_script == ScriptPreference::Romanized && !non_hindi {
        push_script_run_violations(
            rendered,
            rewrite,
            rewrite_values,
            "devanagari",
            is_devanagari_letter,
            "Devanagari text appears in a Romanized Hindi draft.",
            &mut violations,
        );
    } else {
        push_native_script_drop_violations(
            rendered,
            rewrite,
            rendered_values,
            rewrite_values,
            "devanagari",
            if non_hindi { preferences.spoken_language.display_name() } else { "Hindi" },
            is_devanagari_letter,
            &mut violations,
        );
    }
    if preferences.kn_script == ScriptPreference::Romanized {
        push_script_run_violations(
            rendered,
            rewrite,
            rewrite_values,
            "kannada",
            is_kannada_letter,
            "Kannada script appears in a Romanized Kannada draft.",
            &mut violations,
        );
    } else {
        push_native_script_drop_violations(
            rendered,
            rewrite,
            rendered_values,
            rewrite_values,
            "kannada",
            "Kannada",
            is_kannada_letter,
            &mut violations,
        );
    }
    violations
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TokClass {
    Word,
    Space,
    Punct,
}

#[derive(Debug, Clone, Copy)]
struct Token<'a> {
    text: &'a str,
    start: usize,
    end: usize,
}

/// Fast exact check for Unicode-alphanumeric Devanagari and Kannada letters, avoiding
/// `char::is_alphanumeric()` binary searches over Unicode tables for every Indic character.
/// Reserved Kannada slots (U+0C8D, U+0C91, U+0CA9, U+0CB4) and Vedic marks (U+1CD0..=U+1CFF)
/// intentionally fall through to `char::is_alphanumeric()`.
#[inline]
fn is_fast_indic_alnum(c: char) -> bool {
    matches!(
        c as u32,
        0x0904..=0x0939
            | 0x0950
            | 0x0958..=0x0961
            | 0x0972..=0x097F
            | 0x0C85..=0x0C8C
            | 0x0C8E..=0x0C90
            | 0x0C92..=0x0CA8
            | 0x0CAA..=0x0CB3
            | 0x0CB5..=0x0CB9
    )
}

fn is_word_char(c: char) -> bool {
    if c.is_ascii() {
        return c.is_ascii_alphanumeric() || c == '_' || c == '\'';
    }
    is_fast_indic_alnum(c)
        || is_devanagari_mark(c)
        || is_kannada_mark(c)
        || c == '\u{2019}'
        || is_other_native_mark(c)
        || matches!(c as u32, 0x0300..=0x036F)
        || c.is_alphanumeric()
}

fn classify(c: char) -> TokClass {
    if c.is_whitespace() {
        TokClass::Space
    } else if is_word_char(c) {
        TokClass::Word
    } else {
        TokClass::Punct
    }
}

fn tokenize(text: &str) -> Vec<Token<'_>> {
    let mut tokens = Vec::new();
    let mut current: Option<(TokClass, usize, usize)> = None;
    for (idx, c) in text.char_indices() {
        let class = classify(c);
        let end = idx + c.len_utf8();
        match &mut current {
            Some((cur_class, start, cur_end)) => {
                // Word and whitespace runs group; punctuation is one token per character.
                if *cur_class == class && class != TokClass::Punct {
                    *cur_end = end;
                } else {
                    tokens.push(Token {
                        text: &text[*start..*cur_end],
                        start: *start,
                        end: *cur_end,
                    });
                    current = Some((class, idx, end));
                }
            }
            None => current = Some((class, idx, end)),
        }
    }
    if let Some((_, start, end)) = current {
        tokens.push(Token {
            text: &text[start..end],
            start,
            end,
        });
    }
    tokens
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Op {
    Equal(usize, usize),
    Delete(usize),
    Insert(usize),
}

enum MatchBits {
    Single(usize, u64),
    Multi(usize),
}

enum SmallVRows {
    U8(Vec<u8>),
    U16(Vec<u16>),
    U32(Vec<u32>),
    U64(Vec<u64>),
}

impl SmallVRows {
    fn new(rm: usize, len: usize) -> Self {
        if rm <= 8 {
            SmallVRows::U8(vec![0; len])
        } else if rm <= 16 {
            SmallVRows::U16(vec![0; len])
        } else if rm <= 32 {
            SmallVRows::U32(vec![0; len])
        } else {
            SmallVRows::U64(vec![0; len])
        }
    }

    #[inline]
    fn set(&mut self, idx: usize, val: u64) {
        match self {
            SmallVRows::U8(v) => v[idx] = val as u8,
            SmallVRows::U16(v) => v[idx] = val as u16,
            SmallVRows::U32(v) => v[idx] = val as u32,
            SmallVRows::U64(v) => v[idx] = val,
        }
    }

    #[inline]
    fn is_zero_bit(&self, idx: usize, bit_pos: usize) -> bool {
        let mask = 1u64 << bit_pos;
        match self {
            SmallVRows::U8(v) => idx >= v.len() || ((v[idx] as u64) & mask) == 0,
            SmallVRows::U16(v) => idx >= v.len() || ((v[idx] as u64) & mask) == 0,
            SmallVRows::U32(v) => idx >= v.len() || ((v[idx] as u64) & mask) == 0,
            SmallVRows::U64(v) => idx >= v.len() || (v[idx] & mask) == 0,
        }
    }
}

#[inline]
fn record_match_bit(
    entry: &mut MatchBits,
    word: usize,
    bit: u64,
    words: usize,
    multi_words: &mut Vec<u64>,
) {
    match entry {
        MatchBits::Single(_, b0) if *b0 == 0 => {
            *entry = MatchBits::Single(word, bit);
        }
        MatchBits::Single(w0, b0) if *w0 == word => {
            *b0 |= bit;
        }
        MatchBits::Single(w0, b0) => {
            let off = multi_words.len();
            multi_words.resize(off + words, 0);
            multi_words[off + *w0] = *b0;
            multi_words[off + word] |= bit;
            *entry = MatchBits::Multi(off);
        }
        MatchBits::Multi(off) => {
            multi_words[*off + word] |= bit;
        }
    }
}

/// Single-word bit-parallel LCS for `2 <= rm <= 64`. Packs vertical step bits into the
/// narrowest integer width (`u8`/`u16`/`u32`/`u64`) with no `row_slots` array so heavily
/// skewed reverse inputs (`rn >> rm`) stay strictly smaller than the old `u32` DP table.
fn diff_tokens_small_b(
    a_rem: &[Token<'_>],
    b_rem: &[Token<'_>],
    p: usize,
    mut ops: Vec<Op>,
) -> Vec<Op> {
    let rn = a_rem.len();
    let rm = b_rem.len();
    let mut b_map: HashMap<&str, u64> = HashMap::with_capacity(rn.min(rm));
    if rn <= rm {
        for tok in a_rem {
            b_map.entry(tok.text).or_insert(0);
        }
        for (j, tok) in b_rem.iter().enumerate() {
            if let Some(mask) = b_map.get_mut(tok.text) {
                *mask |= 1u64 << (rm - 1 - j);
            }
        }
    } else {
        for (j, tok) in b_rem.iter().enumerate() {
            *b_map.entry(tok.text).or_insert(0) |= 1u64 << (rm - 1 - j);
        }
    }

    let mut s = 0u64;
    let mut v_rows: Option<SmallVRows> = None;
    for i in (0..rn).rev() {
        let Some(&m) = b_map.get(a_rem[i].text) else {
            continue;
        };
        if m == 0 {
            continue;
        }
        let rows = v_rows.get_or_insert_with(|| SmallVRows::new(rm, i + 1));
        let x = s | m;
        let shifted = (s << 1) | 1;
        let d = x.wrapping_sub(shifted);
        rows.set(i, !s & (x | !d));
        s = x & !d;
    }

    let Some(v_rows) = v_rows else {
        for i in 0..rn {
            ops.push(Op::Delete(p + i));
        }
        for j in 0..rm {
            ops.push(Op::Insert(p + j));
        }
        return ops;
    };

    let (mut i, mut j) = (0usize, 0usize);
    while i < rn && j < rm {
        if a_rem[i].text == b_rem[j].text {
            ops.push(Op::Equal(p + i, p + j));
            i += 1;
            j += 1;
        } else if v_rows.is_zero_bit(i, rm - 1 - j) {
            ops.push(Op::Delete(p + i));
            i += 1;
        } else {
            ops.push(Op::Insert(p + j));
            j += 1;
        }
    }
    while i < rn {
        ops.push(Op::Delete(p + i));
        i += 1;
    }
    while j < rm {
        ops.push(Op::Insert(p + j));
        j += 1;
    }
    ops
}

/// Exact token LCS diff matching the suffix-DP traceback tie-break (`Equal`, then `Delete` when
/// `dp[i + 1][j] >= dp[i][j + 1]`, else `Insert`).
///
/// Trims any exact common prefix first, then uses bit-parallel horizontal/vertical differences
/// (`H = dp[i][j] - dp[i][j + 1]`, `V = dp[i][j] - dp[i + 1][j]`) in 64-bit chunks so memory is
/// bounded by `O(min(rn, rm) * ceil(rm / 64))` for match masks (only tokens present in both
/// sides are allocated) and narrow row storage for small `rm`.
fn diff_tokens(a: &[Token<'_>], b: &[Token<'_>]) -> Vec<Op> {
    let n = a.len();
    let m = b.len();
    // Guard against pathological token counts: present as one replacement hunk.
    if (n + 1).saturating_mul(m + 1) > 4_000_000 {
        let mut ops = Vec::with_capacity(n + m);
        for i in 0..n {
            ops.push(Op::Delete(i));
        }
        for j in 0..m {
            ops.push(Op::Insert(j));
        }
        return ops;
    }

    // Any common prefix is unconditionally matched as Equal by the forward traceback.
    let mut p = 0usize;
    while p < n && p < m && a[p].text == b[p].text {
        p += 1;
    }
    if p == n || p == m {
        let mut ops = Vec::with_capacity(n.max(m));
        for k in 0..p {
            ops.push(Op::Equal(k, k));
        }
        for i in p..n {
            ops.push(Op::Delete(i));
        }
        for j in p..m {
            ops.push(Op::Insert(j));
        }
        return ops;
    }

    let a_rem = &a[p..];
    let b_rem = &b[p..];
    let rn = a_rem.len();
    let rm = b_rem.len();

    if rm == 1 {
        let mut ops = Vec::with_capacity(p + rn + 1);
        for k in 0..p {
            ops.push(Op::Equal(k, k));
        }
        if let Some(hit) = a_rem.iter().position(|tok| tok.text == b_rem[0].text) {
            for i in 0..hit {
                ops.push(Op::Delete(p + i));
            }
            ops.push(Op::Equal(p + hit, p));
            for i in (hit + 1)..rn {
                ops.push(Op::Delete(p + i));
            }
        } else {
            for i in 0..rn {
                ops.push(Op::Delete(p + i));
            }
            ops.push(Op::Insert(p));
        }
        return ops;
    }
    if rn == 1 {
        let mut ops = Vec::with_capacity(p + rm + 1);
        for k in 0..p {
            ops.push(Op::Equal(k, k));
        }
        if let Some(hit) = b_rem.iter().position(|tok| tok.text == a_rem[0].text) {
            for j in 0..hit {
                ops.push(Op::Insert(p + j));
            }
            ops.push(Op::Equal(p, p + hit));
            for j in (hit + 1)..rm {
                ops.push(Op::Insert(p + j));
            }
        } else {
            ops.push(Op::Delete(p));
            for j in 0..rm {
                ops.push(Op::Insert(p + j));
            }
        }
        return ops;
    }

    let mut ops = Vec::with_capacity(p + rn + rm);
    for k in 0..p {
        ops.push(Op::Equal(k, k));
    }

    if rm <= 64 {
        return diff_tokens_small_b(a_rem, b_rem, p, ops);
    }

    // Column index `j` maps to bit `k = rm - 1 - j` so suffix DP runs from LSB to MSB.
    // Preallocate the map at `min(rn, rm)` and build match bitvectors only for tokens present
    // in BOTH `a_rem` and `b_rem`, preventing unbounded `multi_words` blowup on skewed inputs.
    const NO_ENTRY: usize = usize::MAX;
    const NO_ROW: u32 = u32::MAX;
    let words = rm.div_ceil(64);
    let mut tok_map: HashMap<&str, usize> = HashMap::with_capacity(rn.min(rm));
    let mut entries: Vec<MatchBits> = Vec::new();
    let mut multi_words: Vec<u64> = Vec::new();
    let mut row_slots = vec![NO_ROW; rn];
    let mut matched_rows = 0usize;

    if rn <= rm {
        for tok in a_rem {
            tok_map.entry(tok.text).or_insert(NO_ENTRY);
        }
        for (j, tok) in b_rem.iter().enumerate() {
            let Some(slot) = tok_map.get_mut(tok.text) else {
                continue;
            };
            let k = rm - 1 - j;
            let word = k >> 6;
            let bit = 1u64 << (k & 63);
            if *slot == NO_ENTRY {
                let idx = entries.len();
                entries.push(MatchBits::Single(word, bit));
                *slot = idx;
            } else {
                record_match_bit(&mut entries[*slot], word, bit, words, &mut multi_words);
            }
        }
        for (i, tok) in a_rem.iter().enumerate() {
            if let Some(&entry_idx) = tok_map.get(tok.text) {
                if entry_idx != NO_ENTRY {
                    row_slots[i] = entry_idx as u32;
                    matched_rows += 1;
                }
            }
        }
    } else {
        for tok in b_rem {
            tok_map.entry(tok.text).or_insert(NO_ENTRY);
        }
        for (i, tok) in a_rem.iter().enumerate() {
            let Some(slot) = tok_map.get_mut(tok.text) else {
                continue;
            };
            if *slot == NO_ENTRY {
                let idx = entries.len();
                entries.push(MatchBits::Single(0, 0));
                *slot = idx;
            }
            row_slots[i] = *slot as u32;
            matched_rows += 1;
        }
        if matched_rows > 0 {
            for (j, tok) in b_rem.iter().enumerate() {
                if let Some(&entry_idx) = tok_map.get(tok.text) {
                    if entry_idx != NO_ENTRY {
                        let k = rm - 1 - j;
                        record_match_bit(
                            &mut entries[entry_idx],
                            k >> 6,
                            1u64 << (k & 63),
                            words,
                            &mut multi_words,
                        );
                    }
                }
            }
        }
    }

    if matched_rows == 0 {
        for i in 0..rn {
            ops.push(Op::Delete(p + i));
        }
        for j in 0..rm {
            ops.push(Op::Insert(p + j));
        }
        return ops;
    }

    // Horizontal step bits `s` (`dp[i+1][j] - dp[i+1][j+1]`) and vertical step bits `v_bits`
    // (`dp[i][j] - dp[i+1][j]`). When `a_rem[i]` is absent from `b_rem`, `dp[i][j] == dp[i+1][j]`
    // so `s` is unchanged and traceback always deletes `a_rem[i]`.
    let mut s = vec![0u64; words];
    let mut v_bits = vec![0u64; matched_rows * words];
    let mut next_slot = 0usize;
    for i in (0..rn).rev() {
        let entry_idx = row_slots[i];
        if entry_idx == NO_ROW {
            continue;
        }
        let slot = next_slot;
        next_slot += words;
        row_slots[i] = slot as u32;
        let v_row = &mut v_bits[slot..slot + words];
        let mut shift_carry = 1u64;
        let mut borrow = false;
        match &entries[entry_idx as usize] {
            MatchBits::Single(mw, mm) => {
                let (mw, mm) = (*mw, *mm);
                for w in 0..words {
                    let sw = s[w];
                    let x = if w == mw { sw | mm } else { sw };
                    let shifted = (sw << 1) | shift_carry;
                    shift_carry = sw >> 63;
                    let (d1, b1) = x.overflowing_sub(shifted);
                    let (d2, b2) = d1.overflowing_sub(borrow as u64);
                    borrow = b1 || b2;
                    s[w] = x & !d2;
                    v_row[w] = !sw & (x | !d2);
                }
            }
            MatchBits::Multi(off) => {
                let m_row = &multi_words[*off..*off + words];
                for w in 0..words {
                    let sw = s[w];
                    let x = sw | m_row[w];
                    let shifted = (sw << 1) | shift_carry;
                    shift_carry = sw >> 63;
                    let (d1, b1) = x.overflowing_sub(shifted);
                    let (d2, b2) = d1.overflowing_sub(borrow as u64);
                    borrow = b1 || b2;
                    s[w] = x & !d2;
                    v_row[w] = !sw & (x | !d2);
                }
            }
        }
    }

    let (mut i, mut j) = (0usize, 0usize);
    while i < rn && j < rm {
        if a_rem[i].text == b_rem[j].text {
            ops.push(Op::Equal(p + i, p + j));
            i += 1;
            j += 1;
        } else {
            let slot = row_slots[i];
            let delete = if slot == NO_ROW {
                true
            } else {
                let k = rm - 1 - j;
                (v_bits[slot as usize + (k >> 6)] & (1u64 << (k & 63))) == 0
            };
            if delete {
                ops.push(Op::Delete(p + i));
                i += 1;
            } else {
                ops.push(Op::Insert(p + j));
                j += 1;
            }
        }
    }
    while i < rn {
        ops.push(Op::Delete(p + i));
        i += 1;
    }
    while j < rm {
        ops.push(Op::Insert(p + j));
        j += 1;
    }
    ops
}

fn overlaps(a: (usize, usize), b: (usize, usize)) -> bool {
    // Empty ranges (insertions) count as overlapping when they sit inside or at the edge.
    if a.0 == a.1 {
        return b.0 <= a.0 && a.0 <= b.1;
    }
    if b.0 == b.1 {
        return a.0 <= b.0 && b.0 <= a.1;
    }
    a.0 < b.1 && b.0 < a.1
}

type FlagKey<'a> = (FlagKind, Option<ValueCategory>, &'a str);

const FLAG_INDEX_THRESHOLD: usize = 8;

fn flag_key(flag: &HunkFlag) -> FlagKey<'_> {
    (flag.kind, flag.category, &flag.detail)
}

fn hash_flag_key(hash_state: &RandomState, key: FlagKey<'_>) -> u64 {
    let mut hasher = hash_state.build_hasher();
    key.hash(&mut hasher);
    hasher.finish()
}

struct FlagIndex {
    by_hash: HashMap<u64, usize>,
    collisions: Vec<usize>,
}

impl FlagIndex {
    fn from_flags(hash_state: &RandomState, flags: &[HunkFlag]) -> Self {
        let mut index = Self {
            by_hash: HashMap::with_capacity(flags.len()),
            collisions: Vec::new(),
        };
        for (idx, existing) in flags.iter().enumerate() {
            let key = flag_key(existing);
            let hash = hash_flag_key(hash_state, key);
            let _ = index.contains_or_insert_hashed(flags, key, hash, idx);
        }
        index
    }

    fn contains_or_insert_hashed(
        &mut self,
        flags: &[HunkFlag],
        key: FlagKey<'_>,
        hash: u64,
        next_idx: usize,
    ) -> bool {
        match self.by_hash.entry(hash) {
            Entry::Vacant(slot) => {
                slot.insert(next_idx);
                false
            }
            Entry::Occupied(slot) => {
                if flag_key(&flags[*slot.get()]) == key {
                    return true;
                }
                if self.collisions.iter().any(|&i| flag_key(&flags[i]) == key) {
                    return true;
                }
                self.collisions.push(next_idx);
                false
            }
        }
    }
}

struct FlagDedup {
    num_hunks: usize,
    state: Option<(RandomState, Vec<Option<FlagIndex>>)>,
}

impl FlagDedup {
    fn new(num_hunks: usize) -> Self {
        Self {
            num_hunks,
            state: None,
        }
    }

    fn push_unique(
        &mut self,
        hunk_idx: usize,
        hunk: &mut DiffHunk,
        flag: &HunkFlag,
        query_hash: &mut Option<u64>,
    ) -> bool {
        if hunk.flags.is_empty() {
            hunk.flags.push(flag.clone());
            return true;
        }
        let key = flag_key(flag);
        if hunk.flags.len() < FLAG_INDEX_THRESHOLD {
            if hunk.flags.iter().any(|f| flag_key(f) == key) {
                return false;
            }
            hunk.flags.push(flag.clone());
            return true;
        }
        let (hash_state, indexes) = self
            .state
            .get_or_insert_with(|| (RandomState::new(), (0..self.num_hunks).map(|_| None).collect()));
        let index = indexes[hunk_idx]
            .get_or_insert_with(|| FlagIndex::from_flags(hash_state, &hunk.flags));
        let hash = *query_hash.get_or_insert_with(|| hash_flag_key(hash_state, key));
        if index.contains_or_insert_hashed(&hunk.flags, key, hash, hunk.flags.len()) {
            return false;
        }
        hunk.flags.push(flag.clone());
        true
    }

    fn push_unconditional(&mut self, hunk_idx: usize, hunk: &mut DiffHunk, flag: HunkFlag) {
        let idx = hunk.flags.len();
        hunk.flags.push(flag);
        if let Some((hash_state, indexes)) = self.state.as_mut() {
            if let Some(index) = indexes[hunk_idx].as_mut() {
                let key = flag_key(&hunk.flags[idx]);
                let hash = hash_flag_key(hash_state, key);
                let _ = index.contains_or_insert_hashed(&hunk.flags, key, hash, idx);
            }
        }
    }
}

/// Token-diff rendered draft against rewrite, then annotate sensitive hunks.
pub fn validate_rewrite(
    rendered: &str,
    rewrite: &str,
    preferences: &ResolvedPreferences,
    protected_terms: &[String],
) -> RewriteReview {
    let a = tokenize(rendered);
    let b = tokenize(rewrite);
    let ops = diff_tokens(&a, &b);

    let mut hunks: Vec<DiffHunk> = Vec::new();
    let mut idx = 0usize;
    let mut rendered_consumed = 0usize;
    let mut rewrite_consumed = 0usize;
    while idx < ops.len() {
        match ops[idx] {
            Op::Equal(_, _) => {
                rendered_consumed += 1;
                rewrite_consumed += 1;
                idx += 1;
            }
            _ => {
                let start_ops = idx;
                let mut deleted: Vec<usize> = Vec::new();
                let mut inserted: Vec<usize> = Vec::new();
                while idx < ops.len() {
                    match ops[idx] {
                        Op::Equal(_, _) => break,
                        Op::Delete(i) => {
                            deleted.push(i);
                            idx += 1;
                        }
                        Op::Insert(j) => {
                            inserted.push(j);
                            idx += 1;
                        }
                    }
                }
                let _ = start_ops;
                let rendered_start = if let Some(&first) = deleted.first() {
                    a[first].start
                } else if rendered_consumed < a.len() {
                    a[rendered_consumed].start
                } else {
                    rendered.len()
                };
                let rendered_end = if let Some(&last) = deleted.last() {
                    a[last].end
                } else {
                    rendered_start
                };
                let rewrite_start = if let Some(&first) = inserted.first() {
                    b[first].start
                } else if rewrite_consumed < b.len() {
                    b[rewrite_consumed].start
                } else {
                    rewrite.len()
                };
                let rewrite_end = if let Some(&last) = inserted.last() {
                    b[last].end
                } else {
                    rewrite_start
                };
                let rendered_text: String = deleted.iter().map(|i| a[*i].text).collect();
                let rewrite_text: String = inserted.iter().map(|j| b[*j].text).collect();
                hunks.push(DiffHunk {
                    id: hunks.len(),
                    rendered_start,
                    rendered_end,
                    rewrite_start,
                    rewrite_end,
                    rendered_text,
                    rewrite_text,
                    flags: Vec::new(),
                    sensitive: false,
                });
                rendered_consumed += deleted.len();
                rewrite_consumed += inserted.len();
            }
        }
    }

    // Protected values and script checks are evaluated with the diff hunks available so that
    // edits changing a value's category (10:30 -> 10.30) pair with the right change.
    let hunk_ranges: Vec<(usize, usize, usize, usize)> = hunks
        .iter()
        .map(|h| (h.rendered_start, h.rendered_end, h.rewrite_start, h.rewrite_end))
        .collect();
    let rendered_values = extract_values(rendered, protected_terms);
    let rewrite_values = extract_values(rewrite, protected_terms);
    let protected_changes = compute_protected_changes(
        rendered,
        rewrite,
        &rendered_values,
        &rewrite_values,
        &hunk_ranges,
    );
    let script_violations = check_script_violations(
        rendered,
        rewrite,
        &rendered_values,
        &rewrite_values,
        preferences,
    );

    let mut flag_dedup = FlagDedup::new(hunks.len());

    // Attach protected-value flags to overlapping hunks.
    for change in &protected_changes {
        let flag = HunkFlag {
            kind: match change.kind {
                ProtectedChangeKind::Changed => FlagKind::Changed,
                ProtectedChangeKind::Added => FlagKind::Added,
                ProtectedChangeKind::Dropped => FlagKind::Dropped,
            },
            category: Some(change.category),
            detail: change.detail(),
        };
        let mut query_hash = None;
        let rendered_r = change.rendered_range.map(|r| (r[0], r[1]));
        let rewrite_r = change.rewrite_range.map(|r| (r[0], r[1]));
        for (hunk_idx, hunk) in hunks.iter_mut().enumerate() {
            let hr = (hunk.rendered_start, hunk.rendered_end);
            let hw = (hunk.rewrite_start, hunk.rewrite_end);
            let hit_rendered = rendered_r.is_some_and(|r| overlaps(hr, r) || overlaps(r, hr) && r.0 == r.1);
            let hit_rewrite = rewrite_r.is_some_and(|r| overlaps(hw, r) || overlaps(r, hw) && r.0 == r.1);
            // Changed pairs should attach once; Added/Dropped only where their own side lives.
            let attach = match change.kind {
                ProtectedChangeKind::Changed => hit_rendered || hit_rewrite,
                ProtectedChangeKind::Dropped => hit_rendered,
                ProtectedChangeKind::Added => hit_rewrite,
            };
            if attach {
                flag_dedup.push_unique(hunk_idx, hunk, &flag, &mut query_hash);
            }
        }
    }

    // Attach script violations to overlapping rewrite hunks; if none overlap, attach to hunks
    // that removed native-script rendered text, else the first hunk.
    for violation in &script_violations {
        let flag = HunkFlag {
            kind: FlagKind::ScriptViolation,
            category: None,
            detail: violation.message.clone(),
        };
        let mut query_hash = None;
        let vr = (violation.rewrite_range[0], violation.rewrite_range[1]);
        let mut attached = false;
        if vr.0 != vr.1 {
            for (hunk_idx, hunk) in hunks.iter_mut().enumerate() {
                let hw = (hunk.rewrite_start, hunk.rewrite_end);
                if hw.0 != hw.1 && overlaps(hw, vr) {
                    if flag_dedup.push_unique(hunk_idx, hunk, &flag, &mut query_hash) {
                        attached = true;
                    }
                }
            }
        }
        if !attached && !hunks.is_empty() {
            let is_target: fn(char) -> bool = if violation.script == "devanagari" {
                is_devanagari_letter
            } else {
                is_kannada_letter
            };
            let mut attached_any = false;
            for (hunk_idx, hunk) in hunks.iter_mut().enumerate() {
                if hunk.rendered_text.chars().any(is_target) {
                    flag_dedup.push_unique(hunk_idx, hunk, &flag, &mut query_hash);
                    attached_any = true;
                }
            }
            if !attached_any {
                flag_dedup.push_unconditional(0, &mut hunks[0], flag);
            }
        }
    }

    for hunk in hunks.iter_mut() {
        hunk.sensitive = !hunk.flags.is_empty();
    }

    let stats = RewriteStats {
        hunks_total: hunks.len(),
        sensitive_hunks: hunks.iter().filter(|h| h.sensitive).count(),
        protected_changes: protected_changes.len(),
        script_violations: script_violations.len(),
        rendered_values: rendered_values.len(),
        rewrite_values: rewrite_values.len(),
    };

    RewriteReview {
        rendered: rendered.to_string(),
        rewrite: rewrite.to_string(),
        hunks,
        protected_changes,
        script_violations,
        requires_explicit_commit: true,
        stats,
    }
}

/// Assemble the text that would be inserted for the chosen accepted hunk ids.
/// Accepting every hunk reproduces the rewrite exactly; accepting none reproduces the draft.
pub fn assemble_rewrite(review: &RewriteReview, accepted_hunk_ids: &[usize]) -> String {
    let mut out = String::with_capacity(review.rendered.len().max(review.rewrite.len()));
    let mut cursor = 0usize;
    for hunk in &review.hunks {
        if hunk.rendered_start < cursor || hunk.rendered_start > hunk.rendered_end {
            continue;
        }
        out.push_str(&review.rendered[cursor..hunk.rendered_start]);
        if accepted_hunk_ids.contains(&hunk.id) {
            out.push_str(&hunk.rewrite_text);
        } else {
            out.push_str(&review.rendered[hunk.rendered_start..hunk.rendered_end]);
        }
        cursor = hunk.rendered_end;
    }
    out.push_str(&review.rendered[cursor..]);
    out
}

/// All hunk ids, for "Accept draft".
pub fn all_hunk_ids(review: &RewriteReview) -> Vec<usize> {
    review.hunks.iter().map(|h| h.id).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::prefs::GlobalPreferences;
    use crate::render::{render_transcript, RenderInput};
    use crate::lang::SpokenLanguage;

    fn prefs(hi: ScriptPreference, kn: ScriptPreference) -> ResolvedPreferences {
        ResolvedPreferences::global(&GlobalPreferences::new(SpokenLanguage::Auto, hi, kn))
    }

    #[test]
    fn rewrite_always_requires_explicit_commit_even_when_identical() {
        let r = validate_rewrite("Hello world.", "Hello world.", &prefs(ScriptPreference::Native, ScriptPreference::Native), &[]);
        assert!(r.requires_explicit_commit);
        assert!(r.hunks.is_empty());
        assert!(r.protected_changes.is_empty());
        assert!(r.script_violations.is_empty());
        assert_eq!(assemble_rewrite(&r, &[]), "Hello world.");
    }

    #[test]
    fn detects_changed_numbers_names_urls_identifiers_and_dates() {
        let rendered = "Meet Alex at 10:30 about PR_42 and https://example.com on 2026-12-23.";
        let rewrite = "Meet Ali at 10.30 about PR_43 and https://evil.example on 2026-12-24.";
        let review = validate_rewrite(rendered, rewrite, &prefs(ScriptPreference::Native, ScriptPreference::Native), &[]);
        let changes: Vec<(ValueCategory, ProtectedChangeKind, Option<&str>, Option<&str>)> = review
            .protected_changes
            .iter()
            .map(|c| (c.category, c.kind, c.rendered_value.as_deref(), c.rewrite_value.as_deref()))
            .collect();
        assert!(changes.contains(&(ValueCategory::Name, ProtectedChangeKind::Changed, Some("Alex"), Some("Ali"))), "{changes:?}");
        assert!(changes.contains(&(ValueCategory::DateTime, ProtectedChangeKind::Changed, Some("10:30"), Some("10.30"))), "{changes:?}");
        assert!(changes.contains(&(ValueCategory::Identifier, ProtectedChangeKind::Changed, Some("PR_42"), Some("PR_43"))), "{changes:?}");
        assert!(changes.contains(&(ValueCategory::Url, ProtectedChangeKind::Changed, Some("https://example.com"), Some("https://evil.example"))), "{changes:?}");
        assert!(changes.iter().any(|c| c.0 == ValueCategory::DateTime && c.2 == Some("2026-12-23") && c.3 == Some("2026-12-24")), "{changes:?}");
        assert!(review.hunks.iter().any(|h| h.flags.iter().any(|f| f.category == Some(ValueCategory::Name))), "name hunk flagged");
        assert!(review.hunks.iter().any(|h| h.flags.iter().any(|f| f.category == Some(ValueCategory::DateTime))), "date hunk flagged");
        assert!(review.stats.sensitive_hunks >= 4);
        // Script was untouched; no violations.
        assert!(review.script_violations.is_empty());
    }

    #[test]
    fn flags_dropped_and_added_values_including_duplicates() {
        let rendered = "Send 2 files to Alex and 2 notes to Priya.";
        let rewrite = "Send 3 files to Alex and 2 notes to Priya.";
        let review = validate_rewrite(rendered, rewrite, &prefs(ScriptPreference::Native, ScriptPreference::Native), &[]);
        let kinds: Vec<(ValueCategory, ProtectedChangeKind, Option<&str>, Option<&str>)> = review
            .protected_changes
            .iter()
            .map(|c| (c.category, c.kind, c.rendered_value.as_deref(), c.rewrite_value.as_deref()))
            .collect();
        assert_eq!(kinds.len(), 1, "{kinds:?}");
        assert!(kinds.contains(&(ValueCategory::Number, ProtectedChangeKind::Changed, Some("2"), Some("3"))), "{kinds:?}");
        // The second "2" and all names are preserved: no false flags.
        assert_eq!(review.protected_changes.len(), 1);
        assert!(review.protected_changes.iter().any(|c| c.rendered_value.as_deref() == Some("2") && c.kind == ProtectedChangeKind::Changed));

        // Dropped number without replacement; added URL.
        let dropped = validate_rewrite(
            "There are 3 items left.",
            "There are a few items left.",
            &prefs(ScriptPreference::Native, ScriptPreference::Native),
            &[],
        );
        assert!(dropped.protected_changes.iter().any(|c| c.category == ValueCategory::Number && c.kind == ProtectedChangeKind::Dropped && c.rendered_value.as_deref() == Some("3")));
        let added = validate_rewrite(
            "See the docs.",
            "See the docs at https://example.com/docs.",
            &prefs(ScriptPreference::Native, ScriptPreference::Native),
            &[],
        );
        assert!(added.protected_changes.iter().any(|c| c.category == ValueCategory::Url && c.kind == ProtectedChangeKind::Added));
    }

    #[test]
    fn swapped_identifiers_are_flagged() {
        let rendered = "Move task_A to owner_B and owner_B to task_A.";
        let review = validate_rewrite(
            rendered,
            "Move task_A to owner_B and owner_B to task_A.",
            &prefs(ScriptPreference::Native, ScriptPreference::Native),
            &[],
        );
        assert!(review.protected_changes.is_empty());
        let swapped = validate_rewrite(
            rendered,
            "Move task_B to owner_B and owner_B to task_A.",
            &prefs(ScriptPreference::Native, ScriptPreference::Native),
            &[],
        );
        assert!(swapped.protected_changes.iter().any(|c| c.category == ValueCategory::Identifier && c.rendered_value.as_deref() == Some("task_A")));
        assert!(swapped.protected_changes.iter().any(|c| c.category == ValueCategory::Identifier && c.rewrite_value.as_deref() == Some("task_B") && c.kind == ProtectedChangeKind::Changed));
    }

    #[test]
    fn protected_terms_are_checked_literally() {
        let terms = vec!["release notes".to_string(), "Shivaji".to_string()];
        let review = validate_rewrite(
            "Shivaji will send release notes today.",
            "Shivaji will send the notes today.",
            &prefs(ScriptPreference::Native, ScriptPreference::Native),
            &terms,
        );
        assert!(review.protected_changes.iter().any(|c| c.category == ValueCategory::Term && c.kind == ProtectedChangeKind::Dropped && c.rendered_value.as_deref() == Some("release notes")));
        assert!(review.hunks.iter().any(|h| h.flags.iter().any(|f| f.category == Some(ValueCategory::Term))));
    }

    #[test]
    fn romanized_scripts_still_containing_native_text_are_flagged() {
        let prefs = prefs(ScriptPreference::Romanized, ScriptPreference::Romanized);
        let rendered = "bhai kal meeting hai, naale meeting ide.";
        let review = validate_rewrite(
            rendered,
            "भाई कल meeting है, naale meeting ide.",
            &prefs,
            &[],
        );
        assert!(review.script_violations.iter().any(|v| v.script == "devanagari"));
        assert!(review.hunks.iter().any(|h| h.flags.iter().any(|f| f.kind == FlagKind::ScriptViolation)));
        // A URL containing Devanagari in the rewrite is protected and not counted.
        let protected_url = validate_rewrite(
            rendered,
            "bhai kal meeting hai, see https://example.com/हिंदी and naale meeting ide.",
            &prefs,
            &[],
        );
        assert!(protected_url.script_violations.is_empty(), "{:?}", protected_url.script_violations);
    }

    #[test]
    fn partial_native_script_drop_is_flagged() {
        let prefs = prefs(ScriptPreference::Native, ScriptPreference::Native);
        // One native word kept, one replaced by English: must be flagged as a partial drop.
        let review = validate_rewrite(
            "नमस्ते दोस्त, कल मिलेंगे",
            "नमस्ते friend, kal milenge",
            &prefs,
            &[],
        );
        assert!(review.script_violations.iter().any(|v| v.script == "devanagari" && v.message.contains("दोस्त")), "{:?}", review.script_violations);
        assert!(!review.script_violations.iter().any(|v| v.message.contains("नमस्ते")), "{:?}", review.script_violations);
        assert!(review.hunks.iter().any(|h| h.flags.iter().any(|f| f.kind == FlagKind::ScriptViolation)));

        // Full Kannada drop still flagged; partial Kannada transliteration too.
        let full = validate_rewrite("ನಾಳೆ ಮೀಟಿಂಗ್ ಇದೆ", "Tomorrow there is a meeting", &prefs, &[]);
        assert!(full.script_violations.iter().any(|v| v.script == "kannada" && v.message.contains("removed from a native Kannada draft")));
        let partial = validate_rewrite(
            "ನಾಳೆ meeting ಇದೆ",
            "naale meeting ಇದೆ",
            &prefs,
            &[],
        );
        assert!(partial.script_violations.iter().any(|v| v.script == "kannada" && v.message.contains("ನಾಳೆ")), "{:?}", partial.script_violations);

        // Reordering or punctuation edits that keep every native word are not script drops.
        let reordered = validate_rewrite("नमस्ते दोस्त", "दोस्त, नमस्ते!", &prefs, &[]);
        assert!(reordered.script_violations.is_empty(), "{:?}", reordered.script_violations);

        // Native script inside a protected URL or glossary term is not counted as dropped text.
        let protected = validate_rewrite(
            "देखो https://example.com/हिंदी और शिवाजी",
            "देखो https://example.com/हिंदी और शिवाजी।",
            &prefs,
            &["शिवाजी".to_string()],
        );
        assert!(protected.script_violations.is_empty(), "{:?}", protected.script_violations);
    }

    #[test]
    fn native_script_dropped_by_rewrite_is_flagged() {
        let prefs = prefs(ScriptPreference::Native, ScriptPreference::Native);
        let review = validate_rewrite("नमस्ते दोस्त", "Hello friend", &prefs, &[]);
        assert!(review.script_violations.iter().any(|v| v.script == "devanagari"));
        let fixed = validate_rewrite("नमस्ते दोस्त", "नमस्ते दोस्त!", &prefs, &[]);
        assert!(fixed.script_violations.is_empty());
    }

    #[test]
    fn marathi_drafts_keep_devanagari_with_hinglish_enabled() {
        let mut prefs = prefs(ScriptPreference::Romanized, ScriptPreference::Native);
        prefs.spoken_language = SpokenLanguage::Mr;
        let kept = validate_rewrite("मी उद्या येतो", "मी उद्या येतो.", &prefs, &[]);
        assert!(kept.script_violations.is_empty(), "{:?}", kept.script_violations);
        let dropped = validate_rewrite("मी उद्या येतो", "mi udya yeto", &prefs, &[]);
        assert!(dropped.script_violations.iter().any(|v| v.message.contains("native Marathi draft")));
    }

    #[test]
    fn assembly_accepting_none_all_and_subsets() {
        let rendered = "Meet Alex at 10:30 about PR_42 and the release notes.";
        let rewrite = "Meet Ali at 10:30 about PR_42. The release notes are ready.";
        let review = validate_rewrite(rendered, rewrite, &prefs(ScriptPreference::Native, ScriptPreference::Native), &[]);
        assert!(!review.hunks.is_empty());
        assert_eq!(assemble_rewrite(&review, &[]), rendered);
        assert_eq!(assemble_rewrite(&review, &all_hunk_ids(&review)), rewrite);
        // Accepting one hunk at a time and then all must remain deterministic.
        for h in &review.hunks {
            let partial = assemble_rewrite(&review, &[h.id]);
            assert!(partial.contains(&h.rewrite_text) || h.rewrite_text.is_empty());
            let again = assemble_rewrite(&review, &[h.id]);
            assert_eq!(partial, again);
        }
        // Accept a subset (all but first) and make sure it differs from both endpoints.
        let subset: Vec<usize> = review.hunks.iter().skip(1).map(|h| h.id).collect();
        let partial = assemble_rewrite(&review, &subset);
        assert_ne!(partial, rendered);
        assert_ne!(partial, rewrite);
        // Unknown ids are ignored.
        assert_eq!(assemble_rewrite(&review, &[999]), rendered);
    }

    #[test]
    fn end_to_end_missing_script_fixture_never_claims_auto_insert() {
        let prefs = ResolvedPreferences::global(&GlobalPreferences::new(
            SpokenLanguage::Auto,
            ScriptPreference::Romanized,
            ScriptPreference::Romanized,
        ));
        let mut input = RenderInput::new("भाई कल meeting है", prefs.clone());
        input.pack_versions.hi = None;
        let render = render_transcript(&input);
        assert_eq!(render.status, crate::render::RenderStatus::Failed);
        assert_eq!(render.rendered, render.original);
        // The user can still explicitly copy the original transcript.
        assert!(render.fallback_available);
    }

    #[test]
    fn non_sensitive_edits_have_no_flags() {
        let review = validate_rewrite(
            "please send the file tomorrow",
            "Please send the file tomorrow.",
            &prefs(ScriptPreference::Native, ScriptPreference::Native),
            &[],
        );
        assert!(!review.hunks.is_empty());
        assert!(review.hunks.iter().all(|h| !h.sensitive && h.flags.is_empty()));
        assert!(review.protected_changes.is_empty());
        assert!(review.script_violations.is_empty());
    }

    fn make_flag(kind: FlagKind, category: Option<ValueCategory>, detail: &str) -> HunkFlag {
        HunkFlag {
            kind,
            category,
            detail: detail.to_string(),
        }
    }

    fn empty_hunk(id: usize) -> DiffHunk {
        DiffHunk {
            id,
            rendered_start: 0,
            rendered_end: 0,
            rewrite_start: 0,
            rewrite_end: 0,
            rendered_text: String::new(),
            rewrite_text: String::new(),
            flags: Vec::new(),
            sensitive: false,
        }
    }

    #[test]
    fn flag_index_handles_collisions_and_duplicate_backfill() {
        let mut flags = vec![
            make_flag(FlagKind::Changed, Some(ValueCategory::Number), "dup"),
            make_flag(FlagKind::Changed, Some(ValueCategory::Number), "dup"),
            make_flag(FlagKind::Added, Some(ValueCategory::Number), "dup"),
            make_flag(FlagKind::Changed, Some(ValueCategory::Identifier), "dup"),
            make_flag(FlagKind::ScriptViolation, None, "msg-a"),
            make_flag(FlagKind::ScriptViolation, None, "msg-b"),
            make_flag(FlagKind::ScriptViolation, None, "msg-c"),
            make_flag(FlagKind::ScriptViolation, None, "msg-d"),
        ];
        let hash_state = RandomState::new();
        let mut index = FlagIndex::from_flags(&hash_state, &flags);

        // Existing entries (including different kind/category with the same detail) dedup accurately.
        assert!(index.contains_or_insert_hashed(
            &flags,
            (FlagKind::Changed, Some(ValueCategory::Number), "dup"),
            hash_flag_key(&hash_state, (FlagKind::Changed, Some(ValueCategory::Number), "dup")),
            flags.len(),
        ));
        assert!(index.contains_or_insert_hashed(
            &flags,
            (FlagKind::Added, Some(ValueCategory::Number), "dup"),
            hash_flag_key(&hash_state, (FlagKind::Added, Some(ValueCategory::Number), "dup")),
            flags.len(),
        ));
        assert!(!index.contains_or_insert_hashed(
            &flags,
            (FlagKind::Dropped, Some(ValueCategory::Number), "dup"),
            hash_flag_key(&hash_state, (FlagKind::Dropped, Some(ValueCategory::Number), "dup")),
            flags.len(),
        ));
        flags.push(make_flag(FlagKind::Dropped, Some(ValueCategory::Number), "dup"));

        // Force three distinct keys onto one colliding hash value.
        let forced_hash = 0xdead_beef_cafe_babe_u64;
        for detail in ["collide-1", "collide-2", "collide-3"] {
            let f = make_flag(FlagKind::ScriptViolation, None, detail);
            let idx = flags.len();
            assert!(!index.contains_or_insert_hashed(&flags, flag_key(&f), forced_hash, idx));
            flags.push(f);
        }
        for detail in ["collide-1", "collide-2", "collide-3"] {
            let f = make_flag(FlagKind::ScriptViolation, None, detail);
            assert!(index.contains_or_insert_hashed(&flags, flag_key(&f), forced_hash, flags.len()));
        }
        let absent = make_flag(FlagKind::ScriptViolation, None, "collide-4");
        assert!(!index.contains_or_insert_hashed(&flags, flag_key(&absent), forced_hash, flags.len()));
    }

    #[test]
    fn flag_dedup_tracks_threshold_and_unconditional_pushes() {
        let mut hunk = empty_hunk(0);
        let mut dedup = FlagDedup::new(1);

        // Push up to FLAG_INDEX_THRESHOLD with one duplicate skipped before indexing.
        for i in 0..FLAG_INDEX_THRESHOLD {
            let f = make_flag(FlagKind::Changed, Some(ValueCategory::Number), &format!("n-{i}"));
            let mut q = None;
            assert!(dedup.push_unique(0, &mut hunk, &f, &mut q));
            assert!(!dedup.push_unique(0, &mut hunk, &f, &mut q));
        }
        assert_eq!(hunk.flags.len(), FLAG_INDEX_THRESHOLD);

        // Push a duplicate unconditionally before the index is built, then cross threshold.
        let pre_uncond = make_flag(FlagKind::ScriptViolation, None, "pre-uncond");
        dedup.push_unconditional(0, &mut hunk, pre_uncond.clone());
        let mut q = None;
        assert!(!dedup.push_unique(0, &mut hunk, &pre_uncond, &mut q));

        // Now the index exists; push_unconditional with a brand-new key must be visible to push_unique.
        let post_uncond = make_flag(FlagKind::ScriptViolation, None, "post-uncond");
        dedup.push_unconditional(0, &mut hunk, post_uncond.clone());
        let mut q = None;
        assert!(!dedup.push_unique(0, &mut hunk, &post_uncond, &mut q));

        // Calling push_unconditional with an existing key still preserves the duplicate entry.
        let before = hunk.flags.len();
        dedup.push_unconditional(0, &mut hunk, post_uncond.clone());
        assert_eq!(hunk.flags.len(), before + 1);
    }

    #[test]
    fn flag_dedup_preserves_order_and_script_violation_duplicate_semantics() {
        // 1. Duplicate partial-drop fallback marks attached_any=true even on dedup skip,
        // so hunks[0] (without Devanagari) stays unflagged.
        let nat_prefs = prefs(ScriptPreference::Native, ScriptPreference::Native);
        let fallback_review = validate_rewrite(
            "foo bar नमस्ते नमस्ते दोस्त",
            "bar दोस्त",
            &nat_prefs,
            &[],
        );
        assert_eq!(fallback_review.hunks.len(), 2);
        assert!(fallback_review.hunks[0].flags.is_empty(), "{:?}", fallback_review.hunks[0].flags);
        assert_eq!(fallback_review.hunks[1].flags.len(), 1, "{:?}", fallback_review.hunks[1].flags);
        assert_eq!(fallback_review.hunks[1].flags[0].kind, FlagKind::ScriptViolation);

        // 2. Duplicate Romanized script-run violations keep exact unconditional fallback duplicates
        // past FLAG_INDEX_THRESHOLD: first attaches on overlap, remaining fall through to hunks[0].
        let rom_prefs = prefs(ScriptPreference::Romanized, ScriptPreference::Romanized);
        let mut rewrite = String::from("prefix");
        for _ in 0..20 {
            rewrite.push_str(" नमस्ते");
        }
        let rom_review = validate_rewrite("other", &rewrite, &rom_prefs, &[]);
        assert_eq!(rom_review.hunks.len(), 1);
        assert_eq!(rom_review.script_violations.len(), 40);
        assert_eq!(rom_review.hunks[0].flags.len(), 40);
        assert!(rom_review.hunks[0].flags.iter().all(|f| {
            f.kind == FlagKind::ScriptViolation
                && f.category.is_none()
                && f.detail == rom_review.script_violations[0].message
        }));

        // 3. Large distinct partial drop matches exact linear-scan dedup order and contents.
        const SUF: &[&str] = &["क", "ख", "ग", "घ", "च", "छ", "ज", "झ", "ट", "ठ"];
        let mut rendered_words = Vec::new();
        let mut rewrite_words = Vec::new();
        for i in 0..30 {
            let w = format!("समीक्षा{}{}", SUF[i % SUF.len()], SUF[(i / SUF.len()) % SUF.len()]);
            rendered_words.push(w.clone());
            if i % 2 == 0 {
                rewrite_words.push(format!("eng{i}"));
            } else {
                rewrite_words.push(w);
            }
        }
        let rendered = rendered_words.join(" ");
        let rewrite = rewrite_words.join(" ");
        let review = validate_rewrite(&rendered, &rewrite, &nat_prefs, &[]);
        let mut expected_flags: Vec<Vec<HunkFlag>> = vec![Vec::new(); review.hunks.len()];
        for change in &review.protected_changes {
            let flag = HunkFlag {
                kind: match change.kind {
                    ProtectedChangeKind::Changed => FlagKind::Changed,
                    ProtectedChangeKind::Added => FlagKind::Added,
                    ProtectedChangeKind::Dropped => FlagKind::Dropped,
                },
                category: Some(change.category),
                detail: change.detail(),
            };
            let rr = change.rendered_range.map(|r| (r[0], r[1]));
            let rw = change.rewrite_range.map(|r| (r[0], r[1]));
            for (i, hunk) in review.hunks.iter().enumerate() {
                let hr = (hunk.rendered_start, hunk.rendered_end);
                let hw = (hunk.rewrite_start, hunk.rewrite_end);
                let hit_r = rr.is_some_and(|r| overlaps(hr, r) || overlaps(r, hr) && r.0 == r.1);
                let hit_w = rw.is_some_and(|r| overlaps(hw, r) || overlaps(r, hw) && r.0 == r.1);
                let attach = match change.kind {
                    ProtectedChangeKind::Changed => hit_r || hit_w,
                    ProtectedChangeKind::Dropped => hit_r,
                    ProtectedChangeKind::Added => hit_w,
                };
                if attach && !expected_flags[i].iter().any(|f| flag_key(f) == flag_key(&flag)) {
                    expected_flags[i].push(flag.clone());
                }
            }
        }
        for violation in &review.script_violations {
            let flag = HunkFlag {
                kind: FlagKind::ScriptViolation,
                category: None,
                detail: violation.message.clone(),
            };
            let vr = (violation.rewrite_range[0], violation.rewrite_range[1]);
            let mut attached = false;
            if vr.0 != vr.1 {
                for (i, hunk) in review.hunks.iter().enumerate() {
                    let hw = (hunk.rewrite_start, hunk.rewrite_end);
                    if hw.0 != hw.1 && overlaps(hw, vr)
                        && !expected_flags[i].iter().any(|f| flag_key(f) == flag_key(&flag))
                    {
                        expected_flags[i].push(flag.clone());
                        attached = true;
                    }
                }
            }
            if !attached && !review.hunks.is_empty() {
                let is_target: fn(char) -> bool = if violation.script == "devanagari" {
                    is_devanagari_letter
                } else {
                    is_kannada_letter
                };
                let mut attached_any = false;
                for (i, hunk) in review.hunks.iter().enumerate() {
                    if hunk.rendered_text.chars().any(is_target) {
                        if !expected_flags[i].iter().any(|f| flag_key(f) == flag_key(&flag)) {
                            expected_flags[i].push(flag.clone());
                        }
                        attached_any = true;
                    }
                }
                if !attached_any {
                    expected_flags[0].push(flag);
                }
            }
        }
        let actual_flags: Vec<&Vec<HunkFlag>> = review.hunks.iter().map(|h| &h.flags).collect();
        let expected_refs: Vec<&Vec<HunkFlag>> = expected_flags.iter().collect();
        assert_eq!(actual_flags, expected_refs);
        assert!(review.hunks[0].flags.len() > FLAG_INDEX_THRESHOLD);
    }

    fn reference_diff_tokens(a: &[Token<'_>], b: &[Token<'_>]) -> Vec<Op> {
        let n = a.len();
        let m = b.len();
        if (n + 1).saturating_mul(m + 1) > 4_000_000 {
            let mut ops = Vec::with_capacity(n + m);
            for i in 0..n {
                ops.push(Op::Delete(i));
            }
            for j in 0..m {
                ops.push(Op::Insert(j));
            }
            return ops;
        }
        let width = m + 1;
        let mut dp = vec![0u32; (n + 1) * (m + 1)];
        for i in (0..n).rev() {
            for j in (0..m).rev() {
                dp[i * width + j] = if a[i].text == b[j].text {
                    dp[(i + 1) * width + (j + 1)] + 1
                } else {
                    dp[(i + 1) * width + j].max(dp[i * width + (j + 1)])
                };
            }
        }
        let mut ops = Vec::new();
        let (mut i, mut j) = (0usize, 0usize);
        while i < n && j < m {
            if a[i].text == b[j].text {
                ops.push(Op::Equal(i, j));
                i += 1;
                j += 1;
            } else if dp[(i + 1) * width + j] >= dp[i * width + (j + 1)] {
                ops.push(Op::Delete(i));
                i += 1;
            } else {
                ops.push(Op::Insert(j));
                j += 1;
            }
        }
        while i < n {
            ops.push(Op::Delete(i));
            i += 1;
        }
        while j < m {
            ops.push(Op::Insert(j));
            j += 1;
        }
        ops
    }

    fn reference_script_drop_violations(
        rendered: &str,
        rewrite: &str,
        rendered_values: &[ValueSpan],
        rewrite_values: &[ValueSpan],
        script: &str,
        language: &str,
        is_target: fn(char) -> bool,
    ) -> Vec<ScriptViolation> {
        let mut out = Vec::new();
        let rendered_words = script_words(rendered, rendered_values, is_target);
        if rendered_words.is_empty() {
            return out;
        }
        let mut rewrite_words = script_words(rewrite, rewrite_values, is_target);
        let rewrite_native_count = rewrite_words.len();
        for (word, start, end) in rendered_words {
            if let Some(pos) = rewrite_words.iter().position(|(candidate, _, _)| candidate == &word) {
                rewrite_words.remove(pos);
            } else {
                let message = if rewrite_native_count == 0 {
                    format!("{language} script was removed from a native {language} draft.")
                } else {
                    format!("Native {language} text was removed or rewritten (partial script drop): \"{word}\".")
                };
                out.push(ScriptViolation {
                    script: script.to_string(),
                    message,
                    rendered_range: Some([start, end]),
                    rewrite_range: [0, rewrite.len()],
                });
            }
        }
        out
    }

    fn toks<'a>(strs: &[&'a str]) -> Vec<Token<'a>> {
        strs.iter()
            .enumerate()
            .map(|(i, s)| Token { text: s, start: i, end: i + s.len() })
            .collect()
    }

    #[test]
    fn bit_parallel_diff_matches_reference_on_edge_cases() {
        let cases: Vec<(Vec<&str>, Vec<&str>)> = vec![
            (vec![], vec![]),
            (vec!["a"], vec![]),
            (vec![], vec!["a"]),
            (vec!["a"], vec!["a"]),
            (vec!["a"], vec!["b"]),
            (vec!["x", "x"], vec!["x"]),
            (vec!["x"], vec!["x", "x"]),
            (vec!["y", "x", "x"], vec!["x"]),
            (vec!["a", "b"], vec!["b", "a"]),
            (vec!["a", "b", "c", "b"], vec!["a", "b"]),
            (vec!["w75", "w76", "w77"], vec!["w76", "w76", "w77"]),
            (vec!["p", "a", "b", "c"], vec!["p", "x", "y", "z"]),
            (vec!["p", "a"], vec!["p", "x", "a", "y"]),
            (vec!["p", "x", "a", "y"], vec!["p", "a"]),
            (vec!["a", "b", "c"], vec!["d", "e", "f"]),
            (vec!["a"; 70], vec!["a"; 35]),
            (vec!["a"; 64], vec!["b"; 64]),
            (vec!["a"; 128], {
                let mut v = vec!["a"; 128];
                v[63] = "b";
                v[64] = "c";
                v[127] = "d";
                v
            }),
        ];
        for (a, b) in cases {
            let ta = toks(&a);
            let tb = toks(&b);
            assert_eq!(diff_tokens(&ta, &tb), reference_diff_tokens(&ta, &tb), "a={a:?} b={b:?}");
        }

        // Cross multi-word 64-bit boundaries cleanly.
        let alpha: [&str; 6] = ["a", "b", "c", "d", "e", "f"];
        for len in [63usize, 64, 65, 127, 128, 129, 191, 192, 193] {
            let a: Vec<&str> = (0..len).map(|i| alpha[(i * 7 + 3) % alpha.len()]).collect();
            let b: Vec<&str> = (0..len)
                .map(|i| if i % 11 == 0 { "z" } else { alpha[(i * 5 + 1) % alpha.len()] })
                .collect();
            let ta = toks(&a);
            let tb = toks(&b);
            assert_eq!(diff_tokens(&ta, &tb), reference_diff_tokens(&ta, &tb), "len={len}");
        }

        // Exact fallback guard boundary: 2000 * 2000 == 4_000_000 runs LCS, 2001 * 2000 falls back.
        let big_a = vec![Token { text: "a", start: 0, end: 1 }; 2000];
        let big_b = vec![Token { text: "b", start: 0, end: 1 }; 1999];
        let ops_in = diff_tokens(&big_a, &big_b);
        assert_eq!(ops_in.len(), 3999);
        let over_a = vec![Token { text: "a", start: 0, end: 1 }; 2000];
        let over_b = vec![Token { text: "a", start: 0, end: 1 }; 2000];
        let ops_over = diff_tokens(&over_a, &over_b);
        assert_eq!(ops_over.len(), 4000);
        assert!(matches!(ops_over[0], Op::Delete(0)));
        assert!(matches!(ops_over[2000], Op::Insert(0)));
    }

    #[test]
    fn bit_parallel_diff_fuzzes_identically_to_reference() {
        let vocab: Vec<String> = (0..80).map(|i| format!("t{i}")).collect();
        let mut seed = 0x9E37_79B9_7F4A_7C15u64;
        let mut next = || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        for case in 0..2000usize {
            let alpha_len = match case % 6 {
                0 => 1,
                1 => 2,
                2 => 3,
                3 => 5,
                4 => 12,
                _ => vocab.len(),
            };
            let n = if case % 10 == 0 {
                (next() as usize) % 210
            } else {
                (next() as usize) % 85
            };
            let m = if case % 10 == 0 {
                (next() as usize) % 210
            } else {
                (next() as usize) % 85
            };
            let a: Vec<Token<'_>> = (0..n)
                .map(|i| {
                    let s = vocab[(next() as usize) % alpha_len].as_str();
                    Token { text: s, start: i, end: i + s.len() }
                })
                .collect();
            let b: Vec<Token<'_>> = if case % 4 == 0 && n > 0 {
                // Mutate a copy of `a` to stress shared prefixes, runs, and repeated tokens.
                let mut mutated: Vec<Token<'_>> = a.iter().copied().take(m.min(n)).collect();
                for t in &mut mutated {
                    if (next() & 7) == 0 {
                        let s = vocab[(next() as usize) % alpha_len].as_str();
                        t.text = s;
                    }
                }
                while mutated.len() < m {
                    let s = vocab[(next() as usize) % alpha_len].as_str();
                    mutated.push(Token { text: s, start: 0, end: s.len() });
                }
                mutated
            } else {
                (0..m)
                    .map(|j| {
                        let s = vocab[(next() as usize) % alpha_len].as_str();
                        Token { text: s, start: j, end: j + s.len() }
                    })
                    .collect()
            };
            assert_eq!(diff_tokens(&a, &b), reference_diff_tokens(&a, &b), "case={case}");
        }
    }

    #[test]
    fn native_script_drop_multiset_matches_reference() {
        let terms = vec!["भाई".to_string(), "ಬೆಂಗಳೂರು".to_string()];
        let cases = [
            ("कल कल सुबह भाई https://example.com/कल", "कल सुबह ऑफिस भाई", "devanagari", "Hindi", is_devanagari_letter as fn(char) -> bool),
            ("कल कल सुबह", "कल", "devanagari", "Hindi", is_devanagari_letter),
            ("कल सुबह", "hello world", "devanagari", "Hindi", is_devanagari_letter),
            ("hello", "कल सुबह", "devanagari", "Hindi", is_devanagari_letter),
            ("ನಾಳೆ ನಾಳೆ ಸಭೆ ಬೆಂಗಳೂರು", "ನಾಳೆ ಸಭೆ ಬದಲಾವಣೆ ಬೆಂಗಳೂರು", "kannada", "Kannada", is_kannada_letter),
            ("ನಾಳೆ ಬೆಳಗ್ಗೆ ಸಭೆ", "tomorrow morning", "kannada", "Kannada", is_kannada_letter),
        ];
        for (rendered, rewrite, script, lang, is_target) in cases {
            let rv = extract_values(rendered, &terms);
            let wv = extract_values(rewrite, &terms);
            let mut got = Vec::new();
            push_native_script_drop_violations(
                rendered,
                rewrite,
                &rv,
                &wv,
                script,
                lang,
                is_target,
                &mut got,
            );
            let expected = reference_script_drop_violations(
                rendered, rewrite, &rv, &wv, script, lang, is_target,
            );
            assert_eq!(got, expected, "rendered={rendered:?} rewrite={rewrite:?}");
        }
    }

    fn reference_extract_values(text: &str, protected_terms: &[String]) -> Vec<ValueSpan> {
        let mut all: Vec<ValueSpan> = Vec::new();
        push_matches(text, &URL_RE, ValueCategory::Url, &mut all, true);
        push_matches(text, &EMAIL_RE, ValueCategory::Email, &mut all, false);
        push_matches(text, &SNAKE_RE, ValueCategory::Identifier, &mut all, false);
        push_matches(text, &ALNUM_RE, ValueCategory::Identifier, &mut all, false);
        push_matches(text, &VERSION_RE, ValueCategory::Identifier, &mut all, false);
        push_matches(text, &DATETIME_RE, ValueCategory::DateTime, &mut all, false);
        push_matches(text, &NUMBER_RE, ValueCategory::Number, &mut all, false);
        push_term_matches(text, protected_terms, &mut all);
        push_name_matches(text, &mut all);
        all.sort_by(|a, b| {
            a.start
                .cmp(&b.start)
                .then(a.category.priority().cmp(&b.category.priority()))
                .then(b.end.cmp(&a.end))
        });
        let mut selected: Vec<ValueSpan> = Vec::new();
        let mut last_end = 0usize;
        for cand in all {
            if cand.start < last_end {
                continue;
            }
            last_end = cand.end;
            selected.push(cand);
        }
        selected
    }

    #[test]
    fn guarded_extract_values_matches_reference() {
        let terms = vec!["परियोजना".to_string(), "Afterquill".to_string(), "ಬೆಂಗಳೂರು".to_string()];
        let cases = [
            "",
            "plain lowercase text with no triggers at all",
            "भाई कल सुबह परियोजना की समीक्षा है",
            "ನಾಳೆ ಬೆಂಗಳೂರು ಸಭೆ ಇದೆ",
            "http\u{017F}://example.com/a and www.example.org.",
            "२०२६ और ₹१२३.४५ और २०२६-१२-२७ और १०:३० AM",
            "email dev_1@example.com about user_id AQ42 v1.2.3-rc1 for Afterquill and Alice",
            "10:30 -> 10.30 at 2026/12/28",
            "only_snake_case",
            "onlyUppercase A",
            "just digits 999 and 0%",
            "AM PM Alice Bob",
        ];
        for text in cases {
            assert_eq!(
                extract_values(text, &terms),
                reference_extract_values(text, &terms),
                "text={text:?}"
            );
        }
    }

    #[test]
    fn fast_indic_alnum_is_subset_of_unicode_alphanumeric() {
        for c in '\u{0000}'..=char::MAX {
            if is_fast_indic_alnum(c) {
                assert!(c.is_alphanumeric(), "U+{:04X} is not alphanumeric", c as u32);
            }
        }
        // Check exact equivalence of is_word_char against the original order on Indic blocks.
        for cp in (0x0900u32..=0x097F)
            .chain(0x1CD0..=0x1CFF)
            .chain(0x0C80..=0x0CFF)
        {
            let c = char::from_u32(cp).unwrap();
            let expected = c.is_alphanumeric()
                || c == '_'
                || c == '\''
                || c == '\u{2019}'
                || is_devanagari_mark(c)
                || is_kannada_mark(c)
                || is_other_native_mark(c)
                || matches!(c as u32, 0x0300..=0x036F);
            assert_eq!(is_word_char(c), expected, "U+{cp:04X}");
        }
    }

    #[test]
    fn skewed_diff_matches_reference_across_widths_and_directions() {
        let vocab: Vec<String> = (0..300).map(|i| format!("w{i}")).collect();
        // Forward skew (rn <= rm): cover all SmallVRows widths and multi-word boundaries.
        for rn in [2usize, 3, 5, 12] {
            for rm in [7usize, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 129, 257, 513] {
                if (rn + 1) * (rm + 1) > 4_000_000 {
                    continue;
                }
                // Case 1: b repeats many tokens absent from a.
                let a_disjoint: Vec<&str> = (0..rn).map(|i| if i == 0 { "aa" } else { "bb" }).collect();
                let b_rep: Vec<&str> = (0..rm)
                    .map(|j| if j % 2 == 1 { " " } else { vocab[(j / 2) % 80].as_str() })
                    .collect();
                let ta = toks(&a_disjoint);
                let tb = toks(&b_rep);
                assert_eq!(diff_tokens(&ta, &tb), reference_diff_tokens(&ta, &tb), "disjoint rn={rn} rm={rm}");

                // Case 2: a shares repeated tokens spanning multiple 64-bit words in b.
                let a_shared: Vec<&str> = (0..rn)
                    .map(|i| if i % 2 == 0 { " " } else { vocab[(i * 3) % 10].as_str() })
                    .collect();
                let ta2 = toks(&a_shared);
                assert_eq!(diff_tokens(&ta2, &tb), reference_diff_tokens(&ta2, &tb), "shared rn={rn} rm={rm}");
            }
        }

        // Reverse skew (rn > rm): exercise U8/U16/U32/U64 SmallVRows and multi-word Branch B.
        for rm in [2usize, 3, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 66] {
            for rn in [rm + 1, 64, 65, 128, 257, 513] {
                if rn <= rm || (rn + 1) * (rm + 1) > 4_000_000 {
                    continue;
                }
                let b_vals: Vec<&str> = (0..rm).map(|j| vocab[j % 12].as_str()).collect();
                let a_all_match: Vec<&str> = (0..rn).map(|i| vocab[i % rm.min(12)].as_str()).collect();
                let a_tail_unmatched: Vec<&str> = (0..rn)
                    .map(|i| if i * 2 < rn { vocab[i % rm.min(12)].as_str() } else { "zz" })
                    .collect();
                let a_disjoint: Vec<&str> = (0..rn).map(|_| "zz").collect();
                let tb = toks(&b_vals);
                assert_eq!(diff_tokens(&toks(&a_all_match), &tb), reference_diff_tokens(&toks(&a_all_match), &tb), "rev all rn={rn} rm={rm}");
                assert_eq!(diff_tokens(&toks(&a_tail_unmatched), &tb), reference_diff_tokens(&toks(&a_tail_unmatched), &tb), "rev tail rn={rn} rm={rm}");
                assert_eq!(diff_tokens(&toks(&a_disjoint), &tb), reference_diff_tokens(&toks(&a_disjoint), &tb), "rev disj rn={rn} rm={rm}");
            }
        }
    }

    #[test]
    fn skewed_large_inputs_exact_ops_without_unmatched_mask_allocation() {
        // Reviewer reproducer shape: rn=2, rm=99_999 with 25k distinct words repeated twice
        // separated by spaces (passes the 4M cell guard).
        let words: Vec<String> = (0..25_000).map(|i| format!("u{i}")).collect();
        let mut b: Vec<Token<'_>> = Vec::with_capacity(99_999);
        for pass in 0..2 {
            for w in &words {
                if !b.is_empty() {
                    b.push(Token { text: " ", start: 0, end: 1 });
                }
                b.push(Token { text: w.as_str(), start: pass, end: pass + w.len() });
            }
        }
        assert_eq!(b.len(), 99_999);

        let a_disjoint = [
            Token { text: "only_a0", start: 0, end: 7 },
            Token { text: "only_a1", start: 8, end: 15 },
        ];
        let ops_disj = diff_tokens(&a_disjoint, &b);
        assert_eq!(ops_disj.len(), 2 + b.len());
        assert_eq!(&ops_disj[..3], &[Op::Delete(0), Op::Delete(1), Op::Insert(0)]);
        assert_eq!(ops_disj.last().copied(), Some(Op::Insert(b.len() - 1)));

        let a_shared = [
            Token { text: " ", start: 0, end: 1 },
            Token { text: "u0", start: 1, end: 3 },
        ];
        let ops_shared = diff_tokens(&a_shared, &b);
        // Optimal LCS matches " " at b[1] and the second "u0" at b[50_000].
        assert_eq!(ops_shared.len(), b.len());
        assert_eq!(&ops_shared[..3], &[Op::Insert(0), Op::Equal(0, 1), Op::Insert(2)]);
        assert_eq!(ops_shared[50_000], Op::Equal(1, 50_000));
        assert_eq!(ops_shared.last().copied(), Some(Op::Insert(b.len() - 1)));

        // Reverse skew: rn=100_000, rm=2 (all matching, leading mismatch so prefix trim is 0).
        let a_rev: Vec<Token<'_>> = (0..100_000)
            .map(|i| Token { text: "a", start: i, end: i + 1 })
            .collect();
        let b_rev = [
            Token { text: "b", start: 0, end: 1 },
            Token { text: "a", start: 1, end: 2 },
        ];
        let ops_rev = diff_tokens(&a_rev, &b_rev);
        assert_eq!(ops_rev.len(), 100_001);
        assert_eq!(ops_rev[0], Op::Delete(0));
        assert_eq!(ops_rev[99_998], Op::Delete(99_998));
        assert_eq!(ops_rev[99_999], Op::Insert(0));
        assert_eq!(ops_rev[100_000], Op::Equal(99_999, 1));
    }
}
