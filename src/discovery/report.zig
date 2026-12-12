//! Line-numbered diagnostics collected while parsing or linting an adapter.
//!
//! `autocli validate` fills a report and prints it; the runtime parser passes
//! `null` and logs instead, so the hot path stays allocation free.

const std = @import("std");

pub const Severity = enum { err, warning };

pub const Diagnostic = struct {
    /// 1-based line number, or 0 when the diagnostic has no line.
    line: usize,
    severity: Severity,
    /// Owned by the report.
    message: []const u8,
};

pub const Report = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Diagnostic) = .empty,

    pub fn init(allocator: std.mem.Allocator) Report {
        return .{ .allocator = allocator };
    }

    pub fn add(
        self: *Report,
        line: usize,
        severity: Severity,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        const message = try std.fmt.allocPrint(self.allocator, fmt, args);
        errdefer self.allocator.free(message);
        try self.items.append(self.allocator, .{
            .line = line,
            .severity = severity,
            .message = message,
        });
    }

    pub fn count(self: *const Report, severity: Severity) usize {
        var n: usize = 0;
        for (self.items.items) |item| {
            if (item.severity == severity) n += 1;
        }
        return n;
    }

    pub fn deinit(self: *Report) void {
        for (self.items.items) |item| self.allocator.free(item.message);
        self.items.deinit(self.allocator);
    }
};

test "report counts severities and frees its messages" {
    var report = Report.init(std.testing.allocator);
    defer report.deinit();
    try report.add(3, .err, "bad step {s}", .{"nope"});
    try report.add(0, .warning, "unknown key", .{});
    try std.testing.expectEqual(@as(usize, 1), report.count(.err));
    try std.testing.expectEqual(@as(usize, 1), report.count(.warning));
    try std.testing.expectEqualStrings("bad step nope", report.items.items[0].message);
}
