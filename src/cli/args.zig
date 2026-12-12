const std = @import("std");
const json = @import("std").json;

/// Parsed CLI arguments
pub const CliArgs = struct {
    site: ?[]const u8 = null,
    command: ?[]const u8 = null,
    format: []const u8 = "table",
    limit: ?u32 = null,
    output: ?[]const u8 = null,
    /// Comma-separated field names from --fields, kept as written.
    fields: ?[]const u8 = null,
    version_flag: bool = false,
    verbose: bool = false,
    step: bool = false,
    sandbox: bool = false,
    extra_args: std.StringHashMap(json.Value),
    /// Bare positional arguments in command-line order. They are bound to the
    /// adapter's positional args when the command executes.
    positionals: std.ArrayList([]const u8),
};

/// Store a named argument, owning a copy of the key.
///
/// The map keeps the first key it saw, so a repeated key has to release the
/// freshly allocated one instead of leaking it.
fn putExtra(args: *CliArgs, allocator: std.mem.Allocator, key: []const u8, value: json.Value) !void {
    const owned = try allocator.dupe(u8, key);
    const gop = try args.extra_args.getOrPut(owned);
    if (gop.found_existing) allocator.free(owned);
    gop.value_ptr.* = value;
}

/// Parse raw arguments into structured CliArgs
pub fn parseArgs(allocator: std.mem.Allocator, raw_args: [][]const u8) !CliArgs {
    var args = CliArgs{
        .extra_args = std.StringHashMap(json.Value).init(allocator),
        .positionals = std.ArrayList([]const u8).empty,
    };

    var i: usize = 0;
    while (i < raw_args.len) : (i += 1) {
        const arg = raw_args[i];

        // Handle --key=value format
        if (std.mem.startsWith(u8, arg, "--")) {
            if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
                const key = arg[0..eq];
                const value = arg[eq + 1 ..];
                if (std.mem.eql(u8, key, "--format")) {
                    args.format = value;
                } else if (std.mem.eql(u8, key, "--limit")) {
                    args.limit = try std.fmt.parseInt(u32, value, 10);
                } else if (std.mem.eql(u8, key, "--output")) {
                    args.output = value;
                } else if (std.mem.eql(u8, key, "--fields")) {
                    args.fields = value;
                } else if (std.mem.eql(u8, key, "--shell")) {
                    try putExtra(&args, allocator, "shell", json.Value{ .string = value });
                } else {
                    try putExtra(&args, allocator, key[2..], json.Value{ .string = value });
                }
                continue;
            }
        }

        if (std.mem.eql(u8, arg, "--format") or std.mem.eql(u8, arg, "-f")) {
            if (i + 1 < raw_args.len) {
                args.format = raw_args[i + 1];
                i += 1;
            }
        } else if (std.mem.eql(u8, arg, "--limit") or std.mem.eql(u8, arg, "-l")) {
            if (i + 1 < raw_args.len) {
                const limit_str = raw_args[i + 1];
                args.limit = try std.fmt.parseInt(u32, limit_str, 10);
                i += 1;
            }
        } else if (std.mem.eql(u8, arg, "--output") or std.mem.eql(u8, arg, "-o")) {
            if (i + 1 < raw_args.len) {
                args.output = raw_args[i + 1];
                i += 1;
            }
        } else if (std.mem.eql(u8, arg, "--fields")) {
            if (i + 1 < raw_args.len) {
                args.fields = raw_args[i + 1];
                i += 1;
            }
        } else if (std.mem.eql(u8, arg, "--shell")) {
            if (i + 1 < raw_args.len) {
                try putExtra(&args, allocator, "shell", json.Value{ .string = raw_args[i + 1] });
                i += 1;
            }
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            // Handled by caller
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v")) {
            args.version_flag = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            args.verbose = true;
        } else if (std.mem.eql(u8, arg, "--step")) {
            args.step = true;
        } else if (std.mem.eql(u8, arg, "--sandbox")) {
            args.sandbox = true;
        } else if (args.site == null) {
            args.site = arg;
        } else if (args.command == null) {
            args.command = arg;
        } else if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
            // Named argument: `key=value`
            try putExtra(&args, allocator, arg[0..eq], json.Value{ .string = arg[eq + 1 ..] });
        } else {
            // Bare positional argument, bound to the adapter's positional args
            try args.positionals.append(allocator, arg);
        }
    }

    return args;
}
