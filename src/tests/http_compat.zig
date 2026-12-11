const std = @import("std");
const core = @import("core");

/// Regression tests for std.http behaviour that changed in Zig 0.17.1.
///
/// Two upstream fixes are covered here:
///
/// 1. `std.http.Client.sendBodilessUnflushed` used to assert
///    `!method.requestHasBody()`. A POST without a body therefore panicked
///    under 0.17.0. 0.17.1 dropped the assertion, and the fetch pipeline
///    sends bodiless POST requests.
/// 2. `std.http.Client` now tracks `payload_pending` so a connection only
///    returns to the pool once the request payload has actually been sent.
///    Sending a body and then reading the response must still work.
const Method = enum(u8) { none = 0, get = 1, post = 2 };

/// A minimal HTTP server that answers every request with a fixed JSON body
/// and records what the client sent.
const TestServer = struct {
    port: u16 = 0,
    thread: std.Thread = undefined,
    seen_method: std.atomic.Value(u8) = .init(0),
    seen_body_len: std.atomic.Value(usize) = .init(0),

    fn start(self: *TestServer, io: std.Io) !void {
        const addr = std.Io.net.IpAddress{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
        var server = try addr.listen(io, .{ .reuse_address = true });
        errdefer server.deinit(io);

        // Port 0 asks the OS for an ephemeral port; read it back off the socket.
        const bound = server.socket.address;
        self.port = switch (bound) {
            .ip4 => |a| a.port,
            else => return error.UnexpectedAddressFamily,
        };

        // The server outlives this function, so it must not live on the stack.
        const server_ptr = try std.testing.allocator.create(std.Io.net.Server);
        errdefer std.testing.allocator.destroy(server_ptr);
        server_ptr.* = server;

        self.thread = std.Thread.spawn(.{}, serve, .{ self, io, server_ptr }) catch {
            std.testing.allocator.destroy(server_ptr);
            return error.ThreadSpawnFailed;
        };
    }

    /// Serve exactly one connection and then return, so the test can join
    /// the thread and let it release its allocations deterministically.
    fn serve(self: *TestServer, io: std.Io, server: *std.Io.net.Server) void {
        defer {
            server.deinit(io);
            std.testing.allocator.destroy(server);
        }
        const stream = server.accept(io) catch return;
        self.handleConnection(io, stream);
    }

    fn handleConnection(self: *TestServer, io: std.Io, stream: std.Io.net.Stream) void {
        defer stream.close(io);

        var read_buf: [4096]u8 = undefined;
        var write_buf: [4096]u8 = undefined;
        var stream_reader = stream.reader(io, &read_buf);
        var stream_writer = stream.writer(io, &write_buf);
        var http_server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);

        while (true) {
            var request = http_server.receiveHead() catch return;

            self.seen_method.store(switch (request.head.method) {
                .GET => @backingInt(Method.get),
                .POST => @backingInt(Method.post),
                else => @backingInt(Method.none),
            }, .release);

            // Read the request body when one was announced. Under 0.17.1
            // `readerExpectNone` returns an ending reader for bodiless requests.
            var body_buf: [4096]u8 = undefined;
            const body_reader = request.readerExpectNone(&body_buf);
            const body = body_reader.allocRemaining(std.testing.allocator, std.Io.Limit.limited(64 * 1024)) catch {
                return;
            };
            defer std.testing.allocator.free(body);
            self.seen_body_len.store(body.len, .release);

            const headers = [_]std.http.Header{
                .{ .name = "content-type", .value = "application/json" },
            };
            request.respond("{\"ok\":true}", .{ .extra_headers = &headers }) catch return;
        }
    }
};

/// Send one request through the project's HTTP layer and return the response body.
fn sendRequest(
    io: std.Io,
    allocator: std.mem.Allocator,
    port: u16,
    method: std.http.Method,
    body: ?[]const u8,
) ![]u8 {
    var client = std.http.Client{ .allocator = allocator, .io = io };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/echo", .{port});
    const uri = try std.Uri.parse(url);

    var req = try core.requestWithTimeout(&client, method, uri, .{}, 5000);
    defer req.deinit();

    if (body) |b| {
        req.sendBodyComplete(@constCast(b)) catch return error.SendFailed;
    } else {
        // A bodiless POST: this panicked under Zig 0.17.0.
        req.sendBodiless() catch return error.SendFailed;
    }

    var redirect_buffer: [1024]u8 = undefined;
    var response = req.receiveHead(&redirect_buffer) catch return error.ReceiveFailed;
    if (response.head.status != .ok) return error.BadStatus;

    var transfer_buffer: [64]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    return reader.allocRemaining(allocator, std.Io.Limit.limited(64 * 1024)) catch return error.ReadFailed;
}

test "POST without a body does not panic and reaches the server" {
    const io = std.testing.io;
    var server = TestServer{};
    try server.start(io);

    const body = try sendRequest(io, std.testing.allocator, server.port, .POST, null);
    defer std.testing.allocator.free(body);

    try std.testing.expectEqualStrings("{\"ok\":true}", body);
    try std.testing.expectEqual(Method.post, @as(Method, @fromBackingInt(@intCast(server.seen_method.load(.acquire)))));
    try std.testing.expectEqual(@as(usize, 0), server.seen_body_len.load(.acquire));

    server.thread.join();
}

test "POST with a body sends the payload and reads the response" {
    const io = std.testing.io;
    var server = TestServer{};
    try server.start(io);

    const payload = "{\"cmd\":\"ping\"}";
    const body = try sendRequest(io, std.testing.allocator, server.port, .POST, payload);
    defer std.testing.allocator.free(body);

    try std.testing.expectEqualStrings("{\"ok\":true}", body);
    try std.testing.expectEqual(Method.post, @as(Method, @fromBackingInt(@intCast(server.seen_method.load(.acquire)))));
    try std.testing.expectEqual(payload.len, server.seen_body_len.load(.acquire));

    server.thread.join();
}

test "GET requests still work after the 0.17.1 client changes" {
    const io = std.testing.io;
    var server = TestServer{};
    try server.start(io);

    const body = try sendRequest(io, std.testing.allocator, server.port, .GET, null);
    defer std.testing.allocator.free(body);

    try std.testing.expectEqualStrings("{\"ok\":true}", body);
    try std.testing.expectEqual(Method.get, @as(Method, @fromBackingInt(@intCast(server.seen_method.load(.acquire)))));

    server.thread.join();
}
