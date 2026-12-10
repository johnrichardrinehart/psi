import cli;
import path;
import session;
import vt_text;
import tui;
import json;
import fs_ops;

var path_out: u8[>..];

// ---- CLI exports ----

export fn psi_gs_cli_parse(argc: i32, tui_enabled: bool, default_boot: const u8[:]) -> bool {
    return cli::parse_args(argc, tui_enabled, default_boot);
}

export fn psi_gs_cli_options() -> cli::Options {
    return cli::opts;
}

export fn psi_gs_cli_payload() -> const u8[:] { return cli::span_bytes(cli::payload_span); }
export fn psi_gs_cli_boot() -> const u8[:] { return cli::span_bytes(cli::boot_span); }
export fn psi_gs_cli_session() -> const u8[:] { return cli::span_bytes(cli::session_span); }
export fn psi_gs_cli_model() -> const u8[:] { return cli::span_bytes(cli::model_span); }
export fn psi_gs_cli_thinking() -> const u8[:] { return cli::span_bytes(cli::thinking_span); }
export fn psi_gs_cli_layout() -> const u8[:] { return cli::span_bytes(cli::layout_span); }
export fn psi_gs_cli_template() -> const u8[:] { return cli::span_bytes(cli::template_span); }
export fn psi_gs_cli_error() -> const u8[:] { return cli::span_bytes(cli::err_span); }

export fn psi_gs_cli_usage(prog: const u8[:]) -> const u8[:] {
    cli::build_usage(prog);
    return cli::span_bytes(cli::usage_span);
}

// ---- Path & shell exports ----

export fn psi_gs_path_parent(p: const u8[:]) -> const u8[:] {
    path::parent_into(path_out, p);
    return path_out;
}

export fn psi_gs_path_join(base: const u8[:], name: const u8[:]) -> const u8[:] {
    path::join_into(path_out, base, name);
    return path_out;
}

export fn psi_gs_path_expand(p: const u8[:], home: const u8[:]) -> const u8[:] {
    path::expand_into(path_out, p, home);
    return path_out;
}

export fn psi_gs_path_resolve(p: const u8[:], home: const u8[:], cwd: const u8[:]) -> const u8[:] {
    path::resolve_into(path_out, p, home, cwd);
    return path_out;
}

export fn psi_gs_shell_quote(text: const u8[:]) -> const u8[:] {
    path::shell_quote_into(path_out, text);
    return path_out;
}

// ---- Session exports ----

export fn psi_gs_session_reset() { session::reset_all(); }
export fn psi_gs_session_clear() { session::clear_messages(); }
export fn psi_gs_session_count() -> i64 { return session::message_count(); }
export fn psi_gs_session_role_name(role: i32) -> const u8[:] { return session::role_name(role); }
export fn psi_gs_session_role_from_name(name: const u8[:]) -> i32 { return session::role_from_name(name); }

export fn psi_gs_session_append(
    role:             i32,
    has_text:         bool,
    text:             const u8[:],
    has_data:         bool,
    data_json:        const u8[:],
    has_explicit_est: bool,
    explicit_est:     u64,
) {
    session::append_message(role, has_text, text, has_data, data_json, has_explicit_est, explicit_est);
}

export fn psi_gs_session_token_estimate_from(start_index: i64) -> u64 {
    return session::token_estimate_from(start_index);
}

export fn psi_gs_session_keep_recent_by_tokens(target_tokens: u64) -> i64 {
    return session::keep_recent_by_tokens(target_tokens);
}

export fn psi_gs_session_entry_role(idx: i64) -> i32 {
    if idx < 0 || idx >= session::entries.len { return session::ROLE_CUSTOM; }
    return session::entries[idx].role;
}

export fn psi_gs_session_entry_has_text(idx: i64) -> bool {
    if idx < 0 || idx >= session::entries.len { return false; }
    return session::entries[idx].has_text;
}

export fn psi_gs_session_entry_text(idx: i64) -> const u8[:] {
    if idx < 0 || idx >= session::entries.len { return ""; }
    let e = session::entries[idx];
    return session::text_arena[e.text_off..e.text_off + e.text_len];
}

export fn psi_gs_session_entry_has_data(idx: i64) -> bool {
    if idx < 0 || idx >= session::entries.len { return false; }
    return session::entries[idx].has_data;
}

export fn psi_gs_session_entry_data(idx: i64) -> const u8[:] {
    if idx < 0 || idx >= session::entries.len { return ""; }
    let e = session::entries[idx];
    return session::data_arena[e.data_off..e.data_off + e.data_len];
}

export fn psi_gs_session_entry_tokens(idx: i64) -> u64 {
    if idx < 0 || idx >= session::entries.len { return 0; }
    return session::entries[idx].token_estimate;
}

export fn psi_gs_session_set_id(present: bool, val: const u8[:]) { session::set_id(present, val); }
export fn psi_gs_session_set_path(present: bool, val: const u8[:]) { session::set_path(present, val); }
export fn psi_gs_session_set_parent_id(present: bool, val: const u8[:]) { session::set_parent_id(present, val); }
export fn psi_gs_session_has_id() -> bool { return session::has_id; }
export fn psi_gs_session_has_path() -> bool { return session::has_path; }
export fn psi_gs_session_has_parent_id() -> bool { return session::has_parent_id; }
export fn psi_gs_session_id() -> const u8[:] { return session::id_buf; }
export fn psi_gs_session_path() -> const u8[:] { return session::path_buf; }
export fn psi_gs_session_parent_id() -> const u8[:] { return session::parent_id_buf; }

// ---- VT text exports ----

export fn psi_gs_vt_cell_width(cp: i64) -> i32 { return vt_text::cell_width(cp); }
export fn psi_gs_vt_paste_is_safe(data: const u8[:]) -> bool { return vt_text::paste_is_safe(data); }
export fn psi_gs_vt_strip_ansi(text: const u8[:]) -> const u8[:] { return vt_text::strip_ansi(text); }
export fn psi_gs_vt_visible_width(text: const u8[:]) -> i64 { return vt_text::visible_width(text); }

export fn psi_gs_vt_byte_index_for_width(text: const u8[:], max_width: i64, start_pos: i64, end_pos: i64) -> i64 {
    return vt_text::byte_index_for_width(text, max_width, start_pos, end_pos);
}

export fn psi_gs_vt_pad_line(text: const u8[:], width: i64) -> const u8[:] {
    return vt_text::pad_line(text, width);
}

export fn psi_gs_vt_wrap_ansi(L: u64, table_idx: i32, text: const u8[:], width: i64, preserve_ws: bool) {
    vt_text::wrap_ansi_to_lua_table(L, table_idx, text, width, preserve_ws);
}

// ---- TUI exports ----

export fn psi_gs_tui_escape_complete(buf: const u8[:]) -> bool {
    return tui::escape_sequence_complete(buf);
}

export fn psi_gs_tui_escape_key(seq: const u8[:]) -> const u8[:] {
    return tui::escape_sequence_key(seq);
}

export fn psi_gs_tui_is_orphan_escape_final(b: u8) -> bool {
    return tui::is_orphan_escape_final(b);
}

export fn psi_gs_tui_utf8_tail_len(lead: u8) -> i64 {
    return tui::utf8_tail_len(lead);
}

export fn psi_gs_tui_scan_paste_chunk(buf: const u8[:], start: i64) -> i64 {
    return tui::scan_paste_chunk(buf, start);
}

export fn psi_gs_tui_format_draw_raw_line(row: i64, text: const u8[:]) -> const u8[:] {
    return tui::format_draw_raw_line(row, text);
}

export fn psi_gs_tui_format_render_frame(frame: const u8[:], row: i64, col: i64, visible: bool) -> const u8[:] {
    return tui::format_render_frame(frame, row, col, visible);
}

export fn psi_gs_tui_format_set_cursor(row: i64, col: i64, visible: bool) -> const u8[:] {
    return tui::format_set_cursor(row, col, visible);
}

export fn psi_gs_tui_format_refresh() -> const u8[:] {
    return tui::format_refresh();
}

export fn psi_gs_tui_reset_render_cache() { tui::reset_render_cache(); }
export fn psi_gs_tui_render_lines_begin() { tui::render_lines_begin(); }
export fn psi_gs_tui_render_lines_push(line: const u8[:]) { tui::render_lines_push(line); }

export fn psi_gs_tui_render_lines_commit(
    cursor_row:     i64,
    cursor_col:     i64,
    cursor_visible: bool,
    force_full:     bool,
    top:            i64,
) -> const u8[:] {
    return tui::render_lines_commit(cursor_row, cursor_col, cursor_visible, force_full, top);
}

// ---- JSON exports ----

export fn psi_gs_json_encode(L: u64, idx: i32) -> bool {
    return psi_json::encode_lua_to_json(L, idx);
}

export fn psi_gs_json_encoded_bytes() -> const u8[:] {
    return psi_json::enc_out;
}

export fn psi_gs_json_decode(L: u64, src: const u8[:], preserve: bool) -> bool {
    return psi_json::decode_json_to_lua(L, src, preserve);
}

export fn psi_gs_json_session_index(src: const u8[:]) -> bool {
    return psi_json::parse_session_index(src);
}

export fn psi_gs_json_idx_has_type() -> bool { return psi_json::idx_has_type; }
export fn psi_gs_json_idx_has_ts() -> bool { return psi_json::idx_has_ts; }
export fn psi_gs_json_idx_type() -> const u8[:] { return psi_json::idx_type_buf; }
export fn psi_gs_json_idx_ts() -> const u8[:] { return psi_json::idx_ts_buf; }

// ---- FS slice exports ----

export fn psi_gs_slice_begin(offset: i64, limit: i64, max_bytes: i64) {
    fs_ops::slice_begin(offset, limit, max_bytes);
}

export fn psi_gs_slice_feed(chunk: const u8[:]) { fs_ops::slice_feed(chunk); }
export fn psi_gs_slice_finish() { fs_ops::slice_finish(); }
export fn psi_gs_slice_bytes() -> const u8[:] { return fs_ops::slice_out; }
export fn psi_gs_slice_state() -> fs_ops::SliceState { return fs_ops::slice_st; }

fn main() {}
