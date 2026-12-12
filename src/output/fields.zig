//! Keep only the named fields of a result, in the order they were asked for.
//!
//! `--fields title,url` turns a wide row into the two columns the caller
//! actually reads, which matters most when the output goes into a transcript
//! that is sent again on every later turn.

const std = @import("std");
const json = std.json;

/// Split "a,b, c" into trimmed names. The caller owns the returned slice and
/// every name in it.
pub fn splitFields(allocator: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var out = std.ArrayList([]const u8).empty;
    errdefer {
        for (out.items) |name| allocator.free(name);
        out.deinit(allocator);
    }

    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |raw| {
        const name = std.mem.trim(u8, raw, " \t");
        if (name.len == 0) continue;
        try out.append(allocator, try allocator.dupe(u8, name));
    }
    return out.toOwnedSlice(allocator);
}

pub fn freeFields(allocator: std.mem.Allocator, fields: [][]const u8) void {
    for (fields) |name| allocator.free(name);
    allocator.free(fields);
}

/// Release a value built here. Mirrors the pipeline's ownership rules: strings,
/// arrays and objects are owned, every other value is a plain scalar.
pub fn freeValue(allocator: std.mem.Allocator, value: json.Value) void {
    switch (value) {
        .string => |s| allocator.free(s),
        .number_string => |s| allocator.free(s),
        .array => |arr| {
            for (arr.items) |item| freeValue(allocator, item);
            var mut_arr = arr;
            mut_arr.deinit();
        },
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                freeValue(allocator, entry.value_ptr.*);
            }
            var mut_obj = obj;
            mut_obj.deinit(allocator);
        },
        else => {},
    }
}

/// Deep clone, so the projected rows are independent of the result they came
/// from and either can be released first.
pub fn cloneValue(allocator: std.mem.Allocator, value: json.Value) !json.Value {
    switch (value) {
        .null, .bool, .integer, .float => return value,
        .string => |s| return .{ .string = try allocator.dupe(u8, s) },
        .number_string => |s| return .{ .number_string = try allocator.dupe(u8, s) },
        .array => |arr| {
            var items: std.ArrayListUnmanaged(json.Value) = .empty;
            errdefer {
                for (items.items) |item| freeValue(allocator, item);
                items.deinit(allocator);
            }
            for (arr.items) |item| try items.append(allocator, try cloneValue(allocator, item));
            return .{ .array = items.toManaged(allocator) };
        },
        .object => |obj| {
            var map = json.ObjectMap.init(allocator, &[_][]const u8{}, &[_]json.Value{}) catch return error.OutOfMemory;
            errdefer {
                var it = map.iterator();
                while (it.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    freeValue(allocator, entry.value_ptr.*);
                }
                map.deinit(allocator);
            }
            var it = obj.iterator();
            while (it.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                errdefer allocator.free(key);
                try map.put(allocator, key, try cloneValue(allocator, entry.value_ptr.*));
            }
            return .{ .object = map };
        },
    }
}

pub const Projected = struct {
    value: json.Value,
    /// How many rows carried at least one of the requested fields.
    matched_rows: usize,
    rows: usize,
};

const ProjectedRow = struct { value: json.Value, matched: bool };

fn projectObject(allocator: std.mem.Allocator, obj: json.ObjectMap, fields: [][]const u8) !ProjectedRow {
    var map = json.ObjectMap.init(allocator, &[_][]const u8{}, &[_]json.Value{}) catch return error.OutOfMemory;
    errdefer map.deinit(allocator);
    var matched = false;

    // The requested order is the output order, so a table reads as asked.
    for (fields) |name| {
        const value = obj.get(name) orelse continue;
        matched = true;
        const key = try allocator.dupe(u8, name);
        errdefer allocator.free(key);
        try map.put(allocator, key, try cloneValue(allocator, value));
    }
    return .{ .value = json.Value{ .object = map }, .matched = matched };
}

/// Keep only `fields` in every row. A row that has none of them becomes an
/// empty object; `matched_rows` says how many rows carried at least one, so the
/// caller can tell a typo from a sparse result. The caller owns the result and
/// releases it with `freeValue`.
pub fn projectFields(allocator: std.mem.Allocator, data: json.Value, fields: [][]const u8) !Projected {
    switch (data) {
        .array => |arr| {
            var items: std.ArrayListUnmanaged(json.Value) = .empty;
            errdefer {
                for (items.items) |item| freeValue(allocator, item);
                items.deinit(allocator);
            }
            var matched: usize = 0;
            for (arr.items) |row| {
                if (row != .object) {
                    try items.append(allocator, try cloneValue(allocator, row));
                    continue;
                }
                const projected = try projectObject(allocator, row.object, fields);
                if (projected.matched) matched += 1;
                try items.append(allocator, projected.value);
            }
            return .{ .value = json.Value{ .array = items.toManaged(allocator) }, .matched_rows = matched, .rows = arr.items.len };
        },
        .object => |obj| {
            const projected = try projectObject(allocator, obj, fields);
            return .{
                .value = projected.value,
                .matched_rows = if (projected.matched) 1 else 0,
                .rows = 1,
            };
        },
        else => return .{ .value = try cloneValue(allocator, data), .matched_rows = 0, .rows = 0 },
    }
}

/// The first key of the first object row, for an error message that says what
/// the rows actually carry. Null when there is no such row.
pub fn firstRowKey(data: json.Value) ?[]const u8 {
    const row = switch (data) {
        .array => |arr| if (arr.items.len == 0) return null else arr.items[0],
        .object => |obj| return if (obj.count() == 0) null else obj.keys()[0],
        else => return null,
    };
    if (row != .object) return null;
    if (row.object.count() == 0) return null;
    return row.object.keys()[0];
}

test "splitFields trims names and drops empty entries" {
    const gpa = std.testing.allocator;
    const fields = try splitFields(gpa, "title, url ,,score");
    defer freeFields(gpa, fields);

    try std.testing.expectEqual(@as(usize, 3), fields.len);
    try std.testing.expectEqualStrings("title", fields[0]);
    try std.testing.expectEqualStrings("url", fields[1]);
    try std.testing.expectEqualStrings("score", fields[2]);
}

test "projectFields keeps the requested fields in the requested order" {
    const gpa = std.testing.allocator;

    var row: json.ObjectMap = .{};
    try row.put(gpa, try gpa.dupe(u8, "rank"), .{ .integer = 1 });
    try row.put(gpa, try gpa.dupe(u8, "title"), .{ .string = try gpa.dupe(u8, "Hello") });
    try row.put(gpa, try gpa.dupe(u8, "url"), .{ .string = try gpa.dupe(u8, "https://x") });

    var rows = std.array_list.Managed(json.Value).init(gpa);
    try rows.append(.{ .object = row });
    const data = json.Value{ .array = rows };
    defer freeValue(gpa, data);

    const fields = try splitFields(gpa, "url,title");
    defer freeFields(gpa, fields);

    const projected = try projectFields(gpa, data, fields);
    defer freeValue(gpa, projected.value);

    try std.testing.expectEqual(@as(usize, 1), projected.rows);
    try std.testing.expectEqual(@as(usize, 1), projected.matched_rows);

    const first = projected.value.array.items[0].object;
    try std.testing.expectEqual(@as(usize, 2), first.count());
    try std.testing.expectEqualStrings("url", first.keys()[0]);
    try std.testing.expectEqualStrings("title", first.keys()[1]);
    try std.testing.expectEqualStrings("https://x", first.get("url").?.string);
}

test "projectFields reports a name that no row carries" {
    const gpa = std.testing.allocator;

    var row: json.ObjectMap = .{};
    try row.put(gpa, try gpa.dupe(u8, "title"), .{ .string = try gpa.dupe(u8, "Hello") });
    var rows = std.array_list.Managed(json.Value).init(gpa);
    try rows.append(.{ .object = row });
    const data = json.Value{ .array = rows };
    defer freeValue(gpa, data);

    const fields = try splitFields(gpa, "nope");
    defer freeFields(gpa, fields);

    const projected = try projectFields(gpa, data, fields);
    defer freeValue(gpa, projected.value);

    try std.testing.expectEqual(@as(usize, 0), projected.matched_rows);
    try std.testing.expectEqual(@as(usize, 0), projected.value.array.items[0].object.count());
    try std.testing.expectEqualStrings("title", firstRowKey(data).?);
}
