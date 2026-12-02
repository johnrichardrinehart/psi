use flate2::Compression;
use flate2::write::ZlibEncoder;
use std::env;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

fn pkg_config_bin() -> String {
    if let Ok(target) = env::var("TARGET") {
        let norm = target.replace('-', "_");
        for key in [
            format!("PKG_CONFIG_{norm}"),
            format!("PKG_CONFIG_{}", norm.to_ascii_uppercase()),
        ] {
            if let Ok(v) = env::var(&key)
                && !v.is_empty()
            {
                return v;
            }
        }
    }
    if let Ok(v) = env::var("PKG_CONFIG")
        && !v.is_empty()
    {
        return v;
    }
    "pkg-config".to_string()
}

fn pkg_config_variable(pkg: &str, var: &str) -> Option<String> {
    let out = Command::new(pkg_config_bin())
        .args(["--variable", var, pkg])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if s.is_empty() { None } else { Some(s) }
}

fn emit_static_archive_path(path: &Path) {
    if let (Some(parent), Some(fname)) = (path.parent(), path.file_name().and_then(|s| s.to_str()))
        && let Some(stem) = fname.strip_prefix("lib").and_then(|s| s.strip_suffix(".a"))
    {
        println!("cargo:rustc-link-search=native={}", parent.display());
        println!("cargo:rustc-link-lib=static={stem}");
        return;
    }
    println!("cargo:rustc-link-arg={}", path.display());
}

fn pkg_config_link(pkg: &str, fallback_lib: &str, static_mode: bool) {
    let mut cmd = Command::new(pkg_config_bin());
    if static_mode {
        cmd.arg("--static");
    }
    cmd.arg("--libs").arg(pkg);

    let output = match cmd.output() {
        Ok(out) if out.status.success() => out,
        _ => {
            if static_mode {
                println!("cargo:rustc-link-lib=static={fallback_lib}");
            } else {
                println!("cargo:rustc-link-lib={fallback_lib}");
            }
            return;
        }
    };

    let stdout = String::from_utf8_lossy(&output.stdout);
    for token in stdout.split_whitespace() {
        if let Some(dir) = token.strip_prefix("-L") {
            if !dir.is_empty() {
                println!("cargo:rustc-link-search=native={dir}");
            }
        } else if let Some(lib) = token.strip_prefix("-l") {
            if !lib.is_empty() {
                if static_mode && lib == fallback_lib {
                    println!("cargo:rustc-link-lib=static={lib}");
                } else {
                    println!("cargo:rustc-link-lib={lib}");
                }
            }
        } else if token.ends_with(".a") {
            emit_static_archive_path(Path::new(token));
        } else if token.starts_with("-Wl,") {
            println!("cargo:rustc-link-arg={token}");
        }
    }
}

fn env_flag_true(key: &str) -> bool {
    env::var(key)
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
        .unwrap_or(false)
}

fn collect_lua_files(root: &Path, dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let mut items: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
    items.sort();
    for path in items {
        if path.is_dir() {
            collect_lua_files(root, &path, out);
        } else if path.extension().and_then(|e| e.to_str()) == Some("lua")
            && let Ok(rel) = path.strip_prefix(root)
        {
            out.push(rel.to_path_buf());
        }
    }
}

fn derive_modname(rel: &Path) -> String {
    let s = rel.to_string_lossy().replace('\\', "/");
    let s = s.strip_prefix("lua/").unwrap_or(&s);
    let s = s.strip_suffix(".lua").unwrap_or(s);
    s.replace('/', ".")
}

fn emit_embedded_table(
    manifest_dir: &Path,
    out_dir: &Path,
    blob_dir: &Path,
    table_name: &str,
    entries: &[(String, PathBuf)],
) -> String {
    let mut code = format!("pub static {table_name}: &[EmbeddedEntry] = &[\n");
    for (idx, (key, rel_path)) in entries.iter().enumerate() {
        let full = manifest_dir.join(rel_path);
        println!("cargo:rerun-if-changed={}", full.display());
        let raw =
            fs::read(&full).unwrap_or_else(|e| panic!("failed to read {}: {e}", full.display()));
        let mut encoder = ZlibEncoder::new(Vec::new(), Compression::best());
        encoder
            .write_all(&raw)
            .expect("failed to compress embedded asset");
        let compressed = encoder.finish().expect("failed to finish zlib stream");

        let blob_name = format!("{table_name}_{idx}.zlib");
        let blob_path = blob_dir.join(&blob_name);
        fs::write(&blob_path, &compressed).expect("failed to write compressed blob");

        let rel_blob = blob_path
            .strip_prefix(out_dir)
            .unwrap()
            .to_string_lossy()
            .replace('\\', "/");
        code.push_str(&format!(
            "    EmbeddedEntry {{ name: {key:?}, data: include_bytes!(concat!(env!(\"OUT_DIR\"), \"/{rel_blob}\")), raw_len: {} }},\n",
            raw.len()
        ));
    }
    code.push_str("];\n");
    code
}

fn find_lua55_interpreter() -> Option<String> {
    let mut candidates = Vec::new();
    if let Ok(v) = env::var("PSI_BUILD_LUA")
        && !v.is_empty()
    {
        candidates.push(v);
    }
    candidates.push("lua".to_string());
    candidates.push("lua5.5".to_string());

    for bin in candidates {
        let Ok(out) = Command::new(&bin).arg("-v").output() else {
            continue;
        };
        if !out.status.success() {
            continue;
        }
        let ver = format!(
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        if ver.contains("Lua 5.5") {
            return Some(bin);
        }
    }
    None
}

fn find_luac55() -> Option<String> {
    let mut candidates = Vec::new();
    if let Ok(v) = env::var("PSI_BUILD_LUAC")
        && !v.is_empty()
    {
        candidates.push(v);
    }
    candidates.push("luac".to_string());
    candidates.push("luac5.5".to_string());

    for bin in candidates {
        let Ok(out) = Command::new(&bin).arg("-v").output() else {
            continue;
        };
        if !out.status.success() {
            continue;
        }
        let ver = format!(
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        if ver.contains("Lua 5.5") {
            return Some(bin);
        }
    }
    None
}

fn compile_lua_bytecode_via_lua(
    lua_bin: &str,
    manifest_dir: &Path,
    bc_dir: &Path,
    entries: &[(String, PathBuf)],
) -> Result<Vec<PathBuf>, String> {
    // Compile all Lua modules in a single Lua 5.5 process via string.dump(fn, false)
    // so full line/debug info is preserved and chunk names match runtime expectations.
    let compiler = r#"
assert(_VERSION == "Lua 5.5", "expected Lua 5.5, got " .. tostring(_VERSION))
for line in io.lines() do
  if line ~= "" then
    local name, in_path, out_path = line:match("^([^\t]+)\t([^\t]+)\t(.+)$")
    assert(name and in_path and out_path, "malformed manifest line: " .. line)
    local f = assert(io.open(in_path, "rb"))
    local src = f:read("a")
    f:close()
    local chunkname = (name == "boot") and "=boot" or name
    local fn, err = load(src, chunkname, "t")
    assert(fn, "compile failed for " .. name .. ": " .. tostring(err))
    local dump = string.dump(fn, false)
    local out = assert(io.open(out_path, "wb"))
    out:write(dump)
    out:close()
  end
end
"#;
    let mut manifest = String::new();
    let mut out_paths = Vec::with_capacity(entries.len());
    for (idx, (key, rel_path)) in entries.iter().enumerate() {
        let full = manifest_dir.join(rel_path);
        let out_path = bc_dir.join(format!("BC_{idx}.luac"));
        manifest.push_str(&format!(
            "{key}\t{}\t{}\n",
            full.display(),
            out_path.display()
        ));
        out_paths.push(out_path);
    }

    let mut child = Command::new(lua_bin)
        .args(["-e", compiler])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("failed to spawn {lua_bin}: {e}"))?;

    if let Some(mut stdin) = child.stdin.take() {
        stdin
            .write_all(manifest.as_bytes())
            .map_err(|e| format!("failed to write bytecode manifest: {e}"))?;
    }
    let output = child
        .wait_with_output()
        .map_err(|e| format!("failed to wait for {lua_bin}: {e}"))?;
    if !output.status.success() {
        return Err(format!(
            "{lua_bin} bytecode compile failed: {}",
            String::from_utf8_lossy(&output.stderr)
        ));
    }
    Ok(out_paths)
}

fn compile_lua_bytecode_via_luac(
    luac_bin: &str,
    manifest_dir: &Path,
    bc_dir: &Path,
    entries: &[(String, PathBuf)],
) -> Result<Vec<PathBuf>, String> {
    let mut out_paths = Vec::with_capacity(entries.len());
    for (idx, (_key, rel_path)) in entries.iter().enumerate() {
        let out_path = bc_dir.join(format!("BC_{idx}.luac"));
        let status = Command::new(luac_bin)
            .current_dir(manifest_dir)
            .arg("-o")
            .arg(&out_path)
            .arg(rel_path)
            .status()
            .map_err(|e| format!("failed to spawn {luac_bin}: {e}"))?;
        if !status.success() {
            return Err(format!(
                "{luac_bin} failed on {} with status {status}",
                rel_path.display()
            ));
        }
        out_paths.push(out_path);
    }
    Ok(out_paths)
}

fn emit_bytecode_table(
    manifest_dir: &Path,
    out_dir: &Path,
    bc_dir: &Path,
    entries: &[(String, PathBuf)],
) -> String {
    // Only precompile when host and target share 64-bit little-endian Lua 5.5 ABI.
    let target_endian = env::var("CARGO_CFG_TARGET_ENDIAN").unwrap_or_default();
    let target_width = env::var("CARGO_CFG_TARGET_POINTER_WIDTH").unwrap_or_default();
    let host_matches_target = cfg!(target_endian = "little")
        && cfg!(target_pointer_width = "64")
        && target_endian == "little"
        && target_width == "64";

    if !host_matches_target || env_flag_true("PSI_DISABLE_BYTECODE") {
        return "pub static EMBEDDED_LUA_BYTECODE: &[EmbeddedBytecode] = &[];\n".to_string();
    }

    let compiled = if let Some(lua_bin) = find_lua55_interpreter() {
        compile_lua_bytecode_via_lua(&lua_bin, manifest_dir, bc_dir, entries)
    } else if let Some(luac_bin) = find_luac55() {
        compile_lua_bytecode_via_luac(&luac_bin, manifest_dir, bc_dir, entries)
    } else if env_flag_true("PSI_ALLOW_NO_BYTECODE") {
        return "pub static EMBEDDED_LUA_BYTECODE: &[EmbeddedBytecode] = &[];\n".to_string();
    } else {
        panic!(
            "Lua 5.5 interpreter (`lua`) or compiler (`luac`) not found on PATH; set PSI_BUILD_LUA or PSI_BUILD_LUAC"
        );
    };

    let out_paths = compiled.expect("failed to precompile embedded Lua 5.5 bytecode");
    let mut code = String::from("pub static EMBEDDED_LUA_BYTECODE: &[EmbeddedBytecode] = &[\n");
    for ((key, _), bc_path) in entries.iter().zip(out_paths.iter()) {
        let rel_bc = bc_path
            .strip_prefix(out_dir)
            .unwrap()
            .to_string_lossy()
            .replace('\\', "/");
        code.push_str(&format!(
            "    EmbeddedBytecode {{ name: {key:?}, data: include_bytes!(concat!(env!(\"OUT_DIR\"), \"/{rel_bc}\")) }},\n"
        ));
    }
    code.push_str("];\n");
    code
}

fn resolve_libcurl_path() -> String {
    if let Ok(path) = env::var("PSI_LIBCURL_PATH")
        && !path.is_empty()
    {
        return path;
    }
    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_else(|_| "linux".into());
    let soname = if target_os == "macos" {
        "libcurl.4.dylib"
    } else {
        "libcurl.so.4"
    };
    if let Some(libdir) = pkg_config_variable("libcurl", "libdir") {
        let candidate = Path::new(&libdir).join(soname);
        if candidate.exists() {
            return candidate.to_string_lossy().into_owned();
        }
    }
    soname.to_string()
}

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=PSI_GIT_COMMIT");
    println!("cargo:rerun-if-env-changed=PSI_LUA_BOOT_FILE");
    println!("cargo:rerun-if-env-changed=PSI_CA_BUNDLE_FILE");
    println!("cargo:rerun-if-env-changed=PSI_LIBCURL_PATH");
    println!("cargo:rerun-if-env-changed=PSI_LUA_STATIC");
    println!("cargo:rerun-if-env-changed=PSI_ZLIB_STATIC");
    println!("cargo:rerun-if-env-changed=PSI_BUILD_LUA");
    println!("cargo:rerun-if-env-changed=PSI_BUILD_LUAC");
    println!("cargo:rerun-if-env-changed=PSI_DISABLE_BYTECODE");
    println!("cargo:rerun-if-env-changed=LIBGHOSTTY_VT_STATIC");
    println!("cargo:rerun-if-env-changed=PKG_CONFIG_PATH");

    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    let blob_dir = out_dir.join("emb");
    let bc_dir = out_dir.join("bc");
    fs::create_dir_all(&blob_dir).expect("failed to create OUT_DIR/emb");
    fs::create_dir_all(&bc_dir).expect("failed to create OUT_DIR/bc");

    // Link Lua 5.5 (static liblua.a when PSI_LUA_STATIC=1 to eliminate ld.so & PLT overhead).
    if env_flag_true("PSI_LUA_STATIC") {
        if let Some(libdir) = pkg_config_variable("lua5.5", "libdir") {
            let archive = Path::new(&libdir).join("liblua.a");
            if archive.exists() {
                emit_static_archive_path(&archive);
            } else {
                println!("cargo:rustc-link-search=native={libdir}");
                println!("cargo:rustc-link-lib=static=lua");
            }
        } else {
            println!("cargo:rustc-link-lib=static=lua");
        }
        println!("cargo:rustc-link-lib=m");
    } else {
        pkg_config_link("lua5.5", "lua", false);
    }

    // Link zlib (prefer static libz.a when available so libz.so.1 is not in DT_NEEDED).
    let static_zlib = env_flag_true("PSI_ZLIB_STATIC")
        || pkg_config_variable("zlib", "libdir")
            .map(|d| Path::new(&d).join("libz.a").exists())
            .unwrap_or(false);
    if static_zlib {
        if let Some(libdir) = pkg_config_variable("zlib", "libdir") {
            let archive = Path::new(&libdir).join("libz.a");
            if archive.exists() {
                emit_static_archive_path(&archive);
            } else {
                pkg_config_link("zlib", "z", true);
            }
        } else {
            pkg_config_link("zlib", "z", true);
        }
    } else {
        pkg_config_link("zlib", "z", false);
    }

    // libcurl is NEVER linked directly; bake its runtime path for lazy dlopen in src/http.rs.
    let libcurl_path = resolve_libcurl_path();
    println!("cargo:rustc-env=PSI_LIBCURL_PATH={libcurl_path}");

    if env::var_os("CARGO_FEATURE_GHOSTTY_VT").is_some() {
        if env_flag_true("LIBGHOSTTY_VT_STATIC") {
            pkg_config_link("libghostty-vt-static", "ghostty-vt", true);
        } else {
            pkg_config_link("libghostty-vt", "ghostty-vt", false);
        }
    }

    // Collect embedded Lua modules (sorted by modname for binary search).
    let mut lua_paths = Vec::new();
    let boot_rel = PathBuf::from("lua/boot.lua");
    if manifest_dir.join(&boot_rel).exists() {
        lua_paths.push(boot_rel);
    }
    let psi_lua_dir = manifest_dir.join("lua/psi");
    println!("cargo:rerun-if-changed={}", psi_lua_dir.display());
    collect_lua_files(&manifest_dir, &psi_lua_dir, &mut lua_paths);
    let mut lua_entries: Vec<(String, PathBuf)> = lua_paths
        .into_iter()
        .map(|p| (derive_modname(&p), p))
        .collect();
    lua_entries.sort_by(|a, b| a.0.cmp(&b.0));

    // Collect embedded docs (sorted by key).
    let mut doc_entries = Vec::new();
    let readme = PathBuf::from("README.md");
    if manifest_dir.join(&readme).exists() {
        doc_entries.push(("README.md".to_string(), readme));
    }
    let docs_dir = manifest_dir.join("docs");
    println!("cargo:rerun-if-changed={}", docs_dir.display());
    if let Ok(entries) = fs::read_dir(&docs_dir) {
        let mut docs: Vec<PathBuf> = entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("md"))
            .collect();
        docs.sort();
        for p in docs {
            if let Ok(rel) = p.strip_prefix(&manifest_dir) {
                let key = rel.to_string_lossy().replace('\\', "/");
                doc_entries.push((key, rel.to_path_buf()));
            }
        }
    }
    doc_entries.sort_by(|a, b| a.0.cmp(&b.0));

    let mut generated = String::new();
    generated.push_str(&emit_bytecode_table(
        &manifest_dir,
        &out_dir,
        &bc_dir,
        &lua_entries,
    ));
    generated.push('\n');
    generated.push_str(&emit_embedded_table(
        &manifest_dir,
        &out_dir,
        &blob_dir,
        "EMBEDDED_LUA",
        &lua_entries,
    ));
    generated.push('\n');
    generated.push_str(&emit_embedded_table(
        &manifest_dir,
        &out_dir,
        &blob_dir,
        "EMBEDDED_DOCS",
        &doc_entries,
    ));
    fs::write(out_dir.join("embedded_data.rs"), generated)
        .expect("failed to write embedded_data.rs");

    // Build metadata environment variables.
    let git_commit = env::var("PSI_GIT_COMMIT").unwrap_or_else(|_| {
        Command::new("git")
            .args(["rev-parse", "--short", "HEAD"])
            .current_dir(&manifest_dir)
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "unknown".to_string())
    });
    println!("cargo:rustc-env=PSI_GIT_COMMIT={git_commit}");

    let lua_boot_file = env::var("PSI_LUA_BOOT_FILE").unwrap_or_default();
    println!("cargo:rustc-env=PSI_LUA_BOOT_FILE={lua_boot_file}");

    let ca_bundle = env::var("PSI_CA_BUNDLE_FILE").unwrap_or_else(|_| {
        Command::new("curl-config")
            .arg("--ca")
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
            .unwrap_or_default()
    });
    println!("cargo:rustc-env=PSI_CA_BUNDLE_FILE={ca_bundle}");
}
