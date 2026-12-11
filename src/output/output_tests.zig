const std = @import("std");
const json = std.json;
const output = @import("mod.zig");
const core = @import("core");
const OutputFormat = output.OutputFormat;
const RenderOptions = output.RenderOptions;

/// Build an array of objects for rendering tests.
fn sampleRows(allocator: std.mem.Allocator) !json.Value {
    var rows: json.Array = .init(allocator);
    errdefer rows.deinit();

    try rows.append(.{ .object = try makeObject(allocator, &.{
        .{ "rank", json.Value{ .integer = 1 } },
        .{ "title", json.Value{ .string = try allocator.dupe(u8, "First, with comma") } },
        .{ "score", json.Value{ .integer = 42 } },
    }) });
    try rows.append(.{ .object = try makeObject(allocator, &.{
        .{ "rank", json.Value{ .integer = 2 } },
        .{ "title", json.Value{ .string = try allocator.dupe(u8, "Second") } },
        .{ "score", json.Value{ .integer = 7 } },
    }) });

    return .{ .array = rows };
}

/// Build an object map. `json.ObjectMap` takes ownership of the keys, so they
/// are duplicated before being handed over.
fn makeObject(allocator: std.mem.Allocator, entries: []const struct { []const u8, json.Value }) !json.ObjectMap {
    var map = try json.ObjectMap.init(allocator, &.{}, &.{});
    errdefer {
        var it = map.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            core.freeJsonValue(allocator, entry.value_ptr.*);
        }
        map.deinit(allocator);
    }
    for (entries) |entry| {
        const key = try allocator.dupe(u8, entry[0]);
        errdefer allocator.free(key);
        try map.put(allocator, key, entry[1]);
    }
    return map;
}

test "OutputFormat parses known names case-insensitively" {
    try std.testing.expectEqual(OutputFormat.table, OutputFormat.fromString("table").?);
    try std.testing.expectEqual(OutputFormat.json, OutputFormat.fromString("JSON").?);
    try std.testing.expectEqual(OutputFormat.yaml, OutputFormat.fromString("Yaml").?);
    try std.testing.expectEqual(OutputFormat.csv, OutputFormat.fromString("csv").?);
    try std.testing.expectEqual(OutputFormat.markdown, OutputFormat.fromString("md").?);
    try std.testing.expectEqual(OutputFormat.markdown, OutputFormat.fromString("markdown").?);
    try std.testing.expect(OutputFormat.fromString("xml") == null);
    try std.testing.expect(OutputFormat.fromString("") == null);
}

test "OutputFormat round-trips through toString" {
    for ([_]OutputFormat{ .table, .json, .yaml, .csv, .markdown }) |format| {
        try std.testing.expectEqual(format, OutputFormat.fromString(format.toString()).?);
    }
}

test "csv renderer writes a header and rows" {
    const data = try sampleRows(std.testing.allocator);
    defer core.freeJsonValue(std.testing.allocator, data);

    const out = try output.render(std.testing.allocator, data, .{ .format = .csv });
    defer std.testing.allocator.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "rank") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "title") != null);
    // A value containing a comma must be quoted.
    try std.testing.expect(std.mem.indexOf(u8, out, "\"First, with comma\"") != null);
}

test "csv renderer reports an empty result set" {
    const empty: json.Array = .init(std.testing.allocator);
    const data: json.Value = .{ .array = empty };
    const out = try output.render(std.testing.allocator, data, .{ .format = .csv });
    defer std.testing.allocator.free(out);

    try std.testing.expectEqualStrings("(empty)\n", out);
}

test "csv renderer honours an explicit column list" {
    const data = try sampleRows(std.testing.allocator);
    defer core.freeJsonValue(std.testing.allocator, data);

    const out = try output.render(std.testing.allocator, data, .{
        .format = .csv,
        .columns = &.{"rank"},
    });
    defer std.testing.allocator.free(out);

    try std.testing.expectEqualStrings("rank\n1\n2\n", out);
}

test "json renderer emits valid JSON" {
    const data = try sampleRows(std.testing.allocator);
    defer core.freeJsonValue(std.testing.allocator, data);

    const out = try output.render(std.testing.allocator, data, .{ .format = .json });
    defer std.testing.allocator.free(out);

    var parsed = std.json.parseFromSlice(std.json.Value, std.testing.allocator, out, .{}) catch {
        return error.InvalidJson;
    };
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.array.items.len);
}

test "yaml renderer produces key-value lines" {
    const data = try sampleRows(std.testing.allocator);
    defer core.freeJsonValue(std.testing.allocator, data);

    const out = try output.render(std.testing.allocator, data, .{ .format = .yaml });
    defer std.testing.allocator.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "rank:") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "title:") != null);
}

test "markdown renderer emits a table" {
    const data = try sampleRows(std.testing.allocator);
    defer core.freeJsonValue(std.testing.allocator, data);

    const out = try output.render(std.testing.allocator, data, .{ .format = .markdown });
    defer std.testing.allocator.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "|") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "rank") != null);
}

test "table renderer includes every column heading" {
    const data = try sampleRows(std.testing.allocator);
    defer core.freeJsonValue(std.testing.allocator, data);

    const out = try output.render(std.testing.allocator, data, .{ .format = .table });
    defer std.testing.allocator.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "rank") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "score") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "42") != null);
}

test "render prepends the title when one is given" {
    const data = try sampleRows(std.testing.allocator);
    defer core.freeJsonValue(std.testing.allocator, data);

    const out = try output.render(std.testing.allocator, data, .{
        .format = .csv,
        .title = "My Title",
    });
    defer std.testing.allocator.free(out);

    try std.testing.expect(std.mem.startsWith(u8, out, "My Title\n"));
}

test "render appends a footer for human readable formats only" {
    const data = try sampleRows(std.testing.allocator);
    defer core.freeJsonValue(std.testing.allocator, data);

    const table_out = try output.render(std.testing.allocator, data, .{
        .format = .table,
        .elapsed_ms = 1500,
        .source = "hackernews",
    });
    defer std.testing.allocator.free(table_out);
    try std.testing.expect(std.mem.indexOf(u8, table_out, "Elapsed: 1.50s") != null);
    try std.testing.expect(std.mem.indexOf(u8, table_out, "Source: hackernews") != null);

    const json_out = try output.render(std.testing.allocator, data, .{
        .format = .json,
        .elapsed_ms = 1500,
    });
    defer std.testing.allocator.free(json_out);
    try std.testing.expect(std.mem.indexOf(u8, json_out, "Elapsed") == null);
}

test "render escapes CSV values that contain quotes or newlines" {
    var map = try json.ObjectMap.init(std.testing.allocator, &.{}, &.{});
    defer {
        var it = map.iterator();
        while (it.next()) |entry| {
            std.testing.allocator.free(entry.key_ptr.*);
            core.freeJsonValue(std.testing.allocator, entry.value_ptr.*);
        }
        map.deinit(std.testing.allocator);
    }
    try map.put(std.testing.allocator, try std.testing.allocator.dupe(u8, "a"), .{ .string = try std.testing.allocator.dupe(u8, "say \"hi\"") });
    try map.put(std.testing.allocator, try std.testing.allocator.dupe(u8, "b"), .{ .string = try std.testing.allocator.dupe(u8, "line1\nline2") });

    const data: json.Value = .{ .object = map };
    const out = try output.render(std.testing.allocator, data, .{
        .format = .csv,
        .columns = &.{ "a", "b" },
    });
    defer std.testing.allocator.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "\"say \"\"hi\"\"\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"line1\nline2\"") != null);
}
