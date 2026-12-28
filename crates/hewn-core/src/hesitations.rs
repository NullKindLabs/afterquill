//! Conservative cleanup for callers that have opted into English speech cleanup.
use std::borrow::Cow;

fn filler(word: &str, extra: &[String]) -> bool {
    let Some((&first, rest)) = word.as_bytes().split_first() else {
        return false;
    };
    if !first.is_ascii_alphabetic() || !rest.iter().all(u8::is_ascii_lowercase) || rest.is_empty() {
        return false;
    }
    let built_in = match first.to_ascii_lowercase() {
        b'u' => {
            let tail = word[1..].trim_start_matches('u').as_bytes();
            !tail.is_empty() && (tail.iter().all(|&c| c == b'h') || tail.iter().all(|&c| c == b'm'))
        }
        b'e' => {
            let tail = word[1..].trim_start_matches('e');
            let ending = tail.trim_start_matches('r');
            ending.len() < tail.len() && !ending.is_empty() && ending.bytes().all(|c| c == b'm')
        }
        _ => false,
    };
    built_in
        || (word.len() <= 32
            && extra
                .iter()
                .any(|term| word.eq_ignore_ascii_case(term.trim())))
}

// Track quoted phrases as well as individual quoted tokens. Apostrophes within
// words (including contractions) must not turn the rest of a line into a quote.
fn update_quote(token: &str, closing: &mut Option<char>) {
    for (i, c) in token.char_indices() {
        if !matches!(c, '"' | '\'' | '`' | '“' | '”' | '‘' | '’' | '«' | '»') {
            continue;
        }
        let left = token[..i].ends_with(char::is_alphanumeric);
        let right = token[i + c.len_utf8()..].starts_with(char::is_alphanumeric);
        if *closing == Some(c) && !(left && right) {
            *closing = None;
        } else if closing.is_none() && !left {
            *closing = match c {
                '“' => Some('”'),
                '‘' => Some('’'),
                '«' => Some('»'),
                '"' | '\'' | '`' => Some(c),
                _ => None,
            };
        }
    }
}

const STOP: [char; 4] = ['.', '!', '?', '…'];

/// Remove standalone pauses, keeping all untouched slices verbatim. Whitespace
/// token boundaries deliberately exclude compounds, paths and attached syntax.
pub fn clean<'a>(text: &'a str, extra: &[String], glossary: &[String]) -> Cow<'a, str> {
    let mut out = String::new();
    // Only flush unchanged text when a removal starts. Leave the last
    // kept token in the source so its trailing comma can still be removed.
    let mut copied = 0;
    let mut protected = None;

    let mut base = 0;
    for line in text.split_inclusive(['\r', '\n']) {
        let mut previous_end = base;
        let mut pending = false;
        let mut terminal = "";
        let mut quote = None;
        let mut paired = false;
        let mut capitalized = false;
        let mut tokens = line.split_whitespace().peekable();
        while let Some(token) = tokens.next() {
            let start = token.as_ptr() as usize - text.as_ptr() as usize;
            let end = start + token.len();
            let word = token.trim_end_matches([',', '.', '!', '?', ':', ';', '…']);
            let next = tokens.peek().copied().unwrap_or_default();
            let following = next.trim_end_matches([',', '.', '!', '?', ':', ';', '…']);
            // A bare "uh" can be part of an answer, an alarm or a negation.
            let second = paired;
            paired = !second
                && token == word
                && ((word.eq_ignore_ascii_case("uh")
                    && ["oh", "huh", "uh"]
                        .iter()
                        .any(|w| following.eq_ignore_ascii_case(w)))
                    || (word.eq_ignore_ascii_case("um") && following.eq_ignore_ascii_case("hmm")));
            let proper_name = previous_end > base
                && token == word
                && word.starts_with(char::is_uppercase)
                && next.starts_with(char::is_uppercase);
            let candidate = quote.is_none()
                && !paired
                && !second
                && !proper_name
                && filler(word, extra)
                && !(word.eq_ignore_ascii_case("um")
                    && text[base..previous_end].ends_with(|c: char| c.is_numeric()));
            // A leading contraction such as 'cause has no closing apostrophe.
            if quote.is_some()
                || !token.starts_with('\'')
                || !matches!(
                    token.to_ascii_lowercase().as_str(),
                    "'cause" | "'em" | "'tis" | "'til"
                )
            {
                update_quote(token, &mut quote);
            }
            if candidate && !glossary.is_empty() && protected.is_none() {
                let mut mask = vec![false; text.len()];
                crate::protect::for_each_literal_term_match(text, glossary, |a, b| {
                    mask[a..b].fill(true)
                });
                protected = Some(mask);
            }
            let literal = protected
                .as_ref()
                .is_some_and(|mask| mask[start..end].contains(&true));
            if candidate && !literal {
                if !pending {
                    if out.capacity() == 0 {
                        out.reserve(text.len());
                    }
                    capitalized = word.starts_with(char::is_uppercase);
                    let mut cut = previous_end;
                    // Keep a possible list separator. A subject pronoun followed by
                    // a hesitation is the common exception ("I, um, think").
                    let before = text[base..cut].strip_suffix(',').unwrap_or_default();
                    let joins_clause = before.split_whitespace().next_back().is_some_and(|w| {
                        [
                            "i", "we", "you", "he", "she", "it", "they", "please", "think",
                        ]
                        .iter()
                        .any(|p| w.eq_ignore_ascii_case(p))
                    });
                    if text[..cut].ends_with(',')
                        && (joins_clause || !token.ends_with(',') || next.is_empty())
                        && !protected.as_ref().is_some_and(|mask| mask[cut - 1])
                    {
                        cut -= 1;
                    }
                    out.push_str(&text[copied..cut]);
                    pending = true;
                }
                let suffix = &token[word.len()..];
                if suffix.starts_with(STOP) || suffix == ":" || suffix == ";" {
                    terminal = suffix;
                }
                continue;
            }
            if pending {
                let leading = previous_end == base;
                if !leading {
                    if !out.ends_with(STOP) {
                        out.push_str(terminal);
                    }
                    out.push(' ');
                } else {
                    out.push_str(&line[..line.len() - line.trim_start().len()]);
                }
                let sentence = leading
                    || (capitalized
                        && (matches!(terminal, "." | "!" | "?")
                            || text[..previous_end].ends_with(STOP)));
                let plain = word.starts_with(|c: char| c.is_ascii_lowercase())
                    && word
                        .split(['\'', '’'])
                        .all(|part| !part.is_empty() && part.chars().all(char::is_lowercase));
                if sentence && !literal && plain {
                    out.push(token.as_bytes()[0].to_ascii_uppercase() as char);
                    copied = start + 1;
                } else {
                    copied = start;
                }
                pending = false;
                terminal = "";
            }
            previous_end = end;
        }
        if pending {
            if previous_end != base && !out.ends_with(STOP) {
                out.push_str(terminal);
            }
            copied = base + line.trim_end_matches(['\r', '\n']).len();
        }
        base += line.len();
    }
    if copied == 0 {
        return Cow::Borrowed(text);
    }
    out.push_str(&text[copied..]);
    if out.trim().is_empty() {
        Cow::Borrowed("")
    } else {
        Cow::Owned(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pauses_and_punctuation() {
        for (input, expected) in [
            ("Um, hello.", "Hello."),
            ("Um, we’re ready. Uh, let's go.", "We’re ready. Let's go."),
            ("Um, a, uh, b.", "A, b."),
            ("Eerrmmm, Uuuummm, Uhhh.", ""),
            ("Uh, file.txt um and foo_bar.", "file.txt and foo_bar."),
            ("uuuuhh, ummm ermmm… hello!", "Hello!"),
            ("Uuh, I, um, think, uh, so.", "I think so."),
            ("I    uh  agree, erm.", "I agree."),
            ("Done. Erm, next?", "Done. Next?"),
            ("Really, um?!", "Really?!"),
            ("Um, a, uh, b, erm, c.", "A, b, c."),
            ("Rooms 10, uh, 20.", "Rooms 10, 20."),
            ("Call 555, um, 1234.", "Call 555, 1234."),
            ("However, um, we left.", "However, we left."),
            ("5 p.m. um tomorrow", "5 p.m. tomorrow"),
            ("I was um... going home", "I was... going home"),
            ("The list, um: apples", "The list: apples"),
            ("'Cause I um agree.", "'Cause I agree."),
            ("We flew to Umm Qasr.", "We flew to Umm Qasr."),
            ("um, uh!  \n Erm...\t", ""),
            (
                "\tUm, hello  there.\r\n\r\n  Uh, again!",
                "\tHello  there.\r\n\r\n  Again!",
            ),
            ("One uh\nerm\nTwo um.", "One\n\nTwo."),
            ("Um, café déjà vu.", "Café déjà vu."),
            ("Um, iPhone works.", "iPhone works."),
            ("Uh, hello 世界 um 👋", "Hello 世界 👋"),
        ] {
            assert_eq!(clean(input, &[], &[]), expected, "{input:?}");
        }
    }

    #[test]
    fn preserves_literals_and_units() {
        for input in [
            "",
            "  \t\n",
            "UM UMM UH ERM uM UmM Ooh hmm er ah like",
            "summer thumb ermines serum uhum uhm umbrella Utopia",
            "uh-oh uh‑oh pre-um um_1 _uh @um #uh um() 1um um2",
            "https://um.io/uh www.uh.com /tmp/um um.txt foo.um uh@example.com",
            "5 um, 2.5 um. 5\tum 42 UM",
            "'uh' “um” ‘erm’ `uh` \"um\"",
            "He said, \"well um then\" and ‘don’t uh go’.",
            "«say um now» and `keep uh here`",
            "नमस्ते umहै üum umé",
        ] {
            assert!(
                matches!(clean(input, &[], &[]), Cow::Borrowed(s) if s == input),
                "{input:?}"
            );
        }
        assert_eq!(
            clean("Don't uh say 'um' or um wait.", &[], &[]),
            "Don't say 'um' or wait."
        );
    }

    #[test]
    fn custom_words_and_glossary() {
        for phrase in ["Uh huh, yes.", "Uh oh, wait.", "Um hmm.", "Uh uh."] {
            assert_eq!(clean(phrase, &["oh".into(), "hmm".into()], &[]), phrase);
        }
        assert_eq!(clean("Oh, hello.", &["ooh".into()], &[]), "Oh, hello.");
        assert_eq!(clean("Oh, hello.", &["oh".into()], &[]), "Hello.");
        let extra = [" ooh ", "Hmm", "two words", "uh-oh", ".*", "", "a"].map(String::from);
        assert_eq!(
            clean("Ooh, yes hmm ooh OOH oooh two words uh-oh.", &extra, &[]),
            "Yes OOH oooh two words uh-oh."
        );
        assert_eq!(clean("a test", &extra, &[]), "a test");
        let terms = ["Team Um", "um labs", "erm", "acme", "café uh"].map(String::from);
        assert_eq!(
            clean("Uh, acme Team Um Labs um erm CAFÉ Uh.", &[], &terms),
            "acme Team Um Labs erm CAFÉ Uh."
        );
        assert_eq!(
            clean("Team Umber um labs.", &[], &terms),
            "Team Umber um labs."
        );
    }

    #[test]
    #[ignore = "run with cargo test --release -p hewn-core hesitation_bench -- --ignored --nocapture"]
    fn hesitation_bench() {
        use std::{hint::black_box, time::Instant};
        let glossary = ["Team Um", "Sound Labs"].map(String::from);
        for (name, sample, terms) in [
            (
                "unchanged",
                "Please send the report to the team by noon. ",
                &[][..],
            ),
            (
                "pauses",
                "Um, please uh send the report, erm, by noon. ",
                &[][..],
            ),
            (
                "glossary",
                "Um, please uh send the report to Team Um. ",
                &glossary[..],
            ),
        ] {
            let input = sample.repeat(100);
            let start = Instant::now();
            for _ in 0..5000 {
                black_box(clean(black_box(&input), &[], terms));
            }
            eprintln!(
                "{name}: {} bytes, {:.2} us/call",
                input.len(),
                start.elapsed().as_secs_f64() * 200.
            );
        }
    }
}
