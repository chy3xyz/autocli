const std = @import("std");
const builtin = @import("builtin");
const json = @import("std").json;
const CliArgs = @import("cli").CliArgs;
const parseArgs = @import("cli").parseArgs;
const BuiltinCommand = @import("cli").BuiltinCommand;
const BuiltinContext = @import("cli").BuiltinContext;
const runBuiltin = @import("cli").runBuiltin;
const discovery = @import("discovery");
const pipeline_mod = @import("pipeline");
const StepRegistry = pipeline_mod.StepRegistry;
const StepHandler = pipeline_mod.StepHandler;
const PipelineContext = pipeline_mod.PipelineContext;
const executePipeline = pipeline_mod.executePipeline;
const PipelineOptions = pipeline_mod.PipelineOptions;
const ExecutionMetrics = pipeline_mod.ExecutionMetrics;
const freeJsonValue = pipeline_mod.freeJsonValue;
const FetchStepState = pipeline_mod.FetchStepState;
const registerFetchSteps = pipeline_mod.registerFetchSteps;
const registerTransformSteps = pipeline_mod.registerTransformSteps;
const registerBrowserSteps = pipeline_mod.registerBrowserSteps;
const registerDownloadSteps = pipeline_mod.registerDownloadSteps;
const OutputFormat = @import("output/format.zig").OutputFormat;
const RenderOptions = @import("output/format.zig").RenderOptions;
const render = @import("output/render.zig").render;
const core = @import("core");
const CliError = core.CliError;
const IPage = core.IPage;
const errorIcon = core.errorIcon;
const errorCode = core.errorCode;
const castToCliError = core.castToCliError;
const extCli = @import("cli/external.zig");
const BrowserBridge = @import("browser").BrowserBridge;
const Daemon = @import("browser").Daemon;
const SandboxPage = @import("browser").SandboxPage;

var shutdown_requested = false;

/// The running daemon, published so the signal handler can ask it to stop.
/// Signal handlers may only touch atomics and async-signal-safe calls, so
/// this is a raw pointer to the daemon living on `main`'s stack.
var active_daemon: ?*Daemon = null;

fn setupSignalHandlers() void {
    if (builtin.os.tag == .windows) {
        const win = struct {
            extern "kernel32" fn SetConsoleCtrlHandler(
                handler: ?*const fn (ctrl_type: u32) callconv(.winapi) i32,
                add: i32,
            ) callconv(.winapi) i32;

            fn handler(ctrl_type: u32) callconv(.winapi) i32 {
                // CTRL_C_EVENT, CTRL_BREAK_EVENT, CTRL_CLOSE_EVENT
                if (ctrl_type == 0 or ctrl_type == 1 or ctrl_type == 2) {
                    @atomicStore(bool, &shutdown_requested, true, .release);
                    if (active_daemon) |daemon| daemon.requestStop();
                    return 1;
                }
                return 0;
            }
        };
        _ = win.SetConsoleCtrlHandler(&win.handler, 1);
        return;
    }

    const SIGTERM: std.posix.SIG = @fromBackingInt(@intCast(15));
    const SIGINT: std.posix.SIG = @fromBackingInt(@intCast(2));
    var sa_term = makeSigaction();
    std.posix.sigaction(SIGTERM, &sa_term, null);
    var sa_int = makeSigaction();
    std.posix.sigaction(SIGINT, &sa_int, null);
}

/// Build a `Sigaction` with an empty signal mask.
///
/// `Sigaction.mask` is `sigset_t`, whose shape differs per platform: it is a
/// scalar `u32` on Darwin, an array of `c_ulong` on Linux, and an opaque
/// struct on the BSDs. Deriving the value from the field type keeps a single
/// source of truth that compiles everywhere.
fn makeSigaction() std.posix.Sigaction {
    const Mask = @TypeOf(@as(std.posix.Sigaction, undefined).mask);
    const empty_mask: Mask = switch (@typeInfo(Mask)) {
        .array => @splat(0),
        else => 0,
    };
    return .{
        .handler = .{ .handler = struct {
            fn f(sig: std.posix.SIG) callconv(.c) void {
                _ = sig;
                @atomicStore(bool, &shutdown_requested, true, .release);
                if (active_daemon) |daemon| daemon.requestStop();
            }
        }.f },
        .flags = 0,
        .mask = empty_mask,
    };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const environ_map = init.environ_map;

    setupSignalHandlers();

    // Windows command lines are WTF-16. The iterator yields WTF-8 on every OS.
    var arg_iter = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer arg_iter.deinit();
    _ = arg_iter.next();
    var args_list: [16][]const u8 = undefined;
    var count: usize = 0;
    while (arg_iter.next()) |arg| {
        if (count >= 16) break;
        args_list[count] = arg;
        count += 1;
    }

    // Check for daemon mode before normal arg parsing
    for (args_list[0..count]) |arg| {
        if (std.mem.eql(u8, arg, "--daemon")) {
            const port = getDaemonPort(environ_map);
            var daemon = try Daemon.init(gpa, io, port);
            defer daemon.deinit();
            active_daemon = &daemon;
            defer active_daemon = null;
            try daemon.run();
            return;
        }
    }

    var args = try parseArgs(gpa, args_list[0..count]);
    defer {
        var it = args.extra_args.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
        }
        args.extra_args.deinit();
        args.positionals.deinit(gpa);
    }

    // Detect verbose mode from env or flag
    const verbose = args.verbose or
        environ_map.get("OPENCLI_VERBOSE") != null or
        environ_map.get("AUTOCLI_VERBOSE") != null;
    if (verbose) {
        @import("core").http_util.http_logging_enabled = true;
    }

    // Handle --version
    if (args.version_flag) {
        try printVersion(io);
        return;
    }

    // Handle --help / no site given
    if (args.site == null) {
        try printUsage(io, environ_map);
        return;
    }

    // Check for built-in commands
    const builtin_ctx = BuiltinContext{ .environ_map = environ_map, .registry = null };

    if (std.mem.eql(u8, args.site.?, "list")) {
        // list command uses fast metadata path (no YAML parsing)
        try runBuiltin(io, .list, args, gpa, builtin_ctx);
        return;
    }
    if (std.mem.eql(u8, args.site.?, "doctor")) {
        try runBuiltin(io, .doctor, args, gpa, builtin_ctx);
        return;
    }
    if (std.mem.eql(u8, args.site.?, "completion")) {
        try runBuiltin(io, .completion, args, gpa, builtin_ctx);
        return;
    }
    if (std.mem.eql(u8, args.site.?, "help")) {
        try runBuiltin(io, .help, args, gpa, builtin_ctx);
        return;
    }
    if (std.mem.eql(u8, args.site.?, "auth")) {
        try runBuiltin(io, .auth, args, gpa, builtin_ctx);
        return;
    }
    if (std.mem.eql(u8, args.site.?, "search")) {
        try runBuiltin(io, .search, args, gpa, builtin_ctx);
        return;
    }
    if (std.mem.eql(u8, args.site.?, "generate")) {
        try runBuiltin(io, .generate, args, gpa, builtin_ctx);
        return;
    }
    if (std.mem.eql(u8, args.site.?, "read")) {
        try runBuiltin(io, .read, args, gpa, builtin_ctx);
        return;
    }

    // Check for external CLI passthrough (gh, docker, kubectl, etc.)
    {
        const exec_args = args_list[0..count];
        const handled = extCli.tryExecuteExternalCli(gpa, io, environ_map, exec_args, false) catch |err| {
            try printError(io, gpa, err, "failed to execute external CLI");
            std.process.exit(1);
        };
        if (handled) return;
    }

    // Load adapter and execute pipeline
    executeSiteCommand(io, gpa, args, environ_map, verbose) catch |err| {
        try printError(io, gpa, err, "command execution failed");
        std.process.exit(1);
    };
}

fn logVerbose(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    const stderr = std.Io.File.stderr();
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "[verbose] " ++ fmt ++ "\n", args) catch return;
    stderr.writeStreamingAll(io, msg) catch {};
}

fn isShutdownRequested() bool {
    return @atomicLoad(bool, &shutdown_requested, .acquire);
}

fn executeSiteCommand(io: std.Io, gpa: std.mem.Allocator, args: CliArgs, environ_map: *const std.process.Environ.Map, verbose: bool) !void {
    if (isShutdownRequested()) {
        std.log.warn("interrupted by signal", .{});
        std.process.exit(130);
    }

    const stdout = std.Io.File.stdout();
    const site = args.site.?;
    const command = args.command orelse {
        try printError(io, gpa, CliError.CommandExecution, "command required");
        return;
    };

    if (!core.isSafePathComponent(site) or !core.isSafePathComponent(command)) {
        try printError(io, gpa, CliError.Argument, "invalid site or command name");
        return;
    }

    if (verbose) logVerbose(io, "site={s} command={s}", .{ site, command });

    // Try loading adapter in priority order: user overrides → builtins
    // 1. ~/.autocli/adapters/{site}/{command}.yaml
    // 2. ~/.autocli/adapters/{site}_{command}.yaml
    // 3. adapters/{site}/{command}.yaml
    const home = core.env.homeDir(environ_map) orelse ".";
    const nested_name = try std.fmt.allocPrint(gpa, "{s}.yaml", .{command});
    defer gpa.free(nested_name);
    const flat_name = try std.fmt.allocPrint(gpa, "{s}_{s}.yaml", .{ site, command });
    defer gpa.free(flat_name);
    const user_path1 = try std.fs.path.join(gpa, &.{ home, ".autocli", "adapters", site, nested_name });
    defer gpa.free(user_path1);
    const user_path2 = try std.fs.path.join(gpa, &.{ home, ".autocli", "adapters", flat_name });
    defer gpa.free(user_path2);
    const builtin_path = try std.fmt.allocPrint(gpa, "adapters/{s}/{s}.yaml", .{ site, command });
    defer gpa.free(builtin_path);

    var adapter_content: ?[]u8 = tryLoadFile(io, gpa, user_path1);
    if (adapter_content == null) adapter_content = tryLoadFile(io, gpa, user_path2);
    if (adapter_content == null) adapter_content = tryLoadFile(io, gpa, builtin_path);

    // Every built-in adapter is also compiled into the binary, so a command
    // works from any working directory even without the repository checkout.
    if (adapter_content == null) {
        if (discovery.findBuiltinAdapter(site, command)) |embedded| {
            if (verbose) logVerbose(io, "adapter from embedded builtin", .{});
            adapter_content = try gpa.dupe(u8, embedded);
        }
    }

    const loaded = adapter_content orelse {
        try printError(io, gpa, CliError.AdapterLoad, "adapter not found");
        return;
    };
    defer gpa.free(loaded);

    if (verbose) logVerbose(io, "adapter loaded ({d} bytes)", .{loaded.len});

    // Parse adapter
    const cmd = discovery.parseYamlAdapter(gpa, loaded) catch |err| {
        try printError(io, gpa, err, "failed to parse adapter");
        return;
    };
    defer core.freeCliCommand(gpa, cmd);

    if (verbose) logVerbose(io, "strategy={s} needs_browser={}", .{ @tagName(cmd.strategy), cmd.needsBrowser() });

    // Build args hashmap from CLI args and defaults
    var pipeline_args = std.StringHashMap(json.Value).init(gpa);
    defer pipeline_args.deinit();

    // Bare positionals bind to the adapter's positional args, in order.
    var positional_index: usize = 0;
    for (cmd.args) |arg_def| {
        if (!arg_def.positional) continue;
        if (positional_index >= args.positionals.items.len) break;
        try pipeline_args.put(arg_def.name, json.Value{ .string = args.positionals.items[positional_index] });
        positional_index += 1;
    }

    // Add default args from adapter (only if not already provided)
    for (cmd.args) |arg_def| {
        if (arg_def.default) |default_val| {
            if (!pipeline_args.contains(arg_def.name)) {
                try pipeline_args.put(arg_def.name, default_val);
            }
        }
    }

    // Override with provided CLI args
    var it = args.extra_args.iterator();
    while (it.next()) |entry| {
        try pipeline_args.put(entry.key_ptr.*, entry.value_ptr.*);
    }

    // Add -l/--limit flag as 'limit' in pipeline_args
    if (args.limit) |limit_val| {
        try pipeline_args.put("limit", json.Value{ .integer = @as(i64, limit_val) });
    }

    // Validate and coerce every declared argument.
    for (cmd.args) |arg_def| {
        const value = pipeline_args.get(arg_def.name) orelse {
            if (arg_def.required) {
                const message = try std.fmt.allocPrint(gpa, "missing required argument '{s}'", .{arg_def.name});
                defer gpa.free(message);
                try printError(io, gpa, CliError.Argument, message);
                return;
            }
            continue;
        };

        if (arg_def.choices) |choices| {
            var text_buf: [64]u8 = undefined;
            const text = argValueText(value, &text_buf);
            var matched = false;
            for (choices) |choice| {
                if (std.mem.eql(u8, choice, text)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) {
                const joined = try std.mem.join(gpa, ", ", choices);
                defer gpa.free(joined);
                const message = try std.fmt.allocPrint(
                    gpa,
                    "argument '{s}' must be one of: {s}",
                    .{ arg_def.name, joined },
                );
                defer gpa.free(message);
                try printError(io, gpa, CliError.Argument, message);
                return;
            }
        }

        if (value == .string) {
            switch (coerceArgValue(arg_def.arg_type, value.string)) {
                .unchanged => {},
                .value => |new_value| try pipeline_args.put(arg_def.name, new_value),
                .invalid => {
                    const message = try std.fmt.allocPrint(
                        gpa,
                        "argument '{s}' must be of type {s}",
                        .{ arg_def.name, @tagName(arg_def.arg_type) },
                    );
                    defer gpa.free(message);
                    try printError(io, gpa, CliError.Argument, message);
                    return;
                },
            }
        }
    }

    // Create step registry
    var registry = StepRegistry.init(gpa);
    defer registry.deinit();

    // Create fetch step state
    var fetch_state = FetchStepState{
        .allocator = gpa,
        .client = .{ .allocator = gpa, .io = io },
    };
    defer fetch_state.deinit();

    // Register all steps (fetch + transform + browser)
    registerFetchSteps(&registry, &fetch_state) catch |err| {
        try printError(io, gpa, err, "failed to register fetch steps");
        return;
    };

    registerTransformSteps(&registry) catch |err| {
        try printError(io, gpa, err, "failed to register transform steps");
        return;
    };

    registerBrowserSteps(&registry) catch |err| {
        try printError(io, gpa, err, "failed to register browser steps");
        return;
    };

    registerDownloadSteps(&registry) catch |err| {
        try printError(io, gpa, err, "failed to register download steps");
        return;
    };

    // Execute pipeline if present
    if (cmd.pipeline) |pipeline| {
        var maybe_page: ?IPage = null;
        var sandbox_storage: ?SandboxPage = null;
        defer if (maybe_page) |page| {
            page.close() catch |err| {
                std.log.warn("page.close failed: {s}", .{@errorName(err)});
            };
        };

        if (cmd.needsBrowser()) {
            if (args.sandbox) {
                if (verbose) logVerbose(io, "sandbox mode: skipping browser connection", .{});
                sandbox_storage = SandboxPage.init(gpa, io);
                maybe_page = sandbox_storage.?.makeIPage();
            } else {
                if (verbose) logVerbose(io, "connecting browser...", .{});
                var bridge = BrowserBridge.init(gpa, io, getDaemonPort(environ_map));
                bridge.connect_timeout_ms = core.env.secondsToMs(environ_map, &core.env.connect_timeout_names, 30);
                bridge.cdp_endpoint = core.env.first(environ_map, &core.env.cdp_endpoint_names);
                maybe_page = try bridge.connect();
                if (verbose) logVerbose(io, "browser connected", .{});
            }

            // Pre-navigate to domain if set, but ONLY if the pipeline doesn't
            // start with its own navigate step (to avoid double navigation).
            var pipeline_starts_with_navigate = false;
            if (pipeline.len > 0) {
                const first_step = pipeline[0];
                if (first_step == .object) {
                    pipeline_starts_with_navigate = first_step.object.contains("navigate");
                }
            }

            if (!pipeline_starts_with_navigate) {
                var pre_url: ?[]u8 = null;
                defer if (pre_url) |url| gpa.free(url);
                switch (cmd.navigate_before) {
                    .bool => |enabled| if (enabled) {
                        if (cmd.domain) |domain| {
                            pre_url = try std.fmt.allocPrint(gpa, "https://{s}", .{domain});
                        }
                    },
                    .url => |url| pre_url = try gpa.dupe(u8, url),
                }
                if (pre_url) |url| {
                    if (verbose) logVerbose(io, "pre-navigate to {s}", .{url});
                    try maybe_page.?.goto(url, null);
                }
            }
        }

        if (verbose) logVerbose(io, "executing pipeline ({d} steps)", .{pipeline.len});
        // An explicit environment variable wins over the adapter's own value.
        const timeout_ms = if (core.env.first(environ_map, &core.env.command_timeout_names) != null)
            getCommandTimeoutMs(environ_map)
        else if (cmd.timeout_seconds) |seconds|
            seconds * std.time.ms_per_s
        else
            getCommandTimeoutMs(environ_map);
        var metrics = ExecutionMetrics.init(gpa);
        defer metrics.deinit();
        const result = executePipeline(gpa, io, maybe_page, pipeline, pipeline_args, &registry, .{ .timeout_ms = timeout_ms, .step_mode = args.step }, &metrics) catch |err| {
            try printError(io, gpa, err, "pipeline execution failed");
            return;
        };
        defer freeJsonValue(gpa, result);
        if (verbose) {
            logVerbose(io, "pipeline completed", .{});
            metrics.printSummary(io);
        }

        // Render output
        const format = OutputFormat.fromString(args.format);
        const render_opts = RenderOptions{
            .format = format orelse .table,
            .columns = cmd.columns,
            .title = null,
            .elapsed_ms = null,
            .source = null,
            .footer_extra = null,
        };

        const output = render(gpa, result, render_opts) catch |err| {
            try printError(io, gpa, err, "rendering failed");
            return;
        };
        defer gpa.free(output);
        if (verbose) logVerbose(io, "output rendered ({d} bytes)", .{output.len});

        // Write to file or stdout
        if (args.output) |output_path| {
            if (std.mem.indexOf(u8, output_path, "..") != null or std.mem.startsWith(u8, output_path, "/")) {
                try printError(io, gpa, CliError.Argument, "invalid output path");
                return;
            }
            if (verbose) logVerbose(io, "writing output to {s}", .{output_path});
            const file = std.Io.Dir.cwd().createFile(io, output_path, .{}) catch |err| {
                try printError(io, gpa, err, "failed to create output file");
                return;
            };
            defer file.close(io);
            try file.writeStreamingAll(io, output);
        } else {
            try stdout.writeStreamingAll(io, output);
        }
    } else {
        try stdout.writeStreamingAll(io, "No pipeline defined for this command.\n");
    }
}

/// Try to load a file, returning null if not found or on error
fn tryLoadFile(io: std.Io, gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
    const dir = std.Io.Dir.cwd();
    return dir.readFileAlloc(io, path, gpa, @as(std.Io.Limit, @fromBackingInt(@intCast(1024 * 1024)))) catch null;
}

fn printVersion(io: std.Io) !void {
    const stdout = std.Io.File.stdout();
    // Report the compiler version actually used for this build instead of a
    // hardcoded string, so the banner never drifts from the toolchain.
    try stdout.writeStreamingAll(io, "autocli 0.1.0 (zig " ++ builtin.zig_version_string ++ ")\n");
}

fn printUsage(io: std.Io, environ_map: *const std.process.Environ.Map) !void {
    const stdout = std.Io.File.stdout();
    const i18n = @import("cli").i18n;
    const text = switch (i18n.language(environ_map)) {
        .zh =>
        \\autocli - AI 命令行工具
        \\
        \\用法: autocli <站点> <命令> [选项]
        \\      autocli <内置命令> [选项]
        \\
        \\内置命令:
        \\  list        列出站点和命令
        \\  doctor      运行诊断
        \\  completion  生成 shell 补全
        \\  help        显示帮助
        \\
        \\选项:
        \\  -h, --help       显示帮助
        \\  -v, --version    显示版本
        \\  -f, --format     输出格式: table, json, yaml, csv, md
        \\  -l, --limit      限制结果数量
        \\  -o, --output     把输出写入文件
        \\
        \\示例:
        \\  autocli list
        \\  autocli doctor
        \\  autocli hackernews top --limit 10
        \\  autocli hackernews top --format json
        \\
        ,
        .ja =>
        \\autocli - AI コマンドラインツール
        \\
        \\使い方: autocli <サイト> <コマンド> [オプション]
        \\        autocli <組み込み> [オプション]
        \\
        \\組み込み:
        \\  list        サイトとコマンドを表示
        \\  doctor      診断を実行
        \\  completion  シェル補完を生成
        \\  help        ヘルプを表示
        \\
        \\オプション:
        \\  -h, --help       ヘルプを表示
        \\  -v, --version    バージョンを表示
        \\  -f, --format     出力形式: table, json, yaml, csv, md
        \\  -l, --limit      件数を制限
        \\  -o, --output     ファイルへ書き出す
        \\
        \\例:
        \\  autocli list
        \\  autocli doctor
        \\  autocli hackernews top --limit 10
        \\  autocli hackernews top --format json
        \\
        ,
        .en =>
        \\autocli - AI-driven CLI tool
        \\
        \\Usage: autocli <site> <command> [options]
        \\       autocli <builtin> [options]
        \\
        \\Builtins:
        \\  list        List available sites and commands
        \\  doctor      Run diagnostics
        \\  completion  Generate shell completions
        \\  help        Show this help message
        \\
        \\Options:
        \\  -h, --help       Show this help message
        \\  -v, --version    Show version information
        \\  -f, --format     Output format: table, json, yaml, csv, md
        \\  -l, --limit      Limit number of results
        \\  -o, --output      Write output to file
        \\
        \\Examples:
        \\  autocli list
        \\  autocli doctor
        \\  autocli hackernews top --limit 10
        \\  autocli hackernews top --format json
        \\
        ,
    };
    try stdout.writeStreamingAll(io, text);
}

const ANSI_RED = "\x1b[31m";
const ANSI_BOLD = "\x1b[1m";
const ANSI_RESET = "\x1b[0m";

/// Print a rich error message with icon, error code, and ANSI colors
fn printError(io: std.Io, gpa: std.mem.Allocator, err: anyerror, message: []const u8) !void {
    const stderr = std.Io.File.stderr();
    const err_name = @errorName(err);

    const cli_err = castToCliError(err);
    const icon = if (cli_err) |ce| errorIcon(ce) else "❌";
    const code = if (cli_err) |ce| errorCode(ce) else "UNKNOWN";

    const formatted = try std.fmt.allocPrint(
        gpa,
        "{s}{s}{s} [{s}{s}{s}] {s}{s}{s}: {s}\n",
        .{ ANSI_BOLD, icon, ANSI_RESET, ANSI_BOLD, code, ANSI_RESET, ANSI_RED, message, ANSI_RESET, err_name },
    );
    defer gpa.free(formatted);

    try stderr.writeStreamingAll(io, formatted);
}

fn getDaemonPort(environ_map: *const std.process.Environ.Map) u16 {
    if (environ_map.get("AUTOCLI_DAEMON_PORT")) |port_str| {
        return std.fmt.parseInt(u16, port_str, 10) catch 19825;
    }
    if (environ_map.get("OPENCLI_DAEMON_PORT")) |port_str| {
        return std.fmt.parseInt(u16, port_str, 10) catch 19825;
    }
    return 19825;
}

fn getCommandTimeoutMs(environ_map: *const std.process.Environ.Map) u64 {
    return core.env.secondsToMs(environ_map, &core.env.command_timeout_names, 120);
}

/// Text form of an argument value, for `choices` validation.
fn argValueText(value: json.Value, buf: []u8) []const u8 {
    return switch (value) {
        .string => |s| s,
        .integer => |n| std.fmt.bufPrint(buf, "{d}", .{n}) catch "",
        .float => |f| std.fmt.bufPrint(buf, "{d}", .{f}) catch "",
        .bool => |b| if (b) "true" else "false",
        else => "",
    };
}

const CoercedArg = union(enum) { unchanged, value: json.Value, invalid };

/// Convert a CLI string to the declared argument type.
fn coerceArgValue(arg_type: core.ArgType, text: []const u8) CoercedArg {
    return switch (arg_type) {
        .str => .unchanged,
        .int => blk: {
            const n = std.fmt.parseInt(i64, text, 10) catch break :blk .invalid;
            break :blk .{ .value = json.Value{ .integer = n } };
        },
        .number => blk: {
            const f = std.fmt.parseFloat(f64, text) catch break :blk .invalid;
            break :blk .{ .value = json.Value{ .float = f } };
        },
        .bool, .boolean => blk: {
            if (std.mem.eql(u8, text, "true") or std.mem.eql(u8, text, "1")) {
                break :blk .{ .value = json.Value{ .bool = true } };
            }
            if (std.mem.eql(u8, text, "false") or std.mem.eql(u8, text, "0")) {
                break :blk .{ .value = json.Value{ .bool = false } };
            }
            break :blk .invalid;
        },
    };
}
