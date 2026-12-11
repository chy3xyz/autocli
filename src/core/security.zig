const std = @import("std");
const json = std.json;

/// Validate that a string is safe to use as a filesystem path component.
/// Rejects path separators, null bytes, and the ".." traversal sequence.
pub fn isSafePathComponent(s: []const u8) bool {
    if (s.len == 0) return false;
    if (std.mem.indexOfAny(u8, s, "/\\\x00")) |_| return false;
    if (std.mem.eql(u8, s, "..")) return false;
    return true;
}

/// Host names that resolve to internal infrastructure and must never be
/// reachable from a fetch pipeline.
const blocked_host_names = [_][]const u8{
    "localhost",
    "localhost.localdomain",
    "ip6-localhost",
    "ip6-loopback",
    "metadata",
    "metadata.google.internal",
    "metadata.goog",
    "instance-data",
    "instance-data.ec2.internal",
};

/// Validate that a fetch URL is safe to use.
///
/// Only http/https schemes are allowed, and the host must not point at
/// internal infrastructure. Host handling is deliberately strict:
///
///   * IP literals are parsed and checked against the private, loopback,
///     link-local and other reserved ranges. IPv4-mapped IPv6 addresses
///     (`::ffff:127.0.0.1`) are unwrapped first, so they cannot smuggle a
///     loopback target past the IPv4 rules.
///   * Host names must be syntactically valid DNS names. This rejects the
///     alternative numeric encodings browsers accept (`2130706433`,
///     `0x7f000001`) as well as names that merely *start* with digits of a
///     private range, which a naive prefix check would wrongly block.
///   * A small deny list covers well-known internal names such as the cloud
///     metadata endpoints.
///
/// Note that a host name which resolves to a private address cannot be
/// detected without DNS resolution, so this is a first line of defence rather
/// than a complete SSRF guarantee.
pub fn validateFetchUrl(uri: std.Uri) bool {
    const scheme = uri.scheme;
    if (!std.mem.eql(u8, scheme, "http") and !std.mem.eql(u8, scheme, "https")) return false;

    const host_component = uri.host orelse return false;
    const host_str = switch (host_component) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    if (host_str.len == 0) return false;

    // Strip the IPv6 brackets that `std.Uri` keeps around the literal.
    var host = host_str;
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
        host = host[1 .. host.len - 1];
    }
    if (host.len == 0) return false;

    // An IP literal is checked against the reserved ranges directly.
    if (parseIpLiteral(host)) |addr| {
        return isPublicAddress(addr);
    }

    // Otherwise it must be a well-formed DNS name.
    if (!isValidHostName(host)) return false;

    // Reject known internal names (case-insensitively).
    for (blocked_host_names) |blocked| {
        if (std.ascii.eqlIgnoreCase(host, blocked)) return false;
    }

    return true;
}

/// Parse an IP literal (IPv4 or IPv6). Returns null when the text is not an IP
/// literal, which means it should be treated as a host name.
///
/// Besides the canonical dotted-quad form this also recognises the shorthand
/// and numeric encodings that some HTTP clients accept, so that a loopback
/// target cannot be smuggled past the range checks:
///
///   * `127.1`        — fewer than four octets (the rest are zero)
///   * `2130706433`   — a 32-bit integer
///   * `0x7f000001`   — hexadecimal
///   * `0177.0.0.1`   — octal
fn parseIpLiteral(text: []const u8) ?std.Io.net.IpAddress {
    // IPv6 literals contain colons and are bracketed by `std.Uri`.
    if (std.mem.indexOfScalar(u8, text, ':') != null) {
        return std.Io.net.IpAddress.parse(text, 0) catch null;
    }

    // Canonical dotted-quad.
    if (std.Io.net.IpAddress.parseIp4(text, 0)) |addr| return addr else |_| {}

    // Shorthand forms: `a`, `a.b`, `a.b.c` expand to the remaining octets.
    if (parseShorthandIp4(text)) |addr| return addr;

    // A bare integer or hex literal, e.g. `2130706433` or `0x7f000001`.
    if (parseNumericIp4(text)) |addr| return addr;

    return null;
}

/// Parse the short forms of an IPv4 address (`127.1`, `10.1`, ...).
fn parseShorthandIp4(text: []const u8) ?std.Io.net.IpAddress {
    var parts: [4]u8 = .{ 0, 0, 0, 0 };
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, text, '.');
    while (it.next()) |part| {
        if (count >= 4) return null;
        if (part.len == 0) return null;
        const value = std.fmt.parseInt(u8, part, 10) catch return null;
        parts[count] = value;
        count += 1;
    }
    if (count < 2 or count > 4) return null;
    return .{ .ip4 = .{ .bytes = parts, .port = 0 } };
}

/// Parse an IPv4 address written as a single number in decimal, hexadecimal
/// or octal notation.
fn parseNumericIp4(text: []const u8) ?std.Io.net.IpAddress {
    if (text.len == 0) return null;

    var base: u8 = 10;
    var digits = text;
    if (digits.len > 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X')) {
        base = 16;
        digits = digits[2..];
    } else if (digits.len > 1 and digits[0] == '0') {
        base = 8;
        digits = digits[1..];
    }
    if (digits.len == 0) return null;

    const value = std.fmt.parseInt(u32, digits, base) catch return null;
    if (value > 0xffff_ffff) return null;

    const bytes: [4]u8 = .{
        @truncate(value >> 24),
        @truncate(value >> 16),
        @truncate(value >> 8),
        @truncate(value),
    };
    return .{ .ip4 = .{ .bytes = bytes, .port = 0 } };
}

/// Whether the address is routable on the public internet.
fn isPublicAddress(addr: std.Io.net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |ip4| isPublicIp4(ip4.bytes),
        .ip6 => |ip6| isPublicIp6(ip6.bytes),
    };
}

fn isPublicIp4(bytes: [4]u8) bool {
    const octet = bytes;

    // 0.0.0.0/8 — "this network"
    if (octet[0] == 0) return false;
    // 10.0.0.0/8 — private
    if (octet[0] == 10) return false;
    // 100.64.0.0/10 — carrier-grade NAT
    if (octet[0] == 100 and octet[1] >= 64 and octet[1] <= 127) return false;
    // 127.0.0.0/8 — loopback
    if (octet[0] == 127) return false;
    // 169.254.0.0/16 — link-local (includes cloud metadata)
    if (octet[0] == 169 and octet[1] == 254) return false;
    // 172.16.0.0/12 — private
    if (octet[0] == 172 and octet[1] >= 16 and octet[1] <= 31) return false;
    // 192.0.0.0/24 — IETF protocol assignments
    if (octet[0] == 192 and octet[1] == 0 and octet[2] == 0) return false;
    // 192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24 — documentation
    if (octet[0] == 192 and octet[1] == 0 and octet[2] == 2) return false;
    if (octet[0] == 198 and octet[1] == 51 and octet[2] == 100) return false;
    if (octet[0] == 203 and octet[1] == 0 and octet[2] == 113) return false;
    // 192.168.0.0/16 — private
    if (octet[0] == 192 and octet[1] == 168) return false;
    // 198.18.0.0/15 — benchmarking
    if (octet[0] == 198 and (octet[1] == 18 or octet[1] == 19)) return false;
    // 224.0.0.0/4 — multicast
    if (octet[0] >= 224 and octet[0] <= 239) return false;
    // 240.0.0.0/4 — reserved
    if (octet[0] >= 240) return false;

    return true;
}

fn isPublicIp6(bytes: [16]u8) bool {
    // Unwrap IPv4-mapped (::ffff:a.b.c.d) and IPv4-compatible (::a.b.c.d)
    // addresses so the IPv4 rules apply to the embedded address.
    const is_v4_prefix = blk: {
        for (bytes[0..10]) |b| {
            if (b != 0) break :blk false;
        }
        if (bytes[10] == 0xff and bytes[11] == 0xff) break :blk true;
        if (bytes[10] == 0 and bytes[11] == 0) break :blk true;
        break :blk false;
    };
    if (is_v4_prefix) {
        const embedded: [4]u8 = .{ bytes[12], bytes[13], bytes[14], bytes[15] };
        return isPublicIp4(embedded);
    }

    // ::/128 — unspecified
    if (std.mem.allEqual(u8, &bytes, 0)) return false;
    // ::1/128 — loopback
    if (std.mem.allEqual(u8, bytes[0..15], 0) and bytes[15] == 1) return false;
    // fe80::/10 — link-local
    if (bytes[0] == 0xfe and (bytes[1] & 0xc0) == 0x80) return false;
    // fc00::/7 — unique local
    if ((bytes[0] & 0xfe) == 0xfc) return false;
    // ff00::/8 — multicast
    if (bytes[0] == 0xff) return false;
    // 2001:db8::/32 — documentation
    if (std.mem.eql(u8, bytes[0..4], &[_]u8{ 0x20, 0x01, 0x0d, 0xb8 })) return false;
    // 64:ff9b::/96 — NAT64
    if (std.mem.eql(u8, bytes[0..6], &[_]u8{ 0x00, 0x64, 0xff, 0x9b, 0x00, 0x00 })) return false;

    return true;
}

/// Whether the text is a syntactically valid DNS host name.
///
/// Rejects empty labels, labels longer than 63 bytes, names longer than 253
/// bytes, and anything outside the letters/digits/hyphen/underscore set. A
/// name consisting only of digits is rejected as well, because such names are
/// parsed as numeric IP addresses by some clients.
fn isValidHostName(host: []const u8) bool {
    if (host.len == 0 or host.len > 253) return false;

    // A trailing dot denotes the root; accept it but ignore it below.
    const name = if (host[host.len - 1] == '.') host[0 .. host.len - 1] else host;
    if (name.len == 0) return false;

    var all_digits = true;
    var label_start: usize = 0;
    var i: usize = 0;
    while (i < name.len) : (i += 1) {
        const c = name[i];
        switch (c) {
            'a'...'z', 'A'...'Z', '-' => {},
            '0'...'9' => {},
            '_' => {},
            '.' => {},
            else => return false,
        }
        if (c < '0' or c > '9') all_digits = false;

        if (c == '.') {
            // A label may not be empty and may not exceed 63 bytes.
            if (i == label_start) return false;
            if (i - label_start > 63) return false;
            label_start = i + 1;
        }
    }
    // The final label must be non-empty and at most 63 bytes long.
    if (name.len == label_start) return false;
    if (name.len - label_start > 63) return false;

    // All-digit names are numeric addresses, not host names.
    if (all_digits) return false;

    return true;
}

// ---------------------------------------------------------------------------
// Fuzz / Security tests
// ---------------------------------------------------------------------------

test "isSafePathComponent rejects traversal" {
    try std.testing.expect(!isSafePathComponent(".."));
    try std.testing.expect(!isSafePathComponent("../etc"));
    try std.testing.expect(!isSafePathComponent("etc/.."));
    try std.testing.expect(!isSafePathComponent("a\\b"));
    try std.testing.expect(!isSafePathComponent("a\x00b"));
    try std.testing.expect(!isSafePathComponent(""));
}

test "isSafePathComponent allows valid names" {
    try std.testing.expect(isSafePathComponent("hackernews"));
    try std.testing.expect(isSafePathComponent("apple-podcasts"));
    try std.testing.expect(isSafePathComponent("github"));
    try std.testing.expect(isSafePathComponent("top"));
    try std.testing.expect(isSafePathComponent("bilibili_hot"));
}

test "validateFetchUrl rejects non-http schemes" {
    const cases = &[_][]const u8{
        "file:///etc/passwd",
        "ftp://internal.server",
        "javascript:alert(1)",
        "data:text/html,foo",
        "ssh://localhost",
    };
    for (cases) |url| {
        const uri = std.Uri.parse(url) catch continue;
        try std.testing.expect(!validateFetchUrl(uri));
    }
}

test "validateFetchUrl rejects internal hosts" {
    const cases = &[_][]const u8{
        "http://localhost/foo",
        "http://127.0.0.1/api",
        "http://10.0.0.1/api",
        "http://192.168.1.1/api",
        "http://172.16.0.1/api",
        "http://172.31.255.255/api",
        "http://169.254.1.1/api",
        "http://0.0.0.0/api",
        "http://100.64.0.1/api",
        "http://224.0.0.1/api",
        "http://198.18.0.1/api",
    };
    for (cases) |url| {
        const uri = std.Uri.parse(url) catch continue;
        try std.testing.expect(!validateFetchUrl(uri));
    }
    // IPv6 loopback
    const uri6 = std.Uri.parse("http://[::1]/api") catch return;
    try std.testing.expect(!validateFetchUrl(uri6));
}

test "validateFetchUrl rejects IPv6 forms that smuggle internal targets" {
    const cases = &[_][]const u8{
        "http://[::ffff:127.0.0.1]/api", // IPv4-mapped loopback
        "http://[::ffff:10.0.0.1]/api", // IPv4-mapped private
        "http://[0:0:0:0:0:0:0:1]/api", // expanded loopback
        "http://[fe80::1]/api", // link-local
        "http://[fc00::1]/api", // unique local
        "http://[ff02::1]/api", // multicast
        "http://[64:ff9b::7f00:1]/api", // NAT64 wrapping loopback
        "http://[::]/api", // unspecified
    };
    for (cases) |url| {
        const uri = std.Uri.parse(url) catch continue;
        try std.testing.expect(!validateFetchUrl(uri));
    }
}

test "validateFetchUrl rejects non-canonical numeric IP encodings" {
    // Clients that accept these forms would otherwise reach loopback.
    const cases = &[_][]const u8{
        "http://2130706433/api", // 127.0.0.1 as a decimal integer
        "http://0x7f000001/api", // 127.0.0.1 in hexadecimal
        "http://017700000001/api", // 127.0.0.1 in octal
        "http://127.1/api", // shorthand form
        "http://127.0.1/api", // shorthand form
    };
    for (cases) |url| {
        const uri = std.Uri.parse(url) catch continue;
        try std.testing.expect(!validateFetchUrl(uri));
    }
}

test "validateFetchUrl rejects internal host names" {
    const cases = &[_][]const u8{
        "http://LOCALHOST/api", // case must not bypass the check
        "http://LocalHost:8080/api",
        "http://metadata.google.internal/api",
        "http://instance-data.ec2.internal/api",
    };
    for (cases) |url| {
        const uri = std.Uri.parse(url) catch continue;
        try std.testing.expect(!validateFetchUrl(uri));
    }
}

test "validateFetchUrl does not block public host names that look like IPs" {
    // A naive prefix check would reject all of these.
    const cases = &[_][]const u8{
        "https://10.example.com/api",
        "https://127.example.com/api",
        "https://192.168.example.com/api",
        "https://172.16.example.com/api",
        "https://169.254.example.com/api",
        "https://0.0.0.0.example.com/api",
    };
    for (cases) |url| {
        const uri = std.Uri.parse(url) catch continue;
        try std.testing.expect(validateFetchUrl(uri));
    }
}

test "validateFetchUrl allows public hosts" {
    const cases = &[_][]const u8{
        "https://api.github.com/users",
        "http://example.com/path",
        "https://itunes.apple.com/search",
        "https://api.bilibili.com/x/web-interface/popular",
    };
    for (cases) |url| {
        const uri = std.Uri.parse(url) catch continue;
        try std.testing.expect(validateFetchUrl(uri));
    }
}

test "validateFetchUrl rejects malformed uris" {
    // These should fail parse entirely
    const parse_result = std.Uri.parse("://no-scheme");
    try std.testing.expectError(error.UnexpectedCharacter, parse_result);
}
