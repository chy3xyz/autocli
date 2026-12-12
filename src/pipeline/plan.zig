//! Render a pipeline without running it.
//!
//! Every step is listed with its parameters and the templates resolved against
//! the arguments, so a wrong URL or a misspelled field shows up before any
//! request is sent. "autocli <site> <command> --dry-run" prints this plan.

const std = @import("std");
const json = std.json;
const CliError = @import("core").CliError;
const template = @import("template/mod.zig");

pub const PlannedStep = struct {
    /// 1-based position in the pipeline.
    index: usize,
    name: []const u8,
    /// Parameters with every template rendered against the arguments. Owned by
    /// the caller through freePlan.
    params: json.Value,
    /// True when the step runs once per item of the previous step.
    per_item: bool,
};

/// True when any template in the parameters reads the item variable, which is
/// what makes a step run once per item of the previous step. The check is made
/// on the parsed expression, so a field called item, an identifier such as
/// item_id and the word inside a string literal or a URL path do not count.
fn paramsReferenceItem(params: json.Value, allocator: std.mem.Allocator) bool {
    switch (params) {
        .string => |s| return template.referencesItem(s, allocator),
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |entry| {
                if (paramsReferenceItem(entry.value_ptr.*, allocator)) return true;
            }
            return false;
        },
        .array => |arr| {
            for (arr.items) |item| {
                if (paramsReferenceItem(item, allocator)) return true;
            }
            return false;
        },
        else => return false,
    }
}

pub fn plan(
    allocator: std.mem.Allocator,
    pipeline: []const json.Value,
    args: std.StringHashMap(json.Value),
) CliError![]PlannedStep {
    var steps = std.ArrayList(PlannedStep).empty;
    errdefer {
        for (steps.items) |step| {
            allocator.free(step.name);
            @import("core").freeJsonValue(allocator, step.params);
        }
        steps.deinit(allocator);
    }

    const ctx: template.TemplateContext = .{
        .args = args,
        .data = .null,
        .item = .null,
        .index = 0,
    };

    for (pipeline, 0..) |step, idx| {
        if (step != .object or step.object.count() != 1) return CliError.Pipeline;
        var it = step.object.iterator();
        const entry = it.next().?;

        const name = try allocator.dupe(u8, entry.key_ptr.*);
        const per_item = paramsReferenceItem(entry.value_ptr.*, allocator);
        const params = template.renderTemplate(entry.value_ptr.*, ctx, allocator) catch {
            allocator.free(name);
            return CliError.Pipeline;
        };
        steps.append(allocator, .{
            .index = idx + 1,
            .name = name,
            .params = params,
            .per_item = per_item,
        }) catch |err| {
            allocator.free(name);
            @import("core").freeJsonValue(allocator, params);
            return err;
        };
    }

    return steps.toOwnedSlice(allocator);
}

pub fn freePlan(allocator: std.mem.Allocator, steps: []PlannedStep) void {
    for (steps) |step| {
        allocator.free(step.name);
        @import("core").freeJsonValue(allocator, step.params);
    }
    allocator.free(steps);
}

test "plan renders templates and marks a per-item fetch" {
    const gpa = std.testing.allocator;

    var args = std.StringHashMap(json.Value).init(gpa);
    defer args.deinit();
    try args.put("id", .{ .string = "42" });

    // Every key and string is owned, so the steps can be freed below.
    var first: json.ObjectMap = .{};
    try first.put(gpa, try gpa.dupe(u8, "fetch"), .{ .string = try gpa.dupe(u8, "https://example.com/list") });

    // An argument is resolved; an item reference marks the step as per-item and
    // renders as null, because the plan runs before any data exists.
    var second_inner: json.ObjectMap = .{};
    try second_inner.put(gpa, try gpa.dupe(u8, "url"), .{ .string = try gpa.dupe(u8, "https://example.com/${{ args.id }}") });
    var second: json.ObjectMap = .{};
    try second.put(gpa, try gpa.dupe(u8, "fetch"), .{ .object = second_inner });

    var third_inner: json.ObjectMap = .{};
    try third_inner.put(gpa, try gpa.dupe(u8, "url"), .{ .string = try gpa.dupe(u8, "https://example.com/item/${{ item.id }}") });
    var third: json.ObjectMap = .{};
    try third.put(gpa, try gpa.dupe(u8, "fetch"), .{ .object = third_inner });

    var steps = std.array_list.Managed(json.Value).init(gpa);
    defer {
        for (steps.items) |step| @import("core").freeJsonValue(gpa, step);
        steps.deinit();
    }
    try steps.append(.{ .object = first });
    try steps.append(.{ .object = second });
    try steps.append(.{ .object = third });

    const planned = try plan(gpa, steps.items, args);
    defer freePlan(gpa, planned);

    try std.testing.expectEqual(@as(usize, 3), planned.len);
    try std.testing.expectEqualStrings("fetch", planned[1].name);
    try std.testing.expect(!planned[0].per_item);
    try std.testing.expect(!planned[1].per_item);
    try std.testing.expect(planned[2].per_item);
    try std.testing.expectEqualStrings(
        "https://example.com/42",
        planned[1].params.object.get("url").?.string,
    );
}
