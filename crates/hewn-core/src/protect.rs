//! Protected-span detection: URLs, emails, identifiers, numbers, known literal names and
//! glossary terms. Protected spans are never segmented into script runs and are re-validated
//! after rendering.

use std::sync::LazyLock;

use regex::Regex;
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

// Disjoint Unicode simple case-folding rules matching regex-syntax 0.8.12 (`(?i)`):
// `(start, end, delta, step2)`. ASCII A-Z maps to a-z; non-ASCII maps to the class's
// smallest codepoint (with U+212A Kelvin -> 'k' and U+017F long s -> 's').
// When `step2` is true, only codepoints with `(cp - start) % 2 == 0` fold.
const SIMPLE_FOLD_RULES: &[(u32, u32, i32, bool)] = &[
    (0x00E0, 0x00F6, -32, false), (0x00F8, 0x00FE, -32, false), (0x0101, 0x012F, -1, true), (0x0133, 0x0137, -1, true),
    (0x013A, 0x0148, -1, true), (0x014B, 0x0177, -1, true), (0x0178, 0x0178, -121, false), (0x017A, 0x017E, -1, true),
    (0x017F, 0x017F, -268, false), (0x0183, 0x0185, -1, true), (0x0188, 0x0188, -1, false), (0x018C, 0x018C, -1, false),
    (0x0192, 0x0192, -1, false), (0x0199, 0x0199, -1, false), (0x01A1, 0x01A5, -1, true), (0x01A8, 0x01A8, -1, false),
    (0x01AD, 0x01AD, -1, false), (0x01B0, 0x01B0, -1, false), (0x01B4, 0x01B6, -1, true), (0x01B9, 0x01B9, -1, false),
    (0x01BD, 0x01BD, -1, false), (0x01C5, 0x01C5, -1, false), (0x01C6, 0x01C6, -2, false), (0x01C8, 0x01C8, -1, false),
    (0x01C9, 0x01C9, -2, false), (0x01CB, 0x01CB, -1, false), (0x01CC, 0x01CC, -2, false), (0x01CE, 0x01DC, -1, true),
    (0x01DD, 0x01DD, -79, false), (0x01DF, 0x01EF, -1, true), (0x01F2, 0x01F2, -1, false), (0x01F3, 0x01F3, -2, false),
    (0x01F5, 0x01F5, -1, false), (0x01F6, 0x01F6, -97, false), (0x01F7, 0x01F7, -56, false), (0x01F9, 0x021F, -1, true),
    (0x0220, 0x0220, -130, false), (0x0223, 0x0233, -1, true), (0x023C, 0x023C, -1, false), (0x023D, 0x023D, -163, false),
    (0x0242, 0x0242, -1, false), (0x0243, 0x0243, -195, false), (0x0247, 0x024F, -1, true), (0x0253, 0x0253, -210, false),
    (0x0254, 0x0254, -206, false), (0x0256, 0x0257, -205, false), (0x0259, 0x0259, -202, false), (0x025B, 0x025B, -203, false),
    (0x0260, 0x0260, -205, false), (0x0263, 0x0263, -207, false), (0x0268, 0x0268, -209, false), (0x0269, 0x0269, -211, false),
    (0x026F, 0x026F, -211, false), (0x0272, 0x0272, -213, false), (0x0275, 0x0275, -214, false), (0x0280, 0x0280, -218, false),
    (0x0283, 0x0283, -218, false), (0x0288, 0x0288, -218, false), (0x0289, 0x0289, -69, false), (0x028A, 0x028B, -217, false),
    (0x028C, 0x028C, -71, false), (0x0292, 0x0292, -219, false), (0x0371, 0x0373, -1, true), (0x0377, 0x0377, -1, false),
    (0x0399, 0x0399, -84, false), (0x039C, 0x039C, -743, false), (0x03AC, 0x03AC, -38, false), (0x03AD, 0x03AF, -37, false),
    (0x03B1, 0x03B8, -32, false), (0x03B9, 0x03B9, -116, false), (0x03BA, 0x03BB, -32, false), (0x03BC, 0x03BC, -775, false),
    (0x03BD, 0x03C1, -32, false), (0x03C2, 0x03C2, -31, false), (0x03C3, 0x03CB, -32, false), (0x03CC, 0x03CC, -64, false),
    (0x03CD, 0x03CE, -63, false), (0x03D0, 0x03D0, -62, false), (0x03D1, 0x03D1, -57, false), (0x03D5, 0x03D5, -47, false),
    (0x03D6, 0x03D6, -54, false), (0x03D7, 0x03D7, -8, false), (0x03D9, 0x03EF, -1, true), (0x03F0, 0x03F0, -86, false),
    (0x03F1, 0x03F1, -80, false), (0x03F3, 0x03F3, -116, false), (0x03F4, 0x03F4, -92, false), (0x03F5, 0x03F5, -96, false),
    (0x03F8, 0x03F8, -1, false), (0x03F9, 0x03F9, -7, false), (0x03FB, 0x03FB, -1, false), (0x03FD, 0x03FF, -130, false),
    (0x0430, 0x044F, -32, false), (0x0450, 0x045F, -80, false), (0x0461, 0x0481, -1, true), (0x048B, 0x04BF, -1, true),
    (0x04C2, 0x04CE, -1, true), (0x04CF, 0x04CF, -15, false), (0x04D1, 0x052F, -1, true), (0x0561, 0x0586, -48, false),
    (0x13F8, 0x13FD, -8, false), (0x1C80, 0x1C80, -6254, false), (0x1C81, 0x1C81, -6253, false), (0x1C82, 0x1C82, -6244, false),
    (0x1C83, 0x1C84, -6242, false), (0x1C85, 0x1C85, -6243, false), (0x1C86, 0x1C86, -6236, false), (0x1C87, 0x1C87, -6181, false),
    (0x1C8A, 0x1C8A, -1, false), (0x1C90, 0x1CBA, -3008, false), (0x1CBD, 0x1CBF, -3008, false), (0x1E01, 0x1E95, -1, true),
    (0x1E9B, 0x1E9B, -59, false), (0x1E9E, 0x1E9E, -7615, false), (0x1EA1, 0x1EFF, -1, true), (0x1F08, 0x1F0F, -8, false),
    (0x1F18, 0x1F1D, -8, false), (0x1F28, 0x1F2F, -8, false), (0x1F38, 0x1F3F, -8, false), (0x1F48, 0x1F4D, -8, false),
    (0x1F59, 0x1F5F, -8, true), (0x1F68, 0x1F6F, -8, false), (0x1F88, 0x1F8F, -8, false), (0x1F98, 0x1F9F, -8, false),
    (0x1FA8, 0x1FAF, -8, false), (0x1FB8, 0x1FB9, -8, false), (0x1FBA, 0x1FBB, -74, false), (0x1FBC, 0x1FBC, -9, false),
    (0x1FBE, 0x1FBE, -7289, false), (0x1FC8, 0x1FCB, -86, false), (0x1FCC, 0x1FCC, -9, false), (0x1FD3, 0x1FD3, -7235, false),
    (0x1FD8, 0x1FD9, -8, false), (0x1FDA, 0x1FDB, -100, false), (0x1FE3, 0x1FE3, -7219, false), (0x1FE8, 0x1FE9, -8, false),
    (0x1FEA, 0x1FEB, -112, false), (0x1FEC, 0x1FEC, -7, false), (0x1FF8, 0x1FF9, -128, false), (0x1FFA, 0x1FFB, -126, false),
    (0x1FFC, 0x1FFC, -9, false), (0x2126, 0x2126, -7549, false), (0x212A, 0x212A, -8383, false), (0x212B, 0x212B, -8294, false),
    (0x214E, 0x214E, -28, false), (0x2170, 0x217F, -16, false), (0x2184, 0x2184, -1, false), (0x24D0, 0x24E9, -26, false),
    (0x2C30, 0x2C5F, -48, false), (0x2C61, 0x2C61, -1, false), (0x2C62, 0x2C62, -10743, false), (0x2C63, 0x2C63, -3814, false),
    (0x2C64, 0x2C64, -10727, false), (0x2C65, 0x2C65, -10795, false), (0x2C66, 0x2C66, -10792, false), (0x2C68, 0x2C6C, -1, true),
    (0x2C6D, 0x2C6D, -10780, false), (0x2C6E, 0x2C6E, -10749, false), (0x2C6F, 0x2C6F, -10783, false), (0x2C70, 0x2C70, -10782, false),
    (0x2C73, 0x2C73, -1, false), (0x2C76, 0x2C76, -1, false), (0x2C7E, 0x2C7F, -10815, false), (0x2C81, 0x2CE3, -1, true),
    (0x2CEC, 0x2CEE, -1, true), (0x2CF3, 0x2CF3, -1, false), (0x2D00, 0x2D25, -7264, false), (0x2D27, 0x2D27, -7264, false),
    (0x2D2D, 0x2D2D, -7264, false), (0xA641, 0xA649, -1, true), (0xA64A, 0xA64A, -35266, false), (0xA64B, 0xA64B, -35267, false),
    (0xA64D, 0xA66D, -1, true), (0xA681, 0xA69B, -1, true), (0xA723, 0xA72F, -1, true), (0xA733, 0xA76F, -1, true),
    (0xA77A, 0xA77C, -1, true), (0xA77D, 0xA77D, -35332, false), (0xA77F, 0xA787, -1, true), (0xA78C, 0xA78C, -1, false),
    (0xA78D, 0xA78D, -42280, false), (0xA791, 0xA793, -1, true), (0xA797, 0xA7A9, -1, true), (0xA7AA, 0xA7AA, -42308, false),
    (0xA7AB, 0xA7AB, -42319, false), (0xA7AC, 0xA7AC, -42315, false), (0xA7AD, 0xA7AD, -42305, false), (0xA7AE, 0xA7AE, -42308, false),
    (0xA7B0, 0xA7B0, -42258, false), (0xA7B1, 0xA7B1, -42282, false), (0xA7B2, 0xA7B2, -42261, false), (0xA7B5, 0xA7C3, -1, true),
    (0xA7C4, 0xA7C4, -48, false), (0xA7C5, 0xA7C5, -42307, false), (0xA7C6, 0xA7C6, -35384, false), (0xA7C8, 0xA7CA, -1, true),
    (0xA7CB, 0xA7CB, -42343, false), (0xA7CD, 0xA7CD, -1, false), (0xA7D1, 0xA7D1, -1, false), (0xA7D7, 0xA7DB, -1, true),
    (0xA7DC, 0xA7DC, -42561, false), (0xA7F6, 0xA7F6, -1, false), (0xAB53, 0xAB53, -928, false), (0xAB70, 0xABBF, -38864, false),
    (0xFB06, 0xFB06, -1, false), (0xFF41, 0xFF5A, -32, false), (0x10428, 0x1044F, -40, false), (0x104D8, 0x104FB, -40, false),
    (0x10597, 0x105A1, -39, false), (0x105A3, 0x105B1, -39, false), (0x105B3, 0x105B9, -39, false), (0x105BB, 0x105BC, -39, false),
    (0x10CC0, 0x10CF2, -64, false), (0x10D70, 0x10D85, -32, false), (0x118C0, 0x118DF, -32, false), (0x16E60, 0x16E7F, -32, false),
    (0x1E922, 0x1E943, -34, false),
];

#[inline]
fn simple_fold_char(c: char) -> char {
    let cp = c as u32;
    if cp < 128 {
        return (c as u8).to_ascii_lowercase() as char;
    }
    // Fast-skip gaps that cover Indic, Arabic, Kana, Han, Hangul, and punctuation.
    if cp < 0x00E0
        || (0x0587..0x13F8).contains(&cp)
        || (0x2D2E..0xA641).contains(&cp)
        || cp > 0x1E943
    {
        return c;
    }
    if let Ok(idx) = SIMPLE_FOLD_RULES.binary_search_by(|&(start, end, _, _)| {
        if cp < start {
            std::cmp::Ordering::Greater
        } else if cp > end {
            std::cmp::Ordering::Less
        } else {
            std::cmp::Ordering::Equal
        }
    }) {
        let (start, _, delta, step2) = SIMPLE_FOLD_RULES[idx];
        if !step2 || (cp - start) & 1 == 0 {
            if let Some(folded) = char::from_u32((cp as i32 + delta) as u32) {
                return folded;
            }
        }
    }
    c
}

#[inline]
fn bigram_hash(a: u8, b: u8) -> usize {
    (((a as usize).wrapping_mul(263)) ^ (b as usize)) & 4095
}

struct FoldedText<'a> {
    orig: &'a str,
    folded: String,
    /// Maps folded UTF-8 char-start byte offset (and `folded.len()`) to `orig` byte offset.
    /// `None` when every char kept its original UTF-8 byte length.
    orig_offsets: Option<Vec<usize>>,
}

impl<'a> FoldedText<'a> {
    fn new(orig: &'a str) -> Self {
        if orig.is_ascii() {
            let mut bytes = Vec::with_capacity(orig.len());
            bytes.extend(orig.bytes().map(|b| b.to_ascii_lowercase()));
            // Valid ASCII stays valid UTF-8 after ASCII lowercasing.
            let folded = String::from_utf8(bytes).expect("ASCII remains valid UTF-8");
            return Self {
                orig,
                folded,
                orig_offsets: None,
            };
        }

        let mut folded = String::with_capacity(orig.len());
        let mut orig_offsets: Option<Vec<usize>> = None;
        for (orig_idx, ch) in orig.char_indices() {
            let fc = simple_fold_char(ch);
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

struct TermMeta {
    arena_start: usize,
    arena_len: usize,
    first_alnum: bool,
    last_alnum: bool,
}

#[derive(Clone, Copy)]
struct BuildNode {
    first_edge: u32,
    out_head: u32,
}

#[derive(Clone, Copy)]
struct BuildEdge {
    byte: u8,
    next: u32,
    sibling: u32,
}

#[derive(Clone, Copy)]
struct OutItem {
    term_idx: u32,
    pat_len: u32,
    next: u32,
}

#[derive(Clone, Copy)]
struct FlatEdge {
    byte: u8,
    next: u32,
}

#[derive(Clone, Copy)]
struct ScanState {
    edge_start: u32,
    edge_len: u16,
    fail: u32,
    dict: u32,
    out_head: u32,
}

#[inline]
fn find_flat_edge(edges: &[FlatEdge], state: &ScanState, byte: u8) -> Option<u32> {
    let start = state.edge_start as usize;
    let len = state.edge_len as usize;
    if len == 0 {
        return None;
    }
    if len == 1 {
        let e = edges[start];
        return (e.byte == byte).then_some(e.next);
    }
    let slice = &edges[start..start + len];
    if len <= 8 {
        for e in slice {
            if e.byte == byte {
                return Some(e.next);
            }
            if e.byte > byte {
                return None;
            }
        }
        None
    } else {
        slice
            .binary_search_by_key(&byte, |e| e.byte)
            .ok()
            .map(|idx| slice[idx].next)
    }
}

const NO_INDEX: u32 = u32::MAX;

fn match_survivors_ac(
    folded: &FoldedText<'_>,
    arena: &str,
    survivors: &[TermMeta],
    mut on_match: impl FnMut(usize, usize),
) {
    let arena_bytes = arena.as_bytes();
    let mut root_next = [NO_INDEX; 256];
    let mut build_nodes = vec![BuildNode {
        first_edge: NO_INDEX,
        out_head: NO_INDEX,
    }];
    let mut build_edges: Vec<BuildEdge> = Vec::with_capacity(survivors.len() * 8);
    let mut outputs: Vec<OutItem> = Vec::with_capacity(survivors.len());

    // 1. Build trie.
    for (ti, meta) in survivors.iter().enumerate() {
        let pat = &arena_bytes[meta.arena_start..meta.arena_start + meta.arena_len];
        let mut node = root_next[pat[0] as usize];
        if node == NO_INDEX {
            node = build_nodes.len() as u32;
            root_next[pat[0] as usize] = node;
            build_nodes.push(BuildNode {
                first_edge: NO_INDEX,
                out_head: NO_INDEX,
            });
        }
        for &b in &pat[1..] {
            let mut cur_edge = build_nodes[node as usize].first_edge;
            let mut found = NO_INDEX;
            while cur_edge != NO_INDEX {
                let e = build_edges[cur_edge as usize];
                if e.byte == b {
                    found = e.next;
                    break;
                }
                cur_edge = e.sibling;
            }
            if found != NO_INDEX {
                node = found;
            } else {
                let new_node = build_nodes.len() as u32;
                build_nodes.push(BuildNode {
                    first_edge: NO_INDEX,
                    out_head: NO_INDEX,
                });
                let edge_idx = build_edges.len() as u32;
                let prev_head = build_nodes[node as usize].first_edge;
                build_edges.push(BuildEdge {
                    byte: b,
                    next: new_node,
                    sibling: prev_head,
                });
                build_nodes[node as usize].first_edge = edge_idx;
                node = new_node;
            }
        }
        let out_idx = outputs.len() as u32;
        outputs.push(OutItem {
            term_idx: ti as u32,
            pat_len: pat.len() as u32,
            next: build_nodes[node as usize].out_head,
        });
        build_nodes[node as usize].out_head = out_idx;
    }

    // 2. Flatten edges into cache-friendly sorted CSR slices and drop build lists.
    let mut flat_edges: Vec<FlatEdge> = Vec::with_capacity(build_edges.len());
    let mut states: Vec<ScanState> = Vec::with_capacity(build_nodes.len());
    for bn in &build_nodes {
        let edge_start = flat_edges.len() as u32;
        let mut cur_edge = bn.first_edge;
        while cur_edge != NO_INDEX {
            let e = build_edges[cur_edge as usize];
            flat_edges.push(FlatEdge {
                byte: e.byte,
                next: e.next,
            });
            cur_edge = e.sibling;
        }
        let edge_len = flat_edges.len() - edge_start as usize;
        if edge_len > 1 {
            flat_edges[edge_start as usize..].sort_unstable_by_key(|e| e.byte);
        }
        states.push(ScanState {
            edge_start,
            edge_len: edge_len as u16,
            fail: 0,
            dict: NO_INDEX,
            out_head: bn.out_head,
        });
    }
    drop(build_nodes);
    drop(build_edges);

    // 3. Build failure links and dictionary-suffix links via BFS.
    let mut queue: Vec<u32> = Vec::with_capacity(states.len());
    for &child in &root_next {
        if child != NO_INDEX {
            states[child as usize].fail = 0;
            states[child as usize].dict = NO_INDEX;
            queue.push(child);
        }
    }
    let mut qhead = 0usize;
    while qhead < queue.len() {
        let u = queue[qhead];
        qhead += 1;
        let u_start = states[u as usize].edge_start as usize;
        let u_end = u_start + states[u as usize].edge_len as usize;
        let u_fail = states[u as usize].fail;
        for ei in u_start..u_end {
            let edge = flat_edges[ei];
            let mut f = u_fail;
            let fail_v = loop {
                if f == 0 {
                    let rn = root_next[edge.byte as usize];
                    break if rn != NO_INDEX { rn } else { 0 };
                }
                if let Some(target) = find_flat_edge(&flat_edges, &states[f as usize], edge.byte) {
                    break target;
                }
                f = states[f as usize].fail;
            };
            let v = edge.next as usize;
            states[v].fail = fail_v;
            states[v].dict = if states[fail_v as usize].out_head != NO_INDEX {
                fail_v
            } else {
                states[fail_v as usize].dict
            };
            queue.push(edge.next);
        }
    }
    drop(queue);

    // 4. Scan folded bytes once, preserving per-term greedy non-overlapping advancement
    //    (matching `Regex::find_iter` followed by boundary filtering).
    let mut last_end = vec![0usize; survivors.len()];
    let mut state = 0u32;
    for (idx, &b) in folded.folded.as_bytes().iter().enumerate() {
        loop {
            if state == 0 {
                let rn = root_next[b as usize];
                if rn != NO_INDEX {
                    state = rn;
                }
                break;
            }
            if let Some(next) = find_flat_edge(&flat_edges, &states[state as usize], b) {
                state = next;
                break;
            }
            state = states[state as usize].fail;
        }
        if state == 0 {
            continue;
        }
        let end_f = idx + 1;
        let mut emit_state = state;
        loop {
            let mut out_idx = states[emit_state as usize].out_head;
            while out_idx != NO_INDEX {
                let item = outputs[out_idx as usize];
                let ti = item.term_idx as usize;
                let start_f = end_f - item.pat_len as usize;
                if start_f >= last_end[ti] {
                    last_end[ti] = end_f;
                    let (start, end) = folded.orig_span(start_f, end_f);
                    let meta = &survivors[ti];
                    if folded.passes_boundary(start, end, meta.first_alnum, meta.last_alnum) {
                        on_match(start, end);
                    }
                }
                out_idx = item.next;
            }
            emit_state = states[emit_state as usize].dict;
            if emit_state == NO_INDEX {
                break;
            }
        }
    }
}

fn match_terms_in_folded(
    folded: &FoldedText<'_>,
    terms: &[String],
    mut on_match: impl FnMut(usize, usize),
) {
    if folded.orig.is_empty() || terms.is_empty() {
        return;
    }

    // Fast path for tiny term lists: skip Bloom/automaton setup and use std substring search.
    if terms.len() <= 4 {
        let mut buf = String::new();
        for raw in terms {
            let term = raw.trim();
            if term.is_empty() {
                continue;
            }
            buf.clear();
            let mut too_long = false;
            for ch in term.chars() {
                buf.push(simple_fold_char(ch));
                if buf.len() > folded.folded.len() {
                    too_long = true;
                    break;
                }
            }
            if too_long {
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
        return;
    }

    // Build stack-resident byte-presence and 2-byte bigram filters over the folded text.
    let fbytes = folded.folded.as_bytes();
    let max_len = fbytes.len();
    let mut byte_present = [0u64; 4];
    let mut bigram_filter = [0u64; 64];
    let mut prev_b: Option<u8> = None;
    for &b in fbytes {
        byte_present[(b >> 6) as usize] |= 1u64 << (b & 63);
        if let Some(pb) = prev_b {
            let h = bigram_hash(pb, b);
            bigram_filter[h >> 6] |= 1u64 << (h & 63);
        }
        prev_b = Some(b);
    }

    let mut arena = String::new();
    let mut survivors: Vec<TermMeta> = Vec::new();
    let mut enc = [0u8; 4];
    for raw in terms {
        let term = raw.trim();
        if term.is_empty() {
            continue;
        }
        let arena_start = arena.len();
        let mut prev_tb: Option<u8> = None;
        let mut accepted = true;
        for ch in term.chars() {
            let fc = simple_fold_char(ch);
            let s = fc.encode_utf8(&mut enc);
            if arena.len() - arena_start + s.len() > max_len {
                accepted = false;
                break;
            }
            for &b in s.as_bytes() {
                if (byte_present[(b >> 6) as usize] & (1u64 << (b & 63))) == 0 {
                    accepted = false;
                    break;
                }
                if let Some(pb) = prev_tb {
                    let h = bigram_hash(pb, b);
                    if (bigram_filter[h >> 6] & (1u64 << (h & 63))) == 0 {
                        accepted = false;
                        break;
                    }
                }
                prev_tb = Some(b);
            }
            if !accepted {
                break;
            }
            arena.push_str(s);
        }
        if !accepted {
            arena.truncate(arena_start);
            continue;
        }
        let first_alnum = term.chars().next().is_some_and(|c| c.is_alphanumeric());
        let last_alnum = term.chars().last().is_some_and(|c| c.is_alphanumeric());
        survivors.push(TermMeta {
            arena_start,
            arena_len: arena.len() - arena_start,
            first_alnum,
            last_alnum,
        });
    }

    if survivors.is_empty() {
        return;
    }

    if survivors.len() > 1 {
        survivors.sort_unstable_by(|a, b| {
            let sa = &arena.as_bytes()[a.arena_start..a.arena_start + a.arena_len];
            let sb = &arena.as_bytes()[b.arena_start..b.arena_start + b.arena_len];
            sa.cmp(sb)
                .then(a.first_alnum.cmp(&b.first_alnum))
                .then(a.last_alnum.cmp(&b.last_alnum))
        });
        survivors.dedup_by(|a, b| {
            let sa = &arena.as_bytes()[a.arena_start..a.arena_start + a.arena_len];
            let sb = &arena.as_bytes()[b.arena_start..b.arena_start + b.arena_len];
            sa == sb && a.first_alnum == b.first_alnum && a.last_alnum == b.last_alnum
        });
    }

    if survivors.len() <= 4 {
        for meta in &survivors {
            let pat = &arena[meta.arena_start..meta.arena_start + meta.arena_len];
            for (fstart, matched) in folded.folded.match_indices(pat) {
                let (start, end) = folded.orig_span(fstart, fstart + matched.len());
                if folded.passes_boundary(start, end, meta.first_alnum, meta.last_alnum) {
                    on_match(start, end);
                }
            }
        }
        return;
    }

    match_survivors_ac(folded, &arena, &survivors, on_match);
}

/// Call `on_match(start, end)` with UTF-8 byte spans for every case-insensitive
/// (Unicode simple case-folding, matching `regex` `(?i)`) boundary-checked match
/// of each non-empty trimmed term in `terms`.
///
/// Each term independently follows `Regex::find_iter` leftmost non-overlapping
/// advancement (including across boundary-rejected occurrences). Overlapping matches
/// across distinct terms are all emitted; duplicate identical trimmed terms are
/// collapsed within a single call.
pub(crate) fn for_each_literal_term_match(
    text: &str,
    terms: &[String],
    on_match: impl FnMut(usize, usize),
) {
    if text.is_empty() || terms.is_empty() {
        return;
    }
    let folded = FoldedText::new(text);
    match_terms_in_folded(&folded, terms, on_match);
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
        let folded = FoldedText::new(text);
        match_terms_in_folded(&folded, known_names, |start, end| {
            candidates.push(ProtectedSpan {
                start,
                end,
                kind: ProtectedKind::KnownName,
            });
        });
        match_terms_in_folded(&folded, glossary_terms, |start, end| {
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
    fn simple_fold_table_matches_regex_case_folding() {
        // Verify every rule endpoint, every cased char, and tricky multi-byte fold classes.
        let mut check_pair = |a: char, b: char| {
            let mut abuf = [0u8; 4];
            let mut bbuf = [0u8; 4];
            let astr = a.encode_utf8(&mut abuf);
            let bstr = b.encode_utf8(&mut bbuf);
            let re = Regex::new(&format!("(?i)^{}$", regex::escape(astr))).unwrap();
            assert!(
                re.is_match(bstr),
                "table folds U+{:04X} ({a:?}) and U+{:04X} ({b:?}) together, regex does not",
                a as u32,
                b as u32
            );
        };
        for &(start, end, delta, step2) in SIMPLE_FOLD_RULES {
            let step = if step2 { 2usize } else { 1usize };
            let mut cp = start;
            while cp <= end {
                let c = char::from_u32(cp).unwrap();
                let folded = simple_fold_char(c);
                let expected = char::from_u32((cp as i32 + delta) as u32).unwrap();
                assert_eq!(folded, expected, "U+{cp:04X}");
                assert_eq!(simple_fold_char(folded), folded, "not idempotent at U+{cp:04X}");
                check_pair(c, folded);
                cp += step as u32;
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
            let folded_a: String = a.chars().map(simple_fold_char).collect();
            let folded_b: String = b.chars().map(simple_fold_char).collect();
            let re = Regex::new(&format!("(?i)^{}$", regex::escape(a))).unwrap();
            assert_eq!(folded_a == folded_b, re.is_match(b), "{a:?} vs {b:?}");
        }
        // Verify every Unicode char whose std lowercase/uppercase differs agrees with regex(?i).
        for c in '\0'..=char::MAX {
            if c.is_ascii() {
                assert_eq!(simple_fold_char(c), (c as u8).to_ascii_lowercase() as char);
                continue;
            }
            let fc = simple_fold_char(c);
            let mut cbuf = [0u8; 4];
            let mut obuf = [0u8; 4];
            for other in [c.to_lowercase().collect::<Vec<_>>(), c.to_uppercase().collect::<Vec<_>>()] {
                if other.len() == 1 && other[0] != c {
                    let o = other[0];
                    if fc != simple_fold_char(o) {
                        let cstr = c.encode_utf8(&mut cbuf);
                        let ostr = o.encode_utf8(&mut obuf);
                        let re = Regex::new(&format!("(?i)^{}$", regex::escape(cstr))).unwrap();
                        assert!(
                            !re.is_match(ostr),
                            "regex(?i) folds U+{:04X} ({c:?}) with U+{:04X} ({o:?}) but table does not",
                            c as u32,
                            o as u32
                        );
                    }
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
