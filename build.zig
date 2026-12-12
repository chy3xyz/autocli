const std = @import("std");
const builtin = @import("builtin");

/// Minimum Zig version this project is built and tested against.
/// Keep in sync with `.minimum_zig_version` in build.zig.zon.
const minimum_zig_version = .{ .major = 0, .minor = 17, .patch = 1 };

/// Default version, kept in sync with `.version` in build.zig.zon.
const package_version = "0.1.0";

/// Write src/version.zig with the version string the binary reports.
fn generateVersionFile(b: *std.Build, version: []const u8) !void {
    const io = b.graph.io;
    const output_path = "src/version.zig";
    const code = try std.fmt.allocPrint(b.allocator, "pub const version_string = \"{s}\";\n", .{version});
    defer b.allocator.free(code);
    const file = try std.Io.Dir.cwd().createFile(io, output_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, code);
}

pub fn build(b: *std.Build) void {
    checkZigVersion();

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Single source of truth for the version string: -Dversion overrides it,
    // otherwise build.zig.zon's `.version` is used. scripts/build-release.sh
    // passes the release version through here.
    const version = b.option([]const u8, "version", "Version string embedded in the binary") orelse package_version;

    // Generate the version file and the builtin adapters file before compiling
    generateVersionFile(b, version) catch |err| {
        std.log.err("Failed to generate version file: {s}", .{@errorName(err)});
        std.process.exit(1);
    };
    generateBuiltinAdapters(b) catch |err| {
        std.log.err("Failed to generate builtin adapters: {s}", .{@errorName(err)});
        std.process.exit(1);
    };

    // Core 模块
    const core_mod = b.createModule(.{
        .root_source_file = b.path("src/core/mod.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });

    // Pipeline 模块（依赖 core）
    const pipeline_mod = b.createModule(.{
        .root_source_file = b.path("src/pipeline/mod.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    pipeline_mod.addImport("core", core_mod);

    // Output 模块
    const output_mod = b.createModule(.{
        .root_source_file = b.path("src/output/mod.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    output_mod.addImport("core", core_mod);

    // 主可执行文件模块
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    exe_mod.addImport("core", core_mod);
    exe_mod.addImport("pipeline", pipeline_mod);
    exe_mod.addImport("output", output_mod);
    // Discovery 模块（依赖 core）
    const discovery_mod = b.createModule(.{
        .root_source_file = b.path("src/discovery/mod.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    discovery_mod.addImport("core", core_mod);
    exe_mod.addImport("discovery", discovery_mod);
    // External 模块（依赖 core）
    const external_mod = b.createModule(.{
        .root_source_file = b.path("src/external/mod.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    external_mod.addImport("core", core_mod);
    exe_mod.addImport("external", external_mod);
    // Browser 模块（依赖 core）
    const browser_mod = b.createModule(.{
        .root_source_file = b.path("src/browser/mod.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    browser_mod.addImport("core", core_mod);
    exe_mod.addImport("browser", browser_mod);
    // AI 模块（依赖 core + browser + pipeline）
    const ai_mod = b.createModule(.{
        .root_source_file = b.path("src/ai/mod.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    ai_mod.addImport("core", core_mod);
    ai_mod.addImport("browser", browser_mod);
    ai_mod.addImport("pipeline", pipeline_mod);
    // Version string generated by generateVersionFile above. Registered as a
    // named module so the ai module can import it without owning the file.
    const version_mod = b.createModule(.{
        .root_source_file = b.path("src/version.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    ai_mod.addImport("version", version_mod);
    exe_mod.addImport("version", version_mod);
    exe_mod.addImport("ai", ai_mod);
    // CLI 模块（依赖 core + external + ai + discovery）
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/mod.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    cli_mod.addImport("core", core_mod);
    cli_mod.addImport("external", external_mod);
    cli_mod.addImport("ai", ai_mod);
    cli_mod.addImport("discovery", discovery_mod);
    cli_mod.addImport("browser", browser_mod);
    // validate lints template expressions with the pipeline template engine.
    cli_mod.addImport("pipeline", pipeline_mod);
    exe_mod.addImport("cli", cli_mod);

    const exe = b.addExecutable(.{
        .name = "autocli",
        .root_module = exe_mod,
    });

    b.installArtifact(exe);

    // Run command
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    // b.args was removed in Zig 0.17; use addArgs on the run step directly if needed
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    // Lint every adapter under adapters/ with the binary itself.
    const validate_cmd = b.addRunArtifact(exe);
    validate_cmd.step.dependOn(b.getInstallStep());
    validate_cmd.addArgs(&.{ "validate", "adapters" });
    const validate_step = b.step("validate", "Lint every adapter under adapters/");
    validate_step.dependOn(&validate_cmd.step);

    // Tests
    const test_step = b.step("test", "Run unit tests");

    // 核心模块测试
    const core_tests = b.addTest(.{
        .name = "core_tests",
        .root_module = core_mod,
    });
    const run_core_tests = b.addRunArtifact(core_tests);
    test_step.dependOn(&run_core_tests.step);

    // Pipeline 模块测试
    const pipeline_tests = b.addTest(.{
        .name = "pipeline_tests",
        .root_module = pipeline_mod,
    });
    const run_pipeline_tests = b.addRunArtifact(pipeline_tests);
    test_step.dependOn(&run_pipeline_tests.step);

    // Output 模块测试
    const output_tests = b.addTest(.{
        .name = "output_tests",
        .root_module = output_mod,
    });
    const run_output_tests = b.addRunArtifact(output_tests);
    test_step.dependOn(&run_output_tests.step);

    // Output 渲染器测试（独立模块，因为 output/mod.zig 不含测试）
    const output_render_tests_mod = b.createModule(.{
        .root_source_file = b.path("src/output/output_tests.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    output_render_tests_mod.addImport("mod", output_mod);
    output_render_tests_mod.addImport("core", core_mod);
    const output_render_tests = b.addTest(.{
        .name = "output_render_tests",
        .root_module = output_render_tests_mod,
    });
    const run_output_render_tests = b.addRunArtifact(output_render_tests);
    test_step.dependOn(&run_output_render_tests.step);
    const i18n_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/i18n.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    const i18n_tests = b.addTest(.{
        .name = "i18n_tests",
        .root_module = i18n_mod,
    });
    const run_i18n_tests = b.addRunArtifact(i18n_tests);
    test_step.dependOn(&run_i18n_tests.step);

    // Discovery 模块测试
    const discovery_tests = b.addTest(.{
        .name = "discovery_tests",
        .root_module = discovery_mod,
    });
    const run_discovery_tests = b.addRunArtifact(discovery_tests);
    test_step.dependOn(&run_discovery_tests.step);

    // Browser 模块测试
    const browser_tests = b.addTest(.{
        .name = "browser_tests",
        .root_module = browser_mod,
    });
    const run_browser_tests = b.addRunArtifact(browser_tests);
    test_step.dependOn(&run_browser_tests.step);

    // Security tests (core security functions)
    const security_tests_mod = b.createModule(.{
        .root_source_file = b.path("src/core/security.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    const security_tests = b.addTest(.{
        .name = "security_tests",
        .root_module = security_tests_mod,
    });
    const run_security_tests = b.addRunArtifact(security_tests);
    test_step.dependOn(&run_security_tests.step);

    // AI 模块测试
    const ai_tests_mod = b.createModule(.{
        .root_source_file = b.path("src/ai/ai_tests.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    ai_tests_mod.addImport("config", ai_mod);
    // ai_tests.zig imports config.zig by path, so config.zig compiles inside this
    // module and needs the generated version module itself.
    ai_tests_mod.addImport("version", version_mod);
    const ai_tests = b.addTest(.{
        .name = "ai_tests",
        .root_module = ai_tests_mod,
    });
    const run_ai_tests = b.addRunArtifact(ai_tests);
    test_step.dependOn(&run_ai_tests.step);

    // CLI 模块测试（validate / new / schema 的纯函数）
    const cli_tests_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/commands.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    cli_tests_mod.addImport("core", core_mod);
    cli_tests_mod.addImport("ai", ai_mod);
    cli_tests_mod.addImport("browser", browser_mod);
    cli_tests_mod.addImport("discovery", discovery_mod);
    cli_tests_mod.addImport("pipeline", pipeline_mod);
    const cli_tests = b.addTest(.{
        .name = "cli_tests",
        .root_module = cli_tests_mod,
    });
    const run_cli_tests = b.addRunArtifact(cli_tests);
    test_step.dependOn(&run_cli_tests.step);

    // Integration tests (pipeline + browser + core)
    const integration_tests_mod = b.createModule(.{
        .root_source_file = b.path("src/tests/integration.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    integration_tests_mod.addImport("core", core_mod);
    integration_tests_mod.addImport("pipeline", pipeline_mod);
    integration_tests_mod.addImport("browser", browser_mod);
    integration_tests_mod.addImport("discovery", discovery_mod);
    const integration_tests = b.addTest(.{
        .name = "integration_tests",
        .root_module = integration_tests_mod,
    });
    const run_integration_tests = b.addRunArtifact(integration_tests);
    test_step.dependOn(&run_integration_tests.step);

    // YAML 解析器模糊测试
    const yaml_fuzz_mod = b.createModule(.{
        .root_source_file = b.path("src/tests/yaml_fuzz.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    yaml_fuzz_mod.addImport("core", core_mod);
    yaml_fuzz_mod.addImport("discovery", discovery_mod);
    const yaml_fuzz_tests = b.addTest(.{
        .name = "yaml_fuzz_tests",
        .root_module = yaml_fuzz_mod,
    });
    const run_yaml_fuzz_tests = b.addRunArtifact(yaml_fuzz_tests);
    test_step.dependOn(&run_yaml_fuzz_tests.step);

    // HTTP compatibility tests (std.http behaviour on the pinned Zig version)
    const http_compat_mod = b.createModule(.{
        .root_source_file = b.path("src/tests/http_compat.zig"),
        .target = target,
        .optimize = optimize,
        // std.posix.system (libc layer) is only exposed when libc is linked.
        // fetch.zig's connect watchdog needs it on every platform.
        .link_libc = true,
    });
    http_compat_mod.addImport("core", core_mod);
    const http_compat_tests = b.addTest(.{
        .name = "http_compat_tests",
        .root_module = http_compat_mod,
    });
    const run_http_compat_tests = b.addRunArtifact(http_compat_tests);
    test_step.dependOn(&run_http_compat_tests.step);
}

const BuiltinAdapterEntry = struct { path: []const u8 };

/// Scan adapters/ and generate src/discovery/builtin_adapters.zig
/// so that builtin adapters can be embedded at compile time as string literals.
fn generateBuiltinAdapters(b: *std.Build) !void {
    const adapters_dir = "adapters";
    const output_path = "src/discovery/builtin_adapters.zig";
    const io = b.graph.io;

    // Check if adapters directory exists (gracefully skip if not found)
    std.Io.Dir.cwd().access(io, adapters_dir, .{}) catch {
        // No adapters directory — write empty placeholder
        const file = try std.Io.Dir.cwd().createFile(io, output_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io,
            \\pub const BuiltinAdapter = struct {
            \\    path: []const u8,
            \\    content: []const u8,
            \\};
            \\pub const adapters = [_]BuiltinAdapter{};
            \\
        );
        return;
    };

    var entries = std.ArrayList(BuiltinAdapterEntry).empty;
    defer {
        for (entries.items) |e| {
            b.allocator.free(e.path);
        }
        entries.deinit(b.allocator);
    }

    try collectYamlFiles(b.allocator, io, adapters_dir, adapters_dir, &entries);

    // Sort for deterministic output
    std.mem.sort(BuiltinAdapterEntry, entries.items, {}, struct {
        fn lessThan(_: void, a: BuiltinAdapterEntry, rhs: BuiltinAdapterEntry) bool {
            return std.mem.lessThan(u8, a.path, rhs.path);
        }
    }.lessThan);

    var code = std.ArrayList(u8).empty;
    defer code.deinit(b.allocator);

    try code.appendSlice(b.allocator,
        \\pub const BuiltinAdapter = struct {
        \\    path: []const u8,
        \\    content: []const u8,
        \\};
        \\
        \\pub const adapters = [_]BuiltinAdapter{
        \\
    );

    for (entries.items) |entry| {
        const full_path = try std.fs.path.join(b.allocator, &.{ adapters_dir, entry.path });
        defer b.allocator.free(full_path);

        const content = try readFileAlloc(b.allocator, io, full_path);
        defer b.allocator.free(content);

        try code.appendSlice(b.allocator, "    .{ .path = \"");
        try code.appendSlice(b.allocator, entry.path);
        try code.appendSlice(b.allocator, "\", .content = \"");

        // Escape content for Zig string literal
        for (content) |byte| {
            switch (byte) {
                '\\' => try code.appendSlice(b.allocator, "\\\\"),
                '"' => try code.appendSlice(b.allocator, "\\\""),
                '\n' => try code.appendSlice(b.allocator, "\\n"),
                '\r' => try code.appendSlice(b.allocator, "\\r"),
                '\t' => try code.appendSlice(b.allocator, "\\t"),
                else => try code.append(b.allocator, byte),
            }
        }

        try code.appendSlice(b.allocator, "\" },\n");
    }

    try code.appendSlice(b.allocator, "};\n");

    const file = try std.Io.Dir.cwd().createFile(io, output_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, code.items);
}

fn collectYamlFiles(allocator: std.mem.Allocator, io: std.Io, base: []const u8, dir: []const u8, entries: *std.ArrayList(BuiltinAdapterEntry)) !void {
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);

    var it = d.iterate();
    while (try it.next(io)) |entry| {
        const full_path = try std.fs.path.join(allocator, &.{ dir, entry.name });
        defer allocator.free(full_path);

        if (entry.kind == .directory) {
            try collectYamlFiles(allocator, io, base, full_path, entries);
        } else if (entry.kind == .file) {
            const ext = std.fs.path.extension(entry.name);
            if (std.mem.eql(u8, ext, ".yaml") or std.mem.eql(u8, ext, ".yml")) {
                const rel_path = full_path[base.len + 1 ..];
                const path_copy = try allocator.dupe(u8, rel_path);
                try entries.append(allocator, .{ .path = path_copy });
            }
        }
    }
}

fn readFileAlloc(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    var tmp: [4096]u8 = undefined;
    var reader = file.reader(io, &tmp);
    return try reader.interface.allocRemaining(allocator, std.Io.Limit.unlimited);
}

/// Fail fast when the active toolchain is older than the version this
/// project targets. `build.zig.zon`'s `.minimum_zig_version` is only checked
/// when the package is fetched as a dependency, so the local build needs its
/// own guard.
fn checkZigVersion() void {
    const current = builtin.zig_version;
    const too_old = current.major < minimum_zig_version.major or
        (current.major == minimum_zig_version.major and current.minor < minimum_zig_version.minor) or
        (current.major == minimum_zig_version.major and current.minor == minimum_zig_version.minor and current.patch < minimum_zig_version.patch);
    if (too_old) {
        std.log.err("AutoCLI requires Zig {d}.{d}.{d} or newer — found {s}.", .{
            minimum_zig_version.major,
            minimum_zig_version.minor,
            minimum_zig_version.patch,
            builtin.zig_version_string,
        });
        std.log.err("Download it from https://ziglang.org/download/", .{});
        std.process.exit(1);
    }
}
