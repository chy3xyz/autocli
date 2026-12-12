const std = @import("std");
const json = @import("std").json;
const CliArgs = @import("args.zig").CliArgs;
const Registry = @import("core").Registry;

/// Built-in commands that don't require adapter loading
pub const BuiltinCommand = enum {
    list,
    doctor,
    completion,
    help,
    auth,
    search,
    generate,
    read,
    validate,
    new,
    schema,
    describe,
    find,
};

/// Context passed to built-in commands for runtime data
pub const BuiltinContext = struct {
    environ_map: *const std.process.Environ.Map,
    /// Pre-populated registry with user adapters (for list command)
    registry: ?*Registry = null,
};

/// Execute a built-in command
pub fn runBuiltin(
    io: std.Io,
    builtin: BuiltinCommand,
    args: CliArgs,
    gpa: std.mem.Allocator,
    ctx: BuiltinContext,
) !void {
    switch (builtin) {
        .list => try runList(io, args, gpa, ctx),
        .doctor => try runDoctor(io, gpa, ctx.environ_map, ctx),
        .completion => try runCompletion(io, args),
        .help => try runHelp(io, ctx.environ_map),
        .auth => try runAuth(io, args, gpa, ctx.environ_map),
        .search => try runSearch(io, args, gpa, ctx.environ_map),
        .generate => try runGenerate(io, args, gpa, ctx.environ_map),
        .read => try runRead(io, args, gpa),
        .validate => try runValidate(io, args, gpa),
        .new => try runNew(io, args, gpa, ctx.environ_map),
        .schema => try runSchema(io, gpa),
        .describe => try runDescribe(io, args, gpa, ctx),
        .find => try runFind(io, args, gpa, ctx),
    }
}

/// The site → command names catalog, built once and rendered as text or JSON.
/// A user adapter shadows the built-in one with the same site and command, so a
/// name appears once. The catalog owns its keys and names.
const SiteCatalog = struct {
    map: std.StringHashMap(std.ArrayList([]const u8)),
    gpa: std.mem.Allocator,
    total: usize = 0,

    fn deinit(self: *SiteCatalog) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            for (entry.value_ptr.items) |name| self.gpa.free(name);
            entry.value_ptr.deinit(self.gpa);
        }
        var keys = self.map.keyIterator();
        while (keys.next()) |key| self.gpa.free(key.*);
        self.map.deinit();
    }

    fn add(self: *SiteCatalog, site: []const u8, name: []const u8) !void {
        const gop = try self.map.getOrPut(site);
        if (!gop.found_existing) {
            gop.value_ptr.* = std.ArrayList([]const u8).empty;
            gop.key_ptr.* = try self.gpa.dupe(u8, site);
        }
        for (gop.value_ptr.items) |existing| {
            if (std.mem.eql(u8, existing, name)) return;
        }
        try gop.value_ptr.append(self.gpa, try self.gpa.dupe(u8, name));
        self.total += 1;
    }

    /// Site names in ascending order. The caller owns the slice.
    fn sortedSites(self: *SiteCatalog) ![][]const u8 {
        var sites = std.ArrayList([]const u8).empty;
        errdefer sites.deinit(self.gpa);
        var keys = self.map.keyIterator();
        while (keys.next()) |key| try sites.append(self.gpa, key.*);
        std.mem.sort([]const u8, sites.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        return sites.toOwnedSlice(self.gpa);
    }

    /// The command names of one site in ascending order. The caller owns the slice.
    fn sortedNames(self: *SiteCatalog, site: []const u8) ![][]const u8 {
        const names = self.map.get(site) orelse return &.{};
        var list = std.ArrayList([]const u8).empty;
        errdefer list.deinit(self.gpa);
        try list.appendSlice(self.gpa, names.items);
        std.mem.sort([]const u8, list.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        return list.toOwnedSlice(self.gpa);
    }
};

fn collectCatalog(
    gpa: std.mem.Allocator,
    io: std.Io,
    ctx: BuiltinContext,
    filter_site: ?[]const u8,
) !SiteCatalog {
    const discovery = @import("discovery");
    const builtin_metas = discovery.listBuiltinAdapters();
    const empty_metas: []const discovery.AdapterMeta = &.{};
    const user_metas = discovery.listUserAdapters(gpa, io, ctx.environ_map) catch empty_metas;
    defer discovery.freeAdapterMetaList(gpa, user_metas);

    var catalog = SiteCatalog{
        .map = std.StringHashMap(std.ArrayList([]const u8)).init(gpa),
        .gpa = gpa,
    };
    errdefer catalog.deinit();

    // Built-ins first, then user adapters: a user adapter with the same site and
    // command is already in the list, so the built-in one is the one dropped.
    for (builtin_metas) |m| {
        if (filter_site) |wanted| {
            if (!std.mem.eql(u8, m.site, wanted)) continue;
        }
        try catalog.add(m.site, m.name);
    }
    for (user_metas) |m| {
        if (filter_site) |wanted| {
            if (!std.mem.eql(u8, m.site, wanted)) continue;
        }
        try catalog.add(m.site, m.name);
    }
    return catalog;
}

fn runList(io: std.Io, args: CliArgs, gpa: std.mem.Allocator, ctx: BuiltinContext) !void {
    if (hasFlag(args, "json")) return runListJson(io, args, gpa, ctx);

    const stdout = std.Io.File.stdout();
    const i18n = @import("i18n.zig");

    try stdout.writeStreamingAll(io, i18n.t(
        "autocli - 可用站点与命令\n\n",
        "autocli - Available sites and commands\n\n",
        "autocli - 利用できるサイトとコマンド\n\n",
        ctx.environ_map,
    ));
    try stdout.writeStreamingAll(io, i18n.t(
        "用法: autocli list [站点]\n\n",
        "Usage: autocli list [site]\n\n",
        "使い方: autocli list [サイト]\n\n",
        ctx.environ_map,
    ));

    // The site is the first argument that is not a flag.
    var site_values: ArgValues = .{ .args = args };
    const filter_site: ?[]const u8 = site_values.next();

    var catalog = try collectCatalog(gpa, io, ctx, filter_site);
    defer catalog.deinit();

    var buf: [64]u8 = undefined;
    const count_str = std.fmt.bufPrint(&buf, "{d}", .{catalog.total}) catch "?";
    try stdout.writeStreamingAll(io, "Sites (");
    try stdout.writeStreamingAll(io, count_str);
    try stdout.writeStreamingAll(io, " commands total):\n");

    const sites = try catalog.sortedSites();
    defer gpa.free(sites);

    if (sites.len == 0) {
        if (filter_site) |wanted| {
            try stdout.writeStreamingAll(io, i18n.t(
                "未找到站点: ",
                "No such site: ",
                "サイトが見つかりません: ",
                ctx.environ_map,
            ));
            try stdout.writeStreamingAll(io, wanted);
            try stdout.writeStreamingAll(io, "\n");
        }
        try stdout.writeStreamingAll(io, "\n");
        return;
    }

    for (sites) |site| {
        try stdout.writeStreamingAll(io, "  ");
        try stdout.writeStreamingAll(io, site);
        try stdout.writeStreamingAll(io, "   ");

        const names = try catalog.sortedNames(site);
        defer gpa.free(names);

        var first = true;
        for (names) |name| {
            if (!first) try stdout.writeStreamingAll(io, ", ");
            try stdout.writeStreamingAll(io, name);
            first = false;
        }
        try stdout.writeStreamingAll(io, "\n");
    }
    try stdout.writeStreamingAll(io, "\n");
}

fn runDoctor(io: std.Io, gpa: std.mem.Allocator, environ_map: *const std.process.Environ.Map, ctx: BuiltinContext) !void {
    const stdout = std.Io.File.stdout();

    const i18n = @import("i18n.zig");
    try stdout.writeStreamingAll(io, i18n.t("autocli 诊断\n\n", "autocli diagnostics\n\n", "autocli 診断\n\n", environ_map));

    // 1. Check Chrome/Chromium
    const t1 = std.Io.Timestamp.now(io, .real);
    const chrome_ok = try checkChromeRunning(io, gpa);
    try printCheckTimed(io, stdout, i18n.t("Chrome/Chromium", "Chrome/Chromium", "Chrome/Chromium", environ_map), chrome_ok, elapsedMs(io, t1));

    // 2. Check daemon reachable
    const port = getDaemonPort(environ_map);
    const t2 = std.Io.Timestamp.now(io, .real);
    const daemon_ok = try checkDaemonRunning(io, gpa, port);
    try printCheckTimed(io, stdout, i18n.t("Daemon 运行中", "Daemon running", "Daemon 稼働中", environ_map), daemon_ok, elapsedMs(io, t2));

    // 3. Check extension connected
    if (daemon_ok) {
        const t3 = std.Io.Timestamp.now(io, .real);
        const ext_ok = try checkExtensionConnected(io, gpa, port);
        try printCheckTimed(io, stdout, i18n.t("Chrome 扩展已连接", "Chrome extension connected", "Chrome 拡張が接続済み", environ_map), ext_ok, elapsedMs(io, t3));
    } else {
        try printCheck(io, stdout, i18n.t("Chrome 扩展已连接", "Chrome extension connected", "Chrome 拡張が接続済み", environ_map), false);
    }

    // 4. Check external CLIs
    try stdout.writeStreamingAll(io, i18n.t("\n外部 CLI:\n", "\nExternal CLIs:\n", "\n外部 CLI:\n", environ_map));
    const externals = &[_][]const u8{ "gh", "docker", "kubectl", "obsidian", "readwise", "gws" };
    for (externals) |name| {
        const ok = try isBinaryInstalled(io, gpa, name);
        try printCheck(io, stdout, name, ok);
    }

    // 5. Check CDP endpoint
    if (@import("core").env.first(environ_map, &@import("core").env.cdp_endpoint_names)) |endpoint| {
        try stdout.writeStreamingAll(io, "\nCDP endpoint: ");
        try stdout.writeStreamingAll(io, endpoint);
        try stdout.writeStreamingAll(io, "\n");
    }

    // 6. Adapter stats
    try stdout.writeStreamingAll(io, "\nAdapter stats:\n");
    if (ctx.registry) |registry| {
        var buf: [64]u8 = undefined;
        const site_count = registry.siteCount();
        const cmd_count = registry.commandCount();
        const sites_str = try std.fmt.bufPrint(&buf, "  Sites: {d}\n", .{site_count});
        try stdout.writeStreamingAll(io, sites_str);
        const cmds_str = try std.fmt.bufPrint(&buf, "  Commands: {d}\n", .{cmd_count});
        try stdout.writeStreamingAll(io, cmds_str);
    } else {
        try stdout.writeStreamingAll(io, "  No registry loaded\n");
    }

    // 7. Config check
    if (@import("core").env.homeDir(environ_map)) |home| {
        const config_path = try std.fs.path.join(gpa, &.{ home, ".autocli", "config.json" });
        defer gpa.free(config_path);
        var config_exists = false;
        if (std.Io.Dir.cwd().openFile(io, config_path, .{})) |f| {
            f.close(io);
            config_exists = true;
        } else |_| {}
        try printCheck(io, stdout, i18n.t("配置文件", "Config file", "設定ファイル", environ_map), config_exists);
    }

    // 8. Adapter validation (sample built-ins)
    try stdout.writeStreamingAll(io, "\nAdapter validation (sample):\n");
    const builtin_adapters = @import("discovery").builtin_adapters;
    const parseYamlAdapter = @import("discovery").parseYamlAdapter;
    const freeCliCommand = @import("core").freeCliCommand;

    const sample_count = @min(3, builtin_adapters.len);
    var validated: usize = 0;
    var failed: usize = 0;
    for (builtin_adapters[0..sample_count]) |adapter| {
        const t = std.Io.Timestamp.now(io, .real);
        const cmd = parseYamlAdapter(gpa, adapter.content) catch |err| {
            var ebuf: [128]u8 = undefined;
            const label = std.fmt.bufPrint(&ebuf, "{s}: {s}", .{ adapter.path, @errorName(err) }) catch adapter.path;
            try printCheckTimed(io, stdout, label, false, elapsedMs(io, t));
            failed += 1;
            continue;
        };
        freeCliCommand(gpa, cmd);
        try printCheckTimed(io, stdout, adapter.path, true, elapsedMs(io, t));
        validated += 1;
    }
    if (failed > 0) {
        var sbuf: [128]u8 = undefined;
        const summary = std.fmt.bufPrint(&sbuf, "\n  {d}/{d} samples failed\n", .{ failed, sample_count }) catch "";
        try stdout.writeStreamingAll(io, summary);
    }

    try stdout.writeStreamingAll(io, "\n");
}

fn printCheck(io: std.Io, stdout: std.Io.File, label: []const u8, ok: bool) !void {
    try printCheckTimed(io, stdout, label, ok, null);
}

fn printCheckTimed(io: std.Io, stdout: std.Io.File, label: []const u8, ok: bool, duration_ms: ?u64) !void {
    if (ok) {
        try stdout.writeStreamingAll(io, "  ✓ ");
    } else {
        try stdout.writeStreamingAll(io, "  ✗ ");
    }
    try stdout.writeStreamingAll(io, label);
    if (duration_ms) |ms| {
        var buf: [32]u8 = undefined;
        const timing = std.fmt.bufPrint(&buf, " [{d}ms]", .{ms}) catch "";
        try stdout.writeStreamingAll(io, timing);
    }
    try stdout.writeStreamingAll(io, "\n");
}

fn elapsedMs(io: std.Io, start: std.Io.Timestamp) u64 {
    const end = std.Io.Timestamp.now(io, .real);
    const diff = end.nanoseconds - start.nanoseconds;
    return @intCast(@divFloor(diff, std.time.ns_per_ms));
}

fn getDaemonPort(environ_map: *const std.process.Environ.Map) u16 {
    if (@import("core").env.first(environ_map, &@import("core").env.daemon_port_names)) |port_str| {
        return std.fmt.parseInt(u16, port_str, 10) catch 19825;
    }
    return 19825;
}

fn isBinaryInstalled(io: std.Io, gpa: std.mem.Allocator, name: []const u8) !bool {
    const builtin = @import("builtin");
    const cmd = if (builtin.os.tag == .windows) "where" else "which";
    const argv = &[_][]const u8{ cmd, name };
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const term = child.wait(io) catch return false;
    _ = gpa;
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn checkChromeRunning(io: std.Io, gpa: std.mem.Allocator) !bool {
    const builtin = @import("builtin");
    const os_tag = builtin.os.tag;
    if (os_tag == .macos) {
        // Check process or app bundle
        const argv1 = &[_][]const u8{ "pgrep", "-x", "Google Chrome" };
        if (try runCheckCmd(io, gpa, argv1)) return true;
        const argv2 = &[_][]const u8{ "pgrep", "-x", "Chromium" };
        if (try runCheckCmd(io, gpa, argv2)) return true;
        // Check app bundle exists
        if (std.Io.Dir.cwd().openDir(io, "/Applications/Google Chrome.app", .{})) |d| {
            d.close(io);
            return true;
        } else |_| {}
        return false;
    } else if (os_tag == .windows) {
        const argv = &[_][]const u8{ "tasklist", "/FI", "IMAGENAME eq chrome.exe", "/NH" };
        var child = std.process.spawn(io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch return false;
        var buf: [4096]u8 = undefined;
        var iov = [_][]u8{&buf};
        const n = child.stdout.?.readStreaming(io, &iov) catch 0;
        _ = child.wait(io) catch |err| {
            std.log.warn("child.wait failed: {s}", .{@errorName(err)});
        };
        const output = buf[0..n];
        return std.mem.indexOf(u8, output, "chrome.exe") != null;
    } else {
        // Linux
        const checks = &[_][]const u8{ "google-chrome", "google-chrome-stable", "chromium", "chromium-browser" };
        for (checks) |name| {
            const argv = &[_][]const u8{ "which", name };
            if (try runCheckCmd(io, gpa, argv)) return true;
        }
        return false;
    }
}

fn runCheckCmd(io: std.Io, gpa: std.mem.Allocator, argv: []const []const u8) !bool {
    _ = gpa;
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const term = child.wait(io) catch return false;
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn checkDaemonRunning(io: std.Io, gpa: std.mem.Allocator, port: u16) !bool {
    var buf: [256]u8 = undefined;
    const url = std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/status", .{port}) catch return false;

    const http_util = @import("core").http_util;
    var zero_attempt: u32 = 0;
    var log_state = http_util.HttpLogState{
        .enabled = http_util.http_logging_enabled,
        .method = "GET",
        .url = url,
        .start_ts = std.Io.Timestamp.now(io, .real),
        .attempt = &zero_attempt,
    };
    defer log_state.log(io);

    const uri = std.Uri.parse(url) catch return false;
    var client = std.http.Client{ .allocator = gpa, .io = io };
    defer client.deinit();
    var req = @import("core").requestWithTimeout(&client, .GET, uri, .{}, 5_000) catch return false;
    defer req.deinit();
    req.sendBodiless() catch return false;
    var redirect_buf: [4096]u8 = undefined;
    const response = req.receiveHead(&redirect_buf) catch return false;
    const status = response.head.status;
    const ok = @backingInt(status) >= 200 and @backingInt(status) < 300;
    if (ok) log_state.recordStatus(@backingInt(status));
    return ok;
}

fn checkExtensionConnected(io: std.Io, gpa: std.mem.Allocator, port: u16) !bool {
    var buf: [256]u8 = undefined;
    const url = std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/status", .{port}) catch return false;

    const http_util = @import("core").http_util;
    var zero_attempt: u32 = 0;
    var log_state = http_util.HttpLogState{
        .enabled = http_util.http_logging_enabled,
        .method = "GET",
        .url = url,
        .start_ts = std.Io.Timestamp.now(io, .real),
        .attempt = &zero_attempt,
    };
    defer log_state.log(io);

    const uri = std.Uri.parse(url) catch return false;
    var client = std.http.Client{ .allocator = gpa, .io = io };
    defer client.deinit();
    var req = @import("core").requestWithTimeout(&client, .GET, uri, .{}, 5_000) catch return false;
    defer req.deinit();
    req.sendBodiless() catch return false;
    var redirect_buf: [4096]u8 = undefined;
    var response = req.receiveHead(&redirect_buf) catch return false;
    const status = response.head.status;
    if (@backingInt(status) < 200 or @backingInt(status) >= 300) return false;
    log_state.recordStatus(@backingInt(status));

    var transfer_buf: [64]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    const body = reader.allocRemaining(gpa, std.Io.Limit.limited(1024)) catch return false;
    defer gpa.free(body);

    const parsed = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch return false;
    defer parsed.deinit();

    const val = parsed.value;
    if (val != .object) return false;
    const ext = val.object.get("extension") orelse val.object.get("extensionConnected") orelse return false;
    return switch (ext) {
        .bool => |b| b,
        else => false,
    };
}

fn runCompletion(io: std.Io, args: CliArgs) !void {
    const stdout = std.Io.File.stdout();
    const shell = args.extra_args.get("shell") orelse null;
    const shell_str = if (shell) |s| s.string else "bash";

    if (std.mem.eql(u8, shell_str, "zsh")) {
        try stdout.writeStreamingAll(io,
            \\# Autocli ZSH completion
            \\autocli() {
            \\  _arguments \
            \\    '-h[help]' \
            \\    '-v[version]' \
            \\    '-f+[format]:format:(table json yaml csv md)' \
            \\    '-l+[limit]:limit:' \
            \\    '*:site:->sites'
            \\  case $state in
            \\    sites)
            \\      _values 'sites' hackernews reddit twitter bilibili zhihu
            \\      ;;
            \\  esac
            \\}
            \\compdef autocli autocli
        );
    } else if (std.mem.eql(u8, shell_str, "fish")) {
        try stdout.writeStreamingAll(io,
            \\# Autocli fish completion
            \\complete -c autocli -s h -l help -d 'Show help'
            \\complete -c autocli -s v -l version -d 'Show version'
            \\complete -c autocli -s f -l format -d 'Output format' -xa 'table json yaml csv md'
            \\complete -c autocli -s l -l limit -d 'Limit results'
            \\complete -c autocli -s o -l output -d 'Output file'
            \\complete -c autocli -n '__fish_use_subcommand' -a 'list doctor completion help'
            \\complete -c autocli -n '__fish_use_subcommand' -a 'hackernews reddit twitter bilibili zhihu'
        );
    } else {
        try stdout.writeStreamingAll(io,
            \\# Autocli bash completion
            \\_autocli() {
            \\  local cur prev
            \\  COMPREPLY=()
            \\  cur="${COMP_WORDS[COMP_CWORD]}"
            \\  prev="${COMP_WORDS[COMP_CWORD-1]}"
            \\  case "${prev}" in
            \\    -f|--format)
            \\      COMPREPLY=(table json yaml csv md)
            \\      return 0
            \\      ;;
            \\  esac
            \\  COMPREPLY=(hackernews reddit twitter bilibili zhihu)
            \\}
            \\complete -F _autocli autocli
        );
    }
}

fn runHelp(io: std.Io, environ_map: *const std.process.Environ.Map) !void {
    const stdout = std.Io.File.stdout();
    const i18n = @import("i18n.zig");
    const text = switch (i18n.language(environ_map)) {
        .zh =>
        \\autocli - AI 命令行工具
        \\
        \\用法: autocli <站点> <命令> [选项]
        \\
        \\选项:
        \\  -h, --help       显示帮助
        \\  -v, --version    显示版本
        \\  -f, --format     输出格式: table, json, yaml, csv, md
        \\  -l, --limit      限制结果数量
        \\  -o, --output     把输出写入文件
        \\
        \\内置命令:
        \\  autocli list              列出站点和命令
        \\  autocli doctor            运行诊断
        \\  autocli completion        生成 shell 补全
        \\  autocli help              显示帮助
        \\  autocli auth <token>      配置 AI token
        \\  autocli search <query>    搜索适配器
        \\  autocli generate <url>    从 URL 生成适配器
        \\  autocli read <url>        读取文章内容
        \\  autocli validate <path>   校验适配器（带行号）
        \\  autocli new <site> <cmd>  生成适配器骨架
        \\  autocli schema            输出步骤与参数的 JSON 清单
        \\  autocli describe <站点> <命令>  输出该命令的参数、列与用法
        \\  autocli find <关键词>...  在本地适配器中按关键词搜索
        \\
        \\命令选项:
        \\  --fields a,b     只保留这些字段，顺序照给
        \\  --dry-run        打印渲染后的流程，不发任何请求
        \\  --json           失败时输出一个 JSON 对象
        \\
        \\示例:
        \\  autocli hackernews top --limit 10
        \\  autocli hackernews top --format json
        \\  autocli reddit hot --limit 5 --format yaml
        \\  autocli read https://example.com/article --format markdown
        \\
        ,
        .ja =>
        \\autocli - AI コマンドラインツール
        \\
        \\使い方: autocli <サイト> <コマンド> [オプション]
        \\
        \\オプション:
        \\  -h, --help       ヘルプを表示
        \\  -v, --version    バージョンを表示
        \\  -f, --format     出力形式: table, json, yaml, csv, md
        \\  -l, --limit      件数を制限
        \\  -o, --output     ファイルへ書き出す
        \\
        \\組み込みコマンド:
        \\  autocli list              サイトとコマンドを表示
        \\  autocli doctor            診断を実行
        \\  autocli completion        シェル補完を生成
        \\  autocli help              ヘルプを表示
        \\  autocli auth <token>      AI トークンを設定
        \\  autocli search <query>    アダプタを検索
        \\  autocli generate <url>    URL からアダプタを生成
        \\  autocli read <url>        記事を読み取る
        \\  autocli validate <path>   アダプタを検証（行番号付き）
        \\  autocli new <site> <cmd>  アダプタの雛形を生成
        \\  autocli schema            ステップと引数の JSON 一覧を出力
        \\  autocli describe <サイト> <コマンド>  引数・列・使い方を出力
        \\  autocli find <キーワード>...  ローカルのアダプタを検索
        \\
        \\コマンドのオプション:
        \\  --fields a,b     指定した列だけを残す
        \\  --dry-run        実行せずに pipeline を表示
        \\  --json           失敗を JSON オブジェクトで出力
        \\
        \\例:
        \\  autocli hackernews top --limit 10
        \\  autocli hackernews top --format json
        \\  autocli reddit hot --limit 5 --format yaml
        \\  autocli read https://example.com/article --format markdown
        \\
        ,
        .en =>
        \\autocli - AI-driven CLI tool
        \\
        \\Usage: autocli <site> <command> [options]
        \\
        \\Options:
        \\  -h, --help       Show this help message
        \\  -v, --version    Show version information
        \\  -f, --format     Output format: table, json, yaml, csv, md
        \\  -l, --limit      Limit number of results
        \\  -o, --output     Write output to file
        \\
        \\Built-in commands:
        \\  autocli list              List available sites and commands
        \\  autocli doctor            Run diagnostics
        \\  autocli completion        Generate shell completions
        \\  autocli help              Show this help message
        \\  autocli auth <token>      Configure AI token
        \\  autocli search <query>    Search for adapters
        \\  autocli generate <url>    Generate adapter from URL
        \\  autocli read <url>        Read article content
        \\  autocli validate <path>   Lint adapters with line numbers
        \\  autocli new <site> <cmd>  Write an adapter skeleton
        \\  autocli schema            Print the step and key catalog as JSON
        \\  autocli describe <site> <cmd>  Print one command's arguments, columns and usage
        \\  autocli find <keyword>...  Search the local adapters by keyword
        \\
        \\Options for a command:
        \\  --fields a,b     Keep only these fields, in this order
        \\  --dry-run        Print the rendered pipeline without sending anything
        \\  --json           Report a failure as one JSON object
        \\
        \\Examples:
        \\  autocli hackernews top --limit 10
        \\  autocli hackernews top --format json
        \\  autocli reddit hot --limit 5 --format yaml
        \\  autocli read https://example.com/article --format markdown
        \\
        ,
    };
    try stdout.writeStreamingAll(io, text);
}

fn runAuth(io: std.Io, args: CliArgs, gpa: std.mem.Allocator, environ_map: *const std.process.Environ.Map) !void {
    const stdout = std.Io.File.stdout();
    const ai_config = @import("ai").config;

    if (args.command) |token| {
        var config = ai_config.Config{};
        // Load existing config to preserve other fields
        var existing = ai_config.loadConfig(gpa, io, environ_map) catch ai_config.Config{};
        defer existing.deinit(gpa);
        if (existing.llm.endpoint) |e| config.llm.endpoint = try gpa.dupe(u8, e);
        if (existing.llm.apikey) |k| config.llm.apikey = try gpa.dupe(u8, k);
        if (existing.llm.modelname) |m| config.llm.modelname = try gpa.dupe(u8, m);
        config.autocli_token = try gpa.dupe(u8, token);
        defer config.deinit(gpa);

        try ai_config.saveConfig(gpa, io, environ_map, &config);
        const i18n = @import("i18n.zig");
        try stdout.writeStreamingAll(io, i18n.t(
            "Token 已保存到 ~/.autocli/config.json\n",
            "Token saved to ~/.autocli/config.json\n",
            "トークンを ~/.autocli/config.json に保存しました\n",
            environ_map,
        ));
    } else {
        var config = ai_config.loadConfig(gpa, io, environ_map) catch ai_config.Config{};
        defer config.deinit(gpa);
        if (config.autocli_token) |t| {
            try stdout.writeStreamingAll(io, "Token: ");
            if (t.len > 16) {
                try stdout.writeStreamingAll(io, t[0..8]);
                try stdout.writeStreamingAll(io, "...");
                try stdout.writeStreamingAll(io, t[t.len - 4 ..]);
            } else {
                try stdout.writeStreamingAll(io, t);
            }
            try stdout.writeStreamingAll(io, "\n");
        } else {
            const i18n = @import("i18n.zig");
            try stdout.writeStreamingAll(io, i18n.t(
                "尚未配置 token。请运行: autocli auth <token>\n",
                "No token configured. Run: autocli auth <token>\n",
                "トークンが未設定です。実行: autocli auth <token>\n",
                environ_map,
            ));
        }
    }
}

fn runSearch(io: std.Io, args: CliArgs, gpa: std.mem.Allocator, environ_map: *const std.process.Environ.Map) !void {
    const stdout = std.Io.File.stdout();
    const ai_client = @import("ai").client;

    const query = args.command orelse {
        const i18n = @import("i18n.zig");
        try stdout.writeStreamingAll(io, i18n.t(
            "用法: autocli search <url>\n",
            "Usage: autocli search <url-pattern>\n",
            "使い方: autocli search <url>\n",
            environ_map,
        ));
        return;
    };

    var config = @import("ai").config.loadConfig(gpa, io, environ_map) catch @import("ai").config.Config{};
    defer config.deinit(gpa);

    const token = config.autocli_token orelse {
        const i18n = @import("i18n.zig");
        try stdout.writeStreamingAll(io, i18n.t(
            "尚未配置 token。请运行: autocli auth <token>\n",
            "No token configured. Run: autocli auth <token>\n",
            "トークンが未設定です。実行: autocli auth <token>\n",
            environ_map,
        ));
        return;
    };

    const result = ai_client.search(gpa, io, environ_map, token, query) catch |err| {
        try stdout.writeStreamingAll(io, "Search failed: ");
        try stdout.writeStreamingAll(io, @errorName(err));
        try stdout.writeStreamingAll(io, "\n");
        return;
    };
    defer gpa.free(result);

    try stdout.writeStreamingAll(io, result);
    try stdout.writeStreamingAll(io, "\n");
}

fn runGenerate(io: std.Io, args: CliArgs, gpa: std.mem.Allocator, environ_map: *const std.process.Environ.Map) !void {
    const stdout = std.Io.File.stdout();
    const ai_generate = @import("ai").generate;

    const url = args.command orelse {
        const i18n = @import("i18n.zig");
        try stdout.writeStreamingAll(io, i18n.t(
            "用法: autocli generate <url> [目标]\n",
            "Usage: autocli generate <url> [goal]\n",
            "使い方: autocli generate <url> [目的]\n",
            environ_map,
        ));
        return;
    };

    var config = @import("ai").config.loadConfig(gpa, io, environ_map) catch @import("ai").config.Config{};
    defer config.deinit(gpa);

    const token = config.autocli_token orelse {
        const i18n = @import("i18n.zig");
        try stdout.writeStreamingAll(io, i18n.t(
            "尚未配置 token。请运行: autocli auth <token>\n",
            "No token configured. Run: autocli auth <token>\n",
            "トークンが未設定です。実行: autocli auth <token>\n",
            environ_map,
        ));
        return;
    };

    // Goal is optional second arg
    const goal = args.extra_args.get("goal") orelse null;
    const goal_str = if (goal) |g| switch (g) {
        .string => |s| s,
        else => null,
    } else null;

    const result = ai_generate.generateAdapter(gpa, io, environ_map, token, url, goal_str, null) catch |err| {
        try stdout.writeStreamingAll(io, "Generation failed: ");
        try stdout.writeStreamingAll(io, @errorName(err));
        try stdout.writeStreamingAll(io, "\n");
        return;
    };
    defer gpa.free(result);

    try stdout.writeStreamingAll(io, result);
    try stdout.writeStreamingAll(io, "\n");
}

const READ_ARTICLE_JS =
    \\(() => {
    \\    function getMeta(prop) {
    \\        const el = document.querySelector('meta[property="og:' + prop + '"], meta[name="' + prop + '"]');
    \\        return el ? el.getAttribute('content') || '' : '';
    \\    }
    \\    function getByline() {
    \\        const author = getMeta('author');
    \\        if (author) return author;
    \\        const el = document.querySelector('[rel="author"], .author, .byline, [itemprop="author"]');
    \\        return el ? el.textContent.trim() : '';
    \\    }
    \\    function getSiteName() {
    \\        const site = getMeta('site_name');
    \\        if (site) return site;
    \\        try { return new URL(document.URL).hostname.replace(/^www\\./, ''); } catch { return ''; }
    \\    }
    \\    function extractContent() {
    \\        const candidates = document.querySelectorAll('article, [role="main"], main, .post-content, .article-content, .entry-content, .post-body, #content, .content');
    \\        for (const el of candidates) {
    \\            const text = el.textContent.trim();
    \\            if (text.length > 500) return el.innerHTML;
    \\        }
    \\        const divs = document.querySelectorAll('div, section');
    \\        let best = null, bestLen = 0;
    \\        for (const div of divs) {
    \\            if (div.offsetHeight < 100) continue;
    \\            const text = div.textContent.trim();
    \\            if (text.length > bestLen) { bestLen = text.length; best = div; }
    \\        }
    \\        return best ? best.innerHTML : document.body.innerHTML;
    \\    }
    \\    return {
    \\        title: getMeta('title') || document.title || '',
    \\        byline: getByline(),
    \\        siteName: getSiteName(),
    \\        content: extractContent(),
    \\        url: document.URL,
    \\    };
    \\})()
;

fn runRead(io: std.Io, args: CliArgs, gpa: std.mem.Allocator) !void {
    const stdout = std.Io.File.stdout();
    const url = args.command orelse {
        try stdout.writeStreamingAll(io, "Usage: autocli read <url> [--format markdown|text|html|json] [--output <path>]\n");
        return;
    };
    const format_val = args.extra_args.get("format");
    const format: enum { markdown, text, html, json } = if (format_val) |f| blk: {
        if (f == .string) {
            if (std.mem.eql(u8, f.string, "text") or std.mem.eql(u8, f.string, "txt")) break :blk .text;
            if (std.mem.eql(u8, f.string, "html")) break :blk .html;
            if (std.mem.eql(u8, f.string, "json")) break :blk .json;
        }
        break :blk .markdown;
    } else .markdown;
    const output_path = if (args.extra_args.get("output")) |o| blk: {
        if (o == .string) break :blk o.string;
        break :blk null;
    } else null;

    // Connect to Chrome via CDP
    const CdpClient = @import("browser").CdpClient;
    const CdpPage = @import("browser").CdpPage;
    const discoverCdpWsUrl = @import("browser").discoverCdpWsUrl;

    const ws_url = discoverCdpWsUrl(gpa, io) catch |err| {
        try stdout.writeStreamingAll(io, "Failed to discover Chrome: ");
        try stdout.writeStreamingAll(io, @errorName(err));
        try stdout.writeStreamingAll(io, "\nTip: ensure Chrome is running with --remote-debugging-port=9222\n");
        return;
    };
    defer gpa.free(ws_url);

    // Parse ws://host:port/path
    const ws_rest = if (std.mem.startsWith(u8, ws_url, "ws://")) ws_url[5..] else ws_url;
    const host_end = std.mem.indexOfScalar(u8, ws_rest, ':') orelse ws_rest.len;
    const host = ws_rest[0..host_end];
    const port_path = ws_rest[host_end + 1 ..];
    const port_end = std.mem.indexOfScalar(u8, port_path, '/') orelse port_path.len;
    const port_str = port_path[0..port_end];
    const path = if (port_end < port_path.len) port_path[port_end..] else "/";
    const port = std.fmt.parseInt(u16, port_str, 10) catch 9222;

    var client = CdpClient.init(gpa, io, host, port, path) catch |err| {
        try stdout.writeStreamingAll(io, "Failed to connect CDP client: ");
        try stdout.writeStreamingAll(io, @errorName(err));
        try stdout.writeStreamingAll(io, "\n");
        return;
    };
    defer client.deinit();

    const ipage: @import("core").IPage = CdpPage.makeIPage(gpa, &client, false) catch |err| {
        try stdout.writeStreamingAll(io, "Page init failed: ");
        try stdout.writeStreamingAll(io, @errorName(err));
        try stdout.writeStreamingAll(io, "\n");
        return;
    };
    ipage.goto(url, null) catch |err| {
        try stdout.writeStreamingAll(io, "Navigation failed: ");
        try stdout.writeStreamingAll(io, @errorName(err));
        try stdout.writeStreamingAll(io, "\n");
        return;
    };
    ipage.waitForTimeout(3000) catch {};
    const result = ipage.evaluate(READ_ARTICLE_JS) catch |err| {
        try stdout.writeStreamingAll(io, "Article extraction failed: ");
        try stdout.writeStreamingAll(io, @errorName(err));
        try stdout.writeStreamingAll(io, "\n");
        return;
    };
    defer @import("core").freeJsonValue(gpa, result);
    if (result != .object) {
        try stdout.writeStreamingAll(io, "No article content found.\n");
        return;
    }
    const obj = result.object;
    const title = if (obj.get("title")) |v| blk: {
        if (v == .string) break :blk v.string;
        break :blk "";
    } else "";
    const byline = if (obj.get("byline")) |v| blk: {
        if (v == .string) break :blk v.string;
        break :blk "";
    } else "";
    const content = if (obj.get("content")) |v| blk: {
        if (v == .string) break :blk v.string;
        break :blk "";
    } else "";
    var output_buf = std.ArrayList(u8).empty;
    defer output_buf.deinit(gpa);
    switch (format) {
        .json => {
            const json_str = std.json.Stringify.valueAlloc(gpa, result, .{ .whitespace = .indent_2 }) catch "";
            defer gpa.free(json_str);
            try output_buf.appendSlice(gpa, json_str);
        },
        .html => try output_buf.appendSlice(gpa, content),
        .text => {
            try output_buf.appendSlice(gpa, title);
            try output_buf.appendSlice(gpa, "\n\n");
            if (byline.len > 0) {
                try output_buf.appendSlice(gpa, "By ");
                try output_buf.appendSlice(gpa, byline);
                try output_buf.appendSlice(gpa, "\n\n");
            }
            var in_tag = false;
            for (content) |c| {
                if (c == '<') in_tag = true;
                if (!in_tag) try output_buf.append(gpa, c);
                if (c == '>') in_tag = false;
            }
        },
        .markdown => {
            try output_buf.appendSlice(gpa, "# ");
            try output_buf.appendSlice(gpa, title);
            try output_buf.appendSlice(gpa, "\n\n");
            if (byline.len > 0) {
                try output_buf.appendSlice(gpa, "*By ");
                try output_buf.appendSlice(gpa, byline);
                try output_buf.appendSlice(gpa, "*\n\n");
            }
            var in_tag = false;
            var prev_nl = false;
            for (content) |c| {
                if (c == '<') {
                    in_tag = true;
                } else if (c == '>' and in_tag) {
                    in_tag = false;
                } else if (!in_tag) {
                    try output_buf.append(gpa, c);
                    prev_nl = c == '\n';
                }
            }
        },
    }
    try output_buf.append(gpa, '\n');
    if (output_path) |out_path| {
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = output_buf.items }) catch |err| {
            try stdout.writeStreamingAll(io, "Failed to write output: ");
            try stdout.writeStreamingAll(io, @errorName(err));
            try stdout.writeStreamingAll(io, "\n");
            return;
        };
        const saved_msg = try std.fmt.allocPrint(gpa, "Saved to {s}\n", .{out_path});
        defer gpa.free(saved_msg);
        try stdout.writeStreamingAll(io, saved_msg);
    } else {
        try stdout.writeStreamingAll(io, output_buf.items);
    }
}

// ---------------------------------------------------------------------------
// validate / new / schema
// ---------------------------------------------------------------------------

fn writeJsonString(w: *std.Io.Writer, text: []const u8) !void {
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

/// True when a bare flag such as --json was passed. `parseArgs` only stores
/// `--key=value` in `extra_args`, so a bare flag arrives as a positional.
/// True when `value` is a bare flag such as `--json`.
fn isFlag(value: []const u8) bool {
    return std.mem.startsWith(u8, value, "--");
}

/// True when a bare flag such as `--json` was passed. `parseArgs` only stores
/// `--key=value` in `extra_args`; a bare flag lands in the command slot or in
/// the positionals, depending on where it is written.
fn hasFlag(args: CliArgs, name: []const u8) bool {
    if (args.extra_args.get(name) != null) return true;
    if (args.command) |c| {
        if (std.mem.eql(u8, c, name)) return true;
        if (isFlag(c) and std.mem.eql(u8, c[2..], name)) return true;
    }
    for (args.positionals.items) |positional| {
        if (!isFlag(positional)) continue;
        if (std.mem.eql(u8, positional[2..], name)) return true;
    }
    return false;
}

/// The arguments that are not flags, in command-line order. `parseArgs` puts
/// the first one in `command` and the rest in `positionals`, wherever a bare
/// flag was written.
const ArgValues = struct {
    args: CliArgs,
    index: usize = 0,

    fn next(self: *ArgValues) ?[]const u8 {
        if (self.index == 0) {
            self.index = 1;
            if (self.args.command) |c| {
                if (!isFlag(c)) return c;
            }
        }
        const positionals = self.args.positionals.items;
        while (self.index - 1 < positionals.len) {
            const value = positionals[self.index - 1];
            // Advance before returning, or the same value would come back.
            self.index += 1;
            if (!isFlag(value)) return value;
        }
        return null;
    }
};

/// Collect the YAML files under path; a plain file is taken as it is.
fn collectYamlFiles(
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    if (std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true })) |dir| {
        var d = dir;
        defer d.close(io);
        var walker = try d.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.basename, ".yaml") and !std.mem.endsWith(u8, entry.basename, ".yml")) continue;
            try out.append(gpa, try std.fmt.allocPrint(gpa, "{s}/{s}", .{ path, entry.path }));
        }
    } else |_| {
        try out.append(gpa, try gpa.dupe(u8, path));
    }
}

fn runValidate(io: std.Io, args: CliArgs, gpa: std.mem.Allocator) !void {
    const stdout = std.Io.File.stdout();

    // Every argument that is not a flag is a file or a directory.
    var targets = std.ArrayList([]const u8).empty;
    defer targets.deinit(gpa);
    var values: ArgValues = .{ .args = args };
    while (values.next()) |target| try targets.append(gpa, target);

    if (targets.items.len == 0) {
        try stdout.writeStreamingAll(io, "usage: autocli validate <file-or-directory>... [--json]\n");
        std.process.exit(2);
    }

    var files = std.ArrayList([]const u8).empty;
    defer {
        for (files.items) |f| gpa.free(f);
        files.deinit(gpa);
    }
    for (targets.items) |target| try collectYamlFiles(io, gpa, target, &files);

    const want_json = hasFlag(args, "json");

    var aw = std.Io.Writer.Allocating.init(gpa);
    defer aw.deinit();
    const w = &aw.writer;

    var total_errors: usize = 0;
    var total_warnings: usize = 0;
    var first_json = true;

    if (want_json) try w.writeAll("[");

    for (files.items) |path| {
        const content = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, @as(std.Io.Limit, @fromBackingInt(@intCast(4 * 1024 * 1024)))) catch |err| {
            total_errors += 1;
            if (want_json) {
                if (!first_json) try w.writeAll(",");
                first_json = false;
                try w.writeAll("{\"file\":");
                try writeJsonString(w, path);
                try w.print(",\"line\":0,\"severity\":\"error\",\"message\":\"cannot read file ({s})\"}}", .{@errorName(err)});
            } else {
                try w.print("{s}: error: cannot read file ({s})\n", .{ path, @errorName(err) });
            }
            continue;
        };
        defer gpa.free(content);

        var report = try @import("discovery").validateAdapter(gpa, content);
        defer report.deinit();

        // Template syntax: every marker on a line has to parse.
        var line_it = std.mem.splitScalar(u8, content, '\n');
        var line_no: usize = 0;
        while (line_it.next()) |line| : (line_no += 1) {
            if (std.mem.indexOf(u8, line, "${{") == null) continue;
            @import("pipeline").checkTemplateSyntax(line, gpa) catch {
                report.add(line_no + 1, .err, "template syntax error", .{}) catch {};
            };
            // An unknown filter passes its value through unchanged, so a typo
            // would otherwise go unnoticed.
            if (@import("pipeline").findUnknownFilter(line, gpa)) |unknown| {
                defer gpa.free(unknown);
                report.add(line_no + 1, .warning, "unknown filter '{s}'; the value passes through unchanged", .{unknown}) catch {};
            }
        }

        total_errors += report.count(.err);
        total_warnings += report.count(.warning);

        for (report.items.items) |item| {
            const severity = if (item.severity == .err) "error" else "warning";
            if (want_json) {
                if (!first_json) try w.writeAll(",");
                first_json = false;
                try w.writeAll("{\"file\":");
                try writeJsonString(w, path);
                try w.print(",\"line\":{d},\"severity\":\"{s}\",\"message\":", .{ item.line, severity });
                try writeJsonString(w, item.message);
                try w.writeAll("}");
            } else if (item.line == 0) {
                try w.print("{s}: {s}: {s}\n", .{ path, severity, item.message });
            } else {
                try w.print("{s}:{d}: {s}: {s}\n", .{ path, item.line, severity, item.message });
            }
        }
    }

    if (want_json) {
        try w.writeAll("]\n");
    } else {
        try w.print("checked {d} file(s): {d} error(s), {d} warning(s)\n", .{ files.items.len, total_errors, total_warnings });
    }

    try stdout.writeStreamingAll(io, aw.written());
    if (total_errors > 0) std.process.exit(1);
}

fn runNew(io: std.Io, args: CliArgs, gpa: std.mem.Allocator, environ_map: *const std.process.Environ.Map) !void {
    const stdout = std.Io.File.stdout();
    const usage = "usage: autocli new <site> <command> [--force]\n";

    var values: ArgValues = .{ .args = args };
    const site = values.next() orelse {
        try stdout.writeStreamingAll(io, usage);
        std.process.exit(2);
    };
    const command = values.next() orelse {
        try stdout.writeStreamingAll(io, usage);
        std.process.exit(2);
    };

    const home = @import("core").env.homeDir(environ_map) orelse {
        try stdout.writeStreamingAll(io, "cannot resolve the home directory (HOME is not set)\n");
        std.process.exit(2);
    };

    const dir_path = try std.fs.path.join(gpa, &.{ home, ".autocli", "adapters", site });
    defer gpa.free(dir_path);
    const file_path = try std.fmt.allocPrint(gpa, "{s}/{s}.yaml", .{ dir_path, command });
    defer gpa.free(file_path);

    if (!hasFlag(args, "force")) {
        if (std.Io.Dir.cwd().statFile(io, file_path, .{})) |_| {
            try stdout.writeStreamingAll(io, "adapter already exists (pass --force to overwrite): ");
            try stdout.writeStreamingAll(io, file_path);
            try stdout.writeStreamingAll(io, "\n");
            std.process.exit(1);
        } else |_| {}
    }

    try std.Io.Dir.cwd().createDirPath(io, dir_path);

    // Template opener, written as a concatenation so the format string below
    // only has to escape the braces of the expression itself.
    const t = "$" ++ "{";
    const scaffold = try std.fmt.allocPrint(gpa,
        \\site: {s}
        \\name: {s}
        \\description: TODO
        \\strategy: public
        \\browser: false
        \\
        \\args:
        \\  limit:
        \\    type: int
        \\    default: 20
        \\    description: Number of results
        \\
        \\pipeline:
        \\  - fetch:
        \\      url: https://example.com/api
        \\      params:
        \\        limit: {s}{{ args.limit }}{s}
        \\  - map:
        \\      title: {s}{{ item.title }}{s}
        \\  - limit: {s}{{ args.limit }}{s}
        \\
        \\columns: [title]
        \\
    , .{ site, command, t, "}", t, "}", t, "}" });
    defer gpa.free(scaffold);

    const file = try std.Io.Dir.cwd().createFile(io, file_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, scaffold);

    try stdout.writeStreamingAll(io, "wrote ");
    try stdout.writeStreamingAll(io, file_path);
    try stdout.writeStreamingAll(io, "\nnext: autocli validate ");
    try stdout.writeStreamingAll(io, file_path);
    try stdout.writeStreamingAll(io, "\n");
}

fn runSchema(io: std.Io, gpa: std.mem.Allocator) !void {
    const s = @import("discovery").schema;

    var aw = std.Io.Writer.Allocating.init(gpa);
    defer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("{\n  \"steps\": [\n");
    for (s.steps, 0..) |spec, i| {
        if (i > 0) try w.writeAll(",\n");
        try w.writeAll("    {\"name\": ");
        try writeJsonString(w, spec.name);
        try w.print(", \"browser\": {}, \"scalar\": {}, \"keys\": [", .{ spec.browser, spec.scalar });
        for (spec.keys, 0..) |key, j| {
            if (j > 0) try w.writeAll(", ");
            try writeJsonString(w, key);
        }
        try w.writeAll("], \"ignored_keys\": [");
        for (spec.ignored_keys, 0..) |key, j| {
            if (j > 0) try w.writeAll(", ");
            try writeJsonString(w, key);
        }
        try w.writeAll("], \"summary\": ");
        try writeJsonString(w, spec.summary);
        try w.writeAll("}");
    }
    try w.writeAll("\n  ],\n  \"adapter_keys\": [");
    for (s.top_level_keys, 0..) |key, i| {
        if (i > 0) try w.writeAll(", ");
        try writeJsonString(w, key);
    }
    try w.writeAll("],\n  \"arg_keys\": [");
    for (s.arg_keys, 0..) |key, i| {
        if (i > 0) try w.writeAll(", ");
        try writeJsonString(w, key);
    }
    try w.writeAll("]\n}\n");

    try std.Io.File.stdout().writeStreamingAll(io, aw.written());
}

test "writeJsonString escapes quotes, backslashes and control bytes" {
    var aw = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer aw.deinit();
    try writeJsonString(&aw.writer, "a\"b\\c\nd");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\"", aw.written());
}

test "hasFlag reads a bare flag from the positionals" {
    const gpa = std.testing.allocator;
    var args = CliArgs{
        .extra_args = std.StringHashMap(json.Value).init(gpa),
        .positionals = std.ArrayList([]const u8).empty,
    };
    defer args.extra_args.deinit();
    defer args.positionals.deinit(gpa);

    try args.positionals.append(gpa, "file.yaml");
    try args.positionals.append(gpa, "--json");

    try std.testing.expect(hasFlag(args, "json"));
    try std.testing.expect(!hasFlag(args, "force"));
}

// ---------------------------------------------------------------------------
// describe / search
// ---------------------------------------------------------------------------

fn sourceName(source: @import("discovery").Source) []const u8 {
    return switch (source) {
        .user => "user",
        .repository => "repository",
        .builtin => "builtin",
    };
}

/// `autocli <site> <command> ...` with the arguments the adapter declares, so
/// an agent can call it without guessing.
fn usageLine(gpa: std.mem.Allocator, cmd: @import("core").CliCommand) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.print("autocli {s} {s}", .{ cmd.site, cmd.name });
    for (cmd.args) |arg| {
        if (arg.positional) {
            try w.print(" <{s}>", .{arg.name});
        } else if (arg.required) {
            try w.print(" --{s} <{s}>", .{ arg.name, @tagName(arg.arg_type) });
        } else {
            try w.print(" [--{s} <{s}>]", .{ arg.name, @tagName(arg.arg_type) });
        }
    }
    return aw.toOwnedSlice();
}

fn writeArgJson(w: *std.Io.Writer, arg: @import("core").ArgDef) !void {
    try w.writeAll("{\"name\":");
    try writeJsonString(w, arg.name);
    try w.print(",\"type\":\"{s}\",\"required\":{},\"positional\":{}", .{ @tagName(arg.arg_type), arg.required, arg.positional });
    try w.writeAll(",\"description\":");
    if (arg.description) |d| try writeJsonString(w, d) else try w.writeAll("null");
    try w.writeAll(",\"default\":");
    if (arg.default) |d| try writeJsonValue(w, d) else try w.writeAll("null");
    try w.writeAll(",\"choices\":[");
    if (arg.choices) |choices| {
        for (choices, 0..) |choice, i| {
            if (i > 0) try w.writeAll(",");
            try writeJsonString(w, choice);
        }
    }
    try w.writeAll("]}");
}

/// A json.Value as compact JSON, for an argument default.
fn writeJsonValue(w: *std.Io.Writer, value: std.json.Value) !void {
    switch (value) {
        .string => |s| try writeJsonString(w, s),
        .integer => |n| try w.print("{d}", .{n}),
        .float => |f| try w.print("{d}", .{f}),
        .bool => |b| try w.print("{}", .{b}),
        .null => try w.writeAll("null"),
        else => try w.writeAll("null"),
    }
}

fn runDescribe(io: std.Io, args: CliArgs, gpa: std.mem.Allocator, ctx: BuiltinContext) !void {
    const stdout = std.Io.File.stdout();
    const usage = "usage: autocli describe <site> <command> [--json]\n";

    // Flags may be written anywhere, so the two values are taken in order.
    var values: ArgValues = .{ .args = args };
    const site = values.next() orelse {
        try stdout.writeStreamingAll(io, usage);
        std.process.exit(2);
    };
    const command = values.next() orelse {
        try stdout.writeStreamingAll(io, usage);
        std.process.exit(2);
    };

    const discovery = @import("discovery");
    const loaded = (discovery.loadAdapter(gpa, io, ctx.environ_map, site, command) catch null) orelse {
        try stdout.writeStreamingAll(io, "adapter not found: ");
        try stdout.writeStreamingAll(io, site);
        try stdout.writeStreamingAll(io, " ");
        try stdout.writeStreamingAll(io, command);
        try stdout.writeStreamingAll(io, "\n");
        std.process.exit(1);
    };
    defer loaded.deinit(gpa);

    const cmd = discovery.parseYamlAdapter(gpa, loaded.content) catch {
        try stdout.writeStreamingAll(io, "adapter does not parse\n");
        std.process.exit(1);
    };
    defer @import("core").freeCliCommand(gpa, cmd);

    const text = if (hasFlag(args, "json"))
        try describeJson(gpa, cmd, loaded.source)
    else
        try describeText(gpa, cmd, loaded.source);
    defer gpa.free(text);

    try stdout.writeStreamingAll(io, text);
}

/// True when `haystack` contains `needle`, ignoring case.
fn containsFold(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn runFind(io: std.Io, args: CliArgs, gpa: std.mem.Allocator, ctx: BuiltinContext) !void {
    const stdout = std.Io.File.stdout();
    const discovery = @import("discovery");

    if (args.command == null and args.positionals.items.len == 0) {
        try stdout.writeStreamingAll(io, "usage: autocli find <keyword>... [--json]\n");
        std.process.exit(2);
    }

    // Every argument that is not a flag is a keyword.
    var keywords = std.ArrayList([]const u8).empty;
    defer keywords.deinit(gpa);
    var values: ArgValues = .{ .args = args };
    while (values.next()) |keyword| try keywords.append(gpa, keyword);

    const empty_metas: []const discovery.AdapterMeta = &.{};
    const user_metas = discovery.listUserAdapters(gpa, io, ctx.environ_map) catch empty_metas;
    defer discovery.freeAdapterMetaList(gpa, user_metas);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    const want_json = hasFlag(args, "json");
    var first = true;
    if (want_json) try w.writeAll("[");

    // A user adapter shadows the built-in one with the same site and command.
    const shadowed = struct {
        fn is(metas: []const discovery.AdapterMeta, site: []const u8, name: []const u8) bool {
            for (metas) |m| {
                if (std.mem.eql(u8, m.site, site) and std.mem.eql(u8, m.name, name)) return true;
            }
            return false;
        }
    }.is;

    const Candidate = struct { site: []const u8, name: []const u8, user: bool };
    var candidates = std.ArrayList(Candidate).empty;
    defer candidates.deinit(gpa);
    for (user_metas) |m| try candidates.append(gpa, .{ .site = m.site, .name = m.name, .user = true });
    for (discovery.listBuiltinAdapters()) |m| {
        if (shadowed(user_metas, m.site, m.name)) continue;
        try candidates.append(gpa, .{ .site = m.site, .name = m.name, .user = false });
    }

    for (candidates.items) |candidate| {
        var content: []const u8 = undefined;
        var owned = false;
        if (candidate.user) {
            const loaded = (discovery.loadAdapter(gpa, io, ctx.environ_map, candidate.site, candidate.name) catch null) orelse continue;
            content = loaded.content;
            owned = true;
        } else {
            content = discovery.findBuiltinAdapter(candidate.site, candidate.name) orelse continue;
        }
        defer if (owned) gpa.free(content);

        const cmd = discovery.parseYamlAdapter(gpa, content) catch continue;
        defer @import("core").freeCliCommand(gpa, cmd);

        var matched = true;
        for (keywords.items) |keyword| {
            var hit = containsFold(cmd.site, keyword) or containsFold(cmd.name, keyword) or containsFold(cmd.description, keyword);
            if (!hit) {
                for (cmd.columns) |col| {
                    if (containsFold(col, keyword)) {
                        hit = true;
                        break;
                    }
                }
            }
            if (!hit) {
                for (cmd.args) |arg| {
                    if (containsFold(arg.name, keyword) or (arg.description != null and containsFold(arg.description.?, keyword))) {
                        hit = true;
                        break;
                    }
                }
            }
            if (!hit) {
                matched = false;
                break;
            }
        }
        if (!matched) continue;

        if (want_json) {
            if (!first) try w.writeAll(",");
            first = false;
            try w.writeAll("{\"site\":");
            try writeJsonString(w, cmd.site);
            try w.writeAll(",\"command\":");
            try writeJsonString(w, cmd.name);
            try w.writeAll(",\"description\":");
            try writeJsonString(w, cmd.description);
            try w.writeAll("}");
        } else {
            try w.print("{s} {s} — {s}\n", .{ cmd.site, cmd.name, cmd.description });
        }
    }

    if (want_json) try w.writeAll("]\n");
    try stdout.writeStreamingAll(io, aw.written());
}

/// `autocli list --json`: the same catalog as text, in a shape a program can
/// read. One row per site with its command names; no YAML is parsed.
fn runListJson(io: std.Io, args: CliArgs, gpa: std.mem.Allocator, ctx: BuiltinContext) !void {
    const discovery = @import("discovery");
    const builtin_metas = discovery.listBuiltinAdapters();
    const empty_metas: []const discovery.AdapterMeta = &.{};
    const user_metas = discovery.listUserAdapters(gpa, io, ctx.environ_map) catch empty_metas;
    defer discovery.freeAdapterMetaList(gpa, user_metas);

    // A bare flag such as --json arrives as the command; it is not a site.
    const filter_site: ?[]const u8 = if (args.command) |c|
        (if (std.mem.startsWith(u8, c, "--")) null else c)
    else
        null;

    var site_map = std.StringHashMap(std.ArrayList([]const u8)).init(gpa);
    defer {
        var it = site_map.iterator();
        while (it.next()) |entry| entry.value_ptr.deinit(gpa);
        site_map.deinit();
    }

    const add = struct {
        fn one(
            map: *std.StringHashMap(std.ArrayList([]const u8)),
            alloc: std.mem.Allocator,
            site: []const u8,
            name: []const u8,
        ) !void {
            const gop = try map.getOrPut(site);
            if (!gop.found_existing) gop.value_ptr.* = std.ArrayList([]const u8).empty;
            for (gop.value_ptr.items) |existing| {
                if (std.mem.eql(u8, existing, name)) return;
            }
            try gop.value_ptr.append(alloc, name);
        }
    }.one;

    for (builtin_metas) |m| {
        if (filter_site) |wanted| {
            if (!std.mem.eql(u8, m.site, wanted)) continue;
        }
        try add(&site_map, gpa, m.site, m.name);
    }
    for (user_metas) |m| {
        if (filter_site) |wanted| {
            if (!std.mem.eql(u8, m.site, wanted)) continue;
        }
        try add(&site_map, gpa, m.site, m.name);
    }

    var sites = std.ArrayList([]const u8).empty;
    defer sites.deinit(gpa);
    var key_it = site_map.keyIterator();
    while (key_it.next()) |key| try sites.append(gpa, key.*);
    std.mem.sort([]const u8, sites.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    var total: usize = 0;
    for (sites.items) |site| total += site_map.get(site).?.items.len;

    var aw = std.Io.Writer.Allocating.init(gpa);
    defer aw.deinit();
    const w = &aw.writer;

    try w.print("{{\"total\":{d},\"sites\":[", .{total});
    for (sites.items, 0..) |site, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"site\":");
        try writeJsonString(w, site);
        try w.writeAll(",\"commands\":[");
        for (site_map.get(site).?.items, 0..) |name, j| {
            if (j > 0) try w.writeAll(",");
            try writeJsonString(w, name);
        }
        try w.writeAll("]}");
    }
    try w.writeAll("]}\n");

    try std.Io.File.stdout().writeStreamingAll(io, aw.written());
}

/// The command's metadata as one JSON object. Pure, so a test can read it
/// without a terminal.
fn describeJson(gpa: std.mem.Allocator, cmd: @import("core").CliCommand, source: @import("discovery").Source) ![]const u8 {
    const usage_line = try usageLine(gpa, cmd);
    defer gpa.free(usage_line);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("{\"site\":");
    try writeJsonString(w, cmd.site);
    try w.writeAll(",\"command\":");
    try writeJsonString(w, cmd.name);
    try w.writeAll(",\"description\":");
    try writeJsonString(w, cmd.description);
    try w.print(",\"source\":\"{s}\",\"strategy\":\"{s}\",\"browser\":{}", .{ sourceName(source), @tagName(cmd.strategy), cmd.browser });
    try w.writeAll(",\"args\":[");
    for (cmd.args, 0..) |arg, i| {
        if (i > 0) try w.writeAll(",");
        try writeArgJson(w, arg);
    }
    try w.writeAll("],\"columns\":[");
    for (cmd.columns, 0..) |col, i| {
        if (i > 0) try w.writeAll(",");
        try writeJsonString(w, col);
    }
    try w.writeAll("],\"usage\":");
    try writeJsonString(w, usage_line);
    try w.writeAll("}\n");
    return aw.toOwnedSlice();
}

/// The same metadata for a person to read.
fn describeText(gpa: std.mem.Allocator, cmd: @import("core").CliCommand, source: @import("discovery").Source) ![]const u8 {
    const usage_line = try usageLine(gpa, cmd);
    defer gpa.free(usage_line);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;

    try w.print("{s} {s} — {s}\n", .{ cmd.site, cmd.name, cmd.description });
    try w.print("source: {s}   strategy: {s}   browser: {s}\n", .{ sourceName(source), @tagName(cmd.strategy), if (cmd.browser) "yes" else "no" });
    if (cmd.args.len > 0) {
        try w.writeAll("args:\n");
        for (cmd.args) |arg| {
            try w.print("  {s}", .{arg.name});
            try w.print("  {s}", .{@tagName(arg.arg_type)});
            if (arg.positional) try w.writeAll("  positional");
            if (arg.required) try w.writeAll("  required");
            if (arg.default) |d| {
                switch (d) {
                    .string => |s| try w.print("  default {s}", .{s}),
                    .integer => |n| try w.print("  default {d}", .{n}),
                    .float => |f| try w.print("  default {d}", .{f}),
                    .bool => |b| try w.print("  default {}", .{b}),
                    else => {},
                }
            }
            if (arg.choices) |choices| {
                try w.writeAll("  choices ");
                for (choices, 0..) |choice, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll(choice);
                }
            }
            if (arg.description) |d| try w.print("  — {s}", .{d});
            try w.writeAll("\n");
        }
    }
    try w.writeAll("columns: ");
    for (cmd.columns, 0..) |col, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(col);
    }
    try w.writeAll("\nusage: ");
    try w.writeAll(usage_line);
    try w.writeAll("\n");
    return aw.toOwnedSlice();
}

test "describeJson reports every argument with its type, default and choices" {
    const gpa = std.testing.allocator;
    const discovery = @import("discovery");

    const yaml =
        \\site: demo
        \\name: search
        \\description: Demo search
        \\strategy: public
        \\browser: false
        \\args:
        \\  query:
        \\    type: str
        \\    positional: true
        \\    required: true
        \\    description: What to look for
        \\  limit:
        \\    type: int
        \\    default: 20
        \\    description: How many
        \\  sort:
        \\    type: str
        \\    default: relevance
        \\    choices: [relevance, date]
        \\columns: [rank, title]
        \\pipeline:
        \\  - limit: 1
    ;

    const cmd = try discovery.parseYamlAdapter(gpa, yaml);
    defer @import("core").freeCliCommand(gpa, cmd);

    const text = try describeJson(gpa, cmd, .builtin);
    defer gpa.free(text);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{});

    try std.testing.expectEqualStrings("demo", parsed.object.get("site").?.string);
    try std.testing.expectEqualStrings("search", parsed.object.get("command").?.string);
    try std.testing.expectEqualStrings("builtin", parsed.object.get("source").?.string);
    try std.testing.expectEqual(false, parsed.object.get("browser").?.bool);

    const args = parsed.object.get("args").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), args.len);
    try std.testing.expectEqualStrings("query", args[0].object.get("name").?.string);
    try std.testing.expectEqual(true, args[0].object.get("positional").?.bool);
    try std.testing.expectEqual(true, args[0].object.get("required").?.bool);
    try std.testing.expectEqual(@as(i64, 20), args[1].object.get("default").?.integer);
    try std.testing.expectEqual(@as(usize, 2), args[2].object.get("choices").?.array.items.len);

    const columns = parsed.object.get("columns").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), columns.len);
    try std.testing.expectEqualStrings("rank", columns[0].string);

    try std.testing.expectEqualStrings(
        "autocli demo search <query> [--limit <int>] [--sort <str>]",
        parsed.object.get("usage").?.string,
    );
}

test "describeText names the source, the strategy and the browser need" {
    const gpa = std.testing.allocator;
    const discovery = @import("discovery");

    const yaml =
        \\site: demo
        \\name: top
        \\description: Demo top
        \\strategy: cookie
        \\browser: true
        \\args:
        \\  limit:
        \\    type: int
        \\    default: 5
        \\columns: [title]
        \\pipeline:
        \\  - limit: 1
    ;

    const cmd = try discovery.parseYamlAdapter(gpa, yaml);
    defer @import("core").freeCliCommand(gpa, cmd);

    const text = try describeText(gpa, cmd, .user);
    defer gpa.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "source: user") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "browser: yes") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "default 5") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "usage: autocli demo top [--limit <int>]") != null);
}

test "ArgValues skips flags wherever they are written" {
    const gpa = std.testing.allocator;

    const Cases = struct {
        command: ?[]const u8,
        positionals: []const []const u8,
        expected: []const []const u8,
    };

    const cases = [_]Cases{
        .{ .command = "site", .positionals = &.{"cmd"}, .expected = &.{ "site", "cmd" } },
        .{ .command = "--json", .positionals = &.{ "site", "cmd" }, .expected = &.{ "site", "cmd" } },
        .{ .command = "site", .positionals = &.{ "--json", "cmd" }, .expected = &.{ "site", "cmd" } },
        .{ .command = "site", .positionals = &.{ "cmd", "--json" }, .expected = &.{ "site", "cmd" } },
        .{ .command = null, .positionals = &.{ "--json", "site", "cmd" }, .expected = &.{ "site", "cmd" } },
    };

    for (cases) |case| {
        var positionals = std.ArrayList([]const u8).empty;
        defer positionals.deinit(gpa);
        try positionals.appendSlice(gpa, case.positionals);

        const args: CliArgs = .{
            .command = case.command,
            .extra_args = std.StringHashMap(std.json.Value).init(gpa),
            .positionals = positionals,
        };

        var values: ArgValues = .{ .args = args };
        for (case.expected) |want| {
            const got = values.next() orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(want, got);
        }
        try std.testing.expect(values.next() == null);
    }
}
