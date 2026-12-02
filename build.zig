const std = @import("std");

const EmbeddedEntry = struct {
    key: []const u8,
    rel_path: []const u8,
    import_name: []const u8,
    bc_import_name: []const u8,
};

const lua_55_sources = [_][]const u8{
    // CORE_O
    "lapi.c",
    "lcode.c",
    "lctype.c",
    "ldebug.c",
    "ldo.c",
    "ldump.c",
    "lfunc.c",
    "lgc.c",
    "llex.c",
    "lmem.c",
    "lobject.c",
    "lopcodes.c",
    "lparser.c",
    "lstate.c",
    "lstring.c",
    "ltable.c",
    "ltm.c",
    "lundump.c",
    "lvm.c",
    "lzio.c",
    // LIB_O
    "lauxlib.c",
    "lbaselib.c",
    "lcorolib.c",
    "ldblib.c",
    "liolib.c",
    "lmathlib.c",
    "loadlib.c",
    "loslib.c",
    "lstrlib.c",
    "ltablib.c",
    "lutf8lib.c",
    "linit.c",
};

fn stringLessThan(_: void, a: EmbeddedEntry, b: EmbeddedEntry) bool {
    return std.mem.order(u8, a.key, b.key) == .lt;
}

fn deriveLuaModName(alloc: std.mem.Allocator, rel_path: []const u8) ![]u8 {
    var s = rel_path;
    if (std.mem.startsWith(u8, s, "lua/")) {
        s = s[4..];
    }
    if (std.mem.endsWith(u8, s, ".lua")) {
        s = s[0 .. s.len - 4];
    }
    const out = try alloc.alloc(u8, s.len);
    for (s, 0..) |ch, i| {
        out[i] = if (ch == '/') '.' else ch;
    }
    return out;
}

fn collectLuaFiles(b: *std.Build, entries: *std.ArrayList(EmbeddedEntry)) !void {
    const io = b.graph.io;
    try entries.append(b.allocator, .{
        .key = "boot",
        .rel_path = "lua/boot.lua",
        .import_name = "emb_lua_boot",
        .bc_import_name = "emb_bc_boot",
    });

    var lua_psi_dir = b.build_root.handle.openDir(io, "lua/psi", .{ .iterate = true }) catch return;
    defer lua_psi_dir.close(io);

    var walker = try lua_psi_dir.walk(b.allocator);
    defer walker.deinit();

    var idx: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".lua")) continue;
        const rel_path = try std.fmt.allocPrint(b.allocator, "lua/psi/{s}", .{entry.path});
        const key = try deriveLuaModName(b.allocator, rel_path);
        const import_name = try std.fmt.allocPrint(b.allocator, "emb_lua_{d}", .{idx});
        const bc_import_name = try std.fmt.allocPrint(b.allocator, "emb_bc_{d}", .{idx});
        idx += 1;
        try entries.append(b.allocator, .{
            .key = key,
            .rel_path = rel_path,
            .import_name = import_name,
            .bc_import_name = bc_import_name,
        });
    }

    if (entries.items.len > 1) {
        std.mem.sort(EmbeddedEntry, entries.items[1..], {}, stringLessThan);
    }
}

fn collectDocFiles(b: *std.Build, entries: *std.ArrayList(EmbeddedEntry)) !void {
    const io = b.graph.io;
    try entries.append(b.allocator, .{
        .key = "README.md",
        .rel_path = "README.md",
        .import_name = "emb_doc_readme",
        .bc_import_name = "",
    });

    var docs_dir = b.build_root.handle.openDir(io, "docs", .{ .iterate = true }) catch return;
    defer docs_dir.close(io);

    var it = docs_dir.iterate();
    var idx: usize = 0;
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
        const rel_path = try std.fmt.allocPrint(b.allocator, "docs/{s}", .{entry.name});
        const import_name = try std.fmt.allocPrint(b.allocator, "emb_doc_{d}", .{idx});
        idx += 1;
        try entries.append(b.allocator, .{
            .key = rel_path,
            .rel_path = rel_path,
            .import_name = import_name,
            .bc_import_name = "",
        });
    }

    if (entries.items.len > 1) {
        std.mem.sort(EmbeddedEntry, entries.items[1..], {}, stringLessThan);
    }
}

fn buildEmbeddedModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    luac_path: ?[]const u8,
) !*std.Build.Module {
    var lua_entries: std.ArrayList(EmbeddedEntry) = .empty;
    try collectLuaFiles(b, &lua_entries);

    var doc_entries: std.ArrayList(EmbeddedEntry) = .empty;
    try collectDocFiles(b, &doc_entries);

    const has_bc = luac_path != null and luac_path.?.len > 0;

    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(b.allocator,
        \\const std = @import("std");
        \\
        \\pub const Entry = struct {
        \\    name: [:0]const u8,
        \\    content: []const u8,
        \\};
        \\
        \\pub const lua_modules = [_]Entry{
        \\
    );
    for (lua_entries.items) |e| {
        const line = try std.fmt.allocPrint(
            b.allocator,
            "    .{{ .name = \"{s}\", .content = @embedFile(\"{s}\") }},\n",
            .{ e.key, e.import_name },
        );
        try src.appendSlice(b.allocator, line);
    }
    try src.appendSlice(b.allocator,
        \\};
        \\
    );

    if (has_bc) {
        // Align each precompiled Lua 5.5 bytecode blob to 8 bytes so Lua 5.5's
        // zero-copy fixed-buffer mode ("B") can point directly into .rodata.
        for (lua_entries.items, 0..) |e, i| {
            const decl = try std.fmt.allocPrint(
                b.allocator,
                "const bc_blob_{d} align(8) = @embedFile(\"{s}\").*;\n",
                .{ i, e.bc_import_name },
            );
            try src.appendSlice(b.allocator, decl);
        }
        try src.appendSlice(b.allocator,
            \\const lua_bc_map = std.StaticStringMap([]const u8).initComptime(.{
            \\
        );
        for (lua_entries.items, 0..) |e, i| {
            const line = try std.fmt.allocPrint(
                b.allocator,
                "    .{{ \"{s}\", &bc_blob_{d} }},\n",
                .{ e.key, i },
            );
            try src.appendSlice(b.allocator, line);
        }
        try src.appendSlice(b.allocator,
            \\});
            \\
            \\pub fn findLuaBytecode(name: []const u8) ?[]const u8 {
            \\    return lua_bc_map.get(name);
            \\}
            \\
        );
    } else {
        try src.appendSlice(b.allocator,
            \\pub fn findLuaBytecode(_: []const u8) ?[]const u8 {
            \\    return null;
            \\}
            \\
        );
    }

    try src.appendSlice(b.allocator,
        \\pub const docs = [_]Entry{
        \\
    );
    for (doc_entries.items) |e| {
        const line = try std.fmt.allocPrint(
            b.allocator,
            "    .{{ .name = \"{s}\", .content = @embedFile(\"{s}\") }},\n",
            .{ e.key, e.import_name },
        );
        try src.appendSlice(b.allocator, line);
    }
    try src.appendSlice(b.allocator,
        \\};
        \\
        \\const lua_map = std.StaticStringMap([]const u8).initComptime(blk: {
        \\    var kvs: [lua_modules.len]struct { []const u8, []const u8 } = undefined;
        \\    for (lua_modules, 0..) |m, i| {
        \\        kvs[i] = .{ m.name, m.content };
        \\    }
        \\    break :blk kvs;
        \\});
        \\
        \\const doc_map = std.StaticStringMap([]const u8).initComptime(blk: {
        \\    var kvs: [docs.len]struct { []const u8, []const u8 } = undefined;
        \\    for (docs, 0..) |d, i| {
        \\        kvs[i] = .{ d.name, d.content };
        \\    }
        \\    break :blk kvs;
        \\});
        \\
        \\pub fn findLua(name: []const u8) ?[]const u8 {
        \\    return lua_map.get(name);
        \\}
        \\
        \\pub fn findDoc(name: []const u8) ?[]const u8 {
        \\    return doc_map.get(name);
        \\}
        \\
    );

    const wf = b.addWriteFiles();
    const gen_file = wf.add("embedded_data.zig", src.items);

    const mod = b.createModule(.{
        .root_source_file = gen_file,
        .target = target,
        .optimize = optimize,
    });

    for (lua_entries.items, 0..) |e, i| {
        mod.addAnonymousImport(e.import_name, .{
            .root_source_file = b.path(e.rel_path),
        });
        if (has_bc) {
            const cmd = b.addSystemCommand(&.{ luac_path.?, "-o" });
            const out_name = try std.fmt.allocPrint(b.allocator, "bc_{d}.luac", .{i});
            const bc_file = cmd.addOutputFileArg(out_name);
            // Pass repo-relative path so debug info preserves source file & line numbers.
            cmd.addFileArg(b.path(e.rel_path));
            mod.addAnonymousImport(e.bc_import_name, .{
                .root_source_file = bc_file,
            });
        }
    }
    for (doc_entries.items) |e| {
        mod.addAnonymousImport(e.import_name, .{
            .root_source_file = b.path(e.rel_path),
        });
    }

    return mod;
}

const LinkDepsConfig = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    ghostty_vt_include: ?[]const u8,
    ghostty_vt_static_lib: ?[]const u8,
    ghostty_vt_lib_dir: ?[]const u8,
    lua_src_dir: ?[]const u8,
    lua_include: ?[]const u8,
    lua_static_lib: ?[]const u8,
    lua_lib_dir: ?[]const u8,
    curl_include: ?[]const u8,
    lua_pgo_generate: ?[]const u8,
    lua_pgo_use: ?[]const u8,
    pgo_rt_lib: ?[]const u8,
    pgo_builtins_lib: ?[]const u8,
};

fn attachDeps(b: *std.Build, mod: *std.Build.Module, cfg: LinkDepsConfig) !void {
    mod.link_libc = true;
    mod.linkSystemLibrary("m", .{});

    if (cfg.ghostty_vt_include) |inc| {
        mod.addIncludePath(.{ .cwd_relative = inc });
    }
    if (cfg.ghostty_vt_static_lib) |static_a| {
        mod.addObjectFile(.{ .cwd_relative = static_a });
    } else {
        if (cfg.ghostty_vt_lib_dir) |lib_dir| {
            mod.addLibraryPath(.{ .cwd_relative = lib_dir });
        }
        mod.linkSystemLibrary("ghostty-vt", .{});
    }

    if (cfg.lua_src_dir) |lua_src| {
        // Compile Lua 5.5 C sources directly with Zig's Clang so Lua inherits
        // exact target/CPU flags (e.g. cortex_a53+crc-crypto) and participates
        // in cross-TU LLVM LTO and PGO with the Zig host.
        mod.addIncludePath(.{ .cwd_relative = lua_src });
        const os_flag: []const u8 = if (cfg.target.result.os.tag == .macos)
            "-DLUA_USE_MACOSX"
        else
            "-DLUA_USE_LINUX";
        var flags: std.ArrayList([]const u8) = .empty;
        if (cfg.optimize != .Debug) {
            try flags.append(b.allocator, "-O3");
        }
        try flags.append(b.allocator, os_flag);
        try flags.append(b.allocator, "-DLUA_ROOT=\"./\"");
        try flags.append(b.allocator, "-fno-sanitize=undefined");
        if (cfg.lua_pgo_generate) |pgo_dir| {
            const flag = try std.fmt.allocPrint(b.allocator, "-fprofile-generate={s}", .{pgo_dir});
            try flags.append(b.allocator, flag);
        } else if (cfg.lua_pgo_use) |profdata| {
            const flag = try std.fmt.allocPrint(b.allocator, "-fprofile-use={s}", .{profdata});
            try flags.append(b.allocator, flag);
            try flags.append(b.allocator, "-Wno-profile-instr-unprofiled");
            try flags.append(b.allocator, "-Wno-profile-instr-out-of-date");
        }
        mod.addCSourceFiles(.{
            .root = .{ .cwd_relative = lua_src },
            .files = &lua_55_sources,
            .flags = flags.items,
        });
        if (cfg.pgo_rt_lib) |rt| {
            mod.addObjectFile(.{ .cwd_relative = rt });
        }
        if (cfg.pgo_builtins_lib) |builtins| {
            mod.addObjectFile(.{ .cwd_relative = builtins });
        }
    } else {
        if (cfg.lua_include) |inc| {
            mod.addIncludePath(.{ .cwd_relative = inc });
        }
        if (cfg.lua_static_lib) |static_a| {
            mod.addObjectFile(.{ .cwd_relative = static_a });
        } else {
            if (cfg.lua_lib_dir) |lib_dir| {
                mod.addLibraryPath(.{ .cwd_relative = lib_dir });
            }
            mod.linkSystemLibrary("lua", .{});
        }
    }

    // Headers only for libcurl; runtime shared library is loaded lazily via dlopen.
    if (cfg.curl_include) |inc| {
        mod.addIncludePath(.{ .cwd_relative = inc });
    }
}

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const version = b.option([]const u8, "version", "psi version string") orelse "0.4.0";
    const git_commit = b.option([]const u8, "git-commit", "git commit short hash") orelse "unknown";
    const lua_boot_file = b.option([]const u8, "lua-boot-file", "default Lua boot file path") orelse "";
    const ca_bundle_file = b.option([]const u8, "ca-bundle-file", "default CA bundle path") orelse "";
    const curl_soname = b.option([]const u8, "curl-soname", "libcurl shared library path for lazy dlopen") orelse "libcurl.so.4";
    const luac_path = b.option([]const u8, "luac", "path to Lua 5.5 luac compiler for precompiled bytecode");
    const enable_lto = b.option(bool, "lto", "enable cross-TU LLVM LTO") orelse (optimize != .Debug);

    const ansi_opt = b.option(bool, "ansi", "enable ANSI support") orelse
        (b.option(bool, "enable-ansi", "enable ANSI support") orelse true);
    const tui_opt = b.option(bool, "tui", "enable TUI support") orelse
        (b.option(bool, "enable-tui", "enable TUI support") orelse true);
    const color_opt = b.option(bool, "color", "enable color support") orelse
        (b.option(bool, "enable-color", "enable color support") orelse true);
    const mcp_opt = b.option(bool, "mcp", "enable MCP stdio process support") orelse
        (b.option(bool, "enable-mcp", "enable MCP stdio process support") orelse true);
    const editline_opt = b.option(bool, "repl-editline", "enable interactive REPL line editor") orelse
        (b.option(bool, "enable-repl-editline", "enable interactive REPL line editor") orelse true);

    const enable_ansi = ansi_opt;
    const enable_tui = tui_opt and enable_ansi;
    const enable_color = color_opt and enable_ansi;
    const enable_mcp = mcp_opt;
    const enable_repl_editline = editline_opt;

    const deps_cfg: LinkDepsConfig = .{
        .target = target,
        .optimize = optimize,
        .ghostty_vt_include = b.option([]const u8, "ghostty-vt-include", "path to libghostty-vt include directory"),
        .ghostty_vt_static_lib = b.option([]const u8, "ghostty-vt-static-lib", "path to static libghostty-vt.a"),
        .ghostty_vt_lib_dir = b.option([]const u8, "ghostty-vt-lib-dir", "path to libghostty-vt library directory"),
        .lua_src_dir = b.option([]const u8, "lua-src", "path to Lua 5.5 src directory (enables Clang + LTO build)"),
        .lua_include = b.option([]const u8, "lua-include", "path to Lua 5.5 include directory"),
        .lua_static_lib = b.option([]const u8, "lua-static-lib", "path to static liblua.a"),
        .lua_lib_dir = b.option([]const u8, "lua-lib-dir", "path to Lua library directory"),
        .curl_include = b.option([]const u8, "curl-include", "path to libcurl include directory"),
        .lua_pgo_generate = b.option([]const u8, "lua-pgo-generate", "directory for Stage 1 LLVM PGO profile generation"),
        .lua_pgo_use = b.option([]const u8, "lua-pgo-use", "path to merged LLVM .profdata for Stage 2 PGO"),
        .pgo_rt_lib = b.option([]const u8, "pgo-rt-lib", "path to libclang_rt.profile-<arch>.a for Stage 1 PGO"),
        .pgo_builtins_lib = b.option([]const u8, "pgo-builtins-lib", "path to libclang_rt.builtins-<arch>.a for Stage 1 PGO outline atomics"),
    };

    const options = b.addOptions();
    options.addOption([:0]const u8, "version", try b.allocator.dupeZ(u8, version));
    options.addOption([:0]const u8, "git_commit", try b.allocator.dupeZ(u8, git_commit));
    options.addOption([:0]const u8, "lua_boot_file", try b.allocator.dupeZ(u8, lua_boot_file));
    options.addOption([:0]const u8, "ca_bundle_file", try b.allocator.dupeZ(u8, ca_bundle_file));
    options.addOption([:0]const u8, "curl_soname", try b.allocator.dupeZ(u8, curl_soname));
    options.addOption(bool, "enable_tui", enable_tui);
    options.addOption(bool, "enable_ansi", enable_ansi);
    options.addOption(bool, "enable_color", enable_color);
    options.addOption(bool, "enable_mcp", enable_mcp);
    options.addOption(bool, "enable_repl_editline", enable_repl_editline);

    const embedded_mod = try buildEmbeddedModule(b, target, optimize, luac_path);

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    root_mod.addOptions("build_options", options);
    root_mod.addImport("embedded_data", embedded_mod);
    try attachDeps(b, root_mod, deps_cfg);

    const exe = b.addExecutable(.{
        .name = "psi",
        .root_module = root_mod,
    });
    const is_pgo_gen = deps_cfg.lua_pgo_generate != null;
    if ((optimize == .ReleaseFast or optimize == .ReleaseSmall) and !is_pgo_gen) {
        exe.root_module.strip = true;
    }
    exe.lto = if (enable_lto) .full else .none;
    exe.link_gc_sections = !is_pgo_gen;
    if (is_pgo_gen) {
        exe.forceUndefinedSymbol("__llvm_profile_runtime");
    }
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    const run_step = b.step("run", "Run psi");
    run_step.dependOn(&run_cmd.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addOptions("build_options", options);
    test_mod.addImport("embedded_data", embedded_mod);
    try attachDeps(b, test_mod, deps_cfg);

    const unit_tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run Zig unit tests");
    test_step.dependOn(&run_unit_tests.step);
}
