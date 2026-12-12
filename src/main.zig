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
const version_string = @import("version").version_string;
const JsonArray = std.array_list.Managed(json.Value);
const BrowserBridge = @import("browser").BrowserBridge;
const Daemon = @import("browser").Daemon;
const SandboxPage = @import("browser").SandboxPage;

var shutdown_requested = false;

/// Write bytes to a stream, treating a closed downstream pipe (SIGPIPE) as a
/// silent success. `autocli list | head` closes stdout early; reporting that
/// as an error stack would be noise, so the process just exits 0 like a
/// well-behaved Unix filter.
fn writeOut(io: std.Io, stream: std.Io.File, bytes: []const u8) !void {
    stream.writeStreamingAll(io, bytes) catch |err| {
        if (err == error.BrokenPipe) return;
        return err;
    };
}

fn writeErr(io: std.Io, bytes: []const u8) !void {
    std.Io.File.stderr().writeStreamingAll(io, bytes) catch |err| {
        if (err == error.BrokenPipe) return;
        return err;
    };
}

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

    // Registered first, so it runs last: a reported failure becomes the exit
    // status only after every other cleanup has run.
    defer if (pending_exit_code != 0) std.process.exit(pending_exit_code);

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

    // A bare --json anywhere asks for machine-readable failures too.
    for (args_list[0..count]) |arg| {
        if (std.mem.eql(u8, arg, "--json")) error_as_json = true;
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

    var args = parseArgs(gpa, args_list[0..count]) catch |err| {
        // A malformed flag must read like every other failure, not like a crash.
        try printError(io, gpa, err, "invalid arguments");
        return;
    };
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
    if (std.mem.eql(u8, args.site.?, "validate")) {
        try runBuiltin(io, .validate, args, gpa, builtin_ctx);
        return;
    }
    if (std.mem.eql(u8, args.site.?, "new")) {
        try runBuiltin(io, .new, args, gpa, builtin_ctx);
        return;
    }
    if (std.mem.eql(u8, args.site.?, "describe")) {
        try runBuiltin(io, .describe, args, gpa, builtin_ctx);
        return;
    }
    if (std.mem.eql(u8, args.site.?, "find")) {
        try runBuiltin(io, .find, args, gpa, builtin_ctx);
        return;
    }
    if (std.mem.eql(u8, args.site.?, "schema")) {
        try runBuiltin(io, .schema, args, gpa, builtin_ctx);
        return;
    }
    if (std.mem.eql(u8, args.site.?, "explore")) {
        runExplore(io, gpa, args, environ_map) catch |err| {
            try printError(io, gpa, err, "explore failed");
            std.process.exit(1);
        };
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

/// `autocli explore <url>` — probe a site without an adapter and report the
/// endpoints and capabilities found. Works offline against the page's own
/// network traffic; no autocli.ai token required.
fn runExplore(io: std.Io, gpa: std.mem.Allocator, args: CliArgs, environ_map: *const std.process.Environ.Map) !void {
    const url = args.command orelse {
        try writeOut(io, std.Io.File.stdout(), "Usage: autocli explore <url> [--format json]\n");
        return;
    };

    const ai_mod = @import("ai");
    const timeout_s = core.env.seconds(environ_map, &core.env.explore_timeout_names, 120);

    // Explore needs a live page: try the daemon bridge, fall back to sandbox.
    var maybe_page: ?IPage = null;
    var sandbox_storage: ?SandboxPage = null;
    defer if (maybe_page) |page| {
        page.close() catch |err| {
            std.log.warn("page.close failed: {s}", .{@errorName(err)});
        };
    };

    var bridge = BrowserBridge.init(gpa, io, getDaemonPort(environ_map));
    bridge.connect_timeout_ms = core.env.secondsToMs(environ_map, &core.env.connect_timeout_names, 30);
    bridge.cdp_endpoint = core.env.first(environ_map, &core.env.cdp_endpoint_names);
    maybe_page = bridge.connect() catch |err| {
        std.log.warn("browser bridge unavailable ({s}); falling back to sandbox page", .{@errorName(err)});
        sandbox_storage = SandboxPage.init(gpa, io);
        maybe_page = sandbox_storage.?.makeIPage();
        return CliError.BrowserConnect;
    };

    var manifest = try ai_mod.explore_mod.explore(gpa, io, maybe_page, url, .{ .timeout = timeout_s });
    defer manifest.deinit(gpa);

    const stdout = std.Io.File.stdout();
    if (std.mem.eql(u8, args.format, "json")) {
        var obj = json.ObjectMap.empty;
        defer obj.deinit(gpa);
        try obj.put(gpa, "url", json.Value{ .string = manifest.url });
        if (manifest.title) |t| try obj.put(gpa, "title", json.Value{ .string = t });
        var endpoint_list = JsonArray.init(gpa);
        defer endpoint_list.deinit();
        for (manifest.endpoints) |ep| {
            var ep_obj = json.ObjectMap.empty;
            defer ep_obj.deinit(gpa);
            try ep_obj.put(gpa, "url", json.Value{ .string = ep.url });
            try ep_obj.put(gpa, "method", json.Value{ .string = ep.method });
            try ep_obj.put(gpa, "score", json.Value{ .integer = ep.score });
            try endpoint_list.append(json.Value{ .object = ep_obj });
        }
        try obj.put(gpa, "endpoints", json.Value{ .array = endpoint_list });
        const rendered = try json.Stringify.valueAlloc(gpa, json.Value{ .object = obj }, .{ .whitespace = .indent_2 });
        defer gpa.free(rendered);
        try writeOut(io, stdout, rendered);
        try writeOut(io, stdout, "\n");
        return;
    }

    {
        const line = try std.fmt.allocPrint(gpa, "Site: {s}\n", .{manifest.url});
        defer gpa.free(line);
        try writeOut(io, stdout, line);
    }
    if (manifest.title) |t| {
        const line = try std.fmt.allocPrint(gpa, "Title: {s}\n", .{t});
        defer gpa.free(line);
        try writeOut(io, stdout, line);
    }
    {
        const line = try std.fmt.allocPrint(gpa, "Endpoints discovered: {d}\n", .{manifest.endpoints.len});
        defer gpa.free(line);
        try writeOut(io, stdout, line);
    }
    for (manifest.endpoints) |ep| {
        const line = try std.fmt.allocPrint(gpa, "  {s} {s}\n", .{ ep.method, ep.url });
        defer gpa.free(line);
        try writeOut(io, stdout, line);
    }
    if (manifest.auth_indicators.len > 0) {
        try writeOut(io, stdout, "Auth indicators:\n");
        for (manifest.auth_indicators) |ind| {
            const line = try std.fmt.allocPrint(gpa, "  {s}\n", .{ind});
            defer gpa.free(line);
            try writeOut(io, stdout, line);
        }
    }
    if (manifest.framework) |fw| {
        const line = try std.fmt.allocPrint(gpa, "Framework: {s}\n", .{fw});
        defer gpa.free(line);
        try writeOut(io, stdout, line);
    }
    if (manifest.endpoints.len == 0) {
        try writeOut(io, stdout, "No endpoints found. The page may need interaction; try --sandbox or a browser-enabled command.\n");
    }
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

    var want_json_output = false;
    for (args.positionals.items) |positional| {
        if (std.mem.eql(u8, positional, "--json")) want_json_output = true;
    }

    // --dry-run (or --plan) prints the rendered pipeline instead of running it.
    // A bare flag stays among the positionals, so it is taken out before they
    // are bound to the adapter's arguments.
    var dry_run = false;
    var positional_values = std.ArrayList([]const u8).empty;
    defer positional_values.deinit(gpa);
    for (args.positionals.items) |positional| {
        if (std.mem.eql(u8, positional, "--dry-run") or std.mem.eql(u8, positional, "--plan")) {
            dry_run = true;
            continue;
        }
        try positional_values.append(gpa, positional);
    }

    // One resolution order for the runner and for `describe`: a user adapter
    // (nested, then flat), the repository checkout, then the copy embedded in
    // the binary. See src/discovery/resolve.zig.
    const resolved = (discovery.loadAdapter(gpa, io, environ_map, site, command) catch |err| {
        try printError(io, gpa, err, "failed to read adapter");
        return;
    }) orelse {
        try printError(io, gpa, CliError.AdapterLoad, "adapter not found");
        return;
    };
    defer resolved.deinit(gpa);
    const loaded = resolved.content;

    if (verbose) logVerbose(io, "adapter loaded from {s} ({d} bytes)", .{ @tagName(resolved.source), loaded.len });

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
        if (positional_index >= positional_values.items.len) break;
        try pipeline_args.put(arg_def.name, json.Value{ .string = positional_values.items[positional_index] });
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

    if (dry_run) {
        const planned_pipeline = cmd.pipeline orelse &[_]json.Value{};
        try printPlan(io, gpa, cmd, planned_pipeline, pipeline_args, want_json_output);
        return;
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
        var failed_step: pipeline_mod.FailedStep = .{};
        const result = executePipeline(gpa, io, maybe_page, pipeline, pipeline_args, &registry, .{
            .timeout_ms = timeout_ms,
            .step_mode = args.step,
            .failed_step = &failed_step,
        }, &metrics) catch |err| {
            // Name the step that failed: the error code alone does not say
            // where the pipeline stopped.
            const message = if (failed_step.name.len > 0)
                try std.fmt.allocPrint(gpa, "pipeline failed at step {d} ({s})", .{ failed_step.index + 1, failed_step.name })
            else
                try gpa.dupe(u8, "pipeline execution failed");
            defer gpa.free(message);
            try printError(io, gpa, err, message);
            return;
        };
        defer freeJsonValue(gpa, result);
        if (verbose) {
            logVerbose(io, "pipeline completed", .{});
            metrics.printSummary(io);
        }

        // --fields keeps only the named fields, in the order they were asked
        // for: a narrow row costs less in a transcript that is sent again on
        // every later turn.
        const fields_mod = @import("output/fields.zig");
        var projected: ?json.Value = null;
        defer if (projected) |value| fields_mod.freeValue(gpa, value);
        // The names outlive the block: the renderers read them as the column
        // list, so they must live until the output has been written.
        var field_names: ?[][]const u8 = null;
        defer if (field_names) |names| fields_mod.freeFields(gpa, names);
        var render_data = result;
        var render_columns: ?[]const []const u8 = cmd.columns;

        if (args.fields) |spec| {
            const names = fields_mod.splitFields(gpa, spec) catch |err| {
                try printError(io, gpa, err, "cannot read --fields");
                return;
            };
            field_names = names;

            if (names.len == 0) {
                try printError(io, gpa, CliError.Argument, "--fields names no field");
                return;
            }

            const narrow = fields_mod.projectFields(gpa, result, names) catch |err| {
                try printError(io, gpa, err, "cannot apply --fields");
                return;
            };

            // A name no row carries is almost always a typo; say so and name a
            // field the rows do have.
            if (narrow.rows > 0 and narrow.matched_rows == 0) {
                fields_mod.freeValue(gpa, narrow.value);
                const hint = fields_mod.firstRowKey(result) orelse "none";
                const message = try std.fmt.allocPrint(
                    gpa,
                    "no row has any of the fields in --fields (rows carry: {s}, ...)",
                    .{hint},
                );
                defer gpa.free(message);
                try printError(io, gpa, CliError.Argument, message);
                return;
            }

            projected = narrow.value;
            render_data = narrow.value;
            render_columns = names;
        }

        // Render output
        const format = OutputFormat.fromString(args.format);
        const render_opts = RenderOptions{
            .format = format orelse .table,
            .columns = render_columns,
            .title = null,
            .elapsed_ms = null,
            .source = null,
            .footer_extra = null,
        };

        const output = render(gpa, render_data, render_opts) catch |err| {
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
            try writeOut(io, stdout, output);
        }
    } else {
        try writeOut(io, stdout, "No pipeline defined for this command.\n");
    }
}

/// Try to load a file, returning null if not found or on error
fn tryLoadFile(io: std.Io, gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
    const dir = std.Io.Dir.cwd();
    return dir.readFileAlloc(io, path, gpa, @as(std.Io.Limit, @fromBackingInt(@intCast(1024 * 1024)))) catch null;
}

fn printVersion(io: std.Io) !void {
    const stdout = std.Io.File.stdout();
    // `version` comes from build.zig (the -Dversion option, defaulting to the
    // value in build.zig.zon); the compiler version is reported alongside it
    // so the banner never drifts from either source.
    try writeOut(io, stdout, "autocli " ++ version_string ++ " (zig " ++ builtin.zig_version_string ++ ")\n");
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
        \\  explore     探测站点并报告可用的接口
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
        \\  autocli explore https://example.com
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
        \\  explore     サイトを探索して利用可能な端点を報告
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
        \\  explore     Probe a site and report usable endpoints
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
        \\  autocli explore https://example.com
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
/// When set, failures are reported as one JSON object instead of a decorated
/// line, so a program can read the code without parsing prose. Set from the
/// raw command line, so it holds for every subcommand.
var error_as_json: bool = false;

/// The exit status for a failure: 1. Callers that already chose another status
/// (2 for a usage error) keep it.
pub const error_exit_code: u8 = 1;

/// Non-zero once a failure has been reported. `main` turns it into the process
/// exit status from a `defer`, so every other `defer` (browser shutdown, file
/// cleanup) still runs first; a reported failure must not look like success to
/// a script.
var pending_exit_code: u8 = 0;

fn printError(io: std.Io, gpa: std.mem.Allocator, err: anyerror, message: []const u8) !void {
    const stderr = std.Io.File.stderr();
    const err_name = @errorName(err);
    pending_exit_code = error_exit_code;

    const cli_err = castToCliError(err);
    const icon = if (cli_err) |ce| errorIcon(ce) else "❌";
    const code = if (cli_err) |ce| errorCode(ce) else "UNKNOWN";

    if (error_as_json) {
        var aw = std.Io.Writer.Allocating.init(gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("{\"error\":{\"code\":");
        try writeJsonEscape(w, code);
        try w.writeAll(",\"name\":");
        try writeJsonEscape(w, err_name);
        try w.writeAll(",\"message\":");
        try writeJsonEscape(w, message);
        try w.writeAll(",\"exit\":");
        try w.print("{d}", .{error_exit_code});
        try w.writeAll("}}\n");
        try stderr.writeStreamingAll(io, aw.written());
        return;
    }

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
/// Print the rendered pipeline: what each step would send or compute, without
/// running anything. `--json` prints the same plan as one object.
fn printPlan(
    io: std.Io,
    gpa: std.mem.Allocator,
    cmd: core.CliCommand,
    pipeline: []const json.Value,
    pipeline_args: std.StringHashMap(json.Value),
    as_json: bool,
) !void {
    const planned = pipeline_mod.plan(gpa, pipeline, pipeline_args) catch |err| {
        try printError(io, gpa, err, "cannot render the pipeline");
        return;
    };
    defer pipeline_mod.freePlan(gpa, planned);

    var aw = std.Io.Writer.Allocating.init(gpa);
    defer aw.deinit();
    const w = &aw.writer;

    if (as_json) {
        try w.writeAll("{\"site\":");
        try writePlanJsonString(w, cmd.site);
        try w.writeAll(",\"command\":");
        try writePlanJsonString(w, cmd.name);
        try w.writeAll(",\"steps\":[");
        for (planned, 0..) |step, i| {
            if (i > 0) try w.writeAll(",");
            try w.print("{{\"index\":{d},\"name\":", .{step.index});
            try writePlanJsonString(w, step.name);
            try w.print(",\"per_item\":{},\"params\":", .{step.per_item});
            try std.json.Stringify.value(step.params, .{ .whitespace = .minified }, w);
            try w.writeAll("}");
        }
        try w.writeAll("]}\n");
    } else {
        try w.print("plan for {s} {s} ({d} steps)\n", .{ cmd.site, cmd.name, planned.len });
        for (planned) |step| {
            try w.print("{d}. {s}", .{ step.index, step.name });
            if (step.per_item) try w.writeAll("  (once per item of the previous step)");
            try w.writeAll("\n   ");
            try std.json.Stringify.value(step.params, .{ .whitespace = .minified }, w);
            try w.writeAll("\n");
        }
        try w.writeAll("no request was sent\n");
    }

    try std.Io.File.stdout().writeStreamingAll(io, aw.written());
}

fn writePlanJsonString(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeAll("\"");
    for (text) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => try w.writeByte(c),
        }
    }
    try w.writeAll("\"");
}

/// A JSON string literal for text that may hold quotes or control bytes.
fn writeJsonEscape(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeAll("\"");
    for (text) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try w.print("\\u{x:0>4}", .{c});
                } else {
                    try w.writeByte(c);
                }
            },
        }
    }
    try w.writeAll("\"");
}
