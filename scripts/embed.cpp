/* Build-time asset embedder for psi (zero zlib).
 *
 * Usage:
 *   embed [--table=NAME] [--count=NAME] [--key=NAME] [--raw-keys]
 *         [--luac=PATH] [--cold-section] <file1> [<file2> ...] > out.cpp
 *
 * When --luac=PATH is non-empty, compiles each input Lua file via `luac`
 * (preserving debug line numbers; no -s) into an alignas(8) uncompressed
 * bytecode array suitable for Lua 5.5 zero-copy fixed loading ("B").
 * Otherwise embeds raw bytes directly (with a trailing NUL byte so Lua 5.5
 * external strings work zero-copy). Entries are emitted sorted by key so
 * runtime lookup uses O(log N) binary search. */

#include <algorithm>
#include <cctype>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <string_view>
#include <sys/wait.h>
#include <unistd.h>
#include <vector>

namespace {

struct Entry {
    std::string key;
    std::string sym;
    std::string path;
    std::vector<unsigned char> bytes;
    bool is_bytecode = false;
};

std::string derive_modname(std::string_view path) {
    if (path.starts_with("lua/")) {
        path.remove_prefix(4);
    }
    if (path.ends_with(".lua")) {
        path.remove_suffix(4);
    }
    std::string out(path);
    for (char &c : out) {
        if (c == '/' || c == '\\') {
            c = '.';
        }
    }
    return out;
}

std::string sanitize_symbol(std::string_view key) {
    std::string out;
    out.reserve(key.size());
    for (unsigned char c : key) {
        out.push_back(std::isalnum(c) ? static_cast<char>(c) : '_');
    }
    return out;
}

bool slurp_file(const char *path, std::vector<unsigned char> &out) {
    FILE *f = std::fopen(path, "rb");
    if (f == nullptr) {
        std::perror(path);
        return false;
    }
    if (std::fseek(f, 0, SEEK_END) != 0) {
        std::fclose(f);
        return false;
    }
    const long size = std::ftell(f);
    if (size < 0 || std::fseek(f, 0, SEEK_SET) != 0) {
        std::fclose(f);
        return false;
    }
    out.resize(static_cast<size_t>(size));
    if (size > 0 &&
        std::fread(out.data(), 1u, static_cast<size_t>(size), f) != static_cast<size_t>(size)) {
        std::fclose(f);
        return false;
    }
    std::fclose(f);
    return true;
}

bool compile_luac(
    const std::string &luac_path, const std::string &src_path, std::vector<unsigned char> &out) {
    char tmp_path[] = "/tmp/psi-luac-XXXXXX";
    const int fd = mkstemp(tmp_path);
    if (fd < 0) {
        std::perror("mkstemp");
        return false;
    }
    close(fd);

    const pid_t pid = fork();
    if (pid < 0) {
        std::perror("fork");
        unlink(tmp_path);
        return false;
    }
    if (pid == 0) {
        char *argv[5] = {
            const_cast<char *>(luac_path.c_str()),
            const_cast<char *>("-o"),
            tmp_path,
            const_cast<char *>(src_path.c_str()),
            nullptr,
        };
        execvp(luac_path.c_str(), argv);
        _exit(127);
    }

    int status = 0;
    if (waitpid(pid, &status, 0) < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        std::fprintf(stderr, "embed: luac failed on %s\n", src_path.c_str());
        unlink(tmp_path);
        return false;
    }
    const bool ok = slurp_file(tmp_path, out);
    unlink(tmp_path);
    return ok;
}

void emit_bytes(const std::vector<unsigned char> &bytes, bool append_nul) {
    static constexpr char kHex[] = "0123456789abcdef";
    const size_t total = bytes.size() + (append_nul ? 1u : 0u);
    std::string line;
    line.reserve(128u);
    for (size_t i = 0u; i < total; ++i) {
        if ((i % 16u) == 0u) {
            if (i > 0u) {
                line.push_back(',');
                line.push_back('\n');
                std::fwrite(line.data(), 1u, line.size(), stdout);
                line.clear();
            } else {
                std::fputc('\n', stdout);
            }
            line.append("    ");
        } else {
            line.push_back(',');
        }
        const unsigned char b = (i < bytes.size()) ? bytes[i] : 0u;
        line.append("0x");
        line.push_back(kHex[(b >> 4) & 0xfu]);
        line.push_back(kHex[b & 0xfu]);
    }
    if (!line.empty()) {
        std::fwrite(line.data(), 1u, line.size(), stdout);
    }
}

} // namespace

int main(int argc, char **argv) {
    std::string table_name = "psi_embedded_lua_table";
    std::string count_name;
    std::string fixed_key;
    std::string luac_path;
    bool raw_keys = false;
    bool cold_section = false;

    int first_file = 1;
    while (first_file < argc) {
        const std::string_view arg(argv[first_file]);
        if (arg.starts_with("--table=")) {
            table_name = std::string(arg.substr(8));
            ++first_file;
        } else if (arg.starts_with("--count=")) {
            count_name = std::string(arg.substr(8));
            ++first_file;
        } else if (arg.starts_with("--key=")) {
            fixed_key = std::string(arg.substr(6));
            ++first_file;
        } else if (arg.starts_with("--luac=")) {
            luac_path = std::string(arg.substr(7));
            ++first_file;
        } else if (arg == "--raw-keys") {
            raw_keys = true;
            ++first_file;
        } else if (arg == "--cold-section") {
            cold_section = true;
            ++first_file;
        } else if (arg.starts_with("--")) {
            std::fprintf(stderr, "unknown option: %s\n", argv[first_file]);
            return 1;
        } else {
            break;
        }
    }

    if (first_file >= argc) {
        std::fprintf(stderr,
            "usage: %s [--table=NAME] [--count=NAME] [--key=NAME] [--raw-keys] "
            "[--luac=PATH] [--cold-section] <file1> [<file2> ...]\n",
            argv[0]);
        return 1;
    }
    if (!fixed_key.empty() && argc - first_file != 1) {
        std::fprintf(stderr, "embed: --key requires exactly one input file\n");
        return 1;
    }
    if (count_name.empty()) {
        constexpr std::string_view kSuffix = "_table";
        if (table_name.ends_with(kSuffix)) {
            count_name = table_name.substr(0, table_name.size() - kSuffix.size()) + "_count";
        } else {
            count_name = table_name + "_count";
        }
    }

    std::vector<Entry> entries;
    entries.reserve(static_cast<size_t>(argc - first_file));
    for (int i = first_file; i < argc; ++i) {
        Entry e;
        e.path = argv[i];
        if (!fixed_key.empty()) {
            e.key = fixed_key;
        } else if (raw_keys) {
            e.key = e.path;
        } else {
            e.key = derive_modname(e.path);
        }
        e.sym = sanitize_symbol(e.key);
        if (!luac_path.empty()) {
            if (!compile_luac(luac_path, e.path, e.bytes)) {
                return 1;
            }
            e.is_bytecode = true;
        } else {
            if (!slurp_file(e.path.c_str(), e.bytes)) {
                return 1;
            }
            e.is_bytecode = false;
        }
        entries.push_back(std::move(e));
    }

    std::sort(entries.begin(), entries.end(),
        [](const Entry &a, const Entry &b) { return a.key < b.key; });

    std::printf("/* Auto-generated by scripts/embed.cpp; do not edit. */\n");
    std::printf("#include <cstddef>\n");
    std::printf("#include \"psi/embedded_data.hpp\"\n\n");
    if (cold_section) {
        std::printf("#if defined(__linux__) && (defined(__clang__) || defined(__GNUC__))\n");
        std::printf("#define PSI_COLD_RODATA __attribute__((section(\".rodata.psi_cold\")))\n");
        std::printf("#else\n");
        std::printf("#define PSI_COLD_RODATA\n");
        std::printf("#endif\n\n");
    }

    for (size_t idx = 0u; idx < entries.size(); ++idx) {
        const Entry &e = entries[idx];
        if (e.is_bytecode) {
            std::printf(
                "alignas(8) static const unsigned char emb_%zu_%s_data[] = {", idx, e.sym.c_str());
            emit_bytes(e.bytes, false);
        } else if (cold_section) {
            std::printf("PSI_COLD_RODATA static const unsigned char emb_%zu_%s_data[] = {", idx,
                e.sym.c_str());
            emit_bytes(e.bytes, true);
        } else {
            std::printf("static const unsigned char emb_%zu_%s_data[] = {", idx, e.sym.c_str());
            emit_bytes(e.bytes, true);
        }
        std::printf("\n};\n\n");
    }

    std::printf("const psi_embedded_data %s[] = {\n", table_name.c_str());
    for (size_t idx = 0u; idx < entries.size(); ++idx) {
        const Entry &e = entries[idx];
        std::printf("    {\"%s\", emb_%zu_%s_data, %zuu, %d},\n", e.key.c_str(), idx, e.sym.c_str(),
            e.bytes.size(), e.is_bytecode ? 1 : 0);
    }
    std::printf("    {nullptr, nullptr, 0u, 0}\n");
    std::printf("};\n\n");
    std::printf("const size_t %s = %zuu;\n", count_name.c_str(), entries.size());
    return 0;
}
