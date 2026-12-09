namespace path;

fn is_ascii_alpha(b: u8) -> bool {
    return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z');
}

fn is_sep(b: u8) -> bool {
    return b == '/' || b == '\\';
}

fn is_abs(p: const u8[:]) -> bool {
    if p.len == 0 {
        return false;
    }
    if p[0] == '/' {
        return true;
    }
    if p.len >= 3 && is_ascii_alpha(p[0]) && p[1] == ':' && is_sep(p[2]) {
        return true;
    }
    return false;
}

fn join_into(out: u8[>..]&, base: const u8[:], name: const u8[:]) {
    out.clear();
    if base.len == 0 || is_abs(name) || (base.len == 1 && base[0] == '.') {
        out.append(name);
        return;
    }
    if name.len == 0 {
        out.append(base);
        return;
    }
    out.append(base);
    if !is_sep(base[base.len - 1]) {
        out.push('/');
    }
    out.append(name);
}

fn expand_into(out: u8[>..]&, p: const u8[:], home: const u8[:]) {
    out.clear();
    var start: i64 = 0;
    if p.len > 0 && p[0] == '@' {
        start = 1;
    }
    let rest = p[start..];
    if rest.len == 0 || rest[0] != '~' || (rest.len > 1 && rest[1] != '/') {
        out.append(rest);
        return;
    }
    if home.len == 0 {
        out.append(rest);
        return;
    }
    if rest.len == 1 {
        out.append(home);
        return;
    }
    join_into(out, home, rest[2..]);
}

fn resolve_into(out: u8[>..]&, p: const u8[:], home: const u8[:], cwd: const u8[:]) {
    var expanded: u8[>..] = [];
    expand_into(expanded, p, home);
    if is_abs(expanded) {
        out.clear();
        out.append(expanded);
        return;
    }
    join_into(out, cwd, expanded);
}

fn parent_into(out: u8[>..]&, p: const u8[:]) {
    out.clear();
    if p.len == 0 {
        out.push('.');
        return;
    }
    var end = p.len;
    while end > 1 && is_sep(p[end - 1]) {
        end -= 1;
    }
    var sep_idx = end;
    while sep_idx > 0 && !is_sep(p[sep_idx - 1]) {
        sep_idx -= 1;
    }
    if sep_idx == 0 {
        out.push('.');
        return;
    }
    var parent_end = sep_idx;
    while parent_end > 1 && is_sep(p[parent_end - 1]) {
        parent_end -= 1;
    }
    if parent_end == 1 && is_sep(p[0]) {
        out.push('/');
        return;
    }
    out.append(p[0..parent_end]);
}

fn shell_quote_into(out: u8[>..]&, text: const u8[:]) {
    out.clear();
    out.push('\'');
    for b in text {
        if b == '\'' {
            out.append("'\\''");
        } else {
            out.push(b);
        }
    }
    out.push('\'');
}
