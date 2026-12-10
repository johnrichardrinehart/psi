namespace fs_ops;

import std;

struct SliceState {
    offset:             i64,
    limit:              i64,
    max_bytes:          i64,
    line:               i64,
    total_lines:        i64,
    lines_emitted:      i64,
    saw_any:            bool,
    last_was_nl:        bool,
    truncated_by_bytes: bool,
    truncated_by_lines: bool,
}

var slice_out: u8[>..];
var slice_st:  SliceState;

fn slice_begin(offset_arg: i64, limit_arg: i64, max_bytes_arg: i64) {
    slice_out.clear();
    slice_st = SliceState {
        offset:             if offset_arg < 0 { 0 } else { offset_arg },
        limit:              if limit_arg <= 0 { 1 } else { limit_arg },
        max_bytes:          if max_bytes_arg <= 0 { 51200 } else { max_bytes_arg },
        line:               0,
        total_lines:        0,
        lines_emitted:      0,
        saw_any:            false,
        last_was_nl:        false,
        truncated_by_bytes: false,
        truncated_by_lines: false,
    };
}

fn slice_feed(chunk: const u8[:]) {
    let n = chunk.len;
    if n == 0 {
        return;
    }
    slice_st.saw_any = true;
    slice_st.last_was_nl = chunk[n - 1] == '\n';

    // Fast path 1: already past requested window or byte cap.
    if slice_st.truncated_by_bytes || (slice_st.line >= slice_st.offset && (slice_st.line - slice_st.offset) >= slice_st.limit) {
        if !slice_st.truncated_by_bytes {
            slice_st.truncated_by_lines = true;
        }
        let nl = count_byte(chunk, '\n');
        slice_st.total_lines += nl;
        slice_st.line += nl;
        return;
    }

    var pos: i64 = 0;

    // Fast path 2: before requested window, skip in 16 KiB SIMD blocks.
    while slice_st.line < slice_st.offset && pos < n {
        let rem = n - pos;
        let blk = if rem > 16384 { 16384 } else { rem };
        let nl = count_byte(chunk[pos..pos + blk], '\n');
        let next_line = slice_st.line + nl;
        if next_line < slice_st.offset || (next_line == slice_st.offset && chunk[pos + blk - 1] == '\n') {
            slice_st.total_lines += nl;
            slice_st.line = next_line;
            pos += blk;
        } else {
            break;
        }
    }

    while pos < n {
        // Fast path 3: exited window or hit byte cap mid-chunk; count tail in SIMD.
        if slice_st.truncated_by_bytes || (slice_st.line >= slice_st.offset && (slice_st.line - slice_st.offset) >= slice_st.limit) {
            if !slice_st.truncated_by_bytes {
                slice_st.truncated_by_lines = true;
            }
            let nl = count_byte(chunk[pos..n], '\n');
            slice_st.total_lines += nl;
            slice_st.line += nl;
            return;
        }

        // Jump to next newline via memchr.
        let rel = find_byte(chunk[pos..n], '\n');
        let has_nl = rel >= 0;
        let nl_pos = if has_nl { pos + rel } else { n };
        let seg_end = if has_nl { nl_pos + 1 } else { n };

        let in_window = slice_st.line >= slice_st.offset && (slice_st.line - slice_st.offset) < slice_st.limit;
        if in_window && !slice_st.truncated_by_bytes {
            let seg_len = seg_end - pos;
            if slice_out.len + seg_len <= slice_st.max_bytes {
                slice_out.append(chunk[pos..seg_end]);
            } else {
                let rem = slice_st.max_bytes - slice_out.len;
                if rem > 0 {
                    slice_out.append(chunk[pos..pos + rem]);
                }
                slice_st.truncated_by_bytes = true;
            }
        } else if slice_st.line >= slice_st.offset + slice_st.limit && !slice_st.truncated_by_bytes {
            slice_st.truncated_by_lines = true;
        }

        if has_nl {
            if in_window && !slice_st.truncated_by_bytes {
                slice_st.lines_emitted += 1;
            }
            slice_st.line += 1;
            slice_st.total_lines += 1;
        }
        pos = seg_end;
    }
}

fn slice_finish() {
    if slice_st.saw_any && !slice_st.last_was_nl {
        let in_window = slice_st.line >= slice_st.offset && (slice_st.line - slice_st.offset) < slice_st.limit;
        if in_window && !slice_st.truncated_by_bytes {
            slice_st.lines_emitted += 1;
        } else if slice_st.line >= slice_st.offset + slice_st.limit && !slice_st.truncated_by_bytes {
            slice_st.truncated_by_lines = true;
        }
        slice_st.total_lines += 1;
    }
}
