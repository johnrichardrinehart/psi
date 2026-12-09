namespace tui;

let FIRST_CELL: i64 = 1;

var frame_out: u8[>..];

// Double-buffered previous-frame line cache on Goose data stacks (zero malloc!).
var prev_bytes_a: u8[>..];
var prev_offs_a:  i64[>..];
var prev_lens_a:  i64[>..];

var prev_bytes_b: u8[>..];
var prev_offs_b:  i64[>..];
var prev_lens_b:  i64[>..];

var active_bank_b:       bool = false;
var prev_top:            i64  = 1;
var prev_cursor_row:     i64  = 0;
var prev_cursor_col:     i64  = 0;
var prev_cursor_visible: bool = false;
var frame_active:        bool = false;

fn eq(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len {
        return false;
    }
    for i in a.len {
        if a[i] != b[i] {
            return false;
        }
    }
    return true;
}

fn is_csi_final(b: u8) -> bool {
    return b >= 0x40 && b <= 0x7e;
}

fn is_orphan_escape_final(b: u8) -> bool {
    return b == '~' || (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z');
}

fn escape_sequence_complete(buf: const u8[:]) -> bool {
    if buf.len == 0 {
        return true;
    }
    if buf[0] == '[' {
        for i in 1..buf.len {
            if is_csi_final(buf[i]) {
                return true;
            }
        }
        return false;
    }
    if buf[0] == 'O' {
        return buf.len >= 2;
    }
    return true;
}

fn parse_uint(s: const u8[:], pos: i64&) -> u32, bool {
    let start = pos;
    var val: u32 = 0;
    while pos < s.len && s[pos] >= '0' && s[pos] <= '9' {
        let d = (s[pos] - '0') as! u32;
        if val > 429496729 {
            val = 4294967295;
        } else {
            val = val * 10 + d;
        }
        pos += 1;
    }
    if pos == start {
        return 0, false;
    }
    return val, true;
}

fn escape_sequence_key(seq: const u8[:]) -> const u8[:] {
    if seq.len == 0 { return "escape"; }
    if eq(seq, "b") || eq(seq, "B") { return "alt-b"; }
    if eq(seq, "f") || eq(seq, "F") { return "alt-f"; }
    if eq(seq, "d") || eq(seq, "D") { return "alt-d"; }
    if eq(seq, "y") || eq(seq, "Y") { return "alt-y"; }
    if seq.len == 1 && (seq[0] == 0x08 || seq[0] == 0x7f) { return "alt-backspace"; }
    if seq.len == 1 && (seq[0] == '\r' || seq[0] == '\n') { return "alt-enter"; }
    if eq(seq, "[A") || eq(seq, "OA") { return "up"; }
    if eq(seq, "[B") || eq(seq, "OB") { return "down"; }
    if eq(seq, "[C") || eq(seq, "OC") { return "right"; }
    if eq(seq, "[D") || eq(seq, "OD") { return "left"; }
    if eq(seq, "[Z") { return "shift-tab"; }
    if eq(seq, "[H") || eq(seq, "OH") || eq(seq, "[1~") || eq(seq, "[7~") { return "home"; }
    if eq(seq, "[F") || eq(seq, "OF") || eq(seq, "[4~") || eq(seq, "[8~") { return "end"; }
    if eq(seq, "[3~") { return "delete"; }
    if eq(seq, "[200~") { return "paste-start"; }
    if eq(seq, "[201~") { return "paste-end"; }
    if eq(seq, "[5~") { return "page-up"; }
    if eq(seq, "[6~") { return "page-down"; }

    if seq[0] == '[' {
        if seq.len >= 2 && seq[1] == '<' {
            var pos: i64 = 2;
            let button, ok1 = parse_uint(seq, pos);
            if !ok1 || pos >= seq.len || seq[pos] != ';' { return ""; }
            pos += 1;
            let _, ok2 = parse_uint(seq, pos);
            if !ok2 || pos >= seq.len || seq[pos] != ';' { return ""; }
            pos += 1;
            let _, ok3 = parse_uint(seq, pos);
            if !ok3 || pos >= seq.len { return ""; }
            let final_ch = seq[pos];
            if final_ch == 'M' && (button & 64) != 0 {
                if (button & 3) == 0 {
                    return if (button & 8) != 0 { "alt-wheel-up" } else { "wheel-up" };
                }
                if (button & 3) == 1 {
                    return if (button & 8) != 0 { "alt-wheel-down" } else { "wheel-down" };
                }
            }
            return "";
        }

        var pos: i64 = 1;
        let first, ok1 = parse_uint(seq, pos);
        if !ok1 || pos >= seq.len || seq[pos] != ';' { return ""; }
        pos += 1;
        let second, ok2 = parse_uint(seq, pos);
        if !ok2 || pos >= seq.len { return ""; }

        if seq[pos] == ';' {
            pos += 1;
            let third, ok3 = parse_uint(seq, pos);
            if !ok3 || pos >= seq.len { return ""; }
            let final_ch = seq[pos];
            if final_ch == '~' && first == 27 && third == 13 && second >= 2 {
                if second == 3 || second == 4 { return "alt-enter"; }
                return "shift-enter";
            }
            return "";
        }

        let final_ch = seq[pos];
        if first == 1 && second == 5 {
            if final_ch == 'A' { return "ctrl-up"; }
            if final_ch == 'B' { return "ctrl-down"; }
            if final_ch == 'C' { return "ctrl-right"; }
            if final_ch == 'D' { return "ctrl-left"; }
            if final_ch == 'H' { return "ctrl-home"; }
            if final_ch == 'F' { return "ctrl-end"; }
            return "";
        }
        if first == 1 && second == 3 {
            if final_ch == 'A' { return "alt-up"; }
            if final_ch == 'B' { return "alt-down"; }
            if final_ch == 'C' { return "alt-right"; }
            if final_ch == 'D' { return "alt-left"; }
            return "";
        }
        if first == 3 && second == 3 && final_ch == '~' { return "alt-delete"; }
        if first == 5 && second == 5 && final_ch == '~' { return "ctrl-page-up"; }
        if first == 6 && second == 5 && final_ch == '~' { return "ctrl-page-down"; }
        if (final_ch == 'u' || final_ch == '~') && (first == 13 || first == 57414) && second >= 2 {
            if second == 3 || second == 4 { return "alt-enter"; }
            return "shift-enter";
        }
        if final_ch == 'u' && first == 9 && second == 2 { return "shift-tab"; }
        if final_ch == 'u' && first == 112 && second == 6 { return "shift-ctrl-p"; }
        if final_ch == 'u' && first == 45 && second == 5 { return "ctrl--"; }
    }
    return "";
}

fn utf8_tail_len(lead: u8) -> i64 {
    if lead < 0xc2 || lead > 0xf4 { return 0; }
    if lead <= 0xdf { return 1; }
    if lead <= 0xef { return 2; }
    return 3;
}

fn scan_paste_chunk(buf: const u8[:], start: i64) -> i64 {
    var cursor = start;
    while cursor < buf.len {
        let b = buf[cursor];
        if (b >= 0x20 && b <= 0x7e) || b == '\r' || b == '\n' || b == '\t' {
            cursor += 1;
        } else if b >= 0xc2 {
            let tail = utf8_tail_len(b);
            if tail == 0 || cursor + 1 + tail > buf.len {
                break;
            }
            var ok = true;
            for k in 1..tail + 1 {
                if (buf[cursor + k] & 0xc0) != 0x80 {
                    ok = false;
                    break;
                }
            }
            if !ok {
                return cursor;
            }
            cursor += 1 + tail;
        } else {
            break;
        }
    }
    return cursor;
}

fn append_sanitized_line(out: u8[>..]&, text: const u8[:]) {
    var start: i64 = 0;
    var i:     i64 = 0;
    while i < text.len {
        if text[i] == '\r' || text[i] == '\n' {
            if i > start {
                out.append(text[start..i]);
            }
            out.push(' ');
            if text[i] == '\r' && i + 1 < text.len && text[i + 1] == '\n' {
                i += 2;
            } else {
                i += 1;
            }
            start = i;
        } else {
            i += 1;
        }
    }
    if start < text.len {
        out.append(text[start..]);
    }
}

fn format_draw_raw_line(row_arg: i64, text: const u8[:]) -> const u8[:] {
    let row = if row_arg < FIRST_CELL { FIRST_CELL } else { row_arg };
    frame_out.clear();
    format(frame_out, "\x1b[", row, ";", FIRST_CELL, "H\x1b[2K");
    append_sanitized_line(frame_out, text);
    frame_out.append("\x1b[0m");
    return frame_out;
}

fn format_render_frame(frame: const u8[:], row_arg: i64, col_arg: i64, visible: bool) -> const u8[:] {
    let row = if row_arg < FIRST_CELL { FIRST_CELL } else { row_arg };
    let col = if col_arg < FIRST_CELL { FIRST_CELL } else { col_arg };
    frame_out.clear();
    frame_out.append("\x1b[?2026h\x1b[?25l");
    frame_out.append(frame);
    frame_out.append("\x1b[0m");
    if visible {
        format(frame_out, "\x1b[", row, ";", col, "H\x1b[?25h");
    }
    frame_out.append("\x1b[?2026l");
    frame_active = false;
    return frame_out;
}

fn format_set_cursor(row_arg: i64, col_arg: i64, visible: bool) -> const u8[:] {
    let row = if row_arg < FIRST_CELL { FIRST_CELL } else { row_arg };
    let col = if col_arg < FIRST_CELL { FIRST_CELL } else { col_arg };
    frame_out.clear();
    if !visible && !frame_active {
        frame_out.append("\x1b[?2026h");
        frame_active = true;
    }
    if visible {
        frame_out.append("\x1b[?25h");
    } else {
        frame_out.append("\x1b[?25l");
    }
    format(frame_out, "\x1b[", row, ";", col, "H");
    return frame_out;
}

fn format_refresh() -> const u8[:] {
    frame_out.clear();
    if frame_active {
        frame_out.append("\x1b[?2026l");
        frame_active = false;
    }
    return frame_out;
}

fn reset_render_cache() {
    prev_bytes_a.clear();
    prev_offs_a.clear();
    prev_lens_a.clear();
    prev_bytes_b.clear();
    prev_offs_b.clear();
    prev_lens_b.clear();
    active_bank_b = false;
    prev_top = FIRST_CELL;
    prev_cursor_row = 0;
    prev_cursor_col = 0;
    prev_cursor_visible = false;
    frame_active = false;
}

// Incremental line-diff staging API:
// 1. render_lines_begin()
// 2. render_lines_push(line) for each line
// 3. render_lines_commit(cursor_row, cursor_col, cursor_visible, force_full, top) -> ANSI output bytes
fn render_lines_begin() {
    if active_bank_b {
        prev_bytes_a.clear();
        prev_offs_a.clear();
        prev_lens_a.clear();
    } else {
        prev_bytes_b.clear();
        prev_offs_b.clear();
        prev_lens_b.clear();
    }
}

fn render_lines_push(line: const u8[:]) {
    if active_bank_b {
        prev_offs_a.push(prev_bytes_a.len);
        prev_lens_a.push(line.len);
        prev_bytes_a.append(line);
    } else {
        prev_offs_b.push(prev_bytes_b.len);
        prev_lens_b.push(line.len);
        prev_bytes_b.append(line);
    }
}

fn render_lines_commit(
    cursor_row_arg: i64,
    cursor_col_arg: i64,
    cursor_visible: bool,
    force_full:     bool,
    top_arg:        i64,
) -> const u8[:] {
    frame_out.clear();

    // Active bank holds PREVIOUS frame; inactive bank holds NEXT frame.
    let next_count_raw = if active_bank_b { prev_offs_a.len } else { prev_offs_b.len };
    if next_count_raw == 0 {
        render_lines_push("");
    }
    let next_count = if active_bank_b { prev_offs_a.len } else { prev_offs_b.len };
    let old_count = if active_bank_b { prev_offs_b.len } else { prev_offs_a.len };

    let top = if top_arg < FIRST_CELL { FIRST_CELL } else { top_arg };
    var cursor_row = if cursor_row_arg < FIRST_CELL { FIRST_CELL } else { cursor_row_arg };
    if cursor_row > next_count {
        cursor_row = next_count;
    }
    let cursor_col = if cursor_col_arg < FIRST_CELL { FIRST_CELL } else { cursor_col_arg };
    let physical_cursor_row = top + cursor_row - FIRST_CELL;

    let reuse = old_count == next_count;
    let full_redraw = force_full || !reuse || prev_top != top;

    var lines_changed = !reuse;
    if reuse {
        for i in next_count {
            let old_slice = if active_bank_b {
                prev_bytes_b[prev_offs_b[i]..prev_offs_b[i] + prev_lens_b[i]]
            } else {
                prev_bytes_a[prev_offs_a[i]..prev_offs_a[i] + prev_lens_a[i]]
            };
            let new_slice = if active_bank_b {
                prev_bytes_a[prev_offs_a[i]..prev_offs_a[i] + prev_lens_a[i]]
            } else {
                prev_bytes_b[prev_offs_b[i]..prev_offs_b[i] + prev_lens_b[i]]
            };
            if !eq(old_slice, new_slice) {
                lines_changed = true;
                break;
            }
        }
    }

    let cursor_changed = prev_cursor_row != cursor_row ||
        prev_cursor_col != cursor_col ||
        prev_cursor_visible != cursor_visible;

    if full_redraw || cursor_changed || lines_changed {
        frame_out.append("\x1b[?2026h\x1b[?25l");

        if full_redraw && old_count > 0 && (prev_top != top || old_count != next_count) {
            for i in old_count {
                format(frame_out, "\x1b[", prev_top + i, ";", FIRST_CELL, "H\x1b[2K");
            }
        }

        for i in next_count {
            let new_slice = if active_bank_b {
                prev_bytes_a[prev_offs_a[i]..prev_offs_a[i] + prev_lens_a[i]]
            } else {
                prev_bytes_b[prev_offs_b[i]..prev_offs_b[i] + prev_lens_b[i]]
            };
            var changed = full_redraw;
            if !changed {
                let old_slice = if active_bank_b {
                    prev_bytes_b[prev_offs_b[i]..prev_offs_b[i] + prev_lens_b[i]]
                } else {
                    prev_bytes_a[prev_offs_a[i]..prev_offs_a[i] + prev_lens_a[i]]
                };
                if !eq(old_slice, new_slice) {
                    changed = true;
                }
            }
            if changed {
                format(frame_out, "\x1b[", top + i, ";", FIRST_CELL, "H\x1b[2K");
                append_sanitized_line(frame_out, new_slice);
                frame_out.append("\x1b[0m\x1b]8;;\x07");
            }
        }

        if cursor_visible {
            format(frame_out, "\x1b[", physical_cursor_row, ";", cursor_col, "H\x1b[?25h");
        } else {
            frame_out.append("\x1b[?25l");
        }
        frame_out.append("\x1b[?2026l");
    }

    active_bank_b = !active_bank_b;
    prev_top = top;
    prev_cursor_row = cursor_row;
    prev_cursor_col = cursor_col;
    prev_cursor_visible = cursor_visible;
    frame_active = false;
    return frame_out;
}
