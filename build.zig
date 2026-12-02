const std = @import("std");

const EmbeddedEntry = struct {
    key: []const u8,
    rel_path: []const u8,
    import_name: []const u8,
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
        idx += 1;
        try entries.append(b.allocator, .{
            .key = key,
            .rel_path = rel_path,
            .import_name = import_name,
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
) !*std.Build.Module {
    var lua_entries: std.ArrayList(EmbeddedEntry) = .empty;
    try collectLuaFiles(b, &lua_entries);

    var doc_entries: std.ArrayList(EmbeddedEntry) = .empty;
    try collectDocFiles(b, &doc_entries);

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

    for (lua_entries.items) |e| {
        mod.addAnonymousImport(e.import_name, .{
            .root_source_file = b.path(e.rel_path),
        });
    }
    for (doc_entries.items) |e| {
        mod.addAnonymousImport(e.import_name, .{
            .root_source_file = b.path(e.rel_path),
        });
    }

    return mod;
}

const LinkDepsConfig = struct {
    ghostty_vt_include: ?[]const u8,
    ghostty_vt_static_lib: ?[]const u8,
    ghostty_vt_lib_dir: ?[]const u8,
    lua_include: ?[]const u8,
    lua_static_lib: ?[]const u8,
    lua_lib_dir: ?[]const u8,
    curl_include: ?[]const u8,
    curl_lib_dir: ?[]const u8,
    edit_include: ?[]const u8,
    edit_lib_dir: ?[]const u8,
    enable_repl_editline: bool,
};

fn attachDeps(mod: *std.Build.Module, cfg: LinkDepsConfig) void {
    mod.link_libc = true;
    mod.linkSystemLibrary("m", .{});
    mod.linkSystemLibrary("pthread", .{});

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

    if (cfg.curl_include) |inc| {
        mod.addIncludePath(.{ .cwd_relative = inc });
    }
    if (cfg.curl_lib_dir) |lib_dir| {
        mod.addLibraryPath(.{ .cwd_relative = lib_dir });
    }
    mod.linkSystemLibrary("curl", .{});

    if (cfg.enable_repl_editline) {
        if (cfg.edit_include) |inc| {
            mod.addIncludePath(.{ .cwd_relative = inc });
        }
        if (cfg.edit_lib_dir) |lib_dir| {
            mod.addLibraryPath(.{ .cwd_relative = lib_dir });
        }
        mod.linkSystemLibrary("edit", .{});
    }
}

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const version = b.option([]const u8, "version", "psi version string") orelse "0.4.0";
    const git_commit = b.option([]const u8, "git-commit", "git commit short hash") orelse "unknown";
    const lua_boot_file = b.option([]const u8, "lua-boot-file", "default Lua boot file path") orelse "";
    const ca_bundle_file = b.option([]const u8, "ca-bundle-file", "default CA bundle path") orelse "";
    const enable_ansi = b.option(bool, "enable-ansi", "enable ANSI support") orelse true;
    const enable_tui = (b.option(bool, "enable-tui", "enable TUI support") orelse true) and enable_ansi;
    const enable_color = (b.option(bool, "enable-color", "enable color support") orelse true) and enable_ansi;
    const enable_mcp = b.option(bool, "enable-mcp", "enable MCP stdio process support") orelse true;
    const enable_repl_editline = b.option(bool, "enable-repl-editline", "enable libedit REPL support") orelse true;

    const deps_cfg: LinkDepsConfig = .{
        .ghostty_vt_include = b.option([]const u8, "ghostty-vt-include", "path to libghostty-vt include directory"),
        .ghostty_vt_static_lib = b.option([]const u8, "ghostty-vt-static-lib", "path to static libghostty-vt.a"),
        .ghostty_vt_lib_dir = b.option([]const u8, "ghostty-vt-lib-dir", "path to libghostty-vt library directory"),
        .lua_include = b.option([]const u8, "lua-include", "path to Lua 5.5 include directory"),
        .lua_static_lib = b.option([]const u8, "lua-static-lib", "path to static liblua.a"),
        .lua_lib_dir = b.option([]const u8, "lua-lib-dir", "path to Lua library directory"),
        .curl_include = b.option([]const u8, "curl-include", "path to libcurl include directory"),
        .curl_lib_dir = b.option([]const u8, "curl-lib-dir", "path to libcurl library directory"),
        .edit_include = b.option([]const u8, "edit-include", "path to libedit include directory"),
        .edit_lib_dir = b.option([]const u8, "edit-lib-dir", "path to libedit library directory"),
        .enable_repl_editline = enable_repl_editline,
    };

    const options = b.addOptions();
    options.addOption([:0]const u8, "version", try b.allocator.dupeZ(u8, version));
    options.addOption([:0]const u8, "git_commit", try b.allocator.dupeZ(u8, git_commit));
    options.addOption([:0]const u8, "lua_boot_file", try b.allocator.dupeZ(u8, lua_boot_file));
    options.addOption([:0]const u8, "ca_bundle_file", try b.allocator.dupeZ(u8, ca_bundle_file));
    options.addOption(bool, "enable_tui", enable_tui);
    options.addOption(bool, "enable_ansi", enable_ansi);
    options.addOption(bool, "enable_color", enable_color);
    options.addOption(bool, "enable_mcp", enable_mcp);
    options.addOption(bool, "enable_repl_editline", enable_repl_editline);

    const embedded_mod = try buildEmbeddedModule(b, target, optimize);

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    root_mod.addOptions("build_options", options);
    root_mod.addImport("embedded_data", embedded_mod);
    attachDeps(root_mod, deps_cfg);

    const exe = b.addExecutable(.{
        .name = "psi",
        .root_module = root_mod,
    });
    if (optimize == .ReleaseFast or optimize == .ReleaseSmall) {
        exe.root_module.strip = true;
    }
    exe.link_gc_sections = true;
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
    attachDeps(test_mod, deps_cfg);

    const unit_tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run Zig unit tests");
    test_step.dependOn(&run_unit_tests.step);
}
