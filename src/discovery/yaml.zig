const std = @import("std");
const json = @import("std").json;
const CliCommand = @import("core").CliCommand;
const Strategy = @import("core").Strategy;
const ArgDef = @import("core").ArgDef;
const ArgType = @import("core").ArgType;
const NavigateBefore = @import("core").NavigateBefore;
const CliError = @import("core").CliError;

/// Parse a YAML adapter file content into a CliCommand.
/// This is a simplified YAML parser that handles the basic adapter format.
pub fn parseYamlAdapter(allocator: std.mem.Allocator, content: []const u8) !CliCommand {
    var cmd = CliCommand{
        .site = "",
        .name = "",
        .description = "",
    };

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
    var pipeline_step_groups = std.ArrayList([]const []const u8).empty;
    defer {
        for (pipeline_step_groups.items) |group| {
            for (group) |line| allocator.free(line);
            allocator.free(group);
        }
        pipeline_step_groups.deinit(allocator);
    }
    var current_step_lines = std.ArrayList([]const u8).empty;
    defer current_step_lines.deinit(allocator);
    var pipeline_indent: usize = 0;
    var step_indent: usize = 0;
    var collecting_step: bool = false;

    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        const indent = countIndent(line);

        // Capture the raw `args:` block; it is parsed once the scan is done.
        if (in_args) {
            if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "#")) continue;
            if (indent <= args_indent) {
                in_args = false;
            } else {
                try arg_block.append(allocator, try allocator.dupe(u8, line));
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
            continue;
        }

        if (trimmed.len == 0) continue;
        if (std.mem.startsWith(u8, trimmed, "#")) continue;

        // Check if we should stop parsing pipeline
        if (in_pipeline and indent <= pipeline_indent and !std.mem.startsWith(u8, trimmed, "- ") and trimmed.len > 0) {
            // End of pipeline section - flush current step
            if (collecting_step and current_step_lines.items.len > 0) {
                const group = try current_step_lines.toOwnedSlice(allocator);
                try pipeline_step_groups.append(allocator, group);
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
                } else {
                    // New step - flush previous step first
                    if (collecting_step and current_step_lines.items.len > 0) {
                        const group = try current_step_lines.toOwnedSlice(allocator);
                        try pipeline_step_groups.append(allocator, group);
                    }
                    // Start collecting new step
                    collecting_step = true;
                    step_indent = indent;
                    try current_step_lines.append(allocator, try allocator.dupe(u8, line));
                }
            } else if (collecting_step and indent > step_indent) {
                // Sub-line of current step (more indented than the "- " line)
                try current_step_lines.append(allocator, try allocator.dupe(u8, line));
            } else if (indent == 0) {
                // Top-level key reached - flush and stop
                if (collecting_step and current_step_lines.items.len > 0) {
                    const group = try current_step_lines.toOwnedSlice(allocator);
                    try pipeline_step_groups.append(allocator, group);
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
            const value = std.mem.trim(u8, trimmed[colon_pos + 1 ..], " \t");

            if (indent == 0) {
                // Top-level keys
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
                    cmd.strategy = Strategy.fromString(unquote(value));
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
        const group = try current_step_lines.toOwnedSlice(allocator);
        try pipeline_step_groups.append(allocator, group);
    }

    // Parse the collected pipeline step groups into JSON values
    if (pipeline_step_groups.items.len > 0) {
        cmd.pipeline = try parsePipelineStepGroups(allocator, pipeline_step_groups.items);
    }

    // Set parsed fields
    cmd.args = try parseArgsBlock(allocator, arg_block.items);
    cmd.columns = try columns_list.toOwnedSlice(allocator);

    // Validate required fields. On failure every allocation made above has to
    // be released, otherwise a malformed adapter leaks memory.
    if (cmd.site.len == 0 or cmd.name.len == 0) {
        freePartialCommand(allocator, cmd);
        return CliError.AdapterLoad;
    }

    return cmd;
}

/// Parse collected pipeline step groups into JSON values.
/// Each group is a slice of lines: first line is "- key: value" or "- key:",
/// subsequent lines are sub-properties with deeper indentation.
fn parsePipelineStepGroups(allocator: std.mem.Allocator, groups: []const []const []const u8) ![]const json.Value {
    var steps = std.ArrayList(json.Value).empty;
    errdefer {
        for (steps.items) |step| {
            @import("core").freeJsonValue(allocator, step);
        }
        steps.deinit(allocator);
    }

    for (groups) |group| {
        if (group.len == 0) continue;

        const first_trimmed = std.mem.trim(u8, group[0], " \r\t");
        if (!std.mem.startsWith(u8, first_trimmed, "- ")) continue;

        const content = first_trimmed[2..]; // Remove "- "

        // The object map takes ownership of every key and value inserted into
        // it, so it is released here unless it is handed over to `steps`.
        var step_obj = try json.ObjectMap.init(allocator, &[_][]const u8{}, &[_]json.Value{});
        var step_owned = true;
        defer {
            if (step_owned) @import("core").freeJsonValue(allocator, .{ .object = step_obj });
        }

        if (std.mem.indexOf(u8, content, ":")) |colon_pos| {
            const key_raw = std.mem.trim(u8, content[0..colon_pos], " \t");
            const key = try allocator.dupe(u8, key_raw);
            var key_owned = true;
            defer {
                if (key_owned) allocator.free(key);
            }

            const value_str = std.mem.trim(u8, content[colon_pos + 1 ..], " \t");

            if (parseBlockIndicator(value_str)) |style| {
                // Block scalar: "- key: |" followed by the indented body.
                const block = try collectBlock(allocator, group, 1, countIndent(group[0]), style);
                try step_obj.put(allocator, key, .{ .string = block.text });
                key_owned = false;
            } else if (value_str.len == 0 and hasSubstantiveSubLine(group[1..])) {
                // Multi-line object: "- key:" followed by indented sub-properties.
                const obj = try parseStepObject(allocator, group[1..]);
                var obj_owned = true;
                defer {
                    if (obj_owned) @import("core").freeJsonValue(allocator, .{ .object = obj });
                }

                try step_obj.put(allocator, key, .{ .object = obj });
                key_owned = false;
                obj_owned = false;
            } else if (value_str.len > 0) {
                // Inline value: "- key: value"
                const unquoted = unquote(value_str);

                if (std.mem.indexOf(u8, unquoted, "${{") != null) {
                    // Template expression: keep it as a string.
                    const template_str = try allocator.dupe(u8, unquoted);
                    var template_owned = true;
                    defer {
                        if (template_owned) allocator.free(template_str);
                    }
                    try step_obj.put(allocator, key, .{ .string = template_str });
                    template_owned = false;
                } else {
                    const value = try parseJsonPrimitive(allocator, unquoted);
                    var value_owned = true;
                    defer {
                        if (value_owned) freePrimitiveValue(allocator, value);
                    }
                    try step_obj.put(allocator, key, value);
                    value_owned = false;
                }
                key_owned = false;
            } else {
                // "- key:" without a value and without sub-properties.
                try step_obj.put(allocator, key, .null);
                key_owned = false;
            }
        } else {
            // Just a step name with no value: "- step_name"
            const step_name = try allocator.dupe(u8, std.mem.trim(u8, content, " \t"));
            var name_owned = true;
            defer {
                if (name_owned) allocator.free(step_name);
            }
            try step_obj.put(allocator, step_name, .null);
            name_owned = false;
        }

        try steps.append(allocator, .{ .object = step_obj });
        step_owned = false;
    }

    return try steps.toOwnedSlice(allocator);
}

/// Build the object of a multi-line pipeline step from its sub-lines.
/// A sub-line is either a "key: value" pair or a "- list_item" entry.
fn parseStepObject(allocator: std.mem.Allocator, sub_lines: []const []const u8) !json.ObjectMap {
    var obj = try json.ObjectMap.init(allocator, &[_][]const u8{}, &[_]json.Value{});
    errdefer {
        @import("core").freeJsonValue(allocator, .{ .object = obj });
    }

    const JsonArray = std.array_list.Managed(json.Value);
    // `list_key` is the key of the list that is currently being collected.
    var list_key: ?[]const u8 = null;
    var list_items = JsonArray.init(allocator);
    defer {
        if (list_key) |lk| allocator.free(lk);
        for (list_items.items) |item| freePrimitiveValue(allocator, item);
        list_items.deinit();
    }

    var li: usize = 0;
    while (li < sub_lines.len) : (li += 1) {
        const sub_line = sub_lines[li];
        const sub_trimmed = std.mem.trim(u8, sub_line, " \r\t");
        if (sub_trimmed.len == 0) continue;
        if (std.mem.startsWith(u8, sub_trimmed, "#")) continue;

        if (std.mem.startsWith(u8, sub_trimmed, "- ")) {
            // List item: append a value to the array of the current key.
            const item_str = unquote(sub_trimmed[2..]);
            if (std.mem.indexOf(u8, item_str, "${{") != null) {
                const template_str = try allocator.dupe(u8, item_str);
                list_items.append(.{ .string = template_str }) catch |err| {
                    allocator.free(template_str);
                    return err;
                };
            } else {
                const val = try parseJsonPrimitive(allocator, item_str);
                list_items.append(val) catch |err| {
                    freePrimitiveValue(allocator, val);
                    return err;
                };
            }
        } else if (std.mem.indexOf(u8, sub_trimmed, ":")) |sub_colon| {
            // A new key starts, so the pending list has to be flushed first.
            if (list_key != null) try flushPendingList(allocator, &obj, &list_key, &list_items);

            const sub_key_raw = std.mem.trim(u8, sub_trimmed[0..sub_colon], " \t");
            const sub_key = try allocator.dupe(u8, sub_key_raw);
            // Released here unless it is handed over to `list_key` or `obj`.
            var sub_key_owned = true;
            defer {
                if (sub_key_owned) allocator.free(sub_key);
            }

            const sub_value = std.mem.trim(u8, sub_trimmed[sub_colon + 1 ..], " \t");
            const sub_value_unquoted = unquote(sub_value);

            if (parseBlockIndicator(sub_value)) |style| {
                // Block scalar: the deeper-indented lines that follow are the
                // value of this key.
                const block = try collectBlock(allocator, sub_lines, li + 1, countIndent(sub_line), style);
                li = if (block.next > 0) block.next - 1 else 0;
                try putOwned(allocator, &obj, sub_key, .{ .string = block.text });
                sub_key_owned = false;
            } else if (sub_value_unquoted.len == 0) {
                // Empty value: collect the following list items under this key.
                list_key = sub_key;
                sub_key_owned = false;
            } else if (std.mem.indexOf(u8, sub_value_unquoted, "${{") != null) {
                const template_str = try allocator.dupe(u8, sub_value_unquoted);
                try putOwned(allocator, &obj, sub_key, .{ .string = template_str });
                sub_key_owned = false;
            } else {
                const val = try parseJsonPrimitive(allocator, sub_value_unquoted);
                try putOwned(allocator, &obj, sub_key, val);
                sub_key_owned = false;
            }
        }
    }

    // Flush the list that is still pending.
    if (list_key) |lk| {
        if (list_items.items.len > 0) {
            try flushPendingList(allocator, &obj, &list_key, &list_items);
        } else {
            allocator.free(lk);
            list_key = null;
        }
    }

    return obj;
}

/// Move the pending list into `obj` under the pending key.
/// The map takes ownership of both the key and the array.
fn flushPendingList(
    allocator: std.mem.Allocator,
    obj: *json.ObjectMap,
    list_key: *?[]const u8,
    list_items: *std.array_list.Managed(json.Value),
) !void {
    const key = list_key.*.?;
    const arr = list_items.*;
    list_key.* = null;
    list_items.* = std.array_list.Managed(json.Value).init(allocator);

    try putOwned(allocator, obj, key, .{ .array = arr });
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

/// True when at least one sub-line carries content, so that trailing blank or
/// comment lines do not turn a value-less step into an object.
fn hasSubstantiveSubLine(lines: []const []const u8) bool {
    for (lines) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0) continue;
        if (std.mem.startsWith(u8, trimmed, "#")) continue;
        return true;
    }
    return false;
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

/// Parse the captured lines of an `args:` block.
///
/// Two item shapes are accepted, both followed by indented properties:
///   map:   `  limit:`
///   list:  `  - name: limit`
fn parseArgsBlock(allocator: std.mem.Allocator, lines: []const []const u8) ![]const ArgDef {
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
            name = unquote(stripComment(kv.?.value));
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
                    const item = unquote(stripComment(std.mem.trim(u8, trimmed[2..], " \t")));
                    try choices_list.append(allocator, try allocator.dupe(u8, item));
                }
                continue;
            }

            const kv = splitKeyValue(trimmed) orelse continue;
            if (std.mem.eql(u8, kv.key, "type")) {
                arg.arg_type = ArgType.fromString(unquote(stripComment(kv.value)));
            } else if (std.mem.eql(u8, kv.key, "required")) {
                arg.required = std.mem.eql(u8, stripComment(kv.value), "true");
            } else if (std.mem.eql(u8, kv.key, "positional")) {
                arg.positional = std.mem.eql(u8, stripComment(kv.value), "true");
            } else if (std.mem.eql(u8, kv.key, "description")) {
                if (arg.description) |desc| allocator.free(desc);
                arg.description = try allocator.dupe(u8, unquote(stripComment(kv.value)));
            } else if (std.mem.eql(u8, kv.key, "default")) {
                default_raw = kv.value;
            } else if (std.mem.eql(u8, kv.key, "choices")) {
                const value = stripComment(kv.value);
                if (value.len >= 2 and value[0] == '[' and value[value.len - 1] == ']') {
                    var it = std.mem.splitScalar(u8, value[1 .. value.len - 1], ',');
                    while (it.next()) |raw| {
                        const item = unquote(stripComment(std.mem.trim(u8, raw, " \t")));
                        if (item.len == 0) continue;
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

/// Release everything a partially built command owns.
///
/// `freeCliCommand` cannot be used here because the string fields start out as
/// empty literals rather than allocations, and freeing those would be invalid.
fn freePartialCommand(allocator: std.mem.Allocator, cmd: CliCommand) void {
    if (cmd.site.len != 0) allocator.free(cmd.site);
    if (cmd.name.len != 0) allocator.free(cmd.name);
    if (cmd.description.len != 0) allocator.free(cmd.description);
    if (cmd.domain) |d| allocator.free(d);
    switch (cmd.navigate_before) {
        .url => |u| allocator.free(u),
        .bool => {},
    }
    for (cmd.columns) |col| allocator.free(col);
    allocator.free(cmd.columns);
    for (cmd.args) |arg| freeArgDef(allocator, arg);
    allocator.free(cmd.args);
    if (cmd.pipeline) |pipeline| {
        for (pipeline) |step| @import("core").freeJsonValue(allocator, step);
        allocator.free(pipeline);
    }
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
