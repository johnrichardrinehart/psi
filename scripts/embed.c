/* Build-time asset embedder for psi (zero zlib).
 *
 * Usage:
 *   embed [--table=NAME] [--count=NAME] [--key=NAME] [--raw-keys]
 *         [--luac=PATH] [--cold-section] <file1> [<file2> ...] > out.c
 *
 * When --luac=PATH is non-empty, compiles each input Lua file via `luac`
 * into an _Alignas(8) uncompressed bytecode array suitable for Lua 5.5
 * zero-copy fixed loading ("B"). Otherwise embeds raw bytes directly (with
 * a trailing NUL byte). Entries are sorted by key for O(log N) binary search.
 */

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

struct entry {
    char *key;
    char *sym;
    const char *path;
    unsigned char *bytes;
    size_t len;
    int is_bytecode;
};

static char *xstrdup(const char *s) {
    size_t n = strlen(s);
    char *p = (char *)malloc(n + 1u);
    if (p == NULL) {
        fprintf(stderr, "embed: out of memory\n");
        exit(1);
    }
    memcpy(p, s, n + 1u);
    return p;
}

static char *derive_modname(const char *path) {
    size_t len = strlen(path);
    const char *start = path;
    if (len >= 4u && memcmp(start, "lua/", 4u) == 0) {
        start += 4u;
        len -= 4u;
    }
    if (len >= 4u && memcmp(start + len - 4u, ".lua", 4u) == 0) {
        len -= 4u;
    }
    char *out = (char *)malloc(len + 1u);
    if (out == NULL) {
        fprintf(stderr, "embed: out of memory\n");
        exit(1);
    }
    for (size_t i = 0u; i < len; i++) {
        char c = start[i];
        out[i] = (c == '/' || c == '\\') ? '.' : c;
    }
    out[len] = '\0';
    return out;
}

static char *sanitize_symbol(const char *key) {
    size_t len = strlen(key);
    char *out = (char *)malloc(len + 1u);
    if (out == NULL) {
        fprintf(stderr, "embed: out of memory\n");
        exit(1);
    }
    for (size_t i = 0u; i < len; i++) {
        unsigned char c = (unsigned char)key[i];
        out[i] = isalnum(c) ? (char)c : '_';
    }
    out[len] = '\0';
    return out;
}

static int slurp_file(const char *path, unsigned char **out_bytes, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (f == NULL) {
        perror(path);
        return 0;
    }
    if (fseek(f, 0L, SEEK_END) != 0) {
        fclose(f);
        return 0;
    }
    long size = ftell(f);
    if (size < 0L || fseek(f, 0L, SEEK_SET) != 0) {
        fclose(f);
        return 0;
    }
    size_t ulen = (size_t)size;
    unsigned char *buf = (unsigned char *)malloc(ulen > 0u ? ulen : 1u);
    if (buf == NULL) {
        fclose(f);
        return 0;
    }
    if (ulen > 0u && fread(buf, 1u, ulen, f) != ulen) {
        free(buf);
        fclose(f);
        return 0;
    }
    fclose(f);
    *out_bytes = buf;
    *out_len = ulen;
    return 1;
}

static int compile_luac(
    const char *luac_path, const char *src_path, unsigned char **out_bytes, size_t *out_len) {
    char tmp_path[] = "/tmp/psi-luac-XXXXXX";
    int fd = mkstemp(tmp_path);
    if (fd < 0) {
        perror("mkstemp");
        return 0;
    }
    close(fd);

    pid_t pid = fork();
    if (pid < 0) {
        perror("fork");
        unlink(tmp_path);
        return 0;
    }
    if (pid == 0) {
        char *argv[5];
        argv[0] = (char *)luac_path;
        argv[1] = (char *)"-o";
        argv[2] = tmp_path;
        argv[3] = (char *)src_path;
        argv[4] = NULL;
        execvp(luac_path, argv);
        _exit(127);
    }

    int status = 0;
    if (waitpid(pid, &status, 0) < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        fprintf(stderr, "embed: luac failed on %s\n", src_path);
        unlink(tmp_path);
        return 0;
    }
    int ok = slurp_file(tmp_path, out_bytes, out_len);
    unlink(tmp_path);
    return ok;
}

static int cmp_entry(const void *a, const void *b) {
    const struct entry *ea = (const struct entry *)a;
    const struct entry *eb = (const struct entry *)b;
    return strcmp(ea->key, eb->key);
}

static void emit_bytes(const unsigned char *bytes, size_t len, int append_nul) {
    static const char kHex[] = "0123456789abcdef";
    size_t total = len + (append_nul ? 1u : 0u);
    char line[160];
    size_t pos = 0u;
    for (size_t i = 0u; i < total; i++) {
        if ((i % 16u) == 0u) {
            if (i > 0u) {
                line[pos++] = ',';
                line[pos++] = '\n';
                fwrite(line, 1u, pos, stdout);
                pos = 0u;
            } else {
                fputc('\n', stdout);
            }
            memcpy(line + pos, "    ", 4u);
            pos += 4u;
        } else {
            line[pos++] = ',';
        }
        unsigned char b = (i < len) ? bytes[i] : 0u;
        line[pos++] = '0';
        line[pos++] = 'x';
        line[pos++] = kHex[(b >> 4) & 0xfu];
        line[pos++] = kHex[b & 0xfu];
    }
    if (pos > 0u) {
        fwrite(line, 1u, pos, stdout);
    }
}

int main(int argc, char **argv) {
    const char *table_name = "psi_embedded_lua_table";
    const char *count_name = NULL;
    char *derived_count_name = NULL;
    const char *fixed_key = NULL;
    const char *luac_path = NULL;
    int raw_keys = 0;
    int cold_section = 0;

    int first_file = 1;
    while (first_file < argc) {
        const char *arg = argv[first_file];
        if (strncmp(arg, "--table=", 8u) == 0) {
            table_name = arg + 8u;
            first_file++;
        } else if (strncmp(arg, "--count=", 8u) == 0) {
            count_name = arg + 8u;
            first_file++;
        } else if (strncmp(arg, "--key=", 6u) == 0) {
            fixed_key = arg + 6u;
            first_file++;
        } else if (strncmp(arg, "--luac=", 7u) == 0) {
            luac_path = arg + 7u;
            first_file++;
        } else if (strcmp(arg, "--raw-keys") == 0) {
            raw_keys = 1;
            first_file++;
        } else if (strcmp(arg, "--cold-section") == 0) {
            cold_section = 1;
            first_file++;
        } else if (strncmp(arg, "--", 2u) == 0) {
            fprintf(stderr, "unknown option: %s\n", arg);
            return 1;
        } else {
            break;
        }
    }

    if (first_file >= argc) {
        fprintf(stderr,
            "usage: %s [--table=NAME] [--count=NAME] [--key=NAME] [--raw-keys] "
            "[--luac=PATH] [--cold-section] <file1> [<file2> ...]\n",
            argv[0]);
        return 1;
    }
    if (fixed_key != NULL && fixed_key[0] != '\0' && argc - first_file != 1) {
        fprintf(stderr, "embed: --key requires exactly one input file\n");
        return 1;
    }
    if (count_name == NULL || count_name[0] == '\0') {
        size_t tlen = strlen(table_name);
        if (tlen >= 6u && strcmp(table_name + tlen - 6u, "_table") == 0) {
            derived_count_name = (char *)malloc(tlen + 8u);
            memcpy(derived_count_name, table_name, tlen - 6u);
            strcpy(derived_count_name + tlen - 6u, "_count");
        } else {
            derived_count_name = (char *)malloc(tlen + 8u);
            sprintf(derived_count_name, "%s_count", table_name);
        }
        count_name = derived_count_name;
    }

    size_t count = (size_t)(argc - first_file);
    struct entry *entries = (struct entry *)calloc(count, sizeof(struct entry));
    if (entries == NULL) {
        fprintf(stderr, "embed: out of memory\n");
        return 1;
    }

    for (size_t i = 0u; i < count; i++) {
        struct entry *e = &entries[i];
        e->path = argv[first_file + (int)i];
        if (fixed_key != NULL && fixed_key[0] != '\0') {
            e->key = xstrdup(fixed_key);
        } else if (raw_keys) {
            e->key = xstrdup(e->path);
        } else {
            e->key = derive_modname(e->path);
        }
        e->sym = sanitize_symbol(e->key);
        if (luac_path != NULL && luac_path[0] != '\0') {
            if (!compile_luac(luac_path, e->path, &e->bytes, &e->len)) {
                return 1;
            }
            e->is_bytecode = 1;
        } else {
            if (!slurp_file(e->path, &e->bytes, &e->len)) {
                return 1;
            }
            e->is_bytecode = 0;
        }
    }

    qsort(entries, count, sizeof(struct entry), cmp_entry);

    printf("/* Auto-generated by scripts/embed.c; do not edit. */\n");
    printf("#include <stddef.h>\n");
    printf("#include \"psi/embedded_data.h\"\n\n");
    if (cold_section) {
        printf("#if defined(__linux__) && (defined(__clang__) || defined(__GNUC__))\n");
        printf("#define PSI_COLD_RODATA __attribute__((section(\".rodata.psi_cold\")))\n");
        printf("#else\n");
        printf("#define PSI_COLD_RODATA\n");
        printf("#endif\n\n");
    }

    for (size_t i = 0u; i < count; i++) {
        const struct entry *e = &entries[i];
        if (e->is_bytecode) {
            printf("_Alignas(8) static const unsigned char emb_%zu_%s_data[] = {", i, e->sym);
            emit_bytes(e->bytes, e->len, 0);
        } else if (cold_section) {
            printf("PSI_COLD_RODATA static const unsigned char emb_%zu_%s_data[] = {", i, e->sym);
            emit_bytes(e->bytes, e->len, 1);
        } else {
            printf("static const unsigned char emb_%zu_%s_data[] = {", i, e->sym);
            emit_bytes(e->bytes, e->len, 1);
        }
        printf("\n};\n\n");
    }

    printf("const struct psi_embedded_data %s[] = {\n", table_name);
    for (size_t i = 0u; i < count; i++) {
        const struct entry *e = &entries[i];
        printf("    {\"%s\", emb_%zu_%s_data, %zuu, %d},\n", e->key, i, e->sym, e->len,
            e->is_bytecode);
    }
    printf("    {NULL, NULL, 0u, 0}\n");
    printf("};\n\n");
    printf("const size_t %s = %zuu;\n", count_name, count);

    for (size_t i = 0u; i < count; i++) {
        free(entries[i].key);
        free(entries[i].sym);
        free(entries[i].bytes);
    }
    free(entries);
    free(derived_count_name);
    return 0;
}
