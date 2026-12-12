//! Adapter lint: parse with line-numbered diagnostics, then check the parsed
//! command for mistakes a parser cannot see (duplicate arguments, columns no
//! `map` step produces). `autocli validate` is the only caller.

const std = @import("std");
const json = std.json;
const CliCommand = @import("core").CliCommand;
const Report = @import("report.zig").Report;
const yaml = @import("yaml.zig");

/// Parse `content` and lint it. The caller owns the returned report.
pub fn validateAdapter(allocator: std.mem.Allocator, content: []const u8) !Report {
    var report = Report.init(allocator);
    errdefer report.deinit();

    const cmd = yaml.parseYamlAdapterDiag(allocator, content, &report) catch |err| {
        if (report.items.items.len == 0) {
            try report.add(0, .err, "adapter failed to parse ({s})", .{@errorName(err)});
        }
        return report;
    };
    defer @import("core").freeCliCommand(allocator, cmd);

    try checkArgs(cmd, &report);
    try checkColumns(cmd, &report);
    try checkArgReferences(cmd, content, &report);
    return report;
}

fn checkArgs(cmd: CliCommand, report: *Report) !void {
    for (cmd.args, 0..) |arg, i| {
        for (cmd.args[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.name, arg.name)) {
                try report.add(0, .err, "duplicate argument '{s}'", .{arg.name});
                break;
            }
        }
        const choices = arg.choices orelse continue;
        const default = arg.default orelse continue;
        if (default != .string) continue;
        for (choices) |choice| {
            if (std.mem.eql(u8, choice, default.string)) break;
        } else {
            try report.add(0, .warning, "default of argument '{s}' is not one of its choices", .{arg.name});
        }
    }
}

/// True when the adapter declares an argument with this name. The global
/// `--limit` flag always sets `limit`, so it counts as declared.
fn isDeclaredArg(cmd: CliCommand, name: []const u8) bool {
    if (std.mem.eql(u8, name, "limit")) return true;
    for (cmd.args) |arg| {
        if (std.mem.eql(u8, arg.name, name)) return true;
    }
    return false;
}

/// Report `args.<name>` and `args['name']` inside template markers that the
/// adapter does not declare. Only markers are inspected: an `evaluate:` block
/// may use `args.foo` as plain JavaScript.
fn checkArgReferences(cmd: CliCommand, content: []const u8, report: *Report) !void {
    if (cmd.args.len == 0) return;

    var lines = std.mem.splitScalar(u8, content, '\n');
    var line_no: usize = 0;
    while (lines.next()) |line| : (line_no += 1) {
        var rest = line;
        while (std.mem.indexOf(u8, rest, "${{ ")) |pos| {
            const after = rest[pos + 4 ..];
            const close = std.mem.indexOf(u8, after, "}}") orelse break;
            try checkArgExpr(cmd, after[0..close], line_no + 1, report);
            rest = after[close + 2 ..];
        }
    }
}

fn checkArgExpr(cmd: CliCommand, expr: []const u8, line: usize, report: *Report) !void {
    var i: usize = 0;
    while (i + 5 <= expr.len) : (i += 1) {
        if (!std.mem.startsWith(u8, expr[i..], "args")) continue;
        const next = expr[i + 4 ..];
        if (next.len == 0) break;
        if (next[0] == '.') {
            var end: usize = 1;
            while (end < next.len and (std.ascii.isAlphanumeric(next[end]) or next[end] == '_' or next[end] == '-')) end += 1;
            const name = next[1..end];
            if (name.len > 0 and !isDeclaredArg(cmd, name)) {
                try report.add(line, .warning, "template reads args.{s}, which the adapter does not declare", .{name});
            }
            i += 4 + end;
        } else if (next[0] == '[' and next.len >= 2 and (next[1] == 39 or next[1] == 34)) {
            const quote = next[1];
            const end = std.mem.indexOfScalar(u8, next[2..], quote) orelse break;
            const name = next[2 .. 2 + end];
            if (name.len > 0 and !isDeclaredArg(cmd, name)) {
                try report.add(line, .warning, "template reads args['{s}'], which the adapter does not declare", .{name});
            }
            i += 4 + 2 + end;
        }
    }
}

fn checkColumns(cmd: CliCommand, report: *Report) !void {
    const steps = cmd.pipeline orelse return;

    var produced = std.StringHashMap(void).init(report.allocator);
    defer produced.deinit();

    // Only a trailing `map` decides the output fields; when the pipeline ends
    // with a fetch or a select the columns come from that data and cannot be
    // checked statically.
    const last = steps[steps.len - 1];
    if (last != .object) return;
    var last_it = last.object.iterator();
    const last_entry = last_it.next() orelse return;
    if (!std.mem.eql(u8, last_entry.key_ptr.*, "map")) return;
    if (last_entry.value_ptr.* != .object) return;
    var kit = last_entry.value_ptr.*.object.iterator();
    while (kit.next()) |kv| try produced.put(kv.key_ptr.*, {});

    for (cmd.columns) |col| {
        if (!produced.contains(col)) {
            try report.add(0, .warning, "column '{s}' is not produced by any map step", .{col});
        }
    }
}

test "validate reports an unknown step with its line" {
    const yaml_text =
        \\site: test
        \\name: lint
        \\description: Lint
        \\strategy: public
        \\pipeline:
        \\  - fetch: https://example.com
        \\  - frobnicate: 1
        \\columns: [a]
    ;

    var report = try validateAdapter(std.testing.allocator, yaml_text);
    defer report.deinit();

    try std.testing.expectEqual(@as(usize, 1), report.count(.err));
    try std.testing.expectEqual(@as(usize, 7), report.items.items[0].line);
    try std.testing.expect(std.mem.indexOf(u8, report.items.items[0].message, "frobnicate") != null);
}

test "validate warns about keys a step does not read" {
    const yaml_text =
        \\site: test
        \\name: lint
        \\description: Lint
        \\strategy: public
        \\pipeline:
        \\  - fetch:
        \\      url: https://example.com
        \\      headers:
        \\        accept: application/json
        \\columns: [a]
    ;

    var report = try validateAdapter(std.testing.allocator, yaml_text);
    defer report.deinit();

    try std.testing.expectEqual(@as(usize, 0), report.count(.err));
    try std.testing.expect(report.count(.warning) >= 1);
    var found = false;
    for (report.items.items) |item| {
        if (std.mem.indexOf(u8, item.message, "headers") != null) found = true;
    }
    try std.testing.expect(found);
}

test "validate warns about a column no map step produces" {
    const yaml_text =
        \\site: test
        \\name: lint
        \\description: Lint
        \\strategy: public
        \\pipeline:
        \\  - fetch: https://example.com
        \\  - map:
        \\      title: ${{ item.title }}
        \\columns: [title, missing]
    ;

    var report = try validateAdapter(std.testing.allocator, yaml_text);
    defer report.deinit();

    try std.testing.expectEqual(@as(usize, 0), report.count(.err));
    try std.testing.expectEqual(@as(usize, 1), report.count(.warning));
    try std.testing.expect(std.mem.indexOf(u8, report.items.items[0].message, "missing") != null);
}

test "validate reports duplicate arguments" {
    const yaml_text =
        \\site: test
        \\name: lint
        \\description: Lint
        \\strategy: public
        \\args:
        \\  - name: limit
        \\    type: int
        \\  - name: limit
        \\    type: int
        \\pipeline:
        \\  - fetch: https://example.com
        \\columns: [a]
    ;

    var report = try validateAdapter(std.testing.allocator, yaml_text);
    defer report.deinit();

    try std.testing.expectEqual(@as(usize, 1), report.count(.err));
    try std.testing.expect(std.mem.indexOf(u8, report.items.items[0].message, "duplicate") != null);
}

test "validate reports a missing site without leaking" {
    const yaml_text =
        \\name: lint
        \\description: Lint
        \\pipeline:
        \\  - fetch: https://example.com
    ;

    var report = try validateAdapter(std.testing.allocator, yaml_text);
    defer report.deinit();

    try std.testing.expectEqual(@as(usize, 1), report.count(.err));
    try std.testing.expect(std.mem.indexOf(u8, report.items.items[0].message, "site") != null);
}

test "validate warns about an undeclared argument in a template" {
    const yaml_text =
        \\site: test
        \\name: argref
        \\description: Undeclared argument
        \\strategy: public
        \\args:
        \\  limit:
        \\    type: int
        \\pipeline:
        \\  - fetch:
        \\      url: https://example.com/${{ args.missing }}
        \\  - limit: ${{ args.limit }}
        \\columns: [a]
    ;

    var report = try validateAdapter(std.testing.allocator, yaml_text);
    defer report.deinit();

    try std.testing.expectEqual(@as(usize, 0), report.count(.err));
    try std.testing.expectEqual(@as(usize, 1), report.count(.warning));
    try std.testing.expect(std.mem.indexOf(u8, report.items.items[0].message, "args.missing") != null);
}
