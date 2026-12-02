use std::ffi::{c_int, c_ulong};

pub struct EmbeddedEntry {
    pub name: &'static str,
    pub data: &'static [u8],
    pub raw_len: usize,
}

pub struct EmbeddedBytecode {
    pub name: &'static str,
    pub data: &'static [u8],
}

include!(concat!(env!("OUT_DIR"), "/embedded_data.rs"));

unsafe extern "C" {
    fn uncompress(
        dest: *mut u8,
        dest_len: *mut c_ulong,
        source: *const u8,
        source_len: c_ulong,
    ) -> c_int;
}

const Z_OK: c_int = 0;

#[cold]
pub fn inflate(entry: &EmbeddedEntry) -> Option<Vec<u8>> {
    let mut out = vec![0u8; entry.raw_len];
    let mut dest_len = entry.raw_len as c_ulong;
    let rc = unsafe {
        uncompress(
            out.as_mut_ptr(),
            &mut dest_len,
            entry.data.as_ptr(),
            entry.data.len() as c_ulong,
        )
    };
    if rc != Z_OK || dest_len as usize != entry.raw_len {
        eprintln!(
            "psi: inflate failed for {} (zlib {}, {}/{})",
            entry.name, rc, dest_len, entry.raw_len
        );
        return None;
    }
    Some(out)
}

#[inline]
pub fn find_lua_bytecode(name: &str) -> Option<&'static [u8]> {
    EMBEDDED_LUA_BYTECODE
        .binary_search_by_key(&name, |e| e.name)
        .ok()
        .map(|idx| EMBEDDED_LUA_BYTECODE[idx].data)
}

pub fn has_precompiled_bytecode() -> bool {
    !EMBEDDED_LUA_BYTECODE.is_empty()
}

pub fn find_lua(name: &str) -> Option<&'static EmbeddedEntry> {
    EMBEDDED_LUA
        .binary_search_by_key(&name, |e| e.name)
        .ok()
        .map(|idx| &EMBEDDED_LUA[idx])
}

pub fn find_doc(name: &str) -> Option<&'static EmbeddedEntry> {
    EMBEDDED_DOCS
        .binary_search_by_key(&name, |e| e.name)
        .ok()
        .map(|idx| &EMBEDDED_DOCS[idx])
}

pub fn lua_names() -> impl Iterator<Item = &'static str> {
    EMBEDDED_LUA.iter().map(|e| e.name)
}

pub fn doc_names() -> impl Iterator<Item = &'static str> {
    EMBEDDED_DOCS.iter().map(|e| e.name)
}
