//! Integration with Ghostty's `libghostty-vt` C ABI for terminal Unicode cell
//! widths, UAX #29 grapheme segmentation, SGR attribute parsing (including
//! colon subparameters and curly/double/dotted/dashed underlines), and OSC 8
//! hyperlink classification.
//!
//! When built with `--no-default-features` (without `ghostty-vt`), a minimal
//! pure-Rust fallback is compiled so binary size and behavior deltas can be
//! measured directly.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SgrScanResult {
    pub saw_reset: bool,
    pub saw_non_reset: bool,
    pub underline_change: Option<bool>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OscHyperlinkEvent {
    Start,
    End,
    Other,
}

#[cfg(feature = "ghostty-vt")]
mod ffi {
    use std::ffi::{c_char, c_int, c_void};

    pub type GhosttyResult = c_int;
    pub const GHOSTTY_SUCCESS: GhosttyResult = 0;

    pub const GHOSTTY_SGR_ATTR_UNSET: c_int = 0;
    pub const GHOSTTY_SGR_ATTR_UNDERLINE: c_int = 7;
    pub const GHOSTTY_SGR_UNDERLINE_NONE: c_int = 0;

    pub const GHOSTTY_OSC_COMMAND_HYPERLINK_START: c_int = 10;
    pub const GHOSTTY_OSC_COMMAND_HYPERLINK_END: c_int = 11;

    // Verified against libghostty-vt 0.1.0-unstable-2026-08-06 headers:
    // sizeof(GhosttySgrAttribute) == 72, align == 8, offsetof(value) == 8.
    #[repr(C)]
    #[derive(Clone, Copy)]
    pub union GhosttySgrAttributeValue {
        pub underline: c_int,
        pub _padding: [u64; 8],
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct GhosttySgrAttribute {
        pub tag: c_int,
        pub value: GhosttySgrAttributeValue,
    }

    unsafe extern "C" {
        pub fn ghostty_unicode_codepoint_width(cp: u32) -> u8;
        #[allow(dead_code)]
        pub fn ghostty_unicode_grapheme_width(cps: *const u32, len: usize, width: *mut u8)
        -> usize;

        pub fn ghostty_sgr_new(allocator: *const c_void, parser: *mut *mut c_void)
        -> GhosttyResult;
        pub fn ghostty_sgr_free(parser: *mut c_void);
        pub fn ghostty_sgr_set_params(
            parser: *mut c_void,
            params: *const u16,
            separators: *const c_char,
            len: usize,
        ) -> GhosttyResult;
        pub fn ghostty_sgr_next(parser: *mut c_void, attr: *mut GhosttySgrAttribute) -> bool;

        pub fn ghostty_osc_new(allocator: *const c_void, parser: *mut *mut c_void)
        -> GhosttyResult;
        pub fn ghostty_osc_free(parser: *mut c_void);
        pub fn ghostty_osc_reset(parser: *mut c_void);
        pub fn ghostty_osc_next(parser: *mut c_void, byte: u8);
        pub fn ghostty_osc_end(parser: *mut c_void, terminator: u8) -> *mut c_void;
        pub fn ghostty_osc_command_type(command: *mut c_void) -> c_int;
    }
}

#[cfg(feature = "ghostty-vt")]
pub fn codepoint_width(cp: u32) -> u8 {
    unsafe { ffi::ghostty_unicode_codepoint_width(cp) }
}

#[cfg(feature = "ghostty-vt")]
#[allow(dead_code)]
pub fn grapheme_width(cps: &[u32]) -> (usize, u8) {
    if cps.is_empty() {
        return (0, 0);
    }
    let mut width = 0u8;
    let consumed =
        unsafe { ffi::ghostty_unicode_grapheme_width(cps.as_ptr(), cps.len(), &mut width) };
    (consumed.max(1), width)
}

#[cfg(feature = "ghostty-vt")]
pub struct VtParsers {
    sgr: *mut std::ffi::c_void,
    osc: *mut std::ffi::c_void,
}

#[cfg(feature = "ghostty-vt")]
impl VtParsers {
    pub fn new() -> Self {
        let mut sgr = std::ptr::null_mut();
        let mut osc = std::ptr::null_mut();
        unsafe {
            let _ = ffi::ghostty_sgr_new(std::ptr::null(), &mut sgr);
            let _ = ffi::ghostty_osc_new(std::ptr::null(), &mut osc);
        }
        Self { sgr, osc }
    }

    /// Parse an SGR sequence `ESC [ ... m` using Ghostty's SGR state machine.
    /// Supports both semicolon (`;`) and colon (`:`) subparameter separators,
    /// curly/double/dotted/dashed underlines (`4:1`..`4:5`, `4:0`), and RGB
    /// color payloads without false underline detection.
    pub fn scan_sgr(&mut self, seq: &[u8]) -> SgrScanResult {
        let mut result = SgrScanResult {
            saw_reset: false,
            saw_non_reset: false,
            underline_change: None,
        };
        if seq.len() < 3 || seq[0] != 0x1b || seq[1] != b'[' || *seq.last().unwrap() != b'm' {
            return result;
        }
        let body = &seq[2..seq.len() - 1];
        if body.is_empty() {
            result.saw_reset = true;
            result.underline_change = Some(false);
            return result;
        }
        if self.sgr.is_null() {
            return fallback::scan_sgr_bytes(seq);
        }

        // Tokenize numeric parameters and separators (`;` or `:`) on the stack
        // for common sequences (<= 32 params) to avoid per-escape heap allocs.
        let mut params_buf = [0u16; 32];
        let mut seps_buf = [0 as std::ffi::c_char; 32];
        let mut params_vec: Vec<u16> = Vec::new();
        let mut seps_vec: Vec<std::ffi::c_char> = Vec::new();
        let mut count = 0usize;
        let mut cur: u32 = 0;

        let mut push_param = |p: u16, s: std::ffi::c_char| {
            if params_vec.is_empty() && count < params_buf.len() {
                params_buf[count] = p;
                seps_buf[count] = s;
                count += 1;
            } else {
                if params_vec.is_empty() {
                    params_vec.extend_from_slice(&params_buf[..count]);
                    seps_vec.extend_from_slice(&seps_buf[..count]);
                }
                params_vec.push(p);
                seps_vec.push(s);
            }
        };

        for &b in body {
            match b {
                b'0'..=b'9' => {
                    cur = cur.saturating_mul(10).saturating_add((b - b'0') as u32);
                }
                b';' | b':' => {
                    push_param(cur.min(u16::MAX as u32) as u16, b as std::ffi::c_char);
                    cur = 0;
                }
                _ => {
                    // Private/unknown prefix byte in SGR sequence; ignore cleanly.
                    return result;
                }
            }
        }
        push_param(cur.min(u16::MAX as u32) as u16, b';' as std::ffi::c_char);

        let (params_ptr, seps_ptr, params_len) = if params_vec.is_empty() {
            (params_buf.as_ptr(), seps_buf.as_ptr(), count)
        } else {
            (params_vec.as_ptr(), seps_vec.as_ptr(), params_vec.len())
        };

        let rc = unsafe { ffi::ghostty_sgr_set_params(self.sgr, params_ptr, seps_ptr, params_len) };
        if rc != ffi::GHOSTTY_SUCCESS {
            return fallback::scan_sgr_bytes(seq);
        }

        let mut attr = ffi::GhosttySgrAttribute {
            tag: 0,
            value: ffi::GhosttySgrAttributeValue { _padding: [0; 8] },
        };
        while unsafe { ffi::ghostty_sgr_next(self.sgr, &mut attr) } {
            if attr.tag == ffi::GHOSTTY_SGR_ATTR_UNSET {
                result.saw_reset = true;
                result.saw_non_reset = false;
                result.underline_change = Some(false);
            } else {
                result.saw_non_reset = true;
                if attr.tag == ffi::GHOSTTY_SGR_ATTR_UNDERLINE {
                    let style = unsafe { attr.value.underline };
                    result.underline_change = Some(style != ffi::GHOSTTY_SGR_UNDERLINE_NONE);
                }
            }
        }
        result
    }

    /// Classify an OSC sequence (`ESC ] ... BEL` or `ESC ] ... ESC \`) using
    /// Ghostty's streaming OSC parser.
    pub fn classify_osc_hyperlink(&mut self, seq: &[u8]) -> OscHyperlinkEvent {
        if seq.len() < 4 || seq[0] != 0x1b || seq[1] != b']' {
            return OscHyperlinkEvent::Other;
        }
        let (payload, terminator) = if *seq.last().unwrap() == 0x07 {
            (&seq[2..seq.len() - 1], 0x07u8)
        } else if seq.len() >= 5 && seq[seq.len() - 2] == 0x1b && seq[seq.len() - 1] == b'\\' {
            (&seq[2..seq.len() - 2], b'\\')
        } else {
            return OscHyperlinkEvent::Other;
        };

        if self.osc.is_null() {
            return fallback::classify_osc_bytes(seq);
        }

        unsafe {
            ffi::ghostty_osc_reset(self.osc);
            for &b in payload {
                ffi::ghostty_osc_next(self.osc, b);
            }
            let cmd = ffi::ghostty_osc_end(self.osc, terminator);
            match ffi::ghostty_osc_command_type(cmd) {
                ffi::GHOSTTY_OSC_COMMAND_HYPERLINK_START => OscHyperlinkEvent::Start,
                ffi::GHOSTTY_OSC_COMMAND_HYPERLINK_END => OscHyperlinkEvent::End,
                _ => OscHyperlinkEvent::Other,
            }
        }
    }
}

#[cfg(feature = "ghostty-vt")]
impl Drop for VtParsers {
    fn drop(&mut self) {
        unsafe {
            if !self.sgr.is_null() {
                ffi::ghostty_sgr_free(self.sgr);
            }
            if !self.osc.is_null() {
                ffi::ghostty_osc_free(self.osc);
            }
        }
    }
}

#[cfg(feature = "ghostty-vt")]
thread_local! {
    static THREAD_VT: std::cell::RefCell<VtParsers> = std::cell::RefCell::new(VtParsers::new());
}

pub fn scan_sgr_cached(seq: &[u8]) -> SgrScanResult {
    #[cfg(feature = "ghostty-vt")]
    {
        THREAD_VT.with(|vt| vt.borrow_mut().scan_sgr(seq))
    }
    #[cfg(not(feature = "ghostty-vt"))]
    {
        fallback::scan_sgr_bytes(seq)
    }
}

pub fn classify_osc_hyperlink_cached(seq: &[u8]) -> OscHyperlinkEvent {
    #[cfg(feature = "ghostty-vt")]
    {
        THREAD_VT.with(|vt| vt.borrow_mut().classify_osc_hyperlink(seq))
    }
    #[cfg(not(feature = "ghostty-vt"))]
    {
        fallback::classify_osc_bytes(seq)
    }
}

mod fallback {
    use super::{OscHyperlinkEvent, SgrScanResult};

    pub fn scan_sgr_bytes(seq: &[u8]) -> SgrScanResult {
        let mut res = SgrScanResult {
            saw_reset: false,
            saw_non_reset: false,
            underline_change: None,
        };
        if seq.len() < 3 || seq[0] != 0x1b || seq[1] != b'[' || *seq.last().unwrap() != b'm' {
            return res;
        }
        let body = &seq[2..seq.len() - 1];
        if body.is_empty() {
            res.saw_reset = true;
            res.underline_change = Some(false);
            return res;
        }
        let mut nums = Vec::new();
        let mut cur = 0u32;
        let mut saw = false;
        for &b in body {
            if b.is_ascii_digit() {
                cur = cur.saturating_mul(10) + (b - b'0') as u32;
                saw = true;
            } else if b == b';' {
                nums.push(if saw { cur } else { 0 });
                cur = 0;
                saw = false;
            }
        }
        nums.push(if saw { cur } else { 0 });

        let mut i = 0;
        while i < nums.len() {
            match nums[i] {
                0 => {
                    res.saw_reset = true;
                    res.saw_non_reset = false;
                    res.underline_change = Some(false);
                }
                4 => {
                    res.saw_non_reset = true;
                    res.underline_change = Some(true);
                }
                24 => {
                    res.saw_non_reset = true;
                    res.underline_change = Some(false);
                }
                38 | 48 | 58 => {
                    res.saw_non_reset = true;
                    if let Some(&mode) = nums.get(i + 1) {
                        if mode == 5 {
                            i += 2;
                        } else if mode == 2 {
                            i += 4;
                        }
                    }
                }
                _ => {
                    res.saw_non_reset = true;
                }
            }
            i += 1;
        }
        res
    }

    pub fn classify_osc_bytes(seq: &[u8]) -> OscHyperlinkEvent {
        if seq.len() < 5 || seq[0] != 0x1b || seq[1] != b']' || seq[2] != b'8' || seq[3] != b';' {
            return OscHyperlinkEvent::Other;
        }
        let Some(second_semi) = seq[4..].iter().position(|&b| b == b';') else {
            return OscHyperlinkEvent::Other;
        };
        let uri_start = 4 + second_semi + 1;
        let uri_end = if *seq.last().unwrap() == 0x07 {
            seq.len() - 1
        } else if seq.len() >= 2 && seq[seq.len() - 2] == 0x1b && seq[seq.len() - 1] == b'\\' {
            seq.len() - 2
        } else {
            return OscHyperlinkEvent::Other;
        };
        if uri_end <= uri_start {
            OscHyperlinkEvent::End
        } else {
            OscHyperlinkEvent::Start
        }
    }

    #[cfg(not(feature = "ghostty-vt"))]
    pub fn codepoint_width(cp: u32) -> u8 {
        if cp < 0x20 || (0x7f..=0x9f).contains(&cp) {
            return 0;
        }
        if matches!(
            cp,
            0x0300..=0x036f
                | 0x0483..=0x0489
                | 0x0591..=0x05bd
                | 0x05bf
                | 0x05c1..=0x05c2
                | 0x05c4..=0x05c5
                | 0x05c7
                | 0x0610..=0x061a
                | 0x064b..=0x065f
                | 0x0670
                | 0x0730..=0x074a
                | 0x07a6..=0x07b0
                | 0x094d
                | 0x200b..=0x200f
                | 0x20d0..=0x20ff
                | 0xfe00..=0xfe0f
                | 0xfe20..=0xfe2f
                | 0xe0100..=0xe01ef
        ) {
            return 0;
        }
        if matches!(
            cp,
            0x1100..=0x115f
                | 0x2e80..=0x303e
                | 0x3040..=0xa4cf
                | 0xac00..=0xd7a3
                | 0xf900..=0xfaff
                | 0xfe10..=0xfe19
                | 0xfe30..=0xfe6f
                | 0xff00..=0xff60
                | 0xffe0..=0xffe6
                | 0x17000..=0x18aff
                | 0x1f1e6..=0x1f1ff
                | 0x1f300..=0x1faff
                | 0x20000..=0x3fffd
        ) {
            return 2;
        }
        1
    }

    #[cfg(not(feature = "ghostty-vt"))]
    #[allow(dead_code)]
    pub fn grapheme_width(cps: &[u32]) -> (usize, u8) {
        if cps.is_empty() {
            return (0, 0);
        }
        let mut width = codepoint_width(cps[0]);
        let mut i = 1usize;
        if (0x1f1e6..=0x1f1ff).contains(&cps[0])
            && i < cps.len()
            && (0x1f1e6..=0x1f1ff).contains(&cps[i])
        {
            width = 2;
            i += 1;
        }
        let mut saw_zwj = false;
        while i < cps.len() {
            let next = cps[i];
            if next == 0x200d {
                saw_zwj = true;
                i += 1;
            } else if (0x1f3fb..=0x1f3ff).contains(&next) || codepoint_width(next) == 0 {
                i += 1;
            } else if saw_zwj {
                width = width.max(codepoint_width(next)).max(2);
                saw_zwj = false;
                i += 1;
            } else {
                break;
            }
        }
        (i, width)
    }
}

#[cfg(not(feature = "ghostty-vt"))]
pub fn codepoint_width(cp: u32) -> u8 {
    fallback::codepoint_width(cp)
}

#[cfg(not(feature = "ghostty-vt"))]
#[allow(dead_code)]
pub fn grapheme_width(cps: &[u32]) -> (usize, u8) {
    fallback::grapheme_width(cps)
}

#[cfg(not(feature = "ghostty-vt"))]
#[allow(dead_code)]
pub struct VtParsers;

#[cfg(not(feature = "ghostty-vt"))]
#[allow(dead_code)]
impl VtParsers {
    pub fn new() -> Self {
        Self
    }

    pub fn scan_sgr(&mut self, seq: &[u8]) -> SgrScanResult {
        fallback::scan_sgr_bytes(seq)
    }

    pub fn classify_osc_hyperlink(&mut self, seq: &[u8]) -> OscHyperlinkEvent {
        fallback::classify_osc_bytes(seq)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unicode17_codepoint_and_grapheme_widths() {
        assert_eq!(codepoint_width(0x41), 1);
        assert_eq!(codepoint_width(0x4E2D), 2);
        assert_eq!(codepoint_width(0x1F600), 2);
        assert_eq!(codepoint_width(0x0301), 0);
        assert_eq!(codepoint_width(0x200D), 0);
        assert_eq!(codepoint_width(0x17000), 2);
        assert_eq!(codepoint_width(0x065F), 0);
        assert_eq!(codepoint_width(0x303F), 1);

        let family: Vec<u32> = "👨‍👩‍👧‍👦".chars().map(|c| c as u32).collect();
        assert_eq!(grapheme_width(&family), (family.len(), 2));

        let flag: Vec<u32> = "🇺🇸".chars().map(|c| c as u32).collect();
        assert_eq!(grapheme_width(&flag), (2, 2));
    }

    #[test]
    fn sgr_and_osc_parsers_handle_standard_and_colon_sequences() {
        let mut vt = VtParsers::new();

        // Standard underline on/off.
        assert_eq!(vt.scan_sgr(b"\x1b[4m").underline_change, Some(true));
        assert_eq!(vt.scan_sgr(b"\x1b[24m").underline_change, Some(false));
        assert!(vt.scan_sgr(b"\x1b[0m").saw_reset);
        assert!(vt.scan_sgr(b"\x1b[m").saw_reset);

        // RGB color payload with `4` in green channel must NOT imply underline.
        assert_eq!(vt.scan_sgr(b"\x1b[38;2;1;4;5m").underline_change, None);

        // Colon subparameters (requires ghostty-vt for full fidelity).
        #[cfg(feature = "ghostty-vt")]
        {
            // Curly underline 4:3 turns underline on; 4:0 turns it off.
            assert_eq!(vt.scan_sgr(b"\x1b[4:3m").underline_change, Some(true));
            assert_eq!(vt.scan_sgr(b"\x1b[4:0m").underline_change, Some(false));
            // Colon RGB color must not imply underline.
            assert_eq!(vt.scan_sgr(b"\x1b[38:2::1:4:5m").underline_change, None);
            // Combined reset + underline sets underline active after reset.
            let combined = vt.scan_sgr(b"\x1b[0;4m");
            assert!(combined.saw_reset);
            assert!(combined.saw_non_reset);
            assert_eq!(combined.underline_change, Some(true));
        }

        // OSC 8 hyperlink classification (BEL and ST terminators).
        assert_eq!(
            vt.classify_osc_hyperlink(b"\x1b]8;;https://example.com\x07"),
            OscHyperlinkEvent::Start
        );
        assert_eq!(
            vt.classify_osc_hyperlink(b"\x1b]8;;\x07"),
            OscHyperlinkEvent::End
        );
        assert_eq!(
            vt.classify_osc_hyperlink(b"\x1b]8;id=foo;https://example.com\x1b\\"),
            OscHyperlinkEvent::Start
        );
        assert_eq!(
            vt.classify_osc_hyperlink(b"\x1b]8;;\x1b\\"),
            OscHyperlinkEvent::End
        );
        assert_eq!(
            vt.classify_osc_hyperlink(b"\x1b]0;window title\x07"),
            OscHyperlinkEvent::Other
        );
    }
}
