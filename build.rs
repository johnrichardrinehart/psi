use flate2::Compression;
use flate2::write::ZlibEncoder;
use std::env;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;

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

fn pkg_config_link(pkg: &str, fallback_lib: &str, static_mode: bool) {
    let mut cmd = Command::new(pkg_config_bin());
    if static_mode {
        cmd.arg("--static");
    }
    cmd.arg("--libs").arg(pkg);

    let output = match cmd.output() {
        Ok(out) if out.status.success() => out,
        _ => {
            println!("cargo:rustc-link-lib={fallback_lib}");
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
                println!("cargo:rustc-link-lib={lib}");
            }
        } else if token.ends_with(".a") || token.starts_with("-Wl,") {
            println!("cargo:rustc-link-arg={token}");
        }
    }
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

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=PSI_GIT_COMMIT");
    println!("cargo:rerun-if-env-changed=PSI_LUA_BOOT_FILE");
    println!("cargo:rerun-if-env-changed=PSI_CA_BUNDLE_FILE");
    println!("cargo:rerun-if-env-changed=LIBGHOSTTY_VT_STATIC");
    println!("cargo:rerun-if-env-changed=PKG_CONFIG_PATH");

    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    let blob_dir = out_dir.join("emb");
    fs::create_dir_all(&blob_dir).expect("failed to create OUT_DIR/emb");

    // Link native libraries via pkg-config.
    pkg_config_link("lua5.5", "lua", false);
    pkg_config_link("libcurl", "curl", false);
    pkg_config_link("zlib", "z", false);

    if env::var_os("CARGO_FEATURE_GHOSTTY_VT").is_some() {
        let static_vt = env::var("LIBGHOSTTY_VT_STATIC")
            .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
            .unwrap_or(false);
        if static_vt {
            pkg_config_link("libghostty-vt-static", "ghostty-vt", true);
        } else {
            pkg_config_link("libghostty-vt", "ghostty-vt", false);
        }
    }

    // Collect embedded Lua modules.
    let mut lua_paths = Vec::new();
    let boot_rel = PathBuf::from("lua/boot.lua");
    if manifest_dir.join(&boot_rel).exists() {
        lua_paths.push(boot_rel);
    }
    let psi_lua_dir = manifest_dir.join("lua/psi");
    println!("cargo:rerun-if-changed={}", psi_lua_dir.display());
    collect_lua_files(&manifest_dir, &psi_lua_dir, &mut lua_paths);
    let lua_entries: Vec<(String, PathBuf)> = lua_paths
        .into_iter()
        .map(|p| (derive_modname(&p), p))
        .collect();

    // Collect embedded docs.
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

    let mut generated = String::new();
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
