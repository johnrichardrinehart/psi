use crate::ghostty_vt::{
    OscHyperlinkEvent, classify_osc_hyperlink_cached, codepoint_width, scan_sgr_cached,
};
use crate::simd::{scan_ascii_word, scan_no_esc, scan_printable_ascii};

const TAB_WIDTH: usize = 3;
const UNDERLINE_OFF: &[u8] = b"\x1b[24m";
const OSC8_CLOSE_BEL: &[u8] = b"\x1b]8;;\x07";
const OSC8_CLOSE_ST: &[u8] = b"\x1b]8;;\x1b\\";

pub fn cell_width(cp: i64) -> i64 {
    if !(0..=0x10_ffff).contains(&cp) {
        return 1;
    }
    codepoint_width(cp as u32) as i64
}

/// If `text[i..]` starts with an ANSI/CSI/OSC/APC escape sequence, return the
/// byte index immediately after it.
pub fn read_escape(text: &[u8], i: usize) -> Option<usize> {
    if i >= text.len() || text[i] != 0x1b {
        return None;
    }
    if i + 1 >= text.len() {
        return Some(i + 1);
    }
    match text[i + 1] {
        b'[' => {
            let mut j = i + 2;
            while j < text.len() {
                if (0x40..=0x7e).contains(&text[j]) {
                    return Some(j + 1);
                }
                j += 1;
            }
            Some(text.len())
        }
        b']' | b'_' => {
            let mut j = i + 2;
            while j < text.len() {
                if text[j] == 0x07 {
                    return Some(j + 1);
                }
                if text[j] == 0x1b && j + 1 < text.len() && text[j + 1] == b'\\' {
                    return Some(j + 2);
                }
                j += 1;
            }
            Some(text.len())
        }
        _ => Some(i + 2),
    }
}

fn hard_newline_end(text: &[u8], i: usize) -> Option<usize> {
    if i >= text.len() {
        return None;
    }
    match text[i] {
        b'\r' => {
            if i + 1 < text.len() && text[i + 1] == b'\n' {
                Some(i + 2)
            } else {
                Some(i + 1)
            }
        }
        b'\n' => Some(i + 1),
        _ => None,
    }
}

fn decode_utf8_one(text: &[u8], i: usize) -> (u32, usize) {
    let b1 = text[i];
    if b1 < 0x80 {
        return (b1 as u32, i + 1);
    }
    if (0xc2..=0xdf).contains(&b1) && i + 1 < text.len() && (0x80..=0xbf).contains(&text[i + 1]) {
        let cp = (((b1 - 0xc0) as u32) << 6) | ((text[i + 1] - 0x80) as u32);
        return (cp, i + 2);
    }
    if (0xe0..=0xef).contains(&b1)
        && i + 2 < text.len()
        && (0x80..=0xbf).contains(&text[i + 1])
        && (0x80..=0xbf).contains(&text[i + 2])
    {
        let cp = (((b1 - 0xe0) as u32) << 12)
            | (((text[i + 1] - 0x80) as u32) << 6)
            | ((text[i + 2] - 0x80) as u32);
        return (cp, i + 3);
    }
    if (0xf0..=0xf4).contains(&b1)
        && i + 3 < text.len()
        && (0x80..=0xbf).contains(&text[i + 1])
        && (0x80..=0xbf).contains(&text[i + 2])
        && (0x80..=0xbf).contains(&text[i + 3])
    {
        let cp = (((b1 - 0xf0) as u32) << 18)
            | (((text[i + 1] - 0x80) as u32) << 12)
            | (((text[i + 2] - 0x80) as u32) << 6)
            | ((text[i + 3] - 0x80) as u32);
        return (cp, i + 4);
    }
    (b1 as u32, i + 1)
}

fn is_regional_indicator(cp: u32) -> bool {
    (0x1f1e6..=0x1f1ff).contains(&cp)
}

fn is_emoji_modifier(cp: u32) -> bool {
    (0x1f3fb..=0x1f3ff).contains(&cp)
}

fn is_indic_linker(cp: u32) -> bool {
    matches!(
        cp,
        0x094d
            | 0x09cd
            | 0x0acd
            | 0x0b4d
            | 0x0c4d
            | 0x0d4d
            | 0x1039
            | 0x17d2
            | 0x1a60
            | 0x1b44
            | 0x1bab
            | 0xa9c0
            | 0xaaf6
            | 0x10a3f
            | 0x11133
            | 0x113d0
            | 0x1193e
            | 0x11a47
            | 0x11a99
            | 0x11f42
    )
}

fn is_indic_consonant(cp: u32) -> bool {
    if !(0x0915..=0x11f33).contains(&cp) {
        return false;
    }
    matches!(
        cp,
        0x0915..=0x0939
            | 0x0958..=0x095f
            | 0x0978..=0x097f
            | 0x0995..=0x09a8
            | 0x09aa..=0x09b0
            | 0x09b2
            | 0x09b6..=0x09b9
            | 0x09dc..=0x09dd
            | 0x09df
            | 0x09f0..=0x09f1
            | 0x0a95..=0x0aa8
            | 0x0aaa..=0x0ab0
            | 0x0ab2..=0x0ab3
            | 0x0ab5..=0x0ab9
            | 0x0af9
            | 0x0b15..=0x0b28
            | 0x0b2a..=0x0b30
            | 0x0b32..=0x0b33
            | 0x0b35..=0x0b39
            | 0x0b5c..=0x0b5d
            | 0x0b5f
            | 0x0b71
            | 0x0c15..=0x0c28
            | 0x0c2a..=0x0c39
            | 0x0c58..=0x0c5a
            | 0x0d15..=0x0d3a
            | 0x1000..=0x102a
            | 0x103f
            | 0x1050..=0x1055
            | 0x105a..=0x105d
            | 0x1061
            | 0x1065..=0x1066
            | 0x106e..=0x1070
            | 0x1075..=0x1081
            | 0x108e
            | 0x1780..=0x17b3
            | 0x1a20..=0x1a54
            | 0x1b0b..=0x1b0c
            | 0x1b13..=0x1b33
            | 0x1b45..=0x1b4c
            | 0x1b83..=0x1ba0
            | 0x1bae..=0x1baf
            | 0x1bbb..=0x1bbd
            | 0xa989..=0xa98b
            | 0xa98f..=0xa9b2
            | 0xa9e0..=0xa9e4
            | 0xa9e7..=0xa9ef
            | 0xa9fa..=0xa9fe
            | 0xaa60..=0xaa6f
            | 0xaa71..=0xaa73
            | 0xaa7a
            | 0xaa7e..=0xaa7f
            | 0xaae0..=0xaaea
            | 0xabc0..=0xabda
            | 0x10a00
            | 0x10a10..=0x10a13
            | 0x10a15..=0x10a17
            | 0x10a19..=0x10a35
            | 0x11103..=0x11126
            | 0x11144
            | 0x11147
            | 0x11380..=0x11389
            | 0x1138b
            | 0x1138e
            | 0x11390..=0x113b5
            | 0x11900..=0x11906
            | 0x11909
            | 0x1190c..=0x11913
            | 0x11915..=0x11916
            | 0x11918..=0x1192f
            | 0x11a00
            | 0x11a0b..=0x11a32
            | 0x11a50
            | 0x11a5c..=0x11a83
            | 0x11f04..=0x11f10
            | 0x11f12..=0x11f33
    )
}

fn is_control(cp: u32) -> bool {
    cp < 0x20 || (0x7f..=0x9f).contains(&cp)
}

fn text_codepoint_width(cp: u32) -> usize {
    if cp == 0x09 {
        return TAB_WIDTH;
    }
    if cp > 0x10_ffff {
        return 1;
    }
    if is_control(cp) {
        return 0;
    }
    codepoint_width(cp) as usize
}

fn is_zero_width_cluster_modifier(cp: u32) -> bool {
    if cp == 0x200d || cp > 0x10_ffff || is_control(cp) {
        return false;
    }
    is_emoji_modifier(cp) || codepoint_width(cp) == 0
}

/// Advance over the next grapheme cluster starting at `i` (assumed not to be an
/// escape sequence) and return `(next_byte_index, cell_width)`.
///
/// Codepoint widths come from `libghostty-vt`'s Unicode 17 table while cluster
/// boundaries stay locked to `lua/psi/tui_text.lua` so the Lua editor and host
/// rendering helpers agree on every byte offset (including Indic conjunct
/// chains and regional indicator modifier sequences).
fn next_cluster(text: &[u8], i: usize) -> (usize, usize) {
    let b0 = text[i];
    if b0 == b'\t' {
        return (i + 1, TAB_WIDTH);
    }
    if b0 < 0x20 || b0 == 0x7f {
        return (i + 1, 0);
    }
    if b0 < 0x80 && (i + 1 >= text.len() || text[i + 1] < 0x80) {
        return (i + 1, 1);
    }

    let (cp, mut after) = decode_utf8_one(text, i);
    let mut width = text_codepoint_width(cp);
    let cluster_is_indic = is_indic_consonant(cp);
    let mut indic_chain_valid = cluster_is_indic;
    let mut indic_linker_pending = false;

    if is_regional_indicator(cp) {
        width = 2;
        if after < text.len() {
            let (cp2, after2) = decode_utf8_one(text, after);
            if is_regional_indicator(cp2) {
                after = after2;
            }
        }
    }

    let mut cur = after;
    let mut saw_zwj = false;
    while cur < text.len() {
        let (next_cp, next_after) = decode_utf8_one(text, cur);
        if indic_chain_valid && is_indic_linker(next_cp) {
            indic_linker_pending = true;
            cur = next_after;
        } else if next_cp == 0x200c {
            indic_chain_valid = false;
            indic_linker_pending = false;
            saw_zwj = false;
            cur = next_after;
        } else if is_zero_width_cluster_modifier(next_cp) {
            cur = next_after;
        } else if next_cp == 0x200d {
            if !cluster_is_indic {
                saw_zwj = true;
            }
            cur = next_after;
        } else if indic_chain_valid && indic_linker_pending && is_indic_consonant(next_cp) {
            width += text_codepoint_width(next_cp);
            indic_linker_pending = false;
            cur = next_after;
        } else if saw_zwj {
            width = width.max(text_codepoint_width(next_cp)).max(2);
            saw_zwj = false;
            cur = next_after;
        } else {
            break;
        }
    }

    (cur, width)
}

pub fn strip_ansi(text: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(text.len());
    let mut i = 0;
    while i < text.len() {
        let run = scan_no_esc(&text[i..]);
        if run > 0 {
            out.extend_from_slice(&text[i..i + run]);
            i += run;
            if i >= text.len() {
                break;
            }
        }
        if let Some(next_i) = read_escape(text, i) {
            i = next_i;
        } else {
            out.push(text[i]);
            i += 1;
        }
    }
    out
}

pub fn visible_width(text: &[u8]) -> usize {
    let mut i = 0;
    let mut width = 0;
    while i < text.len() {
        let run = scan_printable_ascii(&text[i..]);
        if run > 0 {
            width += run;
            i += run;
            if i >= text.len() {
                break;
            }
        }
        if let Some(next_i) = read_escape(text, i) {
            i = next_i;
        } else {
            let (next_i, w) = next_cluster(text, i);
            width += w;
            i = next_i;
        }
    }
    width
}

pub fn byte_index_for_width(text: &[u8], width: usize, start: usize, finish: usize) -> usize {
    let limit = finish.min(text.len());
    let mut i = start.min(limit);
    if width == 0 {
        return i;
    }
    let mut seen = 0usize;
    while i < limit {
        if let Some(next_i) = read_escape(text, i) {
            i = next_i.min(limit);
        } else {
            let (next_i, w) = next_cluster(&text[..limit], i);
            if seen + w > width {
                return i;
            }
            seen += w;
            i = next_i;
        }
    }
    limit
}

pub fn pad_line(text: &[u8], width: usize) -> Vec<u8> {
    let target = width.max(1);
    let vis = visible_width(text);
    let spaces = target.saturating_sub(vis);
    let mut out = Vec::with_capacity(text.len() + spaces);
    out.extend_from_slice(text);
    out.resize(out.len() + spaces, b' ');
    out
}

struct WrapState {
    lines: Vec<Vec<u8>>,
    line: Vec<u8>,
    word: Vec<u8>,
    active_sgr: Vec<u8>,
    active_hyperlink: Vec<u8>,
    active_hyperlink_bel: bool,
    active_underline: bool,
    line_width: usize,
    word_width: usize,
    pending_space: bool,
    pending_space_width: usize,
    soft_wrapped: bool,
    width: usize,
}

impl WrapState {
    fn new(width: usize) -> Self {
        Self {
            lines: Vec::new(),
            line: Vec::with_capacity(64),
            word: Vec::with_capacity(64),
            active_sgr: Vec::new(),
            active_hyperlink: Vec::new(),
            active_hyperlink_bel: false,
            active_underline: false,
            line_width: 0,
            word_width: 0,
            pending_space: false,
            pending_space_width: 0,
            soft_wrapped: false,
            width: width.max(1),
        }
    }

    fn update_active_escape(&mut self, seq: &[u8]) {
        if seq.len() < 2 || seq[0] != 0x1b {
            return;
        }
        match seq[1] {
            b'[' if *seq.last().unwrap() == b'm' => {
                let scan = scan_sgr_cached(seq);
                if let Some(ul) = scan.underline_change {
                    self.active_underline = ul;
                }
                if scan.saw_reset {
                    self.active_sgr.clear();
                    if scan.saw_non_reset {
                        self.active_sgr.extend_from_slice(seq);
                    }
                } else {
                    self.active_sgr.extend_from_slice(seq);
                }
            }
            b']' => match classify_osc_hyperlink_cached(seq) {
                OscHyperlinkEvent::Start => {
                    self.active_hyperlink.clear();
                    self.active_hyperlink.extend_from_slice(seq);
                    self.active_hyperlink_bel = *seq.last().unwrap() == 0x07;
                }
                OscHyperlinkEvent::End => {
                    self.active_hyperlink.clear();
                    self.active_hyperlink_bel = false;
                }
                OscHyperlinkEvent::Other => {}
            },
            _ => {}
        }
    }

    fn update_active_from_text(&mut self, text: &[u8]) {
        let mut i = 0;
        while i < text.len() {
            if let Some(next_i) = read_escape(text, i) {
                self.update_active_escape(&text[i..next_i]);
                i = next_i;
            } else {
                i += 1;
            }
        }
    }

    fn push_line(&mut self, final_line: bool) {
        if !final_line && !self.line.is_empty() && self.active_underline {
            self.line.extend_from_slice(UNDERLINE_OFF);
        }
        if !final_line && !self.line.is_empty() && !self.active_hyperlink.is_empty() {
            self.line.extend_from_slice(if self.active_hyperlink_bel {
                OSC8_CLOSE_BEL
            } else {
                OSC8_CLOSE_ST
            });
        }
        self.lines.push(std::mem::take(&mut self.line));
        if !final_line && !self.active_sgr.is_empty() {
            self.line.extend_from_slice(&self.active_sgr);
        }
        if !final_line && !self.active_hyperlink.is_empty() {
            self.line.extend_from_slice(&self.active_hyperlink);
        }
    }

    fn append_piece(&mut self, piece: &[u8], piece_width: usize) {
        if piece_width == 0 {
            self.line.extend_from_slice(piece);
            return;
        }
        if self.line_width > 0 && self.line_width + piece_width > self.width {
            self.push_line(false);
            self.line_width = 0;
            self.soft_wrapped = true;
        }
        self.line.extend_from_slice(piece);
        self.line_width += piece_width;
        self.soft_wrapped = false;
    }

    fn flush_word(&mut self) {
        if self.word.is_empty() {
            return;
        }
        if self.pending_space {
            let space_width = self.pending_space_width.max(1);
            if self.line_width == 0 && self.soft_wrapped {
                // Suppress leading whitespace on a soft-wrapped continuation line.
            } else if self.line_width > 0
                && self.line_width + space_width + self.word_width > self.width
            {
                self.push_line(false);
                self.line_width = 0;
                self.soft_wrapped = true;
            } else {
                self.line.resize(self.line.len() + space_width, b' ');
                self.line_width += space_width;
            }
        }
        self.pending_space = false;
        self.pending_space_width = 0;

        let word = std::mem::take(&mut self.word);
        let word_width = self.word_width;
        self.word_width = 0;

        if word_width <= self.width {
            self.append_piece(&word, word_width);
            self.update_active_from_text(&word);
        } else {
            let mut j = 0;
            while j < word.len() {
                if let Some(next_j) = read_escape(&word, j) {
                    self.line.extend_from_slice(&word[j..next_j]);
                    self.update_active_escape(&word[j..next_j]);
                    j = next_j;
                } else {
                    let (next_j, w) = next_cluster(&word, j);
                    self.append_piece(&word[j..next_j], w);
                    j = next_j;
                }
            }
        }
        self.word = word;
        self.word.clear();
    }
}

pub fn wrap_ansi(text: &[u8], width: usize, preserve_whitespace: bool) -> Vec<Vec<u8>> {
    let mut wrap = WrapState::new(width);
    if preserve_whitespace {
        let mut i = 0;
        while i < text.len() {
            if let Some(next_i) = read_escape(text, i) {
                wrap.line.extend_from_slice(&text[i..next_i]);
                wrap.update_active_escape(&text[i..next_i]);
                i = next_i;
            } else if let Some(next_i) = hard_newline_end(text, i) {
                wrap.push_line(false);
                wrap.line_width = 0;
                i = next_i;
            } else {
                let run = scan_printable_ascii(&text[i..]);
                if run > 0 {
                    let mut off = 0;
                    while off < run {
                        if wrap.line_width >= wrap.width {
                            wrap.push_line(false);
                            wrap.line_width = 0;
                            wrap.soft_wrapped = true;
                        }
                        let take = (run - off).min(wrap.width - wrap.line_width);
                        wrap.line.extend_from_slice(&text[i + off..i + off + take]);
                        wrap.line_width += take;
                        wrap.soft_wrapped = false;
                        off += take;
                    }
                    i += run;
                } else {
                    let (next_i, w) = next_cluster(text, i);
                    wrap.append_piece(&text[i..next_i], w);
                    i = next_i;
                }
            }
        }
    } else {
        let mut i = 0;
        while i < text.len() {
            if let Some(next_i) = read_escape(text, i) {
                wrap.word.extend_from_slice(&text[i..next_i]);
                i = next_i;
            } else if let Some(next_i) = hard_newline_end(text, i) {
                wrap.flush_word();
                wrap.push_line(false);
                wrap.line_width = 0;
                wrap.pending_space = false;
                wrap.pending_space_width = 0;
                wrap.soft_wrapped = false;
                i = next_i;
            } else if text[i] == b' ' || text[i] == b'\t' {
                let (next_i, w) = next_cluster(text, i);
                wrap.flush_word();
                wrap.pending_space = true;
                wrap.pending_space_width += w.max(1);
                i = next_i;
            } else {
                let run = scan_ascii_word(&text[i..]);
                if run > 0 {
                    wrap.word.extend_from_slice(&text[i..i + run]);
                    wrap.word_width += run;
                    i += run;
                } else {
                    let (next_i, w) = next_cluster(text, i);
                    wrap.word.extend_from_slice(&text[i..next_i]);
                    wrap.word_width += w;
                    i = next_i;
                }
            }
        }
        wrap.flush_word();
    }

    if !wrap.line.is_empty() || wrap.lines.is_empty() {
        wrap.push_line(true);
    }
    wrap.lines
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wrap_ansi_handles_osc8_and_underline() {
        let lines = wrap_ansi(b"\x1b[48;5;1m\x1b[4mabcdef\x1b[0m", 3, false);
        assert_eq!(lines.len(), 2);
        assert!(lines[0].ends_with(b"\x1b[24m"));
        assert!(lines[1].starts_with(b"\x1b[48;5;1m\x1b[4m"));

        #[cfg(feature = "ghostty-vt")]
        {
            // Curly underline (4:3) properly closes with ESC[24m at wrap boundary!
            let curly = wrap_ansi(b"\x1b[4:3mabcdef\x1b[4:0m", 3, false);
            assert_eq!(curly.len(), 2);
            assert!(curly[0].ends_with(b"\x1b[24m"));
            assert!(curly[1].starts_with(b"\x1b[4:3m"));
        }
    }
}
