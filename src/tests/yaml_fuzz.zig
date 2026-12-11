const std = @import("std");
const discovery = @import("discovery");

/// Deterministic pseudo-random generator (xorshift64*) so failures are
/// reproducible without depending on a platform-specific RNG.
const Rng = struct {
    state: u64,

    fn init(seed: u64) Rng {
        return .{ .state = seed };
    }

    fn next(self: *Rng) u64 {
        var x = self.state;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.state = x;
        return x *% 0x2545F4914F6CDD1D;
    }

    fn below(self: *Rng, n: usize) usize {
        return @intCast(self.next() % n);
    }
};

/// Characters that commonly break hand-written YAML parsers.
const interesting = [_]u8{
    ':',  '-',  '#',  '[',  ']',  '{',    '}', '|',  '>', '&', '*', '!', '%', '@', '`',
    '"',  '\'', '\n', '\t', ' ',  '\x00', '=', '\\', '/', '.', ',', '?', '!', 'a', '1',
    0xc3, 0xa9, 0xe4, 0xb8, 0xad,
};

/// Mutate a valid adapter into something that is likely malformed, while
/// keeping the result structurally plausible.
fn mutate(allocator: std.mem.Allocator, rng: *Rng, source: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, source);

    const mutations = 1 + rng.below(8);
    for (0..mutations) |_| {
        if (out.items.len == 0) break;
        switch (rng.below(4)) {
            // Replace a byte with something interesting.
            0 => {
                const idx = rng.below(out.items.len);
                out.items[idx] = interesting[rng.below(interesting.len)];
            },
            // Insert an interesting character.
            1 => {
                const idx = rng.below(out.items.len + 1);
                try out.insert(allocator, idx, interesting[rng.below(interesting.len)]);
            },
            // Delete a byte.
            2 => {
                const idx = rng.below(out.items.len);
                _ = out.orderedRemove(idx);
            },
            // Truncate.
            3 => {
                out.shrinkRetainingCapacity(rng.below(out.items.len));
            },
            else => unreachable,
        }
    }
    return out.toOwnedSlice(allocator);
}

const valid_adapter =
    \\site: hackernews
    \\name: top
    \\description: Top stories
    \\strategy: public
    \\columns: [rank, title, score]
    \\pipeline:
    \\  - fetch: https://hn.algolia.com/api/v1/search
    \\  - map:
    \\      title: ${{ item.title }}
;

test "yaml parser survives random mutations without crashing" {
    var rng = Rng.init(0x5EED_1234_ABCD_0001);

    for (0..300) |i| {
        const mutated = try mutate(std.testing.allocator, &rng, valid_adapter);
        defer std.testing.allocator.free(mutated);

        // The parser may accept or reject the input, but it must never crash
        // and must never leak. `std.testing.allocator` reports both.
        if (discovery.parseYamlAdapter(std.testing.allocator, mutated)) |cmd| {
            const owned = cmd;
            @import("core").freeCliCommand(std.testing.allocator, owned);
        } else |_| {
            // Rejected input is fine.
        }

        if (i == 299) break;
    }
}

test "yaml parser survives truncated input" {
    for (0..valid_adapter.len) |end| {
        const prefix = valid_adapter[0..end];
        if (discovery.parseYamlAdapter(std.testing.allocator, prefix)) |cmd| {
            const owned = cmd;
            @import("core").freeCliCommand(std.testing.allocator, owned);
        } else |_| {}
    }
}

test "yaml parser survives pathological whitespace and indentation" {
    var tabs = std.ArrayList(u8).empty;
    defer tabs.deinit(std.testing.allocator);
    for (0..100) |_| try tabs.append(std.testing.allocator, '\t');

    var spaces = std.ArrayList(u8).empty;
    defer spaces.deinit(std.testing.allocator);
    for (0..500) |_| try spaces.append(std.testing.allocator, ' ');

    var case1 = std.ArrayList(u8).empty;
    defer case1.deinit(std.testing.allocator);
    try case1.appendSlice(std.testing.allocator, "site: a\n");
    try case1.appendSlice(std.testing.allocator, tabs.items);
    try case1.appendSlice(std.testing.allocator, "name: b\n");

    var case2 = std.ArrayList(u8).empty;
    defer case2.deinit(std.testing.allocator);
    try case2.appendSlice(std.testing.allocator, "site: a\nname: b\npipeline:\n");
    try case2.appendSlice(std.testing.allocator, spaces.items);
    try case2.appendSlice(std.testing.allocator, "- fetch: x\n");

    const cases = [_][]const u8{
        case1.items,
        case2.items,
        "\n\n\n\n",
        "   \n\t\n  \n",
        "site: \xff\xfe\x00\nname: b\n",
    };
    for (cases) |content| {
        if (discovery.parseYamlAdapter(std.testing.allocator, content)) |cmd| {
            const owned = cmd;
            @import("core").freeCliCommand(std.testing.allocator, owned);
        } else |_| {}
    }
}

test "yaml parser handles a large adapter" {
    var content = std.ArrayList(u8).empty;
    defer content.deinit(std.testing.allocator);
    try content.appendSlice(std.testing.allocator, "site: big\nname: big\ncolumns: [a]\npipeline:\n");
    for (0..2000) |i| {
        try content.print(std.testing.allocator, "  - fetch: https://example.com/{d}\n", .{i});
    }

    const cmd = try discovery.parseYamlAdapter(std.testing.allocator, content.items);
    defer @import("core").freeCliCommand(std.testing.allocator, cmd);

    try std.testing.expectEqualStrings("big", cmd.site);
    try std.testing.expectEqual(@as(usize, 2000), cmd.pipeline.?.len);
}
