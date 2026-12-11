const std = @import("std");
const config = @import("config.zig");

/// Build an environment map containing the given key/value pairs.
fn envMap(allocator: std.mem.Allocator, entries: []const struct { []const u8, []const u8 }) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(allocator);
    errdefer map.deinit();
    for (entries) |entry| {
        const key = try allocator.dupe(u8, entry[0]);
        errdefer allocator.free(key);
        const value = try allocator.dupe(u8, entry[1]);
        errdefer allocator.free(value);
        try map.putMove(key, value);
    }
    return map;
}

test "apiBase falls back to the default when unset" {
    var map = try envMap(std.testing.allocator, &.{});
    defer map.deinit();

    try std.testing.expectEqualStrings("https://www.autocli.ai", config.apiBase(&map));
}

test "apiBase honours an https override" {
    var map = try envMap(std.testing.allocator, &.{
        .{ "AUTOCLI_API_BASE", "https://staging.autocli.ai" },
    });
    defer map.deinit();

    try std.testing.expectEqualStrings("https://staging.autocli.ai", config.apiBase(&map));
}

test "apiBase strips trailing slashes from the override" {
    var map = try envMap(std.testing.allocator, &.{
        .{ "AUTOCLI_API_BASE", "https://staging.autocli.ai///" },
    });
    defer map.deinit();

    try std.testing.expectEqualStrings("https://staging.autocli.ai", config.apiBase(&map));
}

test "apiBase rejects a non-https override" {
    // A plain http endpoint would leak the bearer token over the wire.
    var map = try envMap(std.testing.allocator, &.{
        .{ "AUTOCLI_API_BASE", "http://evil.example.com" },
    });
    defer map.deinit();

    try std.testing.expectEqualStrings("https://www.autocli.ai", config.apiBase(&map));
}

test "searchUrl percent-encodes the query" {
    var map = try envMap(std.testing.allocator, &.{});
    defer map.deinit();

    const url = try config.searchUrl(&map, "hello world", std.testing.allocator);
    defer std.testing.allocator.free(url);

    try std.testing.expect(std.mem.indexOf(u8, url, "url=hello+world") != null);
}

test "searchUrl escapes characters that are unsafe in a query" {
    var map = try envMap(std.testing.allocator, &.{});
    defer map.deinit();

    const url = try config.searchUrl(&map, "a&b=c/d?e#f", std.testing.allocator);
    defer std.testing.allocator.free(url);

    try std.testing.expect(std.mem.indexOf(u8, url, "url=a%26b%3Dc%2Fd%3Fe%23f") != null);
    // The encoded query must not introduce extra parameters.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, url, "?"));
}

test "searchUrl keeps unreserved characters untouched" {
    var map = try envMap(std.testing.allocator, &.{});
    defer map.deinit();

    const url = try config.searchUrl(&map, "aZ0-_.~z", std.testing.allocator);
    defer std.testing.allocator.free(url);

    try std.testing.expect(std.mem.indexOf(u8, url, "url=aZ0-_.~z") != null);
}

test "generateAdapterUrl points at the expected endpoint" {
    var map = try envMap(std.testing.allocator, &.{
        .{ "AUTOCLI_API_BASE", "https://staging.autocli.ai" },
    });
    defer map.deinit();

    const url = try config.generateAdapterUrl(&map, std.testing.allocator);
    defer std.testing.allocator.free(url);

    try std.testing.expectEqualStrings("https://staging.autocli.ai/api/ai/generate-adapter", url);
}

test "LlmConfig reports whether it is usable" {
    var cfg = config.LlmConfig{};
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expect(!cfg.isConfigured());

    cfg.endpoint = try std.testing.allocator.dupe(u8, "https://api.example.com");
    try std.testing.expect(!cfg.isConfigured());

    cfg.apikey = try std.testing.allocator.dupe(u8, "secret");
    try std.testing.expect(!cfg.isConfigured());

    cfg.modelname = try std.testing.allocator.dupe(u8, "gpt-4");
    try std.testing.expect(cfg.isConfigured());
}

test "userAgent identifies the tool and version" {
    const ua = config.userAgent();
    try std.testing.expect(std.mem.startsWith(u8, ua, "autocli/"));
}

test "parseConfig reads the autocli_token key" {
    var cfg = try config.parseConfig(std.testing.allocator, "{\"autocli_token\": \"abc123\"}");
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("abc123", cfg.autocli_token.?);
}

test "parseConfig still reads the legacy autocli-token key" {
    var cfg = try config.parseConfig(std.testing.allocator, "{\"autocli-token\": \"legacy\"}");
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("legacy", cfg.autocli_token.?);
}

test "parseConfig prefers autocli_token when both spellings are present" {
    var cfg = try config.parseConfig(std.testing.allocator, "{\"autocli_token\": \"current\", \"autocli-token\": \"legacy\"}");
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("current", cfg.autocli_token.?);
}

test "parseConfig keeps the llm block" {
    var cfg = try config.parseConfig(std.testing.allocator, "{\"autocli_token\": \"t\", \"llm\": {\"endpoint\": \"https://api.example.com\", \"apikey\": \"k\", \"modelname\": \"m\"}}");
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expect(cfg.llm.isConfigured());
}

test "parseConfig returns an empty config for malformed JSON" {
    var cfg = try config.parseConfig(std.testing.allocator, "{not json");
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expect(cfg.autocli_token == null);
    try std.testing.expect(!cfg.llm.isConfigured());
}
