//! Protected-span detection: URLs, emails, identifiers, numbers, known literal names and
//! glossary terms. Protected spans are never segmented into script runs and are re-validated
//! after rendering.

use std::collections::HashMap;
use std::sync::LazyLock;

use regex::Regex;
use regex_syntax::hir::{ClassUnicode, ClassUnicodeRange};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ProtectedKind {
    Url,
    Email,
    Identifier,
    Number,
    KnownName,
    Glossary,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProtectedSpan {
    /// UTF-8 byte offsets into the original text.
    pub start: usize,
    pub end: usize,
    pub kind: ProtectedKind,
}

impl ProtectedSpan {
    pub fn text<'a>(&self, text: &'a str) -> &'a str {
        &text[self.start..self.end]
    }
}

static URL_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"(?i)\b(?:https?://|www\.)[^\s<>"'\x60]+"#).unwrap());
static EMAIL_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b").unwrap()
});
static SNAKE_ID_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"\b_?[A-Za-z0-9]+(?:_[A-Za-z0-9]+)+\b").unwrap());
static ALNUM_ID_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"\b(?:[A-Za-z]+[0-9]+[A-Za-z0-9]*|[0-9]+[A-Za-z]+[A-Za-z0-9]*)\b").unwrap());
static VERSION_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"\bv?[0-9]+(?:\.[0-9]+){2,}(?:[-+][A-Za-z0-9.\-]+)?\b").unwrap());
static NUMBER_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"[0-9\p{Nd}]+(?:[.,:/\-][0-9\p{Nd}]+)*%?").unwrap());
static CASHTAG_NUMBER_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"[₹$€£][0-9\p{Nd}]+(?:[.,][0-9\p{Nd}]+)*").unwrap());

fn push_regex_matches(
    text: &str,
    re: &Regex,
    kind: ProtectedKind,
    out: &mut Vec<ProtectedSpan>,
    trim_url: bool,
) {
    for m in re.find_iter(text) {
        let mut start = m.start();
        let mut end = m.end();
        if trim_url {
            let slice = &text[start..end];
            let mut bytes = slice.len();
            loop {
                let candidate = &slice[..bytes];
                let Some(last) = candidate.chars().last() else {
                    break;
                };
                let trim = match last {
                    '.' | ',' | ';' | ':' | '!' | '?' | '"' | '\'' => true,
                    ')' => {
                        candidate.matches('(').count() < candidate.matches(')').count()
                    }
                    ']' => candidate.matches('[').count() < candidate.matches(']').count(),
                    '}' => candidate.matches('{').count() < candidate.matches('}').count(),
                    _ => false,
                };
                if !trim {
                    break;
                }
                bytes -= last.len_utf8();
            }
            end = start + bytes;
            if end <= start {
                continue;
            }
        }
        // A match must contain at least one alphanumeric character.
        if !text[start..end].chars().any(|c| c.is_alphanumeric()) {
            start = end;
        }
        if end > start {
            out.push(ProtectedSpan { start, end, kind });
        }
    }
}

/// Canonical Unicode simple case-folding representative matching `regex` `(?i)`.
/// ASCII folds to lowercase; non-ASCII delegates to `regex-syntax` and caches per call
/// so user text/terms never live in a persistent global cache.
#[inline]
fn simple_fold_char(c: char, cache: &mut HashMap<char, char>) -> char {
    if c.is_ascii() {
        return c.to_ascii_lowercase();
    }
    if let Some(&folded) = cache.get(&c) {
        return folded;
    }
    let mut cls = ClassUnicode::new([ClassUnicodeRange::new(c, c)]);
    cls.case_fold_simple();
    let mut rep = cls.iter().next().map_or(c, ClassUnicodeRange::start);
    if rep.is_ascii() {
        rep = rep.to_ascii_lowercase();
    }
    cache.insert(c, rep);
    rep
}

#[inline]
fn bigram_hash(a: u8, b: u8) -> usize {
    (((a as usize).wrapping_mul(263)) ^ (b as usize)) & 4095
}

struct FoldedText<'a> {
    orig: &'a str,
    folded: String,
    /// Maps folded UTF-8 byte offsets (and `folded.len()`) to `orig` byte offsets.
    /// `None` when every char kept its original UTF-8 byte length.
    orig_offsets: Option<Vec<usize>>,
}

impl<'a> FoldedText<'a> {
    fn new(orig: &'a str, fold_cache: &mut HashMap<char, char>) -> Self {
        if orig.is_ascii() {
            return Self {
                orig,
                folded: orig.to_ascii_lowercase(),
                orig_offsets: None,
            };
        }

        let mut folded = String::with_capacity(orig.len());
        let mut orig_offsets: Option<Vec<usize>> = None;
        for (orig_idx, ch) in orig.char_indices() {
            let fc = simple_fold_char(ch, fold_cache);
            if orig_offsets.is_none() && fc.len_utf8() != ch.len_utf8() {
                let mut map = Vec::with_capacity(orig.len() + 1);
                map.extend(0..folded.len());
                orig_offsets = Some(map);
            }
            if let Some(map) = orig_offsets.as_mut() {
                map.resize(folded.len() + fc.len_utf8(), orig_idx);
            }
            folded.push(fc);
        }
        if let Some(map) = orig_offsets.as_mut() {
            map.push(orig.len());
        }
        Self {
            orig,
            folded,
            orig_offsets,
        }
    }

    #[inline]
    fn orig_span(&self, fstart: usize, fend: usize) -> (usize, usize) {
        match &self.orig_offsets {
            None => (fstart, fend),
            Some(map) => (map[fstart], map[fend]),
        }
    }

    #[inline]
    fn passes_boundary(&self, start: usize, end: usize, first_alnum: bool, last_alnum: bool) -> bool {
        if first_alnum {
            if let Some(prev) = self.orig[..start].chars().next_back() {
                if crate::lang::continues_word(prev) {
                    return false;
                }
            }
        }
        if last_alnum {
            if let Some(next) = self.orig[end..].chars().next() {
                if crate::lang::continues_word(next) {
                    return false;
                }
            }
        }
        true
    }
}

fn match_terms_in_folded(
    folded: &FoldedText<'_>,
    terms: &[String],
    fold_cache: &mut HashMap<char, char>,
    mut on_match: impl FnMut(usize, usize),
) {
    if folded.orig.is_empty() || terms.is_empty() {
        return;
    }

    let max_len = folded.folded.len();
    let use_filter = terms.len() > 4;
    let mut byte_present = [0u64; 4];
    let mut bigram_filter = [0u64; 64];
    if use_filter {
        let mut prev_b: Option<u8> = None;
        for &b in folded.folded.as_bytes() {
            byte_present[(b >> 6) as usize] |= 1u64 << (b & 63);
            if let Some(pb) = prev_b {
                let h = bigram_hash(pb, b);
                bigram_filter[h >> 6] |= 1u64 << (h & 63);
            }
            prev_b = Some(b);
        }
    }

    let mut buf = String::new();
    let mut enc = [0u8; 4];
    for raw in terms {
        let term = raw.trim();
        if term.is_empty() {
            continue;
        }
        buf.clear();
        let mut prev_tb: Option<u8> = None;
        let mut possible = true;
        for ch in term.chars() {
            let fc = simple_fold_char(ch, fold_cache);
            let s = fc.encode_utf8(&mut enc);
            if buf.len() + s.len() > max_len {
                possible = false;
                break;
            }
            if use_filter {
                for &b in s.as_bytes() {
                    if (byte_present[(b >> 6) as usize] & (1u64 << (b & 63))) == 0 {
                        possible = false;
                        break;
                    }
                    if let Some(pb) = prev_tb {
                        let h = bigram_hash(pb, b);
                        if (bigram_filter[h >> 6] & (1u64 << (h & 63))) == 0 {
                            possible = false;
                            break;
                        }
                    }
                    prev_tb = Some(b);
                }
                if !possible {
                    break;
                }
            }
            buf.push_str(s);
        }
        if !possible {
            continue;
        }
        let first_alnum = term.chars().next().is_some_and(|c| c.is_alphanumeric());
        let last_alnum = term.chars().last().is_some_and(|c| c.is_alphanumeric());
        for (fstart, matched) in folded.folded.match_indices(&buf) {
            let (start, end) = folded.orig_span(fstart, fstart + matched.len());
            if folded.passes_boundary(start, end, first_alnum, last_alnum) {
                on_match(start, end);
            }
        }
    }
}

/// Call `on_match(start, end)` with UTF-8 byte spans for every case-insensitive
/// (Unicode simple case-folding, matching `regex` `(?i)`) boundary-checked match
/// of each non-empty trimmed term in `terms`.
///
/// Each term independently follows `Regex::find_iter` leftmost non-overlapping
/// advancement (including across boundary-rejected occurrences). Overlapping matches
/// across distinct terms are all emitted.
pub(crate) fn for_each_literal_term_match(
    text: &str,
    terms: &[String],
    on_match: impl FnMut(usize, usize),
) {
    if text.is_empty() || terms.is_empty() {
        return;
    }
    let mut fold_cache = HashMap::new();
    let folded = FoldedText::new(text, &mut fold_cache);
    match_terms_in_folded(&folded, terms, &mut fold_cache, on_match);
}

/// Find all protected spans, merging overlaps while keeping the earliest start.
pub fn find_protected_spans(
    text: &str,
    known_names: &[String],
    glossary_terms: &[String],
) -> Vec<ProtectedSpan> {
    let mut candidates: Vec<ProtectedSpan> = Vec::new();
    push_regex_matches(text, &URL_RE, ProtectedKind::Url, &mut candidates, true);
    push_regex_matches(text, &EMAIL_RE, ProtectedKind::Email, &mut candidates, false);
    push_regex_matches(text, &SNAKE_ID_RE, ProtectedKind::Identifier, &mut candidates, false);
    push_regex_matches(text, &ALNUM_ID_RE, ProtectedKind::Identifier, &mut candidates, false);
    push_regex_matches(text, &VERSION_RE, ProtectedKind::Identifier, &mut candidates, false);
    push_regex_matches(text, &CASHTAG_NUMBER_RE, ProtectedKind::Number, &mut candidates, false);
    push_regex_matches(text, &NUMBER_RE, ProtectedKind::Number, &mut candidates, false);
    if !text.is_empty() && (!known_names.is_empty() || !glossary_terms.is_empty()) {
        let mut fold_cache = HashMap::new();
        let folded = FoldedText::new(text, &mut fold_cache);
        match_terms_in_folded(&folded, known_names, &mut fold_cache, |start, end| {
            candidates.push(ProtectedSpan {
                start,
                end,
                kind: ProtectedKind::KnownName,
            });
        });
        match_terms_in_folded(&folded, glossary_terms, &mut fold_cache, |start, end| {
            candidates.push(ProtectedSpan {
                start,
                end,
                kind: ProtectedKind::Glossary,
            });
        });
    }

    candidates.sort_by(|a, b| a.start.cmp(&b.start).then(b.end.cmp(&a.end)));
    let mut merged: Vec<ProtectedSpan> = Vec::new();
    for cand in candidates {
        if let Some(last) = merged.last_mut() {
            if cand.start < last.end {
                if cand.end > last.end {
                    last.end = cand.end;
                }
                continue;
            }
        }
        merged.push(cand);
    }
    merged
}

/// Baseline mapping helper shared by renderer and tests: walk text emitting protected spans
/// and preserved gaps. Used whenever output equals input.
pub fn identity_spans(text: &str, protected: &[ProtectedSpan]) -> Vec<(usize, usize, bool)> {
    let mut out = Vec::new();
    let mut cursor = 0usize;
    for span in protected {
        if span.start < cursor || span.end > text.len() {
            continue;
        }
        if span.start > cursor {
            out.push((cursor, span.start, false));
        }
        out.push((span.start, span.end, true));
        cursor = span.end;
    }
    if cursor < text.len() {
        out.push((cursor, text.len(), false));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn kinds(text: &str, known: &[&str], glossary: &[&str]) -> Vec<(String, ProtectedKind)> {
        let known: Vec<String> = known.iter().map(|s| s.to_string()).collect();
        let glossary: Vec<String> = glossary.iter().map(|s| s.to_string()).collect();
        find_protected_spans(text, &known, &glossary)
            .into_iter()
            .map(|s| (s.text(text).to_string(), s.kind))
            .collect()
    }

    #[test]
    fn protects_urls_emails_identifiers_and_numbers() {
        let text = "kal send PR_42 to https://example.com/docs?x=1, or mail ops@example.com by 5:30 PM (₹1,200).";
        let got = kinds(text, &[], &[]);
        let values: Vec<&str> = got.iter().map(|(s, _)| s.as_str()).collect();
        assert!(values.contains(&"PR_42"));
        assert!(values.contains(&"https://example.com/docs?x=1"));
        assert!(values.contains(&"ops@example.com"));
        assert!(values.contains(&"5:30"));
        assert!(values.contains(&"₹1,200"));
    }

    #[test]
    fn known_names_and_glossary_terms_are_literal_and_boundary_checked() {
        let got = kinds("Ask Shivaji about kaam and kaamgar today.", &["Shivaji"], &["kaam"]);
        let values: Vec<&str> = got.iter().map(|(s, _)| s.as_str()).collect();
        assert_eq!(values, vec!["Shivaji", "kaam"]);
        assert_eq!(got[0].1, ProtectedKind::KnownName);
        assert_eq!(got[1].1, ProtectedKind::Glossary);
    }

    #[test]
    fn overlapping_spans_merge_without_duplicates() {
        // Email inside URL query is one URL-ish span, not two overlapping ones.
        let got = kinds("open https://example.com/?email=a@b.co now", &[], &[]);
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].0, "https://example.com/?email=a@b.co");
    }

    #[test]
    fn versions_and_mixed_identifiers_are_protected() {
        let got = kinds("Release v1.2.3 adds utf8 support for PR42.", &[], &[]);
        let values: Vec<&str> = got.iter().map(|(s, _)| s.as_str()).collect();
        assert!(values.contains(&"v1.2.3"));
        assert!(values.contains(&"utf8"));
        assert!(values.contains(&"PR42"));
    }

    fn reference_push_literal_terms(
        text: &str,
        terms: &[String],
        kind: ProtectedKind,
        out: &mut Vec<ProtectedSpan>,
    ) {
        for term in terms {
            let term = term.trim();
            if term.is_empty() {
                continue;
            }
            let pattern = format!("(?i){}", regex::escape(term));
            let Ok(re) = Regex::new(&pattern) else {
                continue;
            };
            let first_alnum = term.chars().next().is_some_and(|c| c.is_alphanumeric());
            let last_alnum = term.chars().last().is_some_and(|c| c.is_alphanumeric());
            for m in re.find_iter(text) {
                if m.start() >= m.end() {
                    continue;
                }
                if first_alnum {
                    if let Some(prev) = text[..m.start()].chars().next_back() {
                        if crate::lang::continues_word(prev) {
                            continue;
                        }
                    }
                }
                if last_alnum {
                    if let Some(next) = text[m.end()..].chars().next() {
                        if crate::lang::continues_word(next) {
                            continue;
                        }
                    }
                }
                out.push(ProtectedSpan {
                    start: m.start(),
                    end: m.end(),
                    kind,
                });
            }
        }
    }

    fn reference_find_protected_spans(
        text: &str,
        known_names: &[String],
        glossary_terms: &[String],
    ) -> Vec<ProtectedSpan> {
        let mut candidates: Vec<ProtectedSpan> = Vec::new();
        push_regex_matches(text, &URL_RE, ProtectedKind::Url, &mut candidates, true);
        push_regex_matches(text, &EMAIL_RE, ProtectedKind::Email, &mut candidates, false);
        push_regex_matches(text, &SNAKE_ID_RE, ProtectedKind::Identifier, &mut candidates, false);
        push_regex_matches(text, &ALNUM_ID_RE, ProtectedKind::Identifier, &mut candidates, false);
        push_regex_matches(text, &VERSION_RE, ProtectedKind::Identifier, &mut candidates, false);
        push_regex_matches(text, &CASHTAG_NUMBER_RE, ProtectedKind::Number, &mut candidates, false);
        push_regex_matches(text, &NUMBER_RE, ProtectedKind::Number, &mut candidates, false);
        reference_push_literal_terms(text, known_names, ProtectedKind::KnownName, &mut candidates);
        reference_push_literal_terms(text, glossary_terms, ProtectedKind::Glossary, &mut candidates);
        candidates.sort_by(|a, b| a.start.cmp(&b.start).then(b.end.cmp(&a.end)));
        let mut merged: Vec<ProtectedSpan> = Vec::new();
        for cand in candidates {
            if let Some(last) = merged.last_mut() {
                if cand.start < last.end {
                    if cand.end > last.end {
                        last.end = cand.end;
                    }
                    continue;
                }
            }
            merged.push(cand);
        }
        merged
    }

    fn reference_extract_values(text: &str, protected_terms: &[String]) -> Vec<crate::diff::ValueSpan> {
        let mut ref_terms = Vec::new();
        reference_push_literal_terms(text, protected_terms, ProtectedKind::Glossary, &mut ref_terms);
        let mut fast_terms = Vec::new();
        for_each_literal_term_match(text, protected_terms, |start, end| {
            fast_terms.push((start, end));
        });
        let mut ref_pairs: Vec<(usize, usize)> = ref_terms.iter().map(|s| (s.start, s.end)).collect();
        ref_pairs.sort_unstable();
        ref_pairs.dedup();
        fast_terms.sort_unstable();
        fast_terms.dedup();
        assert_eq!(fast_terms, ref_pairs, "term matches diverged for text={text:?}");
        crate::diff::extract_values(text, protected_terms)
    }

    #[test]
    fn simple_fold_matches_regex_case_folding() {
        let mut cache = HashMap::new();
        for group in [
            vec!['K', 'k', '\u{212A}'],
            vec!['S', 's', '\u{017F}'],
            vec!['\u{00C5}', '\u{00E5}', '\u{212B}'],
            vec!['\u{03A3}', '\u{03C2}', '\u{03C3}'],
            vec!['\u{00B5}', '\u{039C}', '\u{03BC}'],
            vec!['\u{03A9}', '\u{03C9}', '\u{2126}'],
            vec!['\u{00DF}', '\u{1E9E}'],
            vec!['\u{0412}', '\u{0432}', '\u{1C80}'],
            vec!['\u{FB05}', '\u{FB06}'],
            vec!['\u{10D50}', '\u{10D70}'],
        ] {
            let expected = simple_fold_char(group[0], &mut cache);
            assert_eq!(simple_fold_char(expected, &mut cache), expected);
            for &ch in &group {
                assert_eq!(simple_fold_char(ch, &mut cache), expected, "U+{:04X}", ch as u32);
            }
        }
        // Verify non-equivalence for full-fold traps and Turkish dotless i.
        for (a, b) in [
            ("ß", "ss"),
            ("ß", "SS"),
            ("ẞ", "ss"),
            ("ﬁ", "fi"),
            ("i", "ı"),
            ("I", "İ"),
            ("ı", "İ"),
        ] {
            let folded_a: String = a.chars().map(|c| simple_fold_char(c, &mut cache)).collect();
            let folded_b: String = b.chars().map(|c| simple_fold_char(c, &mut cache)).collect();
            let re = Regex::new(&format!("(?i)^{}$", regex::escape(a))).unwrap();
            assert_eq!(folded_a == folded_b, re.is_match(b), "{a:?} vs {b:?}");
        }
        // Verify ASCII and every char whose std lowercase/uppercase differs agrees with regex(?i).
        for c in '\0'..=char::MAX {
            if c.is_ascii() {
                assert_eq!(simple_fold_char(c, &mut cache), c.to_ascii_lowercase());
                continue;
            }
            let fc = simple_fold_char(c, &mut cache);
            let mut cbuf = [0u8; 4];
            let mut obuf = [0u8; 4];
            for other in [c.to_lowercase().collect::<Vec<_>>(), c.to_uppercase().collect::<Vec<_>>()] {
                if other.len() == 1 && other[0] != c {
                    let o = other[0];
                    let cstr = c.encode_utf8(&mut cbuf);
                    let ostr = o.encode_utf8(&mut obuf);
                    let re = Regex::new(&format!("(?i)^{}$", regex::escape(cstr))).unwrap();
                    assert_eq!(
                        fc == simple_fold_char(o, &mut cache),
                        re.is_match(ostr),
                        "mismatch for U+{:04X} ({c:?}) vs U+{:04X} ({o:?})",
                        c as u32,
                        o as u32
                    );
                }
            }
        }
    }

    #[test]
    fn differential_unicode_folding_boundaries_overlaps_and_order() {
        let texts = [
            "",
            "a",
            "aa aaa aaaa",
            "xa a a",
            "a-a-a xa-a-a",
            "Kelvin \u{212A}elvin kELVIN \u{212A}ELVIN\u{212A}",
            "sample \u{017F}ample \u{017F}AMPLE Sample",
            "\u{00C5}ngstr\u{00F6}m \u{00E5}ngstr\u{00F6}m \u{212B}ngstr\u{00F6}m",
            "Greek \u{03A3}\u{03AF}\u{03C3}\u{03C5}\u{03C6}\u{03BF}\u{03C2} \u{03C3}\u{03AF}\u{03C3}\u{03C5}\u{03C6}\u{03BF}\u{03C3} \u{03C2} \u{039C}\u{03BC}\u{00B5} \u{03A9}\u{03C9}\u{2126}",
            "German Gro\u{00DF}e GRO\u{1E9E}E Grosse GROSSE",
            "Hindi \u{0938}\u{0924} \u{0938}\u{0924}\u{094D}\u{092F} \u{0930}\u{093E}\u{091C} \u{0930}\u{093E}\u{091C}\u{093C} cafe cafe\u{0301} \u{0C85}\u{0CB5}\u{0CA8} \u{0C85}\u{0CB5}\u{0CA8}\u{0CCD}\u{0CA8}\u{0CC1}",
            "Mixed CJK \u{4F1A}\u{8B70} Arabic \u{0645}\u{0631}\u{062D}\u{0628}\u{0627} Cyrillic \u{0412}\u{0432}\u{1C80} Garay \u{10D50}\u{10D70} emoji \u{1F680}",
            "alpha beta gamma alpha beta alpha beta gamma",
            "C++ (ok) v1.2.3 [tag] a+b*c?d(e)f$g^h|i\\j",
            "a\u{212A}b \u{017F}\u{017F} \u{212B}a \u{00E5}b x\u{212A}y",
            "aaaaaaaaaaaaaaaaaaaaaaaaab",
            "  leading and trailing  ",
            "PR_42 ops@example.com https://example.com/?x=1",
        ];

        let term_sets: Vec<(Vec<&str>, Vec<&str>)> = vec![
            (vec![], vec![]),
            (vec!["kelvin"], vec![]),
            (vec!["\u{212A}elvin"], vec!["\u{017F}ample"]),
            (
                vec!["k", "s", "\u{00E5}", "\u{03C2}", "alpha"],
                vec!["\u{212A}", "\u{017F}", "\u{212B}", "\u{03A3}", "alpha beta", "beta gamma"],
            ),
            (
                vec!["alpha", "alpha beta", "beta"],
                vec!["alpha beta gamma", "a", "aa", "a a", "a-a", " ", ""],
            ),
            (
                vec!["\u{00DF}", "grosse", "\u{1E9E}", "mu", "\u{039C}\u{03BC}"],
                vec!["\u{00B5}\u{03BC}", "\u{03A9}\u{03C9}\u{2126}", "\u{0412}\u{0432}\u{1C80}", "\u{10D50}\u{10D70}"],
            ),
            (
                vec!["\u{0938}\u{0924}", "\u{0930}\u{093E}\u{091C}", "\u{0C85}\u{0CB5}\u{0CA8}", "cafe"],
                vec!["\u{4F1A}\u{8B70}", "\u{0645}\u{0631}\u{062D}\u{0628}\u{0627}", "\u{1F680}", "C++", "(ok)", "a+b*c?d(e)f$g^h|i\\j"],
            ),
            // Force AC path (> 4 terms and > 4 survivors) and duplicate/tie-breaking behavior.
            (
                vec!["alpha", "ALPHA", "  alpha  ", "kelvin", "sample", "a"],
                vec!["alpha", "alpha beta", "beta gamma", "kelvin", "sample", "k", "s", "aa", "a a", "a-a", "C++"],
            ),
            // Single-char and longer-than-text terms.
            (
                vec!["x", "a", "z", "q", "w", "e"],
                vec![
                    "this term is definitely longer than most short test strings in this matrix",
                    "k\u{017F}",
                    "\u{212A}s",
                    "  leading and trailing  ",
                    "pr_42",
                    "ops@example.com",
                ],
            ),
            // Overlapping prefixes and suffixes where AC dict-suffix links matter.
            (
                vec!["a", "aa", "aaa", "aab", "ab", "b"],
                vec!["aaaa", "aaab", "aba", "ba", "aaaab", "aaaaaa"],
            ),
        ];

        for text in &texts {
            for (known_raw, glossary_raw) in &term_sets {
                let known: Vec<String> = known_raw.iter().map(|s| (*s).to_string()).collect();
                let glossary: Vec<String> = glossary_raw.iter().map(|s| (*s).to_string()).collect();
                let expected = reference_find_protected_spans(text, &known, &glossary);
                let got = find_protected_spans(text, &known, &glossary);
                assert_eq!(
                    got, expected,
                    "find_protected_spans diverged\ntext={text:?}\nknown={known:?}\nglossary={glossary:?}"
                );
                // Also verify diff.rs path (`for_each_literal_term_match` + `extract_values`).
                let _ = reference_extract_values(text, &glossary);
            }
        }
    }

    #[test]
    fn differential_deterministic_pseudo_random_corpus() {
        let mut seed = 0x9E37_79B9_7F4A_7C15u64;
        let mut next = || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        let alphabet: &[char] = &[
            'a', 'A', 'b', 'k', 'K', '\u{212A}', 's', 'S', '\u{017F}', '\u{00C5}', '\u{00E5}',
            '\u{212B}', '\u{03A3}', '\u{03C2}', '\u{03C3}', '\u{00DF}', '\u{1E9E}', ' ', '-', '_',
            '.', '\u{0938}', '\u{0924}', '\u{094D}', '\u{0301}', '1',
        ];
        for _case in 0..80 {
            let tlen = (next() % 48) as usize;
            let text: String = (0..tlen)
                .map(|_| alphabet[(next() as usize) % alphabet.len()])
                .collect();
            let n_known = (next() % 8) as usize;
            let n_gloss = (next() % 16) as usize;
            let gen_terms = |n: usize, next: &mut dyn FnMut() -> u64| -> Vec<String> {
                (0..n)
                    .map(|_| {
                        let len = (next() % 6) as usize;
                        (0..len)
                            .map(|_| alphabet[(next() as usize) % alphabet.len()])
                            .collect()
                    })
                    .collect()
            };
            let known = gen_terms(n_known, &mut next);
            let glossary = gen_terms(n_gloss, &mut next);
            let expected = reference_find_protected_spans(&text, &known, &glossary);
            let got = find_protected_spans(&text, &known, &glossary);
            assert_eq!(got, expected, "case={_case} text={text:?} known={known:?} glossary={glossary:?}");
            let _ = reference_extract_values(&text, &glossary);
        }
    }

    #[test]
    fn known_name_beats_glossary_on_exact_tie() {
        let text = "Ask \u{212A}elvin today.";
        let got = find_protected_spans(text, &["kelvin".into()], &["KELVIN".into()]);
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].text(text), "\u{212A}elvin");
        assert_eq!(got[0].kind, ProtectedKind::KnownName);
    }
}
