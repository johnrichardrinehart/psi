//! 128-bit ARMv8 NEON SIMD scanning kernels for hot host byte-scanning loops
//! (Cortex-A53 `asimd`, zero crypto extensions), with clean scalar/libc
//! fallbacks on other architectures.

/// Length of leading printable ASCII (`0x20..=0x7e`) bytes safe to treat as
/// width-1 terminal cells. If the run ends right before a non-ASCII byte
/// (`>= 0x80`), steps back by 1 so any trailing UTF-8 combining mark stays
/// attached to its ASCII base character.
#[inline]
pub fn scan_printable_ascii(bytes: &[u8]) -> usize {
    let mut i = 0;
    let len = bytes.len();

    #[cfg(target_arch = "aarch64")]
    unsafe {
        use std::arch::aarch64::*;
        let lo = vdupq_n_u8(0x20);
        let hi = vdupq_n_u8(0x7e);
        let ptr = bytes.as_ptr();
        while i + 16 <= len {
            let v = vld1q_u8(ptr.add(i));
            let bad = vorrq_u8(vcltq_u8(v, lo), vcgtq_u8(v, hi));
            if vmaxvq_u8(bad) != 0 {
                break;
            }
            i += 16;
        }
    }

    while i < len {
        let b = bytes[i];
        if !(0x20..=0x7e).contains(&b) {
            break;
        }
        i += 1;
    }

    if i > 0 && i < len && bytes[i] >= 0x80 {
        i -= 1;
    }
    i
}

/// Length of leading printable non-space ASCII (`0x21..=0x7e`) word bytes safe
/// to append directly during word wrapping. Steps back by 1 before any
/// non-ASCII byte so combining marks remain attached to their base character.
#[inline]
pub fn scan_ascii_word(bytes: &[u8]) -> usize {
    let mut i = 0;
    let len = bytes.len();

    #[cfg(target_arch = "aarch64")]
    unsafe {
        use std::arch::aarch64::*;
        let lo = vdupq_n_u8(0x21);
        let hi = vdupq_n_u8(0x7e);
        let ptr = bytes.as_ptr();
        while i + 16 <= len {
            let v = vld1q_u8(ptr.add(i));
            let bad = vorrq_u8(vcltq_u8(v, lo), vcgtq_u8(v, hi));
            if vmaxvq_u8(bad) != 0 {
                break;
            }
            i += 16;
        }
    }

    while i < len {
        let b = bytes[i];
        if !(0x21..=0x7e).contains(&b) {
            break;
        }
        i += 1;
    }

    if i > 0 && i < len && bytes[i] >= 0x80 {
        i -= 1;
    }
    i
}

/// Byte offset of the first ESC (`0x1b`) byte, or `bytes.len()` if none.
#[inline]
pub fn scan_no_esc(bytes: &[u8]) -> usize {
    #[cfg(target_arch = "aarch64")]
    {
        let mut i = 0;
        let len = bytes.len();
        unsafe {
            use std::arch::aarch64::*;
            let esc = vdupq_n_u8(0x1b);
            let ptr = bytes.as_ptr();
            while i + 16 <= len {
                let v = vld1q_u8(ptr.add(i));
                if vmaxvq_u8(vceqq_u8(v, esc)) != 0 {
                    break;
                }
                i += 16;
            }
        }
        while i < len && bytes[i] != 0x1b {
            i += 1;
        }
        i
    }

    #[cfg(not(target_arch = "aarch64"))]
    {
        let len = bytes.len();
        if len < 32 {
            let mut i = 0;
            while i < len && bytes[i] != 0x1b {
                i += 1;
            }
            return i;
        }
        let ptr = unsafe {
            libc::memchr(
                bytes.as_ptr() as *const libc::c_void,
                0x1b as libc::c_int,
                len,
            )
        };
        if ptr.is_null() {
            len
        } else {
            (ptr as usize) - (bytes.as_ptr() as usize)
        }
    }
}

/// Byte offset of the first byte requiring JSON string escaping (`< 0x20`,
/// `'"'`, or `'\\'`), or `bytes.len()` if none.
#[inline]
pub fn scan_json_unescaped(bytes: &[u8]) -> usize {
    let mut i = 0;
    let len = bytes.len();

    #[cfg(target_arch = "aarch64")]
    unsafe {
        use std::arch::aarch64::*;
        let ctrl = vdupq_n_u8(0x20);
        let quote = vdupq_n_u8(b'"');
        let slash = vdupq_n_u8(b'\\');
        let ptr = bytes.as_ptr();
        while i + 16 <= len {
            let v = vld1q_u8(ptr.add(i));
            let hit = vorrq_u8(
                vorrq_u8(vcltq_u8(v, ctrl), vceqq_u8(v, quote)),
                vceqq_u8(v, slash),
            );
            if vmaxvq_u8(hit) != 0 {
                break;
            }
            i += 16;
        }
    }

    while i < len {
        let b = bytes[i];
        if b < 0x20 || b == b'"' || b == b'\\' {
            break;
        }
        i += 1;
    }
    i
}

/// Scan a JSON string payload until the first byte `< 0x20`, `'"'`, or `'\\'`.
/// Returns `(offset, all_ascii)` where `all_ascii` is true iff every byte in
/// `bytes[..offset]` is `< 0x80` (so UTF-8 validation can be skipped safely).
#[inline]
pub fn scan_json_string_fast(bytes: &[u8]) -> (usize, bool) {
    let mut i = 0;
    let len = bytes.len();
    let mut non_ascii_acc: u8 = 0;

    #[cfg(target_arch = "aarch64")]
    unsafe {
        use std::arch::aarch64::*;
        let ctrl = vdupq_n_u8(0x20);
        let quote = vdupq_n_u8(b'"');
        let slash = vdupq_n_u8(b'\\');
        let high = vdupq_n_u8(0x80);
        let mut high_acc = vdupq_n_u8(0);
        let ptr = bytes.as_ptr();
        while i + 16 <= len {
            let v = vld1q_u8(ptr.add(i));
            let hit = vorrq_u8(
                vorrq_u8(vcltq_u8(v, ctrl), vceqq_u8(v, quote)),
                vceqq_u8(v, slash),
            );
            if vmaxvq_u8(hit) != 0 {
                break;
            }
            high_acc = vorrq_u8(high_acc, vcgeq_u8(v, high));
            i += 16;
        }
        non_ascii_acc |= vmaxvq_u8(high_acc);
    }

    while i < len {
        let b = bytes[i];
        if b < 0x20 || b == b'"' || b == b'\\' {
            break;
        }
        non_ascii_acc |= b & 0x80;
        i += 1;
    }
    (i, non_ascii_acc == 0)
}

/// Index of the first `'\n'` byte in `bytes`, or `None`.
#[inline]
pub fn find_newline(bytes: &[u8]) -> Option<usize> {
    #[cfg(target_arch = "aarch64")]
    {
        let mut i = 0;
        let len = bytes.len();
        unsafe {
            use std::arch::aarch64::*;
            let nl = vdupq_n_u8(b'\n');
            let ptr = bytes.as_ptr();
            while i + 16 <= len {
                let v = vld1q_u8(ptr.add(i));
                if vmaxvq_u8(vceqq_u8(v, nl)) != 0 {
                    break;
                }
                i += 16;
            }
        }
        while i < len {
            if bytes[i] == b'\n' {
                return Some(i);
            }
            i += 1;
        }
        None
    }

    #[cfg(not(target_arch = "aarch64"))]
    {
        if bytes.is_empty() {
            return None;
        }
        let ptr = unsafe {
            libc::memchr(
                bytes.as_ptr() as *const libc::c_void,
                b'\n' as libc::c_int,
                bytes.len(),
            )
        };
        if ptr.is_null() {
            None
        } else {
            Some((ptr as usize) - (bytes.as_ptr() as usize))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn printable_ascii_respects_combining_mark_boundary() {
        assert_eq!(scan_printable_ascii(b"0123456789abcdef"), 16);
        assert_eq!(scan_printable_ascii(b"0123456789abcdef\xcc\x81"), 15);
        assert_eq!(scan_printable_ascii(b"a\xcc\x81"), 0);
        assert_eq!(scan_printable_ascii(b"hello world\x1b[0m"), 11);
        assert_eq!(scan_ascii_word(b"0123456789abcdef world"), 16);
        assert_eq!(scan_ascii_word(b"0123456789abcdef\xcc\x81"), 15);
    }

    #[test]
    fn esc_json_and_newline_scanners_match_boundaries() {
        assert_eq!(scan_no_esc(b"0123456789abcdef\x1b[31m"), 16);
        assert_eq!(scan_no_esc(b"0123456789abcdefg"), 17);

        assert_eq!(scan_json_unescaped(b"0123456789abcdef\"rest"), 16);
        assert_eq!(scan_json_unescaped(b"0123456789abcdef\\n"), 16);
        assert_eq!(scan_json_unescaped(b"0123456789abcdef\n"), 16);

        assert_eq!(scan_json_string_fast(b"0123456789abcdef\"x"), (16, true));
        assert_eq!(
            scan_json_string_fast("0123456789abcdef日本語\"".as_bytes()),
            (25, false)
        );

        assert_eq!(find_newline(b"0123456789abcdef\nnext"), Some(16));
        assert_eq!(find_newline(b"0123456789abcdefg"), None);
    }
}
