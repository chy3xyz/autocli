const std = @import("std");
const json = @import("std").json;
const CliCommand = @import("core").CliCommand;
const Strategy = @import("core").Strategy;
const ArgDef = @import("core").ArgDef;
const ArgType = @import("core").ArgType;
const NavigateBefore = @import("core").NavigateBefore;
const CliError = @import("core").CliError;
const Report = @import("report.zig").Report;
const schema = @import("schema.zig");

/// Strategy names the parser understands.
fn isKnownStrategy(value: []const u8) bool {
    const known = [_][]const u8{ "public", "cookie", "header", "intercept", "ui" };
    for (known) |name| {
        if (std.mem.eql(u8, name, value)) return true;
    }
    return false;
}

/// Argument type names the parser understands.
fn isKnownArgType(value: []const u8) bool {
    const known = [_][]const u8{ "int", "number", "bool", "boolean", "str", "string" };
    for (known) |name| {
        if (std.mem.eql(u8, name, value)) return true;
    }
    return false;
}

/// Parse a YAML adapter file content into a CliCommand.
/// This is a simplified YAML parser that handles the basic adapter format.
pub fn parseYamlAdapter(allocator: std.mem.Allocator, content: []const u8) !CliCommand {
    return parseYamlAdapterDiag(allocator, content, null);
}

/// Same as `parseYamlAdapter`, but records line-numbered diagnostics in
/// `report` instead of logging them. `autocli validate` uses this.
pub fn parseYamlAdapterDiag(
    allocator: std.mem.Allocator,
    content: []const u8,
    report: ?*Report,
) !CliCommand {
    var cmd = CliCommand{
        .site = "",
        .name = "",
        .description = "",
    };

    // Anchors declared on top-level keys have to be known before the scan
    // resolves top-level aliases, and step parsing registers its own anchors
    // while it walks the pipeline.
    var anchors: AnchorTable = .{ .allocator = allocator };
    defer anchors.deinit();
    try collectTopLevelAnchors(allocator, &anchors, content, report);

    // Any failure below has to release what is already allocated: the scalar
    // fields are owned as soon as the scan assigns them, while args, columns
    // and pipeline are only owned once their own parse step succeeded.
    var args_owned = false;
    var columns_owned = false;
    errdefer {
        if (cmd.site.len != 0) allocator.free(cmd.site);
        if (cmd.name.len != 0) allocator.free(cmd.name);
        if (cmd.description.len != 0) allocator.free(cmd.description);
        if (cmd.domain) |d| allocator.free(d);
        switch (cmd.navigate_before) {
            .url => |u| allocator.free(u),
            .bool => {},
        }
        if (cmd.pipeline) |steps| {
            for (steps) |step| @import("core").freeJsonValue(allocator, step);
            allocator.free(steps);
        }
        if (args_owned) {
            for (cmd.args) |arg| freeArgDef(allocator, arg);
            allocator.free(cmd.args);
        }
        if (columns_owned) {
            for (cmd.columns) |col| allocator.free(col);
            allocator.free(cmd.columns);
        }
    }

    var seen_top = std.StringHashMap(void).init(allocator);
    defer seen_top.deinit();

    var lines = std.mem.splitScalar(u8, content, '\n');
    var in_args = false;
    var in_columns = false;
    var in_pipeline = false;
    var last_indent: usize = 0;
    // Indent of the `columns:` key; the section ends when a line is not
    // indented deeper than it. Sibling items share an indent, so comparing
    // against `last_indent` would end the section after the first item.
    var columns_indent: usize = 0;

    // The `args:` block is captured verbatim and parsed after the scan: items
    // come in two shapes (map and list) and carry inline values.
    var arg_block = std.ArrayList([]const u8).empty;
    defer {
        for (arg_block.items) |line| allocator.free(line);
        arg_block.deinit(allocator);
    }
    var arg_block_numbers = std.ArrayList(usize).empty;
    defer arg_block_numbers.deinit(allocator);
    var args_indent: usize = 0;

    var columns_list = std.ArrayList([]const u8).empty;
    defer {
        for (columns_list.items) |col| {
            allocator.free(col);
        }
        columns_list.deinit(allocator);
    }

    // Pipeline parsing state: collect ALL lines within the pipeline section
    // grouped into step blocks. Each step block starts with "- " and includes
    // subsequent indented lines until the next "- " at the same indent level.
    var pipeline_step_groups = std.ArrayList(StepGroup).empty;
    defer {
        for (pipeline_step_groups.items) |group| {
            for (group.lines) |line| allocator.free(line);
            allocator.free(group.lines);
            allocator.free(group.numbers);
        }
        pipeline_step_groups.deinit(allocator);
    }
    var current_step_lines = std.ArrayList([]const u8).empty;
    defer current_step_lines.deinit(allocator);
    var current_step_numbers = std.ArrayList(usize).empty;
    defer current_step_numbers.deinit(allocator);
    var pipeline_indent: usize = 0;
    var step_indent: usize = 0;
    var collecting_step: bool = false;

    var line_no: usize = 0;
    while (lines.next()) |line| : (line_no += 1) {
        const number = line_no + 1;
        const trimmed = std.mem.trim(u8, line, " \r\t");
        const indent = countIndent(line);

        // Capture the raw `args:` block; it is parsed once the scan is done.
        if (in_args) {
            if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "#")) continue;
            if (indent <= args_indent) {
                in_args = false;
            } else {
                try arg_block.append(allocator, try allocator.dupe(u8, line));
                try arg_block_numbers.append(allocator, number);
                last_indent = indent;
                continue;
            }
        }

        // Inside a step every raw line is kept, blank lines and lines that
        // look like comments included: a block scalar owns them as content.
        if (in_pipeline and collecting_step and
            (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "#")))
        {
            try current_step_lines.append(allocator, try allocator.dupe(u8, line));
            try current_step_numbers.append(allocator, number);
            continue;
        }

        if (trimmed.len == 0) continue;
        if (std.mem.startsWith(u8, trimmed, "#")) continue;

        // Check if we should stop parsing pipeline
        if (in_pipeline and indent <= pipeline_indent and !std.mem.startsWith(u8, trimmed, "- ") and trimmed.len > 0) {
            // End of pipeline section - flush current step
            if (collecting_step and current_step_lines.items.len > 0) {
                try flushStepGroup(allocator, &pipeline_step_groups, &current_step_lines, &current_step_numbers);
            }
            in_pipeline = false;
            collecting_step = false;
        }

        // Exit sections when indent decreases
        if (indent <= last_indent) {
            in_args = false;
            if (indent <= columns_indent) in_columns = false;
            // Don't exit pipeline here - handled above
        }

        // Parse pipeline section
        if (in_pipeline) {
            if (std.mem.startsWith(u8, trimmed, "- ")) {
                if (collecting_step and indent > step_indent) {
                    // Nested list item inside current step (e.g. args: - value)
                    // Treat as sub-line, not a new step group
                    try current_step_lines.append(allocator, try allocator.dupe(u8, line));
                    try current_step_numbers.append(allocator, number);
                } else {
                    // New step - flush previous step first
                    if (collecting_step and current_step_lines.items.len > 0) {
                        try flushStepGroup(allocator, &pipeline_step_groups, &current_step_lines, &current_step_numbers);
                    }
                    // Start collecting new step
                    collecting_step = true;
                    step_indent = indent;
                    try current_step_lines.append(allocator, try allocator.dupe(u8, line));
                    try current_step_numbers.append(allocator, number);
                }
            } else if (collecting_step and indent > step_indent) {
                // Sub-line of current step (more indented than the "- " line)
                try current_step_lines.append(allocator, try allocator.dupe(u8, line));
                try current_step_numbers.append(allocator, number);
            } else if (indent == 0) {
                // Top-level key reached - flush and stop
                if (collecting_step and current_step_lines.items.len > 0) {
                    try flushStepGroup(allocator, &pipeline_step_groups, &current_step_lines, &current_step_numbers);
                }
                in_pipeline = false;
                collecting_step = false;
            }
            last_indent = indent;
            continue;
        }

        // Parse key: value pairs
        if (std.mem.indexOf(u8, trimmed, ":")) |colon_pos| {
            const key = std.mem.trim(u8, trimmed[0..colon_pos], " \t");
            const raw_value = std.mem.trim(u8, trimmed[colon_pos + 1 ..], " \t");
            const value = topLevelScalar(&anchors, raw_value);

            if (indent == 0) {
                // Top-level keys
                if (seen_top.contains(key)) {
                    if (report) |r| r.add(number, .warning, "duplicate top-level key '{s}'", .{key}) catch {};
                } else {
                    seen_top.put(key, {}) catch {};
                }
                if (std.mem.eql(u8, key, "site")) {
                    // A repeated key would orphan the previous allocation.
                    allocator.free(cmd.site);
                    cmd.site = try allocator.dupe(u8, unquote(value));
                } else if (std.mem.eql(u8, key, "name") or std.mem.eql(u8, key, "command")) {
                    // `command:` is accepted as an alias of `name:`.
                    allocator.free(cmd.name);
                    cmd.name = try allocator.dupe(u8, unquote(value));
                } else if (std.mem.eql(u8, key, "description")) {
                    allocator.free(cmd.description);
                    cmd.description = try allocator.dupe(u8, unquote(value));
                } else if (std.mem.eql(u8, key, "strategy")) {
                    const raw_strategy = unquote(value);
                    cmd.strategy = Strategy.fromString(raw_strategy);
                    if (report) |r| {
                        if (!isKnownStrategy(raw_strategy)) {
                            r.add(number, .warning, "unknown strategy '{s}', falling back to public", .{raw_strategy}) catch {};
                        }
                    }
                } else if (std.mem.eql(u8, key, "browser")) {
                    cmd.browser = std.mem.eql(u8, unquote(value), "true");
                } else if (std.mem.eql(u8, key, "domain")) {
                    if (cmd.domain) |d| allocator.free(d);
                    cmd.domain = try allocator.dupe(u8, unquote(value));
                } else if (std.mem.eql(u8, key, "timeout_seconds")) {
                    cmd.timeout_seconds = std.fmt.parseInt(u64, unquote(value), 10) catch null;
                } else if (std.mem.eql(u8, key, "navigate_before")) {
                    switch (cmd.navigate_before) {
                        .url => |u| allocator.free(u),
                        .bool => {},
                    }
                    const raw = unquote(value);
                    if (std.mem.eql(u8, raw, "true")) {
                        cmd.navigate_before = .{ .bool = true };
                    } else if (std.mem.eql(u8, raw, "false")) {
                        cmd.navigate_before = .{ .bool = false };
                    } else {
                        cmd.navigate_before = .{ .url = try allocator.dupe(u8, raw) };
                    }
                } else if (std.mem.eql(u8, key, "args")) {
                    in_args = true;
                    args_indent = indent;
                    in_columns = false;
                    in_pipeline = false;
                } else if (std.mem.eql(u8, key, "columns")) {
                    in_args = false;
                    in_columns = true;
                    columns_indent = indent;
                    in_pipeline = false;
                    // Parse inline columns: [a, b, c]
                    if (value.len > 0) {
                        try parseColumns(allocator, value, &columns_list);
                    }
                } else if (std.mem.eql(u8, key, "pipeline")) {
                    in_args = false;
                    in_columns = false;
                    in_pipeline = true;
                    pipeline_indent = indent;
                    collecting_step = false;
                } else if (report) |r| {
                    r.add(number, .warning, "unknown top-level key '{s}'", .{key}) catch {};
                }
            } else if (in_columns and indent == 2) {
                // Individual column items in list format
                if (std.mem.startsWith(u8, trimmed, "- ")) {
                    const col = std.mem.trim(u8, trimmed[2..], " \t");
                    try columns_list.append(allocator, try allocator.dupe(u8, unquote(col)));
                }
            }
        } else if (in_columns and std.mem.startsWith(u8, trimmed, "- ")) {
            // List item in columns section
            const col = std.mem.trim(u8, trimmed[2..], " \t");
            try columns_list.append(allocator, try allocator.dupe(u8, unquote(col)));
        }

        last_indent = indent;
    }

    // Flush last step if still collecting
    if (collecting_step and current_step_lines.items.len > 0) {
        try flushStepGroup(allocator, &pipeline_step_groups, &current_step_lines, &current_step_numbers);
    }

    // Parse the collected pipeline step groups into JSON values
    if (pipeline_step_groups.items.len > 0) {
        cmd.pipeline = try parsePipelineStepGroups(allocator, pipeline_step_groups.items, &anchors, report);
    }

    // Set parsed fields
    cmd.args = try parseArgsBlock(allocator, arg_block.items, arg_block_numbers.items, &anchors, report);
    args_owned = true;
    cmd.columns = try columns_list.toOwnedSlice(allocator);
    columns_owned = true;

    // Validate required fields. The errdefer above releases every allocation
    // made so far, otherwise a malformed adapter leaks memory.
    if (cmd.site.len == 0 or cmd.name.len == 0) {
        if (report) |r| {
            if (cmd.site.len == 0) r.add(0, .err, "missing required key 'site'", .{}) catch {};
            if (cmd.name.len == 0) r.add(0, .err, "missing required key 'name'", .{}) catch {};
        }
        return CliError.AdapterLoad;
    }

    return cmd;
}

// ---------------------------------------------------------------------------
// Anchors, aliases and merge keys
// ---------------------------------------------------------------------------

/// Marker that turns a scalar into a template expression.
const template_open = "$" ++ "{";

/// The node parser is mutually recursive, so its functions need a declared
/// error set instead of an inferred one.
const NodeError = std.mem.Allocator.Error || CliError;

/// Deep copy of a parsed node. Every alias hands out a copy, because each node
/// of the finished command is owned exactly once.
fn cloneValue(allocator: std.mem.Allocator, value: json.Value) !json.Value {
    switch (value) {
        .string => |s| return .{ .string = try allocator.dupe(u8, s) },
        .object => |obj| {
            var copy = try json.ObjectMap.init(allocator, &[_][]const u8{}, &[_]json.Value{});
            errdefer @import("core").freeJsonValue(allocator, .{ .object = copy });
            var it = obj.iterator();
            while (it.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                const child = cloneValue(allocator, entry.value_ptr.*) catch |err| {
                    allocator.free(key);
                    return err;
                };
                copy.put(allocator, key, child) catch |err| {
                    allocator.free(key);
                    @import("core").freeJsonValue(allocator, child);
                    return err;
                };
            }
            return .{ .object = copy };
        },
        .array => |arr| {
            var copy = std.array_list.Managed(json.Value).init(allocator);
            errdefer {
                for (copy.items) |item| @import("core").freeJsonValue(allocator, item);
                copy.deinit();
            }
            for (arr.items) |item| {
                const child = try cloneValue(allocator, item);
                copy.append(child) catch |err| {
                    @import("core").freeJsonValue(allocator, child);
                    return err;
                };
            }
            return .{ .array = copy };
        },
        else => return value,
    }
}

/// Anchors declared anywhere in one adapter document. YAML requires an anchor
/// to be declared before it is referenced, and this parser reads the document
/// in order, so a single forward pass is enough.
const AnchorTable = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMapUnmanaged(json.Value) = .empty,

    /// Stores a copy of value under name; the table owns both.
    fn put(self: *AnchorTable, name: []const u8, value: json.Value) !void {
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        if (self.map.fetchRemove(owned_name)) |old| {
            self.allocator.free(old.key);
            @import("core").freeJsonValue(self.allocator, old.value);
        }
        try self.map.put(self.allocator, owned_name, value);
    }

    fn get(self: *const AnchorTable, name: []const u8) ?json.Value {
        return self.map.get(name);
    }

    fn deinit(self: *AnchorTable) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            @import("core").freeJsonValue(self.allocator, entry.value_ptr.*);
        }
        self.map.deinit(self.allocator);
    }
};

/// One pipeline step: its raw lines plus the document line number of each.
const StepGroup = struct {
    lines: [][]const u8,
    numbers: []usize,
};

/// Move the collected step lines into `groups`, keeping their line numbers.
fn flushStepGroup(
    allocator: std.mem.Allocator,
    groups: *std.ArrayList(StepGroup),
    lines: *std.ArrayList([]const u8),
    numbers: *std.ArrayList(usize),
) !void {
    const owned_lines = try lines.toOwnedSlice(allocator);
    errdefer {
        for (owned_lines) |line| allocator.free(line);
        allocator.free(owned_lines);
    }
    const owned_numbers = try numbers.toOwnedSlice(allocator);
    try groups.append(allocator, .{ .lines = owned_lines, .numbers = owned_numbers });
}

/// Record a diagnostic, or log it when no report is collecting.
fn emitAt(rep: ?*Report, line: usize, comptime fmt: []const u8, args: anytype) void {
    if (rep) |r| {
        r.add(line, .err, fmt, args) catch {};
    } else {
        std.log.warn(fmt, args);
    }
}

fn emit(p: NodeParser, index: usize, comptime fmt: []const u8, args: anytype) void {
    const line = if (index < p.numbers.len) p.numbers[index] else 0;
    emitAt(p.report, line, fmt, args);
}

fn contains(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

/// Check one parsed step against the step catalog in `schema.zig`.
fn lintStep(p: NodeParser, step: json.Value, line: usize) void {
    const r = p.report orelse return;
    const obj = switch (step) {
        .object => |o| o,
        else => {
            r.add(line, .err, "a pipeline step must be an object", .{}) catch {};
            return;
        },
    };
    if (obj.count() != 1) {
        r.add(line, .err, "a step object must have exactly one key, found {d}", .{obj.count()}) catch {};
        return;
    }
    var it = obj.iterator();
    const entry = it.next().?;
    const name = entry.key_ptr.*;
    const spec = schema.find(name) orelse {
        r.add(line, .err, "unknown step '{s}'", .{name}) catch {};
        return;
    };
    const params = entry.value_ptr.*;

    if (std.mem.eql(u8, name, "fetch")) {
        const url_text = switch (params) {
            .string => |text| text,
            .object => |o| switch (o.get("url") orelse .null) {
                .string => |text| text,
                else => "",
            },
            else => "",
        };
        // A template may build the scheme at run time, so only a literal URL
        // without http(s) is reported.
        if (params == .object) {
            if (params.object.get("on_error")) |on_error| {
                const text = switch (on_error) {
                    .string => |t| t,
                    else => "",
                };
                if (!std.mem.eql(u8, text, "fail") and !std.mem.eql(u8, text, "skip")) {
                    r.add(line, .warning, "fetch on_error must be fail or skip, got '{s}'", .{text}) catch {};
                }
            }
        }
        if (url_text.len > 0 and std.mem.indexOf(u8, url_text, template_open) == null) {
            if (!std.mem.startsWith(u8, url_text, "http://") and !std.mem.startsWith(u8, url_text, "https://")) {
                r.add(line, .warning, "fetch url '{s}' has no http(s) scheme", .{url_text}) catch {};
            }
        }
    }

    if (params != .object) {
        if (!spec.scalar) {
            r.add(line, .err, "step '{s}' needs an object of parameters", .{name}) catch {};
        }
        return;
    }
    if (spec.open_keys) return;
    var kit = params.object.iterator();
    while (kit.next()) |kv| {
        const key = kv.key_ptr.*;
        if (contains(spec.keys, key)) continue;
        if (contains(spec.ignored_keys, key)) {
            r.add(line, .warning, "step '{s}' ignores key '{s}'", .{ name, key }) catch {};
        } else {
            r.add(line, .warning, "step '{s}' does not read key '{s}'", .{ name, key }) catch {};
        }
    }
}

const NodeParser = struct {
    allocator: std.mem.Allocator,
    anchors: *AnchorTable,
    /// Document line number of every entry in the `lines` slice the parser was
    /// given; empty when the caller does not track them.
    numbers: []const usize = &.{},
    /// Diagnostics collector; null on the runtime path, which logs instead.
    report: ?*Report = null,
};

const NodeResult = struct {
    value: json.Value,
    /// Index of the first line that was not consumed.
    next: usize,
};

const NodeTokenKind = enum { anchor, alias };

const NodeToken = struct {
    kind: NodeTokenKind,
    name: []const u8,
    /// Whatever follows the token on the same line.
    rest: []const u8,
};

/// Split a leading "&anchor" or "*alias" token off a value.
fn leadingNodeToken(value: []const u8) ?NodeToken {
    if (value.len < 2) return null;
    const kind: NodeTokenKind = switch (value[0]) {
        '&' => .anchor,
        '*' => .alias,
        else => return null,
    };
    var end: usize = 1;
    while (end < value.len and value[end] != ' ' and value[end] != '\t') end += 1;
    if (end == 1) return null;
    // A scalar such as "&foo=bar" is not an anchor: anchor names are limited
    // to the characters a YAML anchor may carry.
    for (value[1..end]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return null;
    }
    return .{
        .kind = kind,
        .name = value[1..end],
        .rest = std.mem.trim(u8, value[end..], " \t\r"),
    };
}

/// Index of the first line at or after "from" that carries content.
fn nextSubstantive(lines: []const []const u8, from: usize) ?usize {
    var i = from;
    while (i < lines.len) : (i += 1) {
        const trimmed = std.mem.trim(u8, lines[i], " \r\t");
        if (trimmed.len == 0) continue;
        if (std.mem.startsWith(u8, trimmed, "#")) continue;
        return i;
    }
    return null;
}

/// Position of the colon that separates a key from its value in a sequence
/// item. A colon only starts a mapping when a space or the end of the line
/// follows it, so "- https://example.com" stays a scalar.
fn findMappingColon(text: []const u8) ?usize {
    if (text.len == 0) return null;
    if (text[0] == '"' or text[0] == '\'') return null;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != ':') continue;
        if (i + 1 == text.len) return i;
        if (text[i + 1] == ' ' or text[i + 1] == '\t') return i;
    }
    return null;
}

fn parseScalarValue(allocator: std.mem.Allocator, raw: []const u8) !json.Value {
    const unquoted = unquote(raw);
    if (std.mem.indexOf(u8, unquoted, template_open) != null) {
        return .{ .string = try allocator.dupe(u8, unquoted) };
    }
    return parseJsonPrimitive(allocator, unquoted);
}

/// Parse the value of a key or a sequence item.
///
/// "next_from" is the first line that may belong to this value, "key_indent"
/// the indentation of the line the key sits on. A leading "&anchor" or
/// "*alias" is honoured, an empty value takes the deeper-indented block that
/// follows (mapping or sequence), and a block scalar keeps its body.
fn parseNodeValue(
    p: NodeParser,
    lines: []const []const u8,
    next_from: usize,
    key_indent: usize,
    inline_text: []const u8,
) NodeError!NodeResult {
    const allocator = p.allocator;
    const key_index = if (next_from > 0) next_from - 1 else 0;

    var rest = inline_text;
    var anchor_name: ?[]const u8 = null;
    var alias_name: ?[]const u8 = null;

    if (leadingNodeToken(rest)) |tok| {
        switch (tok.kind) {
            .anchor => anchor_name = tok.name,
            .alias => {
                if (tok.rest.len != 0) {
                    emit(p, key_index, "adapter: alias '*{s}' must be the whole value", .{tok.name});
                    return CliError.AdapterLoad;
                }
                alias_name = tok.name;
            },
        }
        rest = tok.rest;
    }

    var result: NodeResult = undefined;
    if (alias_name) |name| {
        const stored = p.anchors.get(name) orelse {
            emit(p, key_index, "adapter: unknown alias '*{s}'", .{name});
            return CliError.AdapterLoad;
        };
        result = .{ .value = try cloneValue(allocator, stored), .next = next_from };
    } else if (parseBlockIndicator(rest)) |style| {
        const block = try collectBlock(allocator, lines, next_from, key_indent, style);
        result = .{ .value = .{ .string = block.text }, .next = block.next };
    } else if (rest.len != 0) {
        result = .{ .value = try parseScalarValue(allocator, rest), .next = next_from };
    } else if (nextSubstantive(lines, next_from)) |idx| {
        const child_indent = countIndent(lines[idx]);
        const child_trimmed = std.mem.trim(u8, lines[idx], " \r\t");
        if (std.mem.startsWith(u8, child_trimmed, "- ")) {
            if (child_indent < key_indent) {
                result = .{ .value = .null, .next = next_from };
            } else {
                result = try parseSequenceBlock(p, lines, idx, child_indent);
            }
        } else if (child_indent > key_indent) {
            result = try parseMappingBlock(p, lines, idx, child_indent, null);
        } else {
            result = .{ .value = .null, .next = next_from };
        }
    } else {
        result = .{ .value = .null, .next = next_from };
    }

    if (anchor_name) |name| {
        const copy = cloneValue(allocator, result.value) catch |err| {
            @import("core").freeJsonValue(allocator, result.value);
            return err;
        };
        p.anchors.put(name, copy) catch |err| {
            @import("core").freeJsonValue(allocator, copy);
            @import("core").freeJsonValue(allocator, result.value);
            return err;
        };
    }
    return result;
}

/// Merge every entry of the mappings named by a "<<" key into obj. Keys that
/// obj already holds win, and an earlier alias in a sequence wins over a later
/// one, as the YAML merge key specifies.
fn applyMergeKey(
    p: NodeParser,
    obj: *json.ObjectMap,
    next_from: usize,
    value_text: []const u8,
    line_index: usize,
) NodeError!usize {
    const allocator = p.allocator;
    const trimmed = std.mem.trim(u8, value_text, " \t\r");

    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(allocator);

    if (trimmed.len >= 2 and trimmed[0] == '[' and trimmed[trimmed.len - 1] == ']') {
        var it = std.mem.splitScalar(u8, trimmed[1 .. trimmed.len - 1], ',');
        while (it.next()) |raw| {
            const item = std.mem.trim(u8, raw, " \t\r");
            if (item.len == 0) continue;
            if (item[0] != '*' or item.len < 2) {
                emit(p, line_index, "adapter: merge key '<<' only takes aliases, got '{s}'", .{item});
                return CliError.AdapterLoad;
            }
            try names.append(allocator, item[1..]);
        }
    } else if (trimmed.len >= 2 and trimmed[0] == '*') {
        try names.append(allocator, trimmed[1..]);
    } else {
        emit(p, line_index, "adapter: merge key '<<' needs an alias", .{});
        return CliError.AdapterLoad;
    }

    for (names.items) |name| {
        const stored = p.anchors.get(name) orelse {
            emit(p, line_index, "adapter: merge key references unknown alias '*{s}'", .{name});
            return CliError.AdapterLoad;
        };
        const source = switch (stored) {
            .object => |o| o,
            else => {
                emit(p, line_index, "adapter: merge key alias '*{s}' is not a mapping", .{name});
                return CliError.AdapterLoad;
            },
        };
        var it = source.iterator();
        while (it.next()) |entry| {
            if (obj.get(entry.key_ptr.*) != null) continue;
            const key = try allocator.dupe(u8, entry.key_ptr.*);
            const child = cloneValue(allocator, entry.value_ptr.*) catch |err| {
                allocator.free(key);
                return err;
            };
            try putOwned(allocator, obj, key, child);
        }
    }

    return next_from;
}

/// Parse one "key: value" entry into obj and return the next line index.
fn parseMappingEntry(
    p: NodeParser,
    obj: *json.ObjectMap,
    lines: []const []const u8,
    next_from: usize,
    key_indent: usize,
    key_text: []const u8,
    value_text: []const u8,
) NodeError!usize {
    const allocator = p.allocator;
    if (std.mem.eql(u8, key_text, "<<")) {
        return applyMergeKey(p, obj, next_from, value_text, if (next_from > 0) next_from - 1 else 0);
    }
    const key = try allocator.dupe(u8, key_text);
    const node = parseNodeValue(p, lines, next_from, key_indent, value_text) catch |err| {
        allocator.free(key);
        return err;
    };
    try putOwned(allocator, obj, key, node.value);
    return node.next;
}

/// Parse a block of "key: value" lines at "indent".
///
/// "first_content" carries the text of a key line that is not part of "lines",
/// which is how a "- key: value" sequence item is parsed.
fn parseMappingBlock(
    p: NodeParser,
    lines: []const []const u8,
    start: usize,
    indent: usize,
    first_content: ?[]const u8,
) NodeError!NodeResult {
    const allocator = p.allocator;
    var obj = try json.ObjectMap.init(allocator, &[_][]const u8{}, &[_]json.Value{});
    errdefer @import("core").freeJsonValue(allocator, .{ .object = obj });

    var i = start;
    if (first_content) |content| {
        if (splitKeyValue(content)) |kv| {
            i = try parseMappingEntry(p, &obj, lines, start, indent, kv.key, kv.value);
        }
    }

    while (i < lines.len) {
        const trimmed = std.mem.trim(u8, lines[i], " \r\t");
        if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "#")) {
            i += 1;
            continue;
        }
        const line_indent = countIndent(lines[i]);
        if (line_indent < indent) break;
        if (line_indent > indent) {
            // A deeper line that no key claimed: malformed input, skip it.
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "- ")) break;

        const kv = splitKeyValue(trimmed) orelse {
            i += 1;
            continue;
        };
        i = try parseMappingEntry(p, &obj, lines, i + 1, line_indent, kv.key, kv.value);
    }

    return .{ .value = .{ .object = obj }, .next = i };
}

/// Parse a block of "- item" lines at "indent".
fn parseSequenceBlock(
    p: NodeParser,
    lines: []const []const u8,
    start: usize,
    indent: usize,
) NodeError!NodeResult {
    const allocator = p.allocator;
    var arr = std.array_list.Managed(json.Value).init(allocator);
    errdefer {
        for (arr.items) |item| @import("core").freeJsonValue(allocator, item);
        arr.deinit();
    }

    var i = start;
    while (i < lines.len) {
        const trimmed = std.mem.trim(u8, lines[i], " \r\t");
        if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "#")) {
            i += 1;
            continue;
        }
        const line_indent = countIndent(lines[i]);
        if (line_indent < indent) break;
        if (line_indent > indent) {
            i += 1;
            continue;
        }
        if (!std.mem.startsWith(u8, trimmed, "- ")) break;

        const content = std.mem.trim(u8, trimmed[2..], " \t\r");
        const node = if (findMappingColon(content) != null)
            try parseMappingBlock(p, lines, i + 1, line_indent + 2, content)
        else
            try parseNodeValue(p, lines, i + 1, line_indent, content);

        arr.append(node.value) catch |err| {
            @import("core").freeJsonValue(allocator, node.value);
            return err;
        };
        i = node.next;
    }

    return .{ .value = .{ .array = arr }, .next = i };
}

/// Resolve a top-level scalar that carries an anchor or an alias.
/// "&name value" yields "value" and "*name" yields the scalar the anchor holds.
fn topLevelScalar(anchors: *const AnchorTable, value: []const u8) []const u8 {
    const tok = leadingNodeToken(value) orelse return value;
    return switch (tok.kind) {
        .anchor => tok.rest,
        .alias => blk: {
            if (tok.rest.len != 0) break :blk value;
            const stored = anchors.get(tok.name) orelse break :blk value;
            break :blk switch (stored) {
                .string => |s| s,
                else => value,
            };
        },
    };
}

/// Register the anchors declared on top-level keys, for example
/// "defaults: &d" followed by an indented block. The main scan ignores unknown
/// top-level keys, so those anchors have to be captured before it runs.
fn collectTopLevelAnchors(
    allocator: std.mem.Allocator,
    anchors: *AnchorTable,
    content: []const u8,
    report: ?*Report,
) !void {
    var lines = std.ArrayList([]const u8).empty;
    defer lines.deinit(allocator);
    var numbers = std.ArrayList(usize).empty;
    defer numbers.deinit(allocator);
    var it = std.mem.splitScalar(u8, content, '\n');
    var line_no: usize = 0;
    while (it.next()) |line| : (line_no += 1) {
        try lines.append(allocator, line);
        try numbers.append(allocator, line_no + 1);
    }

    const parser: NodeParser = .{
        .allocator = allocator,
        .anchors = anchors,
        .numbers = numbers.items,
        .report = report,
    };
    var i: usize = 0;
    while (i < lines.items.len) : (i += 1) {
        const line = lines.items[i];
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "#")) continue;
        // A block scalar body is always indented deeper than its key, so an
        // unindented line can never be block content.
        if (countIndent(line) != 0) continue;
        const kv = splitKeyValue(trimmed) orelse continue;
        const tok = leadingNodeToken(kv.value) orelse continue;
        if (tok.kind != .anchor) continue;

        const node = try parseNodeValue(parser, lines.items, i + 1, 0, kv.value);
        @import("core").freeJsonValue(allocator, node.value);
    }
}

/// Parse collected pipeline step groups into JSON values.
/// Each group is a slice of lines: first line is "- key: value" or "- key:",
/// subsequent lines are sub-properties with deeper indentation.
fn parsePipelineStepGroups(
    allocator: std.mem.Allocator,
    groups: []const StepGroup,
    anchors: *AnchorTable,
    report: ?*Report,
) ![]const json.Value {
    var steps = std.ArrayList(json.Value).empty;
    errdefer {
        for (steps.items) |step| {
            @import("core").freeJsonValue(allocator, step);
        }
        steps.deinit(allocator);
    }

    for (groups) |group| {
        if (group.lines.len == 0) continue;

        const parser: NodeParser = .{
            .allocator = allocator,
            .anchors = anchors,
            .numbers = group.numbers,
            .report = report,
        };

        const first_trimmed = std.mem.trim(u8, group.lines[0], " \r\t");
        if (!std.mem.startsWith(u8, first_trimmed, "- ")) continue;

        const content = std.mem.trim(u8, first_trimmed[2..], " \t\r");
        const dash_indent = countIndent(group.lines[0]);

        const node = if (splitKeyValue(content) != null)
            try parseMappingBlock(parser, group.lines, 1, dash_indent + 2, content)
        else blk: {
            // A bare "- step_name" is a step without a value.
            var obj = try json.ObjectMap.init(allocator, &[_][]const u8{}, &[_]json.Value{});
            errdefer @import("core").freeJsonValue(allocator, .{ .object = obj });
            const key = try allocator.dupe(u8, content);
            try putOwned(allocator, &obj, key, .null);
            break :blk NodeResult{ .value = .{ .object = obj }, .next = group.lines.len };
        };

        lintStep(parser, node.value, group.numbers[0]);

        steps.append(allocator, node.value) catch |err| {
            @import("core").freeJsonValue(allocator, node.value);
            return err;
        };
    }

    return try steps.toOwnedSlice(allocator);
}

/// Insert `value` under `key`, taking ownership of both.
///
/// `ObjectMap.put` silently clobbers an existing entry: the map keeps the
/// key it already stores and drops the previous value. A duplicate key would
/// therefore orphan both the duplicate key and the replaced value, so the
/// replacement is done explicitly here. The last value still wins.
fn putOwned(
    allocator: std.mem.Allocator,
    obj: *json.ObjectMap,
    key: []const u8,
    value: json.Value,
) !void {
    const gop = obj.getOrPut(allocator, key) catch |err| {
        allocator.free(key);
        @import("core").freeJsonValue(allocator, value);
        return err;
    };

    if (gop.found_existing) {
        allocator.free(key);
        @import("core").freeJsonValue(allocator, gop.value_ptr.*);
    }

    gop.value_ptr.* = value;
}

/// Free a json.Value returned by parseJsonPrimitive (only .string case has allocation).
fn freePrimitiveValue(allocator: std.mem.Allocator, val: json.Value) void {
    if (val == .string) allocator.free(val.string);
}

/// Try to parse a string as a JSON primitive (number, bool, null)
fn parseJsonPrimitive(allocator: std.mem.Allocator, s: []const u8) !json.Value {
    // Try integer
    if (std.fmt.parseInt(i64, s, 10)) |n| {
        return .{ .integer = n };
    } else |_| {}

    // Try float
    if (std.fmt.parseFloat(f64, s)) |f| {
        return .{ .float = f };
    } else |_| {}

    // Try boolean
    if (std.mem.eql(u8, s, "true")) return .{ .bool = true };
    if (std.mem.eql(u8, s, "false")) return .{ .bool = false };

    // Try null
    if (std.mem.eql(u8, s, "null")) return .null;

    // Default to string
    return .{ .string = try allocator.dupe(u8, s) };
}

const BlockChomp = enum { clip, strip, keep };

const BlockStyle = struct {
    /// '>' folds line breaks into spaces, '|' keeps them.
    folded: bool,
    chomp: BlockChomp,
};

/// Recognise a block scalar header: |, |-, |+, > or >-.
/// Returns null for anything else, a quoted pipe included.
fn parseBlockIndicator(value: []const u8) ?BlockStyle {
    if (value.len == 0) return null;
    const folded = switch (value[0]) {
        '|' => false,
        '>' => true,
        else => return null,
    };

    var chomp: BlockChomp = .clip;
    for (value[1..]) |c| {
        switch (c) {
            '-' => chomp = .strip,
            '+' => chomp = .keep,
            // Explicit indentation indicator; no adapter uses one.
            '0'...'9' => {},
            ' ', '\t' => {},
            else => return null,
        }
    }
    return .{ .folded = folded, .chomp = chomp };
}

const BlockResult = struct {
    /// The scalar text; the caller owns it.
    text: []const u8,
    /// Index of the first line after the block.
    next: usize,
};

/// Collect the body of a block scalar whose header sits on the line before
/// `start`.
///
/// Every line indented deeper than `parent_indent` belongs to the block, blank
/// lines included. The first non-blank line decides how much indentation is
/// stripped from all of them, and a less indented line ends the block.
fn collectBlock(
    allocator: std.mem.Allocator,
    lines: []const []const u8,
    start: usize,
    parent_indent: usize,
    style: BlockStyle,
) !BlockResult {
    var content_indent: ?usize = null;
    var end: usize = start;
    while (end < lines.len) : (end += 1) {
        const line = lines[end];
        if (isBlankLine(line)) continue; // a blank line never ends a block
        const indent = countIndent(line);
        if (indent <= parent_indent) break;
        if (content_indent == null) {
            content_indent = indent;
        } else if (indent < content_indent.?) {
            break;
        }
    }

    var body = std.ArrayList([]const u8).empty;
    defer body.deinit(allocator);

    var i: usize = start;
    while (i < end) : (i += 1) {
        const line = lines[i];
        if (isBlankLine(line)) {
            try body.append(allocator, "");
            continue;
        }
        const strip = @min(countIndent(line), content_indent.?);
        try body.append(allocator, std.mem.trimEnd(u8, line[strip..], "\r"));
    }

    var trailing: usize = 0;
    while (trailing < body.items.len and body.items[body.items.len - 1 - trailing].len == 0) : (trailing += 1) {}
    const content_count = body.items.len - trailing;

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    if (style.folded) {
        // Folded: a line break becomes a space, a blank line stays a break.
        var prev_blank = false;
        for (body.items[0..content_count], 0..) |line, idx| {
            if (line.len == 0) {
                try out.append(allocator, '\n');
                prev_blank = true;
                continue;
            }
            if (idx > 0 and !prev_blank) try out.append(allocator, ' ');
            try out.appendSlice(allocator, line);
            prev_blank = false;
        }
    } else {
        for (body.items[0..content_count], 0..) |line, idx| {
            if (idx > 0) try out.append(allocator, '\n');
            try out.appendSlice(allocator, line);
        }
    }

    switch (style.chomp) {
        .strip => {},
        .clip => if (content_count > 0) try out.append(allocator, '\n'),
        .keep => {
            if (content_count > 0) try out.append(allocator, '\n');
            for (0..trailing) |_| try out.append(allocator, '\n');
        },
    }

    return .{ .text = try out.toOwnedSlice(allocator), .next = end };
}

fn isBlankLine(line: []const u8) bool {
    return std.mem.trim(u8, line, " \r\t").len == 0;
}

fn countIndent(line: []const u8) usize {
    var count: usize = 0;
    for (line) |c| {
        if (c == ' ') count += 1 else break;
    }
    return count;
}

fn unquote(value: []const u8) []const u8 {
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
        return value[1 .. value.len - 1];
    }
    if (value.len >= 2 and value[0] == '\'' and value[value.len - 1] == '\'') {
        return value[1 .. value.len - 1];
    }
    return value;
}

const KeyValue = struct { key: []const u8, value: []const u8 };

fn splitKeyValue(line: []const u8) ?KeyValue {
    const pos = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    return .{
        .key = std.mem.trim(u8, line[0..pos], " \t"),
        .value = std.mem.trim(u8, line[pos + 1 ..], " \t\r"),
    };
}

/// Drop a trailing ` # comment` from an unquoted scalar.
fn stripComment(value: []const u8) []const u8 {
    if (value.len > 0 and (value[0] == '"' or value[0] == '\'')) return value;
    const pos = std.mem.indexOf(u8, value, " #") orelse return value;
    return std.mem.trim(u8, value[0..pos], " \t");
}

fn freeArgDef(allocator: std.mem.Allocator, arg: ArgDef) void {
    allocator.free(arg.name);
    if (arg.description) |desc| allocator.free(desc);
    if (arg.choices) |choices| {
        for (choices) |c| allocator.free(c);
        allocator.free(choices);
    }
    if (arg.default) |default_val| @import("core").freeJsonValue(allocator, default_val);
}

/// Convert a `default:` scalar using the declared argument type. Values that
/// do not fit the declared type stay strings instead of failing the adapter.
fn parseDefaultValue(allocator: std.mem.Allocator, raw: []const u8, arg_type: ArgType) !json.Value {
    const unquoted = unquote(stripComment(raw));
    switch (arg_type) {
        .int => if (std.fmt.parseInt(i64, unquoted, 10)) |n| {
            return .{ .integer = n };
        } else |_| {},
        .number => if (std.fmt.parseFloat(f64, unquoted)) |f| {
            return .{ .float = f };
        } else |_| {},
        .bool, .boolean => {
            if (std.mem.eql(u8, unquoted, "true")) return .{ .bool = true };
            if (std.mem.eql(u8, unquoted, "false")) return .{ .bool = false };
        },
        .str => {},
    }
    if (std.mem.eql(u8, unquoted, "null") or std.mem.eql(u8, unquoted, "~")) return .null;
    return .{ .string = try allocator.dupe(u8, unquoted) };
}

/// Resolve a leading anchor or alias on an args property value.
/// "&name value" declares the anchor and yields "value"; "*name" yields the
/// scalar the anchor holds. Anything else is returned unchanged. The returned
/// slice borrows from raw or from the anchor table, so callers must copy it
/// before the table is released.
fn argScalar(
    anchors: *AnchorTable,
    allocator: std.mem.Allocator,
    raw: []const u8,
    line: usize,
    rep: ?*Report,
) ![]const u8 {
    const tok = leadingNodeToken(raw) orelse return raw;
    switch (tok.kind) {
        .anchor => {
            if (tok.rest.len == 0) {
                emitAt(rep, line, "adapter: anchor '&{s}' in args needs a value on the same line", .{tok.name});
                return CliError.AdapterLoad;
            }
            const stored = try allocator.dupe(u8, unquote(tok.rest));
            errdefer allocator.free(stored);
            try anchors.put(tok.name, .{ .string = stored });
            return tok.rest;
        },
        .alias => {
            if (tok.rest.len != 0) {
                emitAt(rep, line, "adapter: alias '*{s}' must be the whole value", .{tok.name});
                return CliError.AdapterLoad;
            }
            const stored = anchors.get(tok.name) orelse {
                emitAt(rep, line, "adapter: unknown alias '*{s}'", .{tok.name});
                return CliError.AdapterLoad;
            };
            return switch (stored) {
                .string => |text| text,
                else => {
                    emitAt(rep, line, "adapter: alias '*{s}' in args must be a scalar", .{tok.name});
                    return CliError.AdapterLoad;
                },
            };
        },
    }
}

/// Parse the captured lines of an `args:` block.
///
/// Two item shapes are accepted, both followed by indented properties:
///   map:   `  limit:`
///   list:  `  - name: limit`
fn parseArgsBlock(
    allocator: std.mem.Allocator,
    lines: []const []const u8,
    numbers: []const usize,
    anchors: *AnchorTable,
    report: ?*Report,
) ![]const ArgDef {
    var out = std.ArrayList(ArgDef).empty;
    errdefer {
        for (out.items) |arg| freeArgDef(allocator, arg);
        out.deinit(allocator);
    }

    var i: usize = 0;
    while (i < lines.len) {
        const header = std.mem.trim(u8, lines[i], " \t\r");
        const item_indent = countIndent(lines[i]);

        var name: []const u8 = "";
        if (std.mem.startsWith(u8, header, "- ")) {
            const kv = splitKeyValue(std.mem.trim(u8, header[2..], " \t"));
            if (kv == null or !std.mem.eql(u8, kv.?.key, "name")) {
                i += 1;
                continue;
            }
            name = unquote(try argScalar(anchors, allocator, stripComment(kv.?.value), numbers[i], report));
        } else if (splitKeyValue(header)) |kv| {
            if (kv.value.len != 0) {
                i += 1;
                continue;
            }
            name = kv.key;
        } else {
            i += 1;
            continue;
        }

        if (name.len == 0) {
            i += 1;
            continue;
        }

        var arg = ArgDef{ .name = try allocator.dupe(u8, name), .arg_type = .str };
        var choices_list = std.ArrayList([]const u8).empty;
        var default_raw: ?[]const u8 = null;
        var pending_choices = false;
        var committed = false;
        errdefer {
            if (!committed) {
                allocator.free(arg.name);
                if (arg.description) |desc| allocator.free(desc);
                for (choices_list.items) |c| allocator.free(c);
                choices_list.deinit(allocator);
            }
        }

        i += 1;
        while (i < lines.len) {
            const line = lines[i];
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (countIndent(line) <= item_indent) break;
            i += 1;

            if (std.mem.startsWith(u8, trimmed, "- ")) {
                if (pending_choices) {
                    const raw_item = stripComment(std.mem.trim(u8, trimmed[2..], " \t"));
                    const item = unquote(try argScalar(anchors, allocator, raw_item, numbers[i - 1], report));
                    try choices_list.append(allocator, try allocator.dupe(u8, item));
                }
                continue;
            }

            const kv = splitKeyValue(trimmed) orelse continue;
            if (report) |r| {
                if (!schema.isArgKey(kv.key)) {
                    r.add(numbers[i - 1], .warning, "unknown args property '{s}'", .{kv.key}) catch {};
                }
            }
            const prop_value = try argScalar(anchors, allocator, stripComment(kv.value), numbers[i - 1], report);
            if (std.mem.eql(u8, kv.key, "type")) {
                arg.arg_type = ArgType.fromString(unquote(prop_value));
                if (report) |r| {
                    if (!isKnownArgType(unquote(prop_value))) {
                        r.add(numbers[i - 1], .warning, "unknown argument type '{s}', using str", .{unquote(prop_value)}) catch {};
                    }
                }
            } else if (std.mem.eql(u8, kv.key, "required")) {
                arg.required = std.mem.eql(u8, prop_value, "true");
            } else if (std.mem.eql(u8, kv.key, "positional")) {
                arg.positional = std.mem.eql(u8, prop_value, "true");
            } else if (std.mem.eql(u8, kv.key, "description")) {
                if (arg.description) |desc| allocator.free(desc);
                arg.description = try allocator.dupe(u8, unquote(prop_value));
            } else if (std.mem.eql(u8, kv.key, "default")) {
                default_raw = prop_value;
            } else if (std.mem.eql(u8, kv.key, "choices")) {
                const value = prop_value;
                if (value.len >= 2 and value[0] == '[' and value[value.len - 1] == ']') {
                    var it = std.mem.splitScalar(u8, value[1 .. value.len - 1], ',');
                    while (it.next()) |raw| {
                        const trimmed_item = stripComment(std.mem.trim(u8, raw, " \t"));
                        if (trimmed_item.len == 0) continue;
                        const item = unquote(try argScalar(anchors, allocator, trimmed_item, numbers[i - 1], report));
                        try choices_list.append(allocator, try allocator.dupe(u8, item));
                    }
                    pending_choices = false;
                } else {
                    pending_choices = true;
                }
            }
        }

        if (default_raw) |raw| {
            arg.default = try parseDefaultValue(allocator, raw, arg.arg_type);
        }
        if (choices_list.items.len > 0) {
            arg.choices = try choices_list.toOwnedSlice(allocator);
            choices_list = std.ArrayList([]const u8).empty;
        }
        choices_list.deinit(allocator);
        committed = true;

        out.append(allocator, arg) catch |err| {
            freeArgDef(allocator, arg);
            return err;
        };
    }

    return try out.toOwnedSlice(allocator);
}

fn parseColumns(allocator: std.mem.Allocator, value: []const u8, list: *std.ArrayList([]const u8)) !void {
    // Parse [a, b, c] format
    const trimmed = std.mem.trim(u8, value, " []");
    var it = std.mem.splitScalar(u8, trimmed, ',');
    while (it.next()) |item| {
        const col = std.mem.trim(u8, item, " \t");
        if (col.len > 0) {
            try list.append(allocator, try allocator.dupe(u8, unquote(col)));
        }
    }
}

test "parse simple adapter" {
    const yaml =
        \\site: hackernews
        \\name: top
        \\description: Top stories
        \\strategy: public
        \\browser: false
        \\columns: [rank, title, score, author]
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqualStrings("hackernews", cmd.site);
    try std.testing.expectEqualStrings("top", cmd.name);
    try std.testing.expectEqualStrings("Top stories", cmd.description);
    try std.testing.expectEqual(Strategy.public, cmd.strategy);
    try std.testing.expect(!cmd.browser);
    try std.testing.expectEqual(@as(usize, 4), cmd.columns.len);
}

test "parse with list columns" {
    const yaml =
        \\site: bilibili
        \\name: hot
        \\description: Hot videos
        \\strategy: cookie
        \\domain: www.bilibili.com
        \\columns:
        \\  - rank
        \\  - title
        \\  - view_count
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqualStrings("bilibili", cmd.site);
    try std.testing.expectEqualStrings("hot", cmd.name);
    try std.testing.expectEqual(Strategy.cookie, cmd.strategy);
    // `browser` is only set by an explicit `browser: true`; the cookie
    // strategy still makes the command need a browser.
    try std.testing.expect(!cmd.browser);
    try std.testing.expect(cmd.needsBrowser());
    try std.testing.expectEqual(@as(usize, 3), cmd.columns.len);
}

test "parse with simple pipeline steps" {
    const yaml =
        \\site: test
        \\name: simple
        \\description: Test
        \\strategy: public
        \\pipeline:
        \\  - limit: 10
        \\  - select: data
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqualStrings("test", cmd.site);
    try std.testing.expect(cmd.pipeline != null);
    try std.testing.expectEqual(@as(usize, 2), cmd.pipeline.?.len);
}

test "parse with multi-line pipeline steps" {
    const yaml =
        \\site: hackernews
        \\name: top
        \\description: Top stories
        \\strategy: public
        \\pipeline:
        \\  - fetch:
        \\      url: https://hacker-news.firebaseio.com/v0/topstories.json
        \\  - limit: 10
        \\  - map:
        \\      id: ${{ item }}
        \\      title: ${{ item.title }}
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqualStrings("hackernews", cmd.site);
    try std.testing.expect(cmd.pipeline != null);
    try std.testing.expectEqual(@as(usize, 3), cmd.pipeline.?.len);

    // First step should be { "fetch": { "url": "https://..." } }
    const step0 = cmd.pipeline.?[0];
    try std.testing.expect(step0 == .object);
    try std.testing.expect(step0.object.count() == 1);
    const fetch_val = step0.object.get("fetch").?;
    try std.testing.expect(fetch_val == .object);
    const url_val = fetch_val.object.get("url").?;
    try std.testing.expect(url_val == .string);
    try std.testing.expectEqualStrings("https://hacker-news.firebaseio.com/v0/topstories.json", url_val.string);

    // Second step should be { "limit": 10 }
    const step1 = cmd.pipeline.?[1];
    try std.testing.expect(step1 == .object);
    const limit_val = step1.object.get("limit").?;
    try std.testing.expect(limit_val == .integer);
    try std.testing.expectEqual(@as(i64, 10), limit_val.integer);

    // Third step should be { "map": { "id": "${{ item }}", "title": "${{ item.title }}" } }
    const step2 = cmd.pipeline.?[2];
    try std.testing.expect(step2 == .object);
    const map_val = step2.object.get("map").?;
    try std.testing.expect(map_val == .object);
    try std.testing.expect(map_val.object.count() == 2);
}

test "malformed adapter does not leak memory" {
    // The adapter is missing the required `site` field, so parsing fails after
    // the pipeline and columns have already been allocated. Every allocation
    // must be released, otherwise `std.testing.allocator` reports a leak.
    const yaml =
        \\name: leaky
        \\columns: [a, b]
        \\pipeline:
        \\  - fetch: https://example.com
    ;

    try std.testing.expectError(
        CliError.AdapterLoad,
        parseYamlAdapter(std.testing.allocator, yaml),
    );
}

test "malformed adapter without a name does not leak memory" {
    const yaml =
        \\site: leaky
        \\columns: [a, b]
        \\pipeline:
        \\  - fetch: https://example.com
    ;

    try std.testing.expectError(
        CliError.AdapterLoad,
        parseYamlAdapter(std.testing.allocator, yaml),
    );
}

test "step without a value does not leak memory" {
    // "- fetch:" is a step whose key has neither an inline value nor
    // sub-properties. The key still has to end up in the step object and must
    // not be leaked.
    const yaml =
        \\site: leaky
        \\name: leaky
        \\pipeline:
        \\  - fetch:
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqual(@as(usize, 1), cmd.pipeline.?.len);
    const step = cmd.pipeline.?[0];
    try std.testing.expect(step == .object);
    const fetch = step.object.get("fetch").?;
    try std.testing.expect(fetch == .null);
}

test "repeated top-level keys do not leak memory" {
    // A malformed adapter may repeat a key. The previous value has to be
    // released instead of being orphaned.
    const yaml =
        \\site: first
        \\name: dup
        \\description: one
        \\domain: a.example.com
        \\site: second
        \\description: two
        \\domain: b.example.com
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqualStrings("second", cmd.site);
    try std.testing.expectEqualStrings("two", cmd.description);
    try std.testing.expectEqualStrings("b.example.com", cmd.domain.?);
}

test "duplicate sub-keys do not leak memory" {
    // `ObjectMap.put` keeps the key it already stores and drops the value it
    // replaces, so a repeated sub-key orphans both unless they are released.
    const yaml =
        \\site: dup
        \\name: dup
        \\pipeline:
        \\  - map:
        \\      key: first
        \\      key: second
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    const step = cmd.pipeline.?[0];
    try std.testing.expect(step == .object);
    const map = step.object.get("map").?;
    try std.testing.expect(map == .object);
    try std.testing.expectEqualStrings("second", map.object.get("key").?.string);
}

test "block scalar keeps the multi-line body" {
    const yaml =
        \\site: block
        \\name: block
        \\pipeline:
        \\  - evaluate: |
        \\      (function() {
        \\        // not a comment
        \\        return [{ a: 1 }];
        \\      })()
        \\  - limit: 10
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqual(@as(usize, 2), cmd.pipeline.?.len);

    const evaluate = cmd.pipeline.?[0].object.get("evaluate").?;
    try std.testing.expect(evaluate == .string);
    try std.testing.expectEqualStrings(
        "(function() {\n  // not a comment\n  return [{ a: 1 }];\n})()\n",
        evaluate.string,
    );

    // The block must not swallow the step that follows it.
    try std.testing.expect(cmd.pipeline.?[1].object.get("limit") != null);
}

test "block scalar content that looks like a list item stays content" {
    const yaml =
        \\site: block
        \\name: listish
        \\pipeline:
        \\  - evaluate: |
        \\      const items = [
        \\        - one
        \\        - two
        \\      ];
        \\  - limit: 1
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqual(@as(usize, 2), cmd.pipeline.?.len);
    const evaluate = cmd.pipeline.?[0].object.get("evaluate").?;
    try std.testing.expectEqualStrings("const items = [\n  - one\n  - two\n];\n", evaluate.string);
}

test "block scalar inside a step object" {
    const yaml =
        \\site: block
        \\name: sub
        \\pipeline:
        \\  - collect:
        \\      pattern: x
        \\      parse: |
        \\        (req) => req.data
        \\      keep: true
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    const collect = cmd.pipeline.?[0].object.get("collect").?;
    try std.testing.expect(collect == .object);
    try std.testing.expectEqualStrings("(req) => req.data\n", collect.object.get("parse").?.string);
    try std.testing.expectEqualStrings("x", collect.object.get("pattern").?.string);
    // Keys after the block must survive.
    try std.testing.expect(collect.object.get("keep").?.bool);
}

test "block scalar chomping and folding" {
    const yaml =
        \\site: block
        \\name: chomp
        \\pipeline:
        \\  - strip: |-
        \\      one
        \\      two
        \\  - keep: |+
        \\      one
        \\
        \\  - folded: >
        \\      one
        \\      two
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqual(@as(usize, 3), cmd.pipeline.?.len);
    try std.testing.expectEqualStrings("one\ntwo", cmd.pipeline.?[0].object.get("strip").?.string);
    try std.testing.expectEqualStrings("one\n\n", cmd.pipeline.?[1].object.get("keep").?.string);
    try std.testing.expectEqualStrings("one two\n", cmd.pipeline.?[2].object.get("folded").?.string);
}

test "block scalar stays a string even when it looks like a number" {
    const yaml =
        \\site: block
        \\name: strnum
        \\pipeline:
        \\  - evaluate: |
        \\      42
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    const evaluate = cmd.pipeline.?[0].object.get("evaluate").?;
    try std.testing.expect(evaluate == .string);
    try std.testing.expectEqualStrings("42\n", evaluate.string);
}

test "value-less step with only comments stays null" {
    const yaml =
        \\site: block
        \\name: nullish
        \\pipeline:
        \\  - wait:
        \\      # nothing here
        \\
        \\  - limit: 1
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqual(@as(usize, 2), cmd.pipeline.?.len);
    try std.testing.expect(cmd.pipeline.?[0].object.get("wait").? == .null);
}
test "args properties are parsed from the map form" {
    const yaml =
        \\site: args
        \\name: map
        \\args:
        \\  limit:
        \\    type: int
        \\    default: 20
        \\    required: true
        \\    description: Number of stories
        \\  sort:
        \\    type: str
        \\    default: relevance
        \\    choices: [relevance, date]
        \\pipeline:
        \\  - limit: 1
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqual(@as(usize, 2), cmd.args.len);

    const limit = cmd.args[0];
    try std.testing.expectEqualStrings("limit", limit.name);
    try std.testing.expectEqual(ArgType.int, limit.arg_type);
    try std.testing.expect(limit.required);
    try std.testing.expect(!limit.positional);
    try std.testing.expectEqualStrings("Number of stories", limit.description.?);
    try std.testing.expect(limit.default.? == .integer);
    try std.testing.expectEqual(@as(i64, 20), limit.default.?.integer);

    const sort = cmd.args[1];
    try std.testing.expectEqualStrings("sort", sort.name);
    try std.testing.expectEqual(@as(usize, 2), sort.choices.?.len);
    try std.testing.expectEqualStrings("relevance", sort.choices.?[0]);
    try std.testing.expectEqualStrings("date", sort.choices.?[1]);
}

test "args properties are parsed from the list form" {
    const yaml =
        \\site: args
        \\name: list
        \\args:
        \\  - name: uid
        \\    positional: true
        \\    required: true
        \\    type: string
        \\  - name: page
        \\    type: int
        \\    default: 1
        \\pipeline:
        \\  - limit: 1
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqual(@as(usize, 2), cmd.args.len);
    try std.testing.expectEqualStrings("uid", cmd.args[0].name);
    try std.testing.expect(cmd.args[0].positional);
    try std.testing.expect(cmd.args[0].required);
    try std.testing.expectEqualStrings("page", cmd.args[1].name);
    try std.testing.expectEqual(@as(i64, 1), cmd.args[1].default.?.integer);
}

test "command is accepted as an alias of name" {
    const yaml =
        \\site: alias
        \\command: renamed
        \\pipeline:
        \\  - limit: 1
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqualStrings("renamed", cmd.name);
}

test "timeout_seconds and navigate_before are parsed" {
    const yaml =
        \\site: opts
        \\name: opts
        \\timeout_seconds: 45
        \\navigate_before: https://example.com/start
        \\pipeline:
        \\  - limit: 1
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqual(@as(u64, 45), cmd.timeout_seconds.?);
    try std.testing.expect(cmd.navigate_before == .url);
    try std.testing.expectEqualStrings("https://example.com/start", cmd.navigate_before.url);
}

test "navigate_before false disables pre-navigation" {
    const yaml =
        \\site: opts
        \\name: nofn
        \\navigate_before: false
        \\pipeline:
        \\  - limit: 1
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expect(cmd.navigate_before == .bool);
    try std.testing.expect(!cmd.navigate_before.bool);
}

test "type comment does not leak into the argument type" {
    const yaml =
        \\site: args
        \\name: comment
        \\args:
        \\  code:
        \\    type: str # using str to prevent parsing issues like 01
        \\    default: 01
        \\pipeline:
        \\  - limit: 1
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqual(ArgType.str, cmd.args[0].arg_type);
    try std.testing.expect(cmd.args[0].default.? == .string);
    try std.testing.expectEqualStrings("01", cmd.args[0].default.?.string);
}

test "nested mapping under a step key stays nested" {
    const yaml =
        \\site: test
        \\name: nested
        \\description: Nested mapping
        \\strategy: public
        \\pipeline:
        \\  - fetch:
        \\      url: https://example.com
        \\      params:
        \\        page: 2
        \\        q: zig
        \\columns: [a]
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    const fetch = cmd.pipeline.?[0].object.get("fetch").?.object;
    const params = fetch.get("params").?;
    try std.testing.expect(params == .object);
    try std.testing.expectEqual(@as(i64, 2), params.object.get("page").?.integer);
    try std.testing.expectEqualStrings("zig", params.object.get("q").?.string);
    // The nested keys must not leak into the step object.
    try std.testing.expect(fetch.get("page") == null);
}

test "anchor and alias share a mapping between steps" {
    const yaml =
        \\site: test
        \\name: anchors
        \\description: Anchors
        \\strategy: public
        \\pipeline:
        \\  - fetch:
        \\      url: https://example.com/one
        \\      params: &p
        \\        a: 1
        \\        b: two
        \\  - fetch:
        \\      url: https://example.com/two
        \\      params: *p
        \\columns: [a]
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    const first = cmd.pipeline.?[0].object.get("fetch").?.object.get("params").?;
    const second = cmd.pipeline.?[1].object.get("fetch").?.object.get("params").?;
    try std.testing.expect(first == .object and second == .object);
    try std.testing.expectEqual(@as(i64, 1), second.object.get("a").?.integer);
    try std.testing.expectEqualStrings("two", second.object.get("b").?.string);
    // An alias is a copy, so the two steps own separate strings.
    try std.testing.expect(first.object.get("b").?.string.ptr != second.object.get("b").?.string.ptr);
}

test "merge key adds anchored entries and keeps explicit keys" {
    const yaml =
        \\site: test
        \\name: merge
        \\description: Merge key
        \\strategy: public
        \\pipeline:
        \\  - fetch:
        \\      url: https://example.com
        \\      headers: &h
        \\        accept: application/json
        \\        x-mode: default
        \\  - fetch:
        \\      url: https://example.com/2
        \\      <<: *h
        \\      x-mode: override
        \\columns: [a]
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    const merged = cmd.pipeline.?[1].object.get("fetch").?.object;
    try std.testing.expectEqualStrings("application/json", merged.get("accept").?.string);
    try std.testing.expectEqualStrings("override", merged.get("x-mode").?.string);
}

test "merge key accepts a sequence of aliases" {
    const yaml =
        \\site: test
        \\name: merge-seq
        \\description: Merge sequence
        \\strategy: public
        \\pipeline:
        \\  - map: &first
        \\      a: 1
        \\  - map: &second
        \\      b: 2
        \\  - map:
        \\      <<: [*first, *second]
        \\columns: [a]
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    const merged = cmd.pipeline.?[2].object.get("map").?.object;
    try std.testing.expectEqual(@as(i64, 1), merged.get("a").?.integer);
    try std.testing.expectEqual(@as(i64, 2), merged.get("b").?.integer);
}

test "top-level anchor block can be merged into a step" {
    const yaml =
        \\site: test
        \\name: top-anchor
        \\description: Top level anchor
        \\strategy: public
        \\defaults: &d
        \\  accept: application/json
        \\pipeline:
        \\  - fetch:
        \\      url: https://example.com
        \\      <<: *d
        \\columns: [a]
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    const fetch = cmd.pipeline.?[0].object.get("fetch").?.object;
    try std.testing.expectEqualStrings("application/json", fetch.get("accept").?.string);
}

test "scalar anchor is reusable through an alias" {
    const yaml =
        \\site: test
        \\name: scalar-anchor
        \\description: Scalar anchor
        \\strategy: public
        \\pipeline:
        \\  - fetch:
        \\      url: &u https://example.com
        \\  - fetch:
        \\      url: *u
        \\columns: [a]
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqualStrings(
        "https://example.com",
        cmd.pipeline.?[1].object.get("fetch").?.object.get("url").?.string,
    );
}

test "alias to a sequence keeps the items" {
    const yaml =
        \\site: test
        \\name: seq-alias
        \\description: Sequence alias
        \\strategy: public
        \\pipeline:
        \\  - select: &s
        \\      - title
        \\      - score
        \\  - map:
        \\      fields: *s
        \\columns: [a]
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    const fields = cmd.pipeline.?[1].object.get("map").?.object.get("fields").?;
    try std.testing.expect(fields == .array);
    try std.testing.expectEqual(@as(usize, 2), fields.array.items.len);
    try std.testing.expectEqualStrings("title", fields.array.items[0].string);
}

test "unknown alias fails the adapter without leaking" {
    const yaml =
        \\site: test
        \\name: bad-alias
        \\description: Unknown alias
        \\strategy: public
        \\pipeline:
        \\  - fetch:
        \\      url: https://example.com
        \\      params: *missing
        \\columns: [a]
    ;

    try std.testing.expectError(
        CliError.AdapterLoad,
        parseYamlAdapter(std.testing.allocator, yaml),
    );
}

test "list item with a url stays a scalar" {
    const yaml =
        \\site: test
        \\name: url-item
        \\description: URL list item
        \\strategy: public
        \\pipeline:
        \\  - fetch:
        \\      url: https://example.com
        \\      urls:
        \\        - https://example.com/a
        \\        - "Accept: application/json"
        \\columns: [a]
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    const urls = cmd.pipeline.?[0].object.get("fetch").?.object.get("urls").?;
    try std.testing.expect(urls == .array);
    try std.testing.expectEqual(@as(usize, 2), urls.array.items.len);
    try std.testing.expectEqualStrings("https://example.com/a", urls.array.items[0].string);
    try std.testing.expectEqualStrings("Accept: application/json", urls.array.items[1].string);
}

test "args properties resolve anchors and aliases" {
    const yaml =
        \\site: test
        \\name: args-anchors
        \\description: Args anchors
        \\strategy: public
        \\args:
        \\  - name: limit
        \\    type: &int_type int
        \\    default: 20
        \\  - name: offset
        \\    type: *int_type
        \\    description: &desc Offset into the list
        \\  - name: sort
        \\    type: str
        \\    choices: [relevance, date]
        \\    description: *desc
        \\columns: [a]
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqual(@as(usize, 3), cmd.args.len);
    try std.testing.expectEqual(ArgType.int, cmd.args[1].arg_type);
    try std.testing.expectEqualStrings("Offset into the list", cmd.args[2].description.?);
    try std.testing.expectEqual(@as(i64, 20), cmd.args[0].default.?.integer);
}

test "args can alias a top-level anchor and anchor a choice" {
    const yaml =
        \\site: test
        \\name: args-top-anchor
        \\description: Args alias to a top level anchor
        \\strategy: public
        \\defaults: &kind int
        \\args:
        \\  limit:
        \\    type: *kind
        \\    default: 5
        \\  sort:
        \\    type: str
        \\    choices:
        \\      - &first relevance
        \\      - *first
        \\columns: [a]
    ;

    const cmd = try parseYamlAdapter(std.testing.allocator, yaml);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqual(ArgType.int, cmd.args[0].arg_type);
    try std.testing.expectEqual(@as(usize, 2), cmd.args[1].choices.?.len);
    try std.testing.expectEqualStrings("relevance", cmd.args[1].choices.?[0]);
    try std.testing.expectEqualStrings("relevance", cmd.args[1].choices.?[1]);
}

test "unknown alias in args fails the adapter without leaking" {
    const yaml =
        \\site: test
        \\name: args-bad-alias
        \\description: Unknown alias in args
        \\strategy: public
        \\args:
        \\  limit:
        \\    type: *missing
        \\columns: [a]
    ;

    try std.testing.expectError(
        CliError.AdapterLoad,
        parseYamlAdapter(std.testing.allocator, yaml),
    );
}
