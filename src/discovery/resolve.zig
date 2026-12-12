//! Where an adapter comes from, and how to load it.
//!
//! The command runner and `autocli describe` share this, so what the agent is
//! told about a command is exactly what will run.

const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin.zig");

pub const Source = enum { user, repository, builtin };

pub const Loaded = struct {
    /// Owned by the caller.
    content: []u8,
    source: Source,

    pub fn deinit(self: Loaded, alloc: std.mem.Allocator) void {
        alloc.free(self.content);
    }
};

fn readOrNull(alloc: std.mem.Allocator, io: Io, path: []const u8) ?[]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4 * 1024 * 1024)) catch null;
}

/// Load the adapter for site/command in priority order: a user adapter
/// (nested, then flat), the repository checkout, then the copy embedded in the
/// binary. Null when there is none.
pub fn loadAdapter(
    alloc: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    site: []const u8,
    command: []const u8,
) !?Loaded {
    const home = @import("core").env.homeDir(environ_map) orelse ".";

    const nested_name = try std.fmt.allocPrint(alloc, "{s}.yaml", .{command});
    defer alloc.free(nested_name);
    const flat_name = try std.fmt.allocPrint(alloc, "{s}_{s}.yaml", .{ site, command });
    defer alloc.free(flat_name);

    const user_path1 = try std.fs.path.join(alloc, &.{ home, ".autocli", "adapters", site, nested_name });
    defer alloc.free(user_path1);
    const user_path2 = try std.fs.path.join(alloc, &.{ home, ".autocli", "adapters", flat_name });
    defer alloc.free(user_path2);
    const repo_path = try std.fmt.allocPrint(alloc, "adapters/{s}/{s}.yaml", .{ site, command });
    defer alloc.free(repo_path);

    if (readOrNull(alloc, io, user_path1)) |content| return .{ .content = content, .source = .user };
    if (readOrNull(alloc, io, user_path2)) |content| return .{ .content = content, .source = .user };
    if (readOrNull(alloc, io, repo_path)) |content| return .{ .content = content, .source = .repository };

    // Every built-in adapter is also compiled into the binary, so a command
    // works from any working directory even without the repository checkout.
    if (builtin.findBuiltinAdapter(site, command)) |embedded| {
        return .{ .content = try alloc.dupe(u8, embedded), .source = .builtin };
    }
    return null;
}
