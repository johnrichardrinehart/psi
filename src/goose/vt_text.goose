namespace vt_text;

import std;

let ESC:         u8  = 0x1b;
let BEL:         u8  = 0x07;
let TAB:         u8  = 0x09;
let SPACE:       u8  = 0x20;
let UNICODE_MAX: u32 = 0x10ffff;

struct SgrEffect {
    resets:           bool,
    sets_underline:   bool,
    clears_underline: bool,
}

extern fn psi_vt_codepoint_width(cp: u32) -> i32;
extern fn psi_vt_paste_is_safe(data: const u8[:]) -> bool;
extern fn psi_vt_sgr_analyze(seq: const u8[:], out: SgrEffect&) -> bool;
extern fn psi_vt_osc8_analyze(seq: const u8[:]) -> i32;
extern fn psi_lua_push_table_line(L: u64, table_idx: i32, row_idx: i64, data: const u8[:]);

var scratch_out: u8[>..];
var wrap_line:   u8[>..];
var wrap_word:   u8[>..];
var wrap_sgr:    u8[>..];
var wrap_link:   u8[>..];

fn cell_width(cp: i64) -> i32 {
    if cp < 0 || cp > UNICODE_MAX {
        return 1;
    }
    return psi_vt_codepoint_width(cp as! u32);
}

fn paste_is_safe(data: const u8[:]) -> bool {
    if data.len == 0 {
        return true;
    }
    return psi_vt_paste_is_safe(data);
}

fn is_control(cp: u32) -> bool {
    return cp < 0x20 || (cp >= 0x7f && cp <= 0x9f);
}

fn codepoint_width(cp: u32) -> i32 {
    if cp == 0x09 {
        return 3;
    }
    if cp > UNICODE_MAX {
        return 1;
    }
    if is_control(cp) {
        return 0;
    }
    let w = psi_vt_codepoint_width(cp);
    if w <= 0 {
        return 0;
    }
    if w >= 2 {
        return 2;
    }
    return 1;
}

fn is_regional_indicator(cp: u32) -> bool {
    return cp >= 0x1f1e6 && cp <= 0x1f1ff;
}

fn is_emoji_modifier(cp: u32) -> bool {
    return cp >= 0x1f3fb && cp <= 0x1f3ff;
}

fn is_indic_linker(cp: u32) -> bool {
    return cp == 0x094d || cp == 0x09cd || cp == 0x0acd || cp == 0x0b4d ||
        cp == 0x0c4d || cp == 0x0d4d || cp == 0x1039 || cp == 0x17d2 ||
        cp == 0x1a60 || cp == 0x1b44 || cp == 0x1bab || cp == 0xa9c0 ||
        cp == 0xaaf6 || cp == 0x10a3f || cp == 0x11133 || cp == 0x113d0 ||
        cp == 0x1193e || cp == 0x11a47 || cp == 0x11a99 || cp == 0x11f42;
}

fn is_indic_consonant(cp: u32) -> bool {
    if cp < 0x0915 || cp > 0x11f33 {
        return false;
    }
    return (cp >= 0x0915 && cp <= 0x0939) ||
        (cp >= 0x0958 && cp <= 0x095f) ||
        (cp >= 0x0978 && cp <= 0x097f) ||
        (cp >= 0x0995 && cp <= 0x09a8) ||
        (cp >= 0x09aa && cp <= 0x09b0) ||
        cp == 0x09b2 ||
        (cp >= 0x09b6 && cp <= 0x09b9) ||
        (cp >= 0x09dc && cp <= 0x09dd) ||
        cp == 0x09df ||
        (cp >= 0x09f0 && cp <= 0x09f1) ||
        (cp >= 0x0a95 && cp <= 0x0aa8) ||
        (cp >= 0x0aaa && cp <= 0x0ab0) ||
        (cp >= 0x0ab2 && cp <= 0x0ab3) ||
        (cp >= 0x0ab5 && cp <= 0x0ab9) ||
        cp == 0x0af9 ||
        (cp >= 0x0b15 && cp <= 0x0b28) ||
        (cp >= 0x0b2a && cp <= 0x0b30) ||
        (cp >= 0x0b32 && cp <= 0x0b33) ||
        (cp >= 0x0b35 && cp <= 0x0b39) ||
        (cp >= 0x0b5c && cp <= 0x0b5d) ||
        cp == 0x0b5f ||
        cp == 0x0b71 ||
        (cp >= 0x0c15 && cp <= 0x0c28) ||
        (cp >= 0x0c2a && cp <= 0x0c39) ||
        (cp >= 0x0c58 && cp <= 0x0c5a) ||
        (cp >= 0x0d15 && cp <= 0x0d3a) ||
        (cp >= 0x1000 && cp <= 0x102a) ||
        cp == 0x103f ||
        (cp >= 0x1050 && cp <= 0x1055) ||
        (cp >= 0x105a && cp <= 0x105d) ||
        cp == 0x1061 ||
        (cp >= 0x1065 && cp <= 0x1066) ||
        (cp >= 0x106e && cp <= 0x1070) ||
        (cp >= 0x1075 && cp <= 0x1081) ||
        cp == 0x108e ||
        (cp >= 0x1780 && cp <= 0x17b3) ||
        (cp >= 0x1a20 && cp <= 0x1a54) ||
        (cp >= 0x1b0b && cp <= 0x1b0c) ||
        (cp >= 0x1b13 && cp <= 0x1b33) ||
        (cp >= 0x1b45 && cp <= 0x1b4c) ||
        (cp >= 0x1b83 && cp <= 0x1ba0) ||
        (cp >= 0x1bae && cp <= 0x1baf) ||
        (cp >= 0x1bbb && cp <= 0x1bbd) ||
        (cp >= 0xa989 && cp <= 0xa98b) ||
        (cp >= 0xa98f && cp <= 0xa9b2) ||
        (cp >= 0xa9e0 && cp <= 0xa9e4) ||
        (cp >= 0xa9e7 && cp <= 0xa9ef) ||
        (cp >= 0xa9fa && cp <= 0xa9fe) ||
        (cp >= 0xaa60 && cp <= 0xaa6f) ||
        (cp >= 0xaa71 && cp <= 0xaa73) ||
        cp == 0xaa7a ||
        (cp >= 0xaa7e && cp <= 0xaa7f) ||
        (cp >= 0xaae0 && cp <= 0xaaea) ||
        (cp >= 0xabc0 && cp <= 0xabda) ||
        cp == 0x10a00 ||
        (cp >= 0x10a10 && cp <= 0x10a13) ||
        (cp >= 0x10a15 && cp <= 0x10a17) ||
        (cp >= 0x10a19 && cp <= 0x10a35) ||
        (cp >= 0x11103 && cp <= 0x11126) ||
        cp == 0x11144 ||
        cp == 0x11147 ||
        (cp >= 0x11380 && cp <= 0x11389) ||
        cp == 0x1138b ||
        cp == 0x1138e ||
        (cp >= 0x11390 && cp <= 0x113b5) ||
        (cp >= 0x11900 && cp <= 0x11906) ||
        cp == 0x11909 ||
        (cp >= 0x1190c && cp <= 0x11913) ||
        (cp >= 0x11915 && cp <= 0x11916) ||
        (cp >= 0x11918 && cp <= 0x1192f) ||
        cp == 0x11a00 ||
        (cp >= 0x11a0b && cp <= 0x11a32) ||
        cp == 0x11a50 ||
        (cp >= 0x11a5c && cp <= 0x11a83) ||
        (cp >= 0x11f04 && cp <= 0x11f10) ||
        (cp >= 0x11f12 && cp <= 0x11f33);
}

fn is_zero_width_cluster_modifier(cp: u32) -> bool {
    if cp == 0x200d || cp > UNICODE_MAX || is_control(cp) {
        return false;
    }
    return is_emoji_modifier(cp) || psi_vt_codepoint_width(cp) == 0;
}

fn read_escape(text: const u8[:], i: i64) -> i64 {
    if i >= text.len || text[i] != ESC {
        return -1;
    }
    if i + 1 >= text.len {
        return i + 1;
    }
    let next_b = text[i + 1];
    if next_b == '[' {
        var j = i + 2;
        while j < text.len {
            let b = text[j];
            if b >= 0x40 && b <= 0x7e {
                return j + 1;
            }
            j += 1;
        }
        return text.len;
    }
    if next_b == ']' || next_b == '_' {
        var j = i + 2;
        while j < text.len {
            let b = text[j];
            if b == BEL {
                return j + 1;
            }
            if b == ESC && j + 1 < text.len && text[j + 1] == '\\' {
                return j + 2;
            }
            j += 1;
        }
        return text.len;
    }
    return i + 2;
}

fn hard_newline_end(text: const u8[:], i: i64) -> i64 {
    if i >= text.len {
        return -1;
    }
    if text[i] == '\r' {
        if i + 1 < text.len && text[i + 1] == '\n' {
            return i + 2;
        }
        return i + 1;
    }
    if text[i] == '\n' {
        return i + 1;
    }
    return -1;
}

fn decode_utf8(text: const u8[:], i: i64) -> u32, i64 {
    if i >= text.len {
        return 0, i;
    }
    let b1 = text[i];
    if b1 < 0x80 {
        return b1, i + 1;
    }
    let b2: u8 = if i + 1 < text.len { text[i + 1] } else { 0 };
    let b3: u8 = if i + 2 < text.len { text[i + 2] } else { 0 };
    let b4: u8 = if i + 3 < text.len { text[i + 3] } else { 0 };

    if b1 >= 0xc2 && b1 <= 0xdf && (b2 & 0xc0) == 0x80 {
        let cp = (((b1 - 0xc0) as! u32) << 6) | (b2 - 0x80);
        return cp, i + 2;
    }
    if b1 >= 0xe0 && b1 <= 0xef && (b2 & 0xc0) == 0x80 && (b3 & 0xc0) == 0x80 {
        let cp = (((b1 - 0xe0) as! u32) << 12) | (((b2 - 0x80) as! u32) << 6) | (b3 - 0x80);
        return cp, i + 3;
    }
    if b1 >= 0xf0 && b1 <= 0xf4 && (b2 & 0xc0) == 0x80 && (b3 & 0xc0) == 0x80 && (b4 & 0xc0) == 0x80 {
        let cp = (((b1 - 0xf0) as! u32) << 18) | (((b2 - 0x80) as! u32) << 12) |
            (((b3 - 0x80) as! u32) << 6) | (b4 - 0x80);
        return cp, i + 4;
    }
    return b1, i + 1;
}

fn next_cluster(text: const u8[:], start: i64) -> i64, i32 {
    let cp, first_next = decode_utf8(text, start);
    var after = first_next;
    var width = codepoint_width(cp);
    let cluster_is_indic = is_indic_consonant(cp);
    var indic_chain_valid = cluster_is_indic;
    var indic_linker_pending = false;

    if is_regional_indicator(cp) {
        width = 2;
        let cp2, next2 = decode_utf8(text, after);
        if is_regional_indicator(cp2) {
            after = next2;
        }
    }

    var i = after;
    var saw_zwj = false;
    while i < text.len {
        let next_cp, nxt = decode_utf8(text, i);
        if indic_chain_valid && is_indic_linker(next_cp) {
            indic_linker_pending = true;
            i = nxt;
        } else if next_cp == 0x200c {
            indic_chain_valid = false;
            indic_linker_pending = false;
            saw_zwj = false;
            i = nxt;
        } else if is_zero_width_cluster_modifier(next_cp) {
            i = nxt;
        } else if next_cp == 0x200d {
            if !cluster_is_indic {
                saw_zwj = true;
            }
            i = nxt;
        } else if indic_chain_valid && indic_linker_pending && is_indic_consonant(next_cp) {
            width += codepoint_width(next_cp);
            indic_linker_pending = false;
            i = nxt;
        } else if saw_zwj {
            let next_w = codepoint_width(next_cp);
            if next_w > width {
                width = next_w;
            }
            if width < 2 {
                width = 2;
            }
            saw_zwj = false;
            i = nxt;
        } else {
            break;
        }
    }
    return i, width;
}

fn find_esc(text: const u8[:], start: i64) -> i64 {
    let rel = find_byte(text[start..text.len], ESC);
    return if rel >= 0 { start + rel } else { text.len };
}

fn strip_ansi(text: const u8[:]) -> const u8[:] {
    scratch_out.clear();
    let first = find_esc(text, 0);
    if first >= text.len {
        scratch_out.append(text);
        return scratch_out;
    }
    scratch_out.append(text[0..first]);
    var i = first;
    while i < text.len {
        if text[i] == ESC {
            let next_i = read_escape(text, i);
            if next_i >= 0 {
                i = next_i;
                continue;
            }
            scratch_out.push(ESC);
            i += 1;
            continue;
        }
        let next_esc = find_esc(text, i);
        scratch_out.append(text[i..next_esc]);
        i = next_esc;
    }
    return scratch_out;
}

fn visible_width(text: const u8[:]) -> i64 {
    var i:     i64 = 0;
    var width: i64 = 0;
    let n = text.len;
    while i < n {
        let hit = find_vt_special(text[i..n]);
        if hit < 0 {
            width += n - i;
            break;
        }
        if hit > 0 {
            let stop = i + hit;
            if text[stop] >= 0x80 {
                // Keep the final ASCII byte before UTF-8 for combining-mark clustering.
                let safe = hit - 1;
                width += safe;
                i += safe;
                let nxt, cw = next_cluster(text, i);
                width += cw;
                i = nxt;
                continue;
            }
            width += hit;
            i = stop;
        }
        let b = text[i];
        if b == ESC {
            let next_i = read_escape(text, i);
            if next_i >= 0 {
                i = next_i;
                continue;
            }
        }
        let nxt, cw = next_cluster(text, i);
        width += cw;
        i = nxt;
    }
    return width;
}

fn byte_index_for_width(text: const u8[:], max_width: i64, start_pos: i64, end_pos: i64) -> i64 {
    var end = end_pos;
    if end > text.len {
        end = text.len;
    }
    var i = start_pos;
    if i < 0 {
        i = 0;
    }
    if i > end {
        i = end;
    }
    if max_width <= 0 {
        return i;
    }
    let slice = text[0..end];
    var seen: i64 = 0;
    while i < end {
        let hit = find_vt_special(slice[i..end]);
        if hit < 0 {
            let rem = max_width - seen;
            return if i + rem < end { i + rem } else { end };
        }
        if hit > 0 {
            let stop = i + hit;
            let safe = if slice[stop] >= 0x80 { hit - 1 } else { hit };
            if safe > 0 {
                let rem = max_width - seen;
                if safe > rem {
                    return i + rem;
                }
                seen += safe;
                i += safe;
                if slice[stop] >= 0x80 {
                    let nxt, cw = next_cluster(slice, i);
                    if seen + cw > max_width {
                        return i;
                    }
                    seen += cw;
                    i = nxt;
                    continue;
                }
            } else {
                let nxt, cw = next_cluster(slice, i);
                if seen + cw > max_width {
                    return i;
                }
                seen += cw;
                i = nxt;
                continue;
            }
        }
        let b = slice[i];
        if b == ESC {
            let next_i = read_escape(slice, i);
            if next_i >= 0 {
                i = next_i;
                continue;
            }
        }
        let nxt, cw = next_cluster(slice, i);
        if seen + cw > max_width {
            return i;
        }
        seen += cw;
        i = nxt;
    }
    return end;
}

fn pad_line(text: const u8[:], width_arg: i64) -> const u8[:] {
    scratch_out.clear();
    let width = if width_arg < 1 { 1 } else { width_arg };
    let vis = visible_width(text);
    scratch_out.append(text);
    if width > vis {
        for _ in width - vis {
            scratch_out.push(SPACE);
        }
    }
    return scratch_out;
}

struct WrapState {
    L:                   u64,
    table_idx:           i32,
    width:               i64,
    line_count:          i64,
    line_width:          i64,
    word_width:          i64,
    word_has_esc:        bool,
    pending_space:       bool,
    pending_space_width: i64,
    soft_wrapped:        bool,
    active_underline:    bool,
    active_link_term:    i32, // 0=none, 1=bel, 2=st
}

fn wrap_update_escape(st: WrapState&, seq: const u8[:]) {
    if seq.len < 2 || seq[0] != ESC {
        return;
    }
    if seq[1] == '[' {
        if seq.len < 3 || seq[seq.len - 1] != 'm' {
            return;
        }
        var eff = SgrEffect { resets: false, sets_underline: false, clears_underline: false };
        if psi_vt_sgr_analyze(seq, eff) {
            if eff.sets_underline {
                st.active_underline = true;
            } else if eff.clears_underline {
                st.active_underline = false;
            }
            if eff.resets {
                wrap_sgr.clear();
                return;
            }
        }
        wrap_sgr.append(seq);
    } else if seq[1] == ']' {
        let kind = psi_vt_osc8_analyze(seq);
        if kind == 3 {
            wrap_link.clear();
            st.active_link_term = 0;
        } else if kind == 1 || kind == 2 {
            wrap_link.clear();
            st.active_link_term = kind;
            wrap_link.append(seq);
        }
    }
}

fn wrap_update_from_text(st: WrapState&, text: const u8[:]) {
    var i: i64 = 0;
    while i < text.len {
        let rel = find_byte(text[i..text.len], ESC);
        if rel < 0 {
            return;
        }
        i += rel;
        let next_i = read_escape(text, i);
        if next_i >= 0 {
            wrap_update_escape(st, text[i..next_i]);
            i = next_i;
        } else {
            i += 1;
        }
    }
}

fn wrap_push_line(st: WrapState&, final_line: bool) {
    if !final_line && wrap_line.len > 0 && st.active_underline {
        wrap_line.append("\x1b[24m");
    }
    if !final_line && wrap_line.len > 0 && wrap_link.len > 0 {
        if st.active_link_term == 1 {
            wrap_line.append("\x1b]8;;\x07");
        } else {
            wrap_line.append("\x1b]8;;\x1b\\");
        }
    }
    st.line_count += 1;
    psi_lua_push_table_line(st.L, st.table_idx, st.line_count, wrap_line);
    wrap_line.clear();

    if !final_line && wrap_sgr.len > 0 {
        wrap_line.append(wrap_sgr);
    }
    if !final_line && wrap_link.len > 0 {
        wrap_line.append(wrap_link);
    }
}

fn wrap_append_piece(st: WrapState&, piece: const u8[:], piece_width: i64) {
    if piece_width == 0 {
        wrap_line.append(piece);
        return;
    }
    if st.line_width > 0 && st.line_width + piece_width > st.width {
        wrap_push_line(st, false);
        st.line_width = 0;
        st.soft_wrapped = true;
    }
    wrap_line.append(piece);
    st.line_width += piece_width;
    st.soft_wrapped = false;
}

fn wrap_flush_word(st: WrapState&) {
    if wrap_word.len == 0 {
        return;
    }
    if st.pending_space {
        let space_w = if st.pending_space_width > 0 { st.pending_space_width } else { 1 };
        if st.line_width == 0 && st.soft_wrapped {
            // Suppress leading whitespace on soft-wrapped continuation line.
        } else if st.line_width > 0 && st.line_width + space_w + st.word_width > st.width {
            wrap_push_line(st, false);
            st.line_width = 0;
            st.soft_wrapped = true;
        } else {
            for _ in space_w {
                wrap_line.push(SPACE);
            }
            st.line_width += space_w;
        }
    }
    st.pending_space = false;
    st.pending_space_width = 0;

    if st.word_width <= st.width {
        wrap_append_piece(st, wrap_word, st.word_width);
        if st.word_has_esc {
            wrap_update_from_text(st, wrap_word);
        }
    } else {
        var j: i64 = 0;
        while j < wrap_word.len {
            if wrap_word[j] == ESC {
                let next_j = read_escape(wrap_word, j);
                if next_j >= 0 {
                    let seq = wrap_word[j..next_j];
                    wrap_line.append(seq);
                    wrap_update_escape(st, seq);
                    j = next_j;
                    continue;
                }
            }
            let nxt, cw = next_cluster(wrap_word, j);
            wrap_append_piece(st, wrap_word[j..nxt], cw);
            j = nxt;
        }
    }
    wrap_word.clear();
    st.word_width = 0;
    st.word_has_esc = false;
}

fn wrap_ansi_to_lua_table(L: u64, table_idx: i32, text: const u8[:], width_arg: i64, preserve_ws: bool) {
    wrap_line.clear();
    wrap_word.clear();
    wrap_sgr.clear();
    wrap_link.clear();

    var st = WrapState {
        L:                   L,
        table_idx:           table_idx,
        width:               if width_arg < 1 { 1 } else { width_arg },
        line_count:          0,
        line_width:          0,
        word_width:          0,
        word_has_esc:        false,
        pending_space:       false,
        pending_space_width: 0,
        soft_wrapped:        false,
        active_underline:    false,
        active_link_term:    0,
    };

    if preserve_ws {
        var i: i64 = 0;
        while i < text.len {
            if text[i] == ESC {
                let next_i = read_escape(text, i);
                if next_i >= 0 {
                    let seq = text[i..next_i];
                    wrap_line.append(seq);
                    wrap_update_escape(st, seq);
                    i = next_i;
                    continue;
                }
            }
            let nl_end = hard_newline_end(text, i);
            if nl_end >= 0 {
                wrap_push_line(st, false);
                st.line_width = 0;
                i = nl_end;
                continue;
            }
            let nxt, cw = next_cluster(text, i);
            wrap_append_piece(st, text[i..nxt], cw);
            i = nxt;
        }
    } else {
        var i: i64 = 0;
        let n = text.len;
        while i < n {
            let b0 = text[i];
            if b0 > SPACE && b0 < 0x7f {
                // Fast bulk ASCII word scan (stop before space, control, or UTF-8).
                var j = i + 1;
                while j < n {
                    let c = text[j];
                    if c <= SPACE || c >= 0x7f {
                        break;
                    }
                    j += 1;
                }
                if j < n && text[j] >= 0x80 && j > i {
                    // Leave final ASCII byte for combining-mark clustering.
                    j -= 1;
                }
                if j > i {
                    wrap_word.append(text[i..j]);
                    st.word_width += j - i;
                    i = j;
                    continue;
                }
            }
            if b0 == ESC {
                let next_i = read_escape(text, i);
                if next_i >= 0 {
                    wrap_word.append(text[i..next_i]);
                    st.word_has_esc = true;
                    i = next_i;
                    continue;
                }
            }
            if b0 == '\r' || b0 == '\n' {
                let nl_end = hard_newline_end(text, i);
                if nl_end >= 0 {
                    wrap_flush_word(st);
                    wrap_push_line(st, false);
                    st.line_width = 0;
                    st.pending_space = false;
                    st.pending_space_width = 0;
                    st.soft_wrapped = false;
                    i = nl_end;
                    continue;
                }
            }
            if b0 == SPACE || b0 == TAB {
                let nxt, cw = next_cluster(text, i);
                wrap_flush_word(st);
                st.pending_space = true;
                st.pending_space_width += if cw > 0 { cw } else { 1 };
                i = nxt;
                continue;
            }
            let nxt, cw = next_cluster(text, i);
            wrap_word.append(text[i..nxt]);
            st.word_width += cw;
            i = nxt;
        }
        wrap_flush_word(st);
    }

    if wrap_line.len > 0 || st.line_count == 0 {
        wrap_push_line(st, true);
    }
}
