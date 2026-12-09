namespace session;

let ROLE_USER:               i32 = 0;
let ROLE_ASSISTANT:          i32 = 1;
let ROLE_TOOL_CALL:          i32 = 2;
let ROLE_TOOL_RESULT:        i32 = 3;
let ROLE_CUSTOM:             i32 = 4;
let ROLE_BRANCH_SUMMARY:     i32 = 5;
let ROLE_COMPACTION_SUMMARY: i32 = 6;

struct Entry {
    role:           i32,
    has_text:       bool,
    has_data:       bool,
    text_off:       i64,
    text_len:       i64,
    data_off:       i64,
    data_len:       i64,
    token_estimate: u64,
}

var entries:      Entry[>..];
var token_prefix: u64[>..];
var text_arena:   u8[>..];
var data_arena:   u8[>..];

var id_buf:        u8[>..];
var path_buf:      u8[>..];
var parent_id_buf: u8[>..];
var has_id:        bool = false;
var has_path:      bool = false;
var has_parent_id: bool = false;

fn bytes_eq(a: const u8[:], b: const u8[:]) -> bool {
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

fn estimate_tokens(text: const u8[:]) -> u64 {
    if text.len == 0 {
        return 0;
    }
    return ((text.len as! u64) + 3) / 4;
}

fn calibrate_tokens(pi_tokens: u64) -> u64 {
    let max_u64: u64 = 18446744073709551615;
    if pi_tokens > (max_u64 - 199) / 221 {
        return max_u64;
    }
    return (221 * pi_tokens + 199) / 200;
}

fn role_name(role: i32) -> const u8[:] {
    if role == ROLE_USER { return "user"; }
    if role == ROLE_ASSISTANT { return "assistant"; }
    if role == ROLE_TOOL_CALL { return "tool-call"; }
    if role == ROLE_TOOL_RESULT { return "tool-result"; }
    if role == ROLE_CUSTOM { return "custom"; }
    if role == ROLE_BRANCH_SUMMARY { return "branch-summary"; }
    if role == ROLE_COMPACTION_SUMMARY { return "compaction-summary"; }
    return "unknown";
}

fn role_from_name(name: const u8[:]) -> i32 {
    if bytes_eq(name, "user") { return ROLE_USER; }
    if bytes_eq(name, "assistant") { return ROLE_ASSISTANT; }
    if bytes_eq(name, "tool-call") { return ROLE_TOOL_CALL; }
    if bytes_eq(name, "tool-result") { return ROLE_TOOL_RESULT; }
    if bytes_eq(name, "branch-summary") { return ROLE_BRANCH_SUMMARY; }
    if bytes_eq(name, "compaction-summary") { return ROLE_COMPACTION_SUMMARY; }
    return ROLE_CUSTOM;
}

fn reset_all() {
    entries.clear();
    token_prefix.clear();
    text_arena.clear();
    data_arena.clear();
    id_buf.clear();
    path_buf.clear();
    parent_id_buf.clear();
    has_id = false;
    has_path = false;
    has_parent_id = false;
}

fn clear_messages() {
    entries.clear();
    token_prefix.clear();
    text_arena.clear();
    data_arena.clear();
}

fn append_message(
    role:             i32,
    has_text:         bool,
    text:             const u8[:],
    has_data:         bool,
    data_json:        const u8[:],
    has_explicit_est: bool,
    explicit_est:     u64,
) {
    if token_prefix.len == 0 {
        token_prefix.push(0);
    }
    let text_off = text_arena.len;
    let text_len = if has_text { text.len } else { 0 };
    if has_text && text.len > 0 {
        text_arena.append(text);
    }
    let data_off = data_arena.len;
    let data_len = if has_data { data_json.len } else { 0 };
    if has_data && data_json.len > 0 {
        data_arena.append(data_json);
    }
    let est = if has_explicit_est {
        explicit_est
    } else if has_text {
        calibrate_tokens(estimate_tokens(text))
    } else {
        0
    };
    let prev_total = token_prefix[token_prefix.len - 1];
    entries.push(Entry {
        role:           role,
        has_text:       has_text,
        has_data:       has_data,
        text_off:       text_off,
        text_len:       text_len,
        data_off:       data_off,
        data_len:       data_len,
        token_estimate: est,
    });
    token_prefix.push(prev_total + est);
}

fn message_count() -> i64 {
    return entries.len;
}

fn token_estimate_from(start_index_arg: i64) -> u64 {
    let n = entries.len;
    if n == 0 || token_prefix.len <= n {
        return 0;
    }
    var start_index = start_index_arg;
    if start_index < 1 {
        start_index = 1;
    }
    if start_index > n {
        return 0;
    }
    return token_prefix[n] - token_prefix[start_index - 1];
}

fn keep_recent_by_tokens(target_tokens: u64) -> i64 {
    let n = entries.len;
    if n == 0 || token_prefix.len <= n {
        return 0;
    }
    let total = token_prefix[n];
    if target_tokens >= total {
        return n;
    }
    let threshold = total - target_tokens;
    var lo: i64 = 0;
    var hi: i64 = n;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        if token_prefix[mid] < threshold {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    var start = lo + 1;
    if start > n {
        start = n;
    }
    return n - start + 1;
}

fn set_id(present: bool, val: const u8[:]) {
    id_buf.clear();
    has_id = present;
    if present {
        id_buf.append(val);
    }
}

fn set_path(present: bool, val: const u8[:]) {
    path_buf.clear();
    has_path = present;
    if present {
        path_buf.append(val);
    }
}

fn set_parent_id(present: bool, val: const u8[:]) {
    parent_id_buf.clear();
    has_parent_id = present;
    if present {
        parent_id_buf.append(val);
    }
}
