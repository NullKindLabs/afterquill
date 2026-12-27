//! Splits a long recording into short windows, cut where the speaker pauses.
//!
//! Whisper writes at most about 220 tokens for each 30 seconds of audio and silently drops the
//! rest. Fluent speech in Indic scripts needs 15 to 26 tokens for each second, so without this a
//! dictation loses words after about 10 seconds.

use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::ops::Range;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Duration;

use crate::temp::{write_private_with, TempGuard};

const RATE: usize = 16_000;
/// Longer windows cut fewer sentences in two and are faster, but very fluent speech fills them.
/// The rest of the recording then gets shorter ones, see [`Recording::shorter_windows`].
const MAX_WINDOW: usize = 9 * RATE;
/// The cut is searched for in the last two thirds of a window. Whisper invents words for shorter
/// pieces.
const MIN_WINDOW: usize = MAX_WINDOW / 3;
/// The shortest pause between two sentences in the voices this was measured with.
const PAUSE: usize = RATE / 5;
const STEP: usize = RATE / 50;
const PAUSE_STEPS: usize = PAUSE / STEP;
/// Mean square of a 16-bit sample at about -60 dBFS. Whispering is louder than this.
const NEAR_SILENCE: u64 = 32 * 32;
/// Streaming read/copy buffer (64 KiB = 32,768 samples, covering 10 `PAUSE` chunks).
const STREAM_BUF_BYTES: usize = 64 * 1024;

enum Source {
    /// Full PCM snapshot held once as raw little-endian 16-bit bytes (survives unlink, rename,
    /// and in-place overwrite).
    Buffered(Vec<u8>),
    /// Open file handle positioned via `data_offset` (zero retained audio bytes; survives unlink
    /// and rename).
    Streaming { file: Mutex<File>, data_offset: u64 },
}

pub struct Recording {
    source: Source,
    sample_count: usize,
    dir: PathBuf,
}

impl Recording {
    /// `None` when the file is not the 16 kHz mono format the apps record. Whisper reports an
    /// unreadable recording better than this can.
    ///
    /// Keeps an in-memory snapshot of the PCM data so subsequent calls remain unaffected even if
    /// `wav` is overwritten in place, renamed, or deleted.
    pub fn open(wav: &Path) -> Option<Self> {
        let mut file = File::open(wav).ok()?;
        let (data_offset, sample_count) = parse_wav_header(&mut file)?;
        let byte_len = sample_count.checked_mul(2)?;
        let mut pcm = vec![0u8; byte_len];
        if byte_len > 0 {
            let cur = file.stream_position().ok()?;
            if cur != data_offset {
                file.seek(SeekFrom::Start(data_offset)).ok()?;
            }
            file.read_exact(&mut pcm).ok()?;
        }
        Some(Self {
            source: Source::Buffered(pcm),
            sample_count,
            dir: wav.parent().unwrap_or(Path::new(".")).to_path_buf(),
        })
    }

    /// Header-only variant for callers (such as `dictation`) that also pass `wav` by path to a
    /// speech worker and therefore already treat the file as immutable for the call.
    pub(crate) fn open_streaming(wav: &Path) -> Option<Self> {
        let mut file = File::open(wav).ok()?;
        let (data_offset, sample_count) = parse_wav_header(&mut file)?;
        Some(Self {
            source: Source::Streaming { file: Mutex::new(file), data_offset },
            sample_count,
            dir: wav.parent().unwrap_or(Path::new(".")).to_path_buf(),
        })
    }

    /// The whole recording as one window.
    pub fn whole(&self) -> Range<usize> {
        0..self.sample_count
    }

    pub fn is_long(&self) -> bool {
        self.sample_count > MAX_WINDOW
    }

    pub fn duration(&self) -> Duration {
        Duration::from_secs_f64(self.sample_count as f64 / RATE as f64)
    }

    /// The parts of the recording to transcribe, without the ones that are nearly silent, because
    /// Whisper invents words for silence.
    pub fn windows(&self) -> Vec<Range<usize>> {
        self.split_from(0, MAX_WINDOW)
    }

    /// The same from the start of `window` on, which Whisper could not write completely. `None`
    /// when it is too short already.
    pub fn shorter_windows(&self, window: &Range<usize>) -> Option<Vec<Range<usize>>> {
        let max = window.len() * 3 / 4;
        (max >= MIN_WINDOW).then(|| self.split_from(window.start, max))
    }

    fn split_from(&self, mut start: usize, max: usize) -> Vec<Range<usize>> {
        let mut windows = Vec::new();
        let mut energies = Vec::new();
        match &self.source {
            Source::Buffered(pcm) => {
                while self.sample_count - start > max {
                    // Leave enough for the last window.
                    let end = (start + max).min(self.sample_count - max / 3);
                    let cut = quietest_cut_buffered(pcm, start + max / 3..end, &mut energies);
                    windows.push(start..cut);
                    start = cut;
                }
                windows.push(start..self.sample_count);
                windows.retain(|window| has_sound_buffered(&pcm[window.start * 2..window.end * 2]));
            }
            Source::Streaming { file, data_offset } => {
                let mut file = file.lock().unwrap_or_else(|e| e.into_inner());
                let mut buf = vec![0u8; STREAM_BUF_BYTES];
                while self.sample_count - start > max {
                    // Leave enough for the last window.
                    let end = (start + max).min(self.sample_count - max / 3);
                    let cut = quietest_cut_streaming(
                        &mut file,
                        *data_offset,
                        self.sample_count,
                        &mut buf,
                        start + max / 3..end,
                        &mut energies,
                    );
                    windows.push(start..cut);
                    start = cut;
                }
                windows.push(start..self.sample_count);
                windows.retain(|window| has_sound_streaming(&mut file, *data_offset, &mut buf, window.clone()));
            }
        }
        windows
    }

    /// Write one window next to the recording as a private file that is deleted on drop.
    pub fn write(&self, window: &Range<usize>) -> io::Result<(TempGuard, PathBuf)> {
        if window.start > window.end || window.end > self.sample_count {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "window out of bounds"));
        }
        write_private_with(&self.dir, "window", Some("wav"), |out| {
            out.write_all(&wav_header(window.len()))?;
            match &self.source {
                Source::Buffered(pcm) => out.write_all(&pcm[window.start * 2..window.end * 2]),
                Source::Streaming { file, data_offset } => {
                    let mut file = file.lock().unwrap_or_else(|e| e.into_inner());
                    file.seek(SeekFrom::Start(data_offset + (window.start as u64) * 2))?;
                    let mut rem = window.len() * 2;
                    let mut buf = [0u8; STREAM_BUF_BYTES];
                    while rem > 0 {
                        let n = rem.min(buf.len());
                        file.read_exact(&mut buf[..n])?;
                        out.write_all(&buf[..n])?;
                        rem -= n;
                    }
                    Ok(())
                }
            }
        })
    }
}

fn sum_sq_bytes(bytes: &[u8]) -> u64 {
    let mut sum = 0u64;
    for chunk in bytes.chunks_exact(2) {
        let s = i16::from_le_bytes([chunk[0], chunk[1]]) as i64;
        sum += (s * s) as u64;
    }
    sum
}

fn has_sound_buffered(pcm: &[u8]) -> bool {
    pcm.chunks(PAUSE * 2).any(|part| sum_sq_bytes(part) / (part.len() / 2).max(1) as u64 > NEAR_SILENCE)
}

fn has_sound_streaming(file: &mut File, data_offset: u64, buf: &mut [u8], window: Range<usize>) -> bool {
    if window.is_empty() {
        return false;
    }
    // On an unexpected read error (e.g. external in-place truncation), keep the window so `write`
    // surfaces the error instead of silently treating the audio as silence.
    if file.seek(SeekFrom::Start(data_offset + (window.start as u64) * 2)).is_err() {
        return true;
    }
    let pause_bytes = PAUSE * 2;
    let max_bytes = (buf.len() / pause_bytes) * pause_bytes;
    let mut rem = window.len() * 2;
    while rem > 0 {
        let n = rem.min(max_bytes);
        if file.read_exact(&mut buf[..n]).is_err() {
            return true;
        }
        if has_sound_buffered(&buf[..n]) {
            return true;
        }
        rem -= n;
    }
    false
}

/// The middle of the last pause in `range`. Speech without a pause is cut at its quietest part.
/// Uses a rolling ring of `PAUSE_STEPS` block sums so each sample is squared once while producing
/// exact integer energies.
fn quietest_cut_buffered(pcm: &[u8], range: Range<usize>, energies: &mut Vec<u64>) -> usize {
    let num_steps = range.end.saturating_sub(range.start) / STEP;
    if num_steps < PAUSE_STEPS {
        return range.end + PAUSE / 2;
    }
    energies.clear();
    energies.reserve(num_steps - PAUSE_STEPS + 1);
    let mut ring = [0u64; PAUSE_STEPS];
    let mut sum = 0u64;
    let mut min_energy = u64::MAX;
    for s in 0..num_steps {
        let byte_start = (range.start + s * STEP) * 2;
        let sq = sum_sq_bytes(&pcm[byte_start..byte_start + STEP * 2]);
        let slot = s % PAUSE_STEPS;
        if s >= PAUSE_STEPS {
            sum -= ring[slot];
        }
        ring[slot] = sq;
        sum += sq;
        if s + 1 >= PAUSE_STEPS {
            let energy = sum / PAUSE as u64;
            min_energy = min_energy.min(energy);
            energies.push(energy);
        }
    }
    choose_cut(range, energies, min_energy)
}

fn quietest_cut_streaming(
    file: &mut File,
    data_offset: u64,
    sample_count: usize,
    buf: &mut [u8],
    range: Range<usize>,
    energies: &mut Vec<u64>,
) -> usize {
    let num_steps = range.end.saturating_sub(range.start) / STEP;
    if num_steps < PAUSE_STEPS {
        return (range.end + PAUSE / 2).min(sample_count);
    }
    let step_bytes = STEP * 2;
    let max_steps_per_read = buf.len() / step_bytes;
    if file.seek(SeekFrom::Start(data_offset + (range.start as u64) * 2)).is_err() {
        return range.end.min(sample_count);
    }
    energies.clear();
    energies.reserve(num_steps - PAUSE_STEPS + 1);
    let mut ring = [0u64; PAUSE_STEPS];
    let mut sum = 0u64;
    let mut min_energy = u64::MAX;
    let mut s = 0;
    while s < num_steps {
        let take_steps = (num_steps - s).min(max_steps_per_read);
        let take_bytes = take_steps * step_bytes;
        if file.read_exact(&mut buf[..take_bytes]).is_err() {
            return range.end.min(sample_count);
        }
        for k in 0..take_steps {
            let sq = sum_sq_bytes(&buf[k * step_bytes..(k + 1) * step_bytes]);
            let idx = s + k;
            let slot = idx % PAUSE_STEPS;
            if idx >= PAUSE_STEPS {
                sum -= ring[slot];
            }
            ring[slot] = sq;
            sum += sq;
            if idx + 1 >= PAUSE_STEPS {
                let energy = sum / PAUSE as u64;
                min_energy = min_energy.min(energy);
                energies.push(energy);
            }
        }
        s += take_steps;
    }
    choose_cut(range, energies, min_energy).min(sample_count)
}

fn choose_cut(range: Range<usize>, energies: &[u64], min_energy: u64) -> usize {
    // Background noise makes equal pauses differ a little.
    let threshold = min_energy * 2;
    let last = energies.iter().rposition(|&energy| energy <= threshold);
    last.map_or(range.end, |idx| range.start + idx * STEP) + PAUSE / 2
}

/// Parses RIFF/WAVE chunk headers without reading the `data` payload, returning
/// `(data_offset, sample_count)` for 16 kHz mono 16-bit PCM.
fn parse_wav_header(file: &mut File) -> Option<(u64, usize)> {
    let file_len = file.metadata().ok()?.len();
    if file_len < 12 {
        return None;
    }
    let mut head = [0u8; 12];
    file.read_exact(&mut head).ok()?;
    if &head[..4] != b"RIFF" || &head[8..12] != b"WAVE" {
        return None;
    }
    let (mut at, mut pos, mut supported) = (12u64, 12u64, false);
    let mut hdr = [0u8; 8];
    loop {
        if at.checked_add(8).is_none_or(|end| end > file_len) {
            return None;
        }
        if pos != at {
            file.seek(SeekFrom::Start(at)).ok()?;
        }
        file.read_exact(&mut hdr).ok()?;
        let body = at + 8;
        pos = body;
        let id = &hdr[..4];
        let size = u32::from_le_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]) as u64;
        if id == b"fmt " {
            if body.checked_add(16).is_none_or(|end| end > file_len) {
                return None;
            }
            let mut fmt = [0u8; 16];
            file.read_exact(&mut fmt).ok()?;
            pos = body + 16;
            // 1 is PCM. 0xFFFE is the extensible form of the same thing.
            let format = u16::from_le_bytes([fmt[0], fmt[1]]);
            let channels = u16::from_le_bytes([fmt[2], fmt[3]]);
            let rate = u32::from_le_bytes([fmt[4], fmt[5], fmt[6], fmt[7]]) as usize;
            let bits = u16::from_le_bytes([fmt[14], fmt[15]]);
            supported = matches!(format, 1 | 0xFFFE) && channels == 1 && rate == RATE && bits == 16;
        } else if id == b"data" {
            let end = body.saturating_add(size).min(file_len);
            let samples = usize::try_from((end - body) / 2).ok()?;
            return supported.then_some((body, samples));
        }
        let next = body.checked_add(size)?.checked_add(size % 2)?;
        if next > file_len {
            return None;
        }
        at = next;
    }
}

fn wav_header(sample_count: usize) -> [u8; 44] {
    let size = (sample_count * 2) as u32;
    let mut out = [0u8; 44];
    out[0..4].copy_from_slice(b"RIFF");
    out[4..8].copy_from_slice(&(36 + size).to_le_bytes());
    out[8..12].copy_from_slice(b"WAVE");
    out[12..16].copy_from_slice(b"fmt ");
    out[16..20].copy_from_slice(&16u32.to_le_bytes());
    out[20..22].copy_from_slice(&1u16.to_le_bytes());
    out[22..24].copy_from_slice(&1u16.to_le_bytes());
    out[24..28].copy_from_slice(&(RATE as u32).to_le_bytes());
    out[28..32].copy_from_slice(&(RATE as u32 * 2).to_le_bytes());
    out[32..34].copy_from_slice(&2u16.to_le_bytes());
    out[34..36].copy_from_slice(&16u16.to_le_bytes());
    out[36..40].copy_from_slice(b"data");
    out[40..44].copy_from_slice(&size.to_le_bytes());
    out
}

#[cfg(test)]
pub(crate) fn wav_bytes(samples: &[i16]) -> Vec<u8> {
    let mut out = Vec::with_capacity(44 + samples.len() * 2);
    out.extend_from_slice(&wav_header(samples.len()));
    out.extend(samples.iter().flat_map(|s| s.to_le_bytes()));
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mono_16k_samples(bytes: &[u8]) -> Option<Vec<i16>> {
        if bytes.get(..4)? != b"RIFF" || bytes.get(8..12)? != b"WAVE" {
            return None;
        }
        let u16_at = |at: usize| Some(u16::from_le_bytes(bytes.get(at..at + 2)?.try_into().ok()?));
        let u32_at = |at: usize| Some(u32::from_le_bytes(bytes.get(at..at + 4)?.try_into().ok()?));
        let (mut at, mut supported) = (12, false);
        loop {
            let (id, size, body) = (bytes.get(at..at + 4)?, u32_at(at + 4)? as usize, at + 8);
            if id == b"fmt " {
                supported = matches!(u16_at(body)?, 1 | 0xFFFE)
                    && u16_at(body + 2)? == 1
                    && u32_at(body + 4)? as usize == RATE
                    && u16_at(body + 14)? == 16;
            } else if id == b"data" {
                let data = bytes.get(body..body.saturating_add(size).min(bytes.len()))?;
                return supported.then(|| data.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect());
            }
            at = body.checked_add(size)?.checked_add(size % 2)?;
        }
    }

    fn speech(samples: usize) -> Vec<i16> {
        (0..samples).map(|i| if i % 2 == 0 { 8_000 } else { -8_000 }).collect()
    }

    fn recording(samples: Vec<i16>) -> Recording {
        let sample_count = samples.len();
        let pcm = samples.into_iter().flat_map(i16::to_le_bytes).collect();
        Recording { source: Source::Buffered(pcm), sample_count, dir: std::env::temp_dir() }
    }

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("hewn-windows-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn long_speech_is_cut_in_the_pauses_without_losing_audio() {
        // Each pause is the last one that the window can reach. The first has an earlier rival.
        let first = MAX_WINDOW - 2 * PAUSE;
        let second = first + MIN_WINDOW + PAUSE;
        let mut samples = speech(MAX_WINDOW * 2);
        for pause in [MIN_WINDOW + PAUSE, first, second] {
            samples[pause..pause + PAUSE].fill(0);
        }
        let len = samples.len();
        let windows = recording(samples).windows();
        assert_eq!(windows.len(), 3, "{windows:?}");
        for (window, pause) in windows.iter().zip([first, second]) {
            assert!((pause..pause + PAUSE).contains(&window.end), "{windows:?}");
        }
        assert_eq!((windows[0].start, windows[2].end), (0, len));
        assert!(windows.windows(2).all(|pair| pair[0].end == pair[1].start));
        // Speech without any pause still gets windows that fit.
        assert!(recording(speech(MAX_WINDOW * 10)).windows().iter().all(|w| w.len() <= MAX_WINDOW));
    }

    #[test]
    fn an_overfull_window_makes_the_rest_shorter() {
        let recording = recording(speech(MAX_WINDOW * 3));
        let full = MAX_WINDOW..MAX_WINDOW * 2;
        let shorter = recording.shorter_windows(&full).unwrap();
        assert_eq!((shorter[0].start, shorter.last().unwrap().end), (full.start, MAX_WINDOW * 3));
        assert!(shorter.windows(2).all(|pair| pair[0].end == pair[1].start));
        assert!(shorter.iter().all(|w| w.len() < full.len() && w.len() >= MAX_WINDOW / 4), "{shorter:?}");
        assert_eq!(recording.shorter_windows(&(0..MIN_WINDOW)), None);
    }

    #[test]
    fn only_nearly_silent_windows_are_left_out() {
        assert_eq!(recording(speech(MAX_WINDOW)).windows(), [0..MAX_WINDOW]);
        assert!(!recording(speech(MAX_WINDOW)).is_long());
        assert!(recording(Vec::new()).windows().is_empty());
        let mut trailing_silence = speech(MIN_WINDOW);
        trailing_silence.resize(MAX_WINDOW * 3, 3);
        assert_eq!(recording(trailing_silence).windows().len(), 1);
        // A bump on the desk is far louder than a quiet speaker.
        let mut quiet: Vec<i16> = speech(MAX_WINDOW * 5).iter().map(|s| s / 80).collect();
        quiet[..PAUSE].fill(i16::MAX);
        let kept: usize = recording(quiet).windows().iter().map(|w| w.len()).sum();
        assert_eq!(kept, MAX_WINDOW * 5);
    }

    #[test]
    fn windows_are_private_wav_files_that_are_deleted() {
        let dir = temp_dir("private");
        let wav = dir.join("capture.wav");
        std::fs::write(&wav, wav_bytes(&speech(MAX_WINDOW * 2))).unwrap();
        let recording = Recording::open(&wav).unwrap();
        assert!(recording.is_long());
        let written: Vec<_> = recording.windows().iter().map(|w| recording.write(w).unwrap()).collect();
        let total: usize = written.iter().map(|(_, p)| mono_16k_samples(&std::fs::read(p).unwrap()).unwrap().len()).sum();
        assert_eq!(total, MAX_WINDOW * 2);
        drop(written);
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1, "only the recording is left");
        // Other formats are left to Whisper.
        std::fs::write(&wav, b"RIFF\0\0\0\0WAVEjunk").unwrap();
        assert!(Recording::open(&wav).is_none());
        let mut other_rate = wav_bytes(&speech(MAX_WINDOW * 2));
        other_rate[24..28].copy_from_slice(&48_000u32.to_le_bytes());
        std::fs::write(&wav, other_rate).unwrap();
        assert!(Recording::open(&wav).is_none());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn buffered_and_streaming_match_across_pauses_silence_and_cut_off() {
        let dir = temp_dir("parity");
        let wav = dir.join("capture.wav");
        let mut with_pauses = speech(MAX_WINDOW * 4);
        for pause in [MAX_WINDOW - 2 * PAUSE, MAX_WINDOW * 2 - PAUSE, MAX_WINDOW * 3 - 3 * PAUSE] {
            with_pauses[pause..pause + PAUSE].fill(0);
        }
        let mut trailing_silence = speech(MIN_WINDOW);
        trailing_silence.resize(MAX_WINDOW * 3, 3);
        let mut quiet_bump: Vec<i16> = speech(MAX_WINDOW * 3).iter().map(|s| s / 80).collect();
        quiet_bump[..PAUSE].fill(i16::MAX);

        for (label, samples) in [
            ("empty", Vec::new()),
            ("short", speech(MIN_WINDOW)),
            ("exact_max", speech(MAX_WINDOW)),
            ("pauses", with_pauses),
            ("no_pauses", speech(MAX_WINDOW * 3)),
            ("all_silence", vec![0; MAX_WINDOW * 2]),
            ("trailing_silence", trailing_silence),
            ("quiet_bump", quiet_bump),
        ] {
            std::fs::write(&wav, wav_bytes(&samples)).unwrap();
            let buffered = Recording::open(&wav).unwrap();
            let streaming = Recording::open_streaming(&wav).unwrap();
            assert_eq!(buffered.whole(), streaming.whole(), "{label}");
            assert_eq!(buffered.is_long(), streaming.is_long(), "{label}");
            assert_eq!(buffered.duration(), streaming.duration(), "{label}");
            let bw = buffered.windows();
            let sw = streaming.windows();
            assert_eq!(bw, sw, "{label}");
            for window in &bw {
                let (_bg, bp) = buffered.write(window).unwrap();
                let (_sg, sp) = streaming.write(window).unwrap();
                assert_eq!(std::fs::read(&bp).unwrap(), std::fs::read(&sp).unwrap(), "{label} {window:?}");
            }
            if let Some(first) = bw.first() {
                assert_eq!(buffered.shorter_windows(first), streaming.shorter_windows(first), "{label} shorter");
            }
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn malformed_and_edge_wav_headers_match_reference_parser() {
        let dir = temp_dir("malformed");
        let wav = dir.join("case.wav");
        let valid = wav_bytes(&speech(RATE / 2));
        let mut stereo = valid.clone();
        stereo[22..24].copy_from_slice(&2u16.to_le_bytes());
        let mut bits24 = valid.clone();
        bits24[34..36].copy_from_slice(&24u16.to_le_bytes());
        let mut ext_pcm = valid.clone();
        ext_pcm[20..22].copy_from_slice(&0xFFFEu16.to_le_bytes());
        let mut trunc_data = valid[..200].to_vec();
        trunc_data[40..44].copy_from_slice(&100_000u32.to_le_bytes());
        let mut odd_data = valid[..44 + 101].to_vec();
        odd_data[40..44].copy_from_slice(&101u32.to_le_bytes());
        let mut odd_junk = b"RIFF\0\0\0\0WAVEJUNK\x03\0\0\0abc\0".to_vec();
        odd_junk.extend_from_slice(&valid[12..]);
        let mut huge_chunk = b"RIFF\0\0\0\0WAVEJUNK\xff\xff\xff\xff".to_vec();
        huge_chunk.extend_from_slice(&[0u8; 64]);
        let mut fmt_after_data = b"RIFF\0\0\0\0WAVEdata\x04\0\0\0\x01\0\x02\0".to_vec();
        fmt_after_data.extend_from_slice(&valid[12..36]);
        let mut short_fmt = b"RIFF\0\0\0\0WAVEfmt \x04\0\0\0\x01\0\x01\0".to_vec();
        short_fmt.extend_from_slice(b"data\x04\0\0\0\0\0\x10\0");

        for (label, bytes) in [
            ("empty", Vec::new()),
            ("short_riff", b"RIFF1234WA".to_vec()),
            ("not_riff", b"OggS0123456789abcdef".to_vec()),
            ("not_wave", b"RIFF1234AVI ".to_vec()),
            ("no_chunks", b"RIFF1234WAVE".to_vec()),
            ("stereo", stereo),
            ("bits24", bits24),
            ("ext_pcm", ext_pcm),
            ("trunc_data", trunc_data),
            ("odd_data", odd_data),
            ("odd_junk", odd_junk),
            ("huge_chunk", huge_chunk),
            ("fmt_after_data", fmt_after_data),
            ("short_fmt", short_fmt),
            ("zero_data", wav_bytes(&[])),
            ("junk_after_wave", b"RIFF\0\0\0\0WAVEjunk".to_vec()),
        ] {
            std::fs::write(&wav, &bytes).unwrap();
            let expected = mono_16k_samples(&bytes).map(|s| s.len());
            assert_eq!(Recording::open(&wav).map(|r| r.whole().len()), expected, "{label} open");
            assert_eq!(Recording::open_streaming(&wav).map(|r| r.whole().len()), expected, "{label} stream");
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn open_keeps_snapshot_across_unlink_rename_and_overwrite() {
        let dir = temp_dir("snapshot");
        let original = speech(MAX_WINDOW * 2);
        let replacement = vec![1234i16; MAX_WINDOW * 2];

        for mutation in ["unlink", "rename", "overwrite"] {
            let wav = dir.join(format!("{mutation}.wav"));
            std::fs::write(&wav, wav_bytes(&original)).unwrap();
            let buffered = Recording::open(&wav).unwrap();
            let streaming = Recording::open_streaming(&wav).unwrap();
            let expected_windows = buffered.windows();
            let (_eg, expected_path) = buffered.write(&expected_windows[0]).unwrap();
            let expected_bytes = std::fs::read(&expected_path).unwrap();

            match mutation {
                "unlink" => std::fs::remove_file(&wav).unwrap(),
                "rename" => {
                    let alt = dir.join("alt.wav");
                    std::fs::write(&alt, wav_bytes(&replacement)).unwrap();
                    std::fs::rename(&alt, &wav).unwrap();
                }
                "overwrite" => std::fs::write(&wav, wav_bytes(&replacement)).unwrap(),
                _ => unreachable!(),
            }

            let bw = buffered.windows();
            let (_bg, bp) = buffered.write(&bw[0]).unwrap();
            assert_eq!(bw, expected_windows, "{mutation} buffered windows");
            assert_eq!(std::fs::read(&bp).unwrap(), expected_bytes, "{mutation} buffered bytes");

            if mutation != "overwrite" {
                let sw = streaming.windows();
                let (_sg, sp) = streaming.write(&sw[0]).unwrap();
                assert_eq!(sw, expected_windows, "{mutation} streaming windows");
                assert_eq!(std::fs::read(&sp).unwrap(), expected_bytes, "{mutation} streaming bytes");
            }
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn out_of_bounds_write_is_rejected() {
        let dir = temp_dir("bounds");
        let wav = dir.join("capture.wav");
        std::fs::write(&wav, wav_bytes(&speech(100))).unwrap();
        let buffered = Recording::open(&wav).unwrap();
        let streaming = Recording::open_streaming(&wav).unwrap();
        assert!(buffered.write(&(0..101)).is_err());
        assert!(streaming.write(&(0..101)).is_err());
        assert!(buffered.write(&(50..10)).is_err());
        assert!(streaming.write(&(50..10)).is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn truncation_after_open_streaming_errors_and_cleans_up() {
        let dir = temp_dir("trunc-stream");
        let wav = dir.join("capture.wav");
        let samples = speech(MAX_WINDOW * 2);

        for (label, truncate_before_windows, new_len) in [
            ("before_windows_zero", true, 0u64),
            ("before_windows_partial", true, 44 + (MAX_WINDOW as u64 * 2) + 100),
            ("before_write_zero", false, 0u64),
        ] {
            std::fs::write(&wav, wav_bytes(&samples)).unwrap();
            let streaming = Recording::open_streaming(&wav).unwrap();
            let truncate = || {
                let file = std::fs::OpenOptions::new().write(true).open(&wav).unwrap();
                file.set_len(new_len).unwrap();
            };

            let windows = if truncate_before_windows {
                truncate();
                streaming.windows()
            } else {
                let windows = streaming.windows();
                truncate();
                windows
            };
            assert!(windows.len() >= 2, "{label}: expected windows to be retained, got {windows:?}");

            // Mirror `dictation::write_windows`: collect into Result so any earlier TempGuard drops.
            let result: io::Result<Vec<_>> = windows.iter().map(|w| streaming.write(w)).collect();
            assert!(result.is_err(), "{label}: expected write error after truncation");
            assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1, "{label}: partial window file leaked");
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
