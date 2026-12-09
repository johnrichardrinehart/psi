namespace fs_ops;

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

    // Fast path: once past requested window or byte cap, only count newlines.
    if slice_st.truncated_by_bytes || (slice_st.line >= slice_st.offset && (slice_st.line - slice_st.offset) >= slice_st.limit) {
        if !slice_st.truncated_by_bytes {
            slice_st.truncated_by_lines = true;
        }
        var nl: i64 = 0;
        for b in chunk {
            if b == '\n' {
                nl += 1;
            }
        }
        slice_st.total_lines += nl;
        slice_st.line += nl;
        return;
    }

    // Fast path: before requested window, count newlines in one linear pass and
    // skip the chunk when the window starts after it.
    if slice_st.line < slice_st.offset {
        var nl: i64 = 0;
        for b in chunk {
            if b == '\n' {
                nl += 1;
            }
        }
        if slice_st.line + nl <= slice_st.offset {
            slice_st.total_lines += nl;
            slice_st.line += nl;
            return;
        }
    }

    var pos: i64 = 0;
    while pos < n {
        // Find next newline from pos
        var nl_pos = pos;
        while nl_pos < n && chunk[nl_pos] != '\n' {
            nl_pos += 1;
        }
        let has_nl = nl_pos < n;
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
