//! Bounded connect for `std.http.Client`.
//!
//! `std.http.Client` cannot be given a connect timeout: `std.Io.Threaded`
//! panics on `ConnectOptions.timeout` and `connectTcpOptions` ignores its own
//! `timeout` field, while `HostName.connect` waits for every resolved address
//! before it returns. A blackholed route therefore parks the caller for the
//! kernel's full connect timeout. This module probes the resolved addresses
//! with non-blocking connects under one deadline and hands back the single
//! address that answered, so a request can be opened on a connection that is
//! known to be reachable.

const std = @import("std");

/// True for a loopback literal, which cannot blackhole: connect() either
/// succeeds or is refused at once, so probing it would only open a second
/// connection to the same server.
fn isLoopbackHost(host: []const u8) bool {
    if (std.mem.eql(u8, host, "::1")) return true;
    if (std.mem.eql(u8, host, "localhost")) return true;
    if (!std.mem.startsWith(u8, host, "127.")) return false;
    var it = std.mem.splitScalar(u8, host, '.');
    var parts: usize = 0;
    while (it.next()) |part| {
        if (part.len == 0 or part.len > 3) return false;
        for (part) |c| {
            if (!std.ascii.isDigit(c)) return false;
        }
        parts += 1;
    }
    return parts == 4;
}

const PROBE_BATCH_SIZE: usize = 8;

/// One in-flight non-blocking connect inside a probe batch.
const ProbeSlot = struct {
    fd: std.posix.fd_t = -1,
    ai: ?*std.c.addrinfo = null,
    done: bool = false,
    error_name: []const u8 = "probe-fail",
};

/// Result of a probe batch.
pub const ProbeOutcome = union(enum) {
    /// Text form of an address that accepted a TCP connection inside the
    /// budget. The slice points into the caller-provided buffer.
    address: []const u8,
    /// Short error name for logging.
    failure: []const u8,
};

/// Longest address text this probe writes: an IPv6 literal in full form.
pub const probe_text_len = 45;

/// Text form of `ai`'s address, or null when it cannot be written.
///
/// IPv6 addresses with a non-zero scope id are rejected: their text form needs
/// an interface name (`fe80::1%en0`), which this probe does not track.
fn addressText(ai: *std.c.addrinfo, out: *[probe_text_len]u8) ?[]const u8 {
    const bytes: [*]const u8 = @ptrCast(ai.addr.?);
    if (ai.family == std.c.AF.INET) {
        return std.fmt.bufPrint(out, "{d}.{d}.{d}.{d}", .{ bytes[4], bytes[5], bytes[6], bytes[7] }) catch null;
    }
    const scope_id = std.mem.readInt(u32, bytes[24..28], .little);
    if (scope_id != 0) return null;
    return std.fmt.bufPrint(out, "{x}:{x}:{x}:{x}:{x}:{x}:{x}:{x}", .{
        std.mem.readInt(u16, bytes[8..10], .big),
        std.mem.readInt(u16, bytes[10..12], .big),
        std.mem.readInt(u16, bytes[12..14], .big),
        std.mem.readInt(u16, bytes[14..16], .big),
        std.mem.readInt(u16, bytes[16..18], .big),
        std.mem.readInt(u16, bytes[18..20], .big),
        std.mem.readInt(u16, bytes[20..22], .big),
        std.mem.readInt(u16, bytes[22..24], .big),
    }) catch null;
}

/// Pre-flight connect probe for `host:port`, run on the fetch worker thread
/// before the request is created.
///
/// Why this exists: `std.http.Client`'s connect path has no timeout, and it
/// cannot be given one — `std.Io.Threaded`'s `netConnectIpPosix` panics on
/// `ConnectOptions.timeout` ("TODO implement netConnectIpPosix with timeout"),
/// while `std.http.Client.connectTcpOptions` ignores its own `timeout` field.
/// `HostName.connect` starts a connect to every resolved address, but its
/// `defer` drains the result queue until every attempt finishes, so one
/// blackholed route still blocks the caller for the kernel's full connect
/// timeout. Measured live on macOS against hacker-news.firebaseio.com:443,
/// where two of five resolved addresses are blackholed: `client.request`
/// needed 75 s per attempt and 653 s for a retried item, while curl took
/// 0.8 s. Cancelling the Io future does not interrupt a thread parked in the
/// `connect` syscall either.
///
/// So the probe finds a reachable address itself — non-blocking connects to up
/// to `PROBE_BATCH_SIZE` candidates, polled together under one shared deadline,
/// so a dead route cannot hide a healthy one — and hands the caller its text
/// form. The caller then connects to that single address through
/// `connectTcpOptions`, which keeps TLS SNI and the pool key on the real host
/// name via `proxied_host`.
pub fn probeHealthyAddress(
    host: []const u8,
    port: u16,
    timeout_ms: u64,
    out: *[probe_text_len]u8,
) ProbeOutcome {
    const c = std.c;

    // A loopback literal is returned as it is: connect() to it either succeeds
    // or is refused immediately, so a probe would only open a second
    // connection to the same server.
    if (host.len <= probe_text_len and isLoopbackHost(host)) {
        @memcpy(out[0..host.len], host);
        return .{ .address = out[0..host.len] };
    }

    // getaddrinfo wants NUL-terminated node and service strings. Host names
    // are ASCII, so the raw bytes are copied into a sentinel-terminated buffer.
    var host_buf: [256]u8 = undefined;
    if (host.len == 0 or host.len >= host_buf.len) return .{ .failure = "probe-fail" };
    @memcpy(host_buf[0..host.len], host);
    host_buf[host.len] = 0;
    const node_ptr: [*:0]u8 = host_buf[0..host.len :0].ptr;

    var service_buf: [8]u8 = undefined;
    const service = std.mem.printSentinel(&service_buf, "{d}", .{port}, 0) catch return .{ .failure = "probe-fail" };

    // AI flags default to false/0, but the outer addrinfo fields do not, so
    // every field is spelled out; only family/socktype/protocol are constrained.
    var hints: c.addrinfo = .{
        .flags = .{},
        .family = c.AF.UNSPEC,
        .socktype = c.SOCK.STREAM,
        .protocol = 0,
        .addrlen = 0,
        .canonname = null,
        .addr = null,
        .next = null,
    };

    var res: ?*c.addrinfo = null;
    const eai = c.getaddrinfo(node_ptr, service.ptr, &hints, &res);
    // darwin's EAI is an enum(c_int) without a zero member, so compare against
    // the explicit failure codes; any nonzero value is a resolution failure.
    if (@backingInt(eai) != 0) {
        if (eai == c.EAI.NONAME) return .{ .failure = "dns-noname" };
        if (eai == c.EAI.NODATA) return .{ .failure = "dns-nodata" };
        return .{ .failure = "dns-fail" };
    }
    defer c.freeaddrinfo(res.?);

    const io = std.Io.Threaded.global_single_threaded.io();
    const start_ts = std.Io.Timestamp.now(io, .real);
    var last_error: ?[]const u8 = null;

    // Phase 1: start every candidate connect before waiting on any of them.
    var slots: [PROBE_BATCH_SIZE]ProbeSlot = @splat(.{});
    var pfds: [PROBE_BATCH_SIZE]std.posix.pollfd = @splat(.{
        .fd = -1,
        .events = std.posix.POLL.OUT | std.posix.POLL.ERR,
        .revents = 0,
    });
    var slot_count: usize = 0;
    var healthy: ?[]const u8 = null;

    var node: ?*c.addrinfo = res.?;
    while (node) |ai| : (node = ai.next) {
        if (healthy != null) break;
        if (ai.addr == null) continue;
        const family = ai.family;
        if (family != c.AF.INET and family != c.AF.INET6) continue;
        if (slot_count >= PROBE_BATCH_SIZE) break;

        const fd = c.socket(@intCast(family), c.SOCK.STREAM, 0);
        if (fd < 0) {
            last_error = "socket";
            continue;
        }
        // Non-blocking so connect() returns EINPROGRESS instead of blocking.
        // darwin: O_NONBLOCK is not in std.posix.O; use the raw flag value.
        const fl = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
        if (fl < 0 or c.fcntl(fd, c.F.SETFL, @as(c_int, fl | 0x4)) < 0) {
            _ = c.close(fd);
            last_error = "fcntl";
            continue;
        }

        // Build the sockaddr from the raw bytes getaddrinfo returned, then
        // overwrite the port in network byte order. c.sockaddr's 14-byte data
        // field cannot hold a full IPv6 sockaddr_in6 (28 bytes), so use the
        // std-provided storage buffer (SS_MAXSIZE=128) which is layout-compatible
        // with sockaddr on darwin; the cast back to sockaddr is then safe.
        var sa_storage: c.sockaddr.storage = std.mem.zeroes(c.sockaddr.storage);
        const sa_len: c.socklen_t = @intCast(ai.addrlen);
        // ai.addr points into the getaddrinfo result, which Zig types as
        // *c.sockaddr (16 bytes on darwin) even though the OS wrote a full
        // sockaddr_in6 (28 bytes) there; asBytes clamps to the static type, so
        // copy through an anyopaque pointer to reach the real bytes.
        const ai_bytes: []const u8 = @as([*]const u8, @ptrCast(ai.addr.?))[0..ai.addrlen];
        // storage layout: len(1) + family(1) + padding(126); sockaddr.data maps
        // onto the padding, so write the raw addr bytes at offset 2. getaddrinfo's
        // ai.addr already carries the 2-byte len/family header, so skip it —
        // otherwise every address byte lands 2 bytes late and connect() fails
        // with AFNOSUPPORT (observed live on macOS).
        @memcpy(sa_storage.padding[0 .. ai_bytes.len - 2], ai_bytes[2..]);
        sa_storage.len = @intCast(sa_len);
        sa_storage.family = @intCast(family);
        const sa: *c.sockaddr = @ptrCast(&sa_storage);
        if (family == c.AF.INET) {
            const sin: *c.sockaddr.in = @ptrCast(@alignCast(sa));
            sin.port = std.mem.nativeToBig(u16, port);
        } else {
            const sin6: *c.sockaddr.in6 = @ptrCast(@alignCast(sa));
            sin6.port = std.mem.nativeToBig(u16, port);
        }

        // `sa` is already `*c.sockaddr`; passing `&sa` would hand connect() a pointer
        // to the local pointer variable, and the kernel then reads the pointer value
        // as len/family and rejects it with EAFNOSUPPORT.
        const rc = c.connect(fd, sa, sa_len);
        if (rc == 0) {
            _ = c.close(fd);
            healthy = addressText(ai, out) orelse {
                last_error = "address-text";
                continue;
            };
            break;
        }
        const err = std.posix.errno(rc);
        if (err != .INPROGRESS and err != .AGAIN) {
            _ = c.close(fd);
            last_error = @tagName(err);
            continue;
        }

        slots[slot_count] = .{ .fd = fd, .ai = ai };
        pfds[slot_count].fd = fd;
        slot_count += 1;
    }

    // Phase 2: wait on all in-flight connects together until one wins.
    var remaining = slot_count;
    while (healthy == null and remaining > 0) {
        const elapsed_ms = @divFloor(
            std.Io.Timestamp.now(io, .real).nanoseconds - start_ts.nanoseconds,
            std.time.ns_per_ms,
        );
        if (elapsed_ms >= @as(i96, @intCast(timeout_ms))) {
            // Unblock the in-flight connects so the syscalls return and the
            // fds do not leak. SHUT_RD never closes the fd.
            for (slots[0..slot_count]) |*slot| {
                if (!slot.done) _ = c.shutdown(slot.fd, c.SHUT.RD);
            }
            last_error = "timeout";
            break;
        }

        const prc = std.posix.poll(&pfds, 100);
        if (prc) |n| {
            if (n == 0) continue;
            for (slots[0..slot_count], pfds[0..slot_count]) |*slot, *pfd| {
                if (slot.done) continue;
                if (pfd.revents == 0) continue;
                // darwin reports a refused connect as POLLHUP alone (no POLLERR),
                // so any of these bits ends the wait and SO_ERROR decides.
                const revents = pfd.revents;
                if (revents & std.posix.POLL.NVAL != 0) {
                    slot.error_name = "socket-invalid";
                } else if (revents & (std.posix.POLL.OUT | std.posix.POLL.ERR | std.posix.POLL.HUP) != 0) {
                    const so_err = getSocketError(slot.fd);
                    if (so_err != 0) {
                        slot.error_name = socketErrorName(so_err);
                    } else if (revents & std.posix.POLL.OUT != 0) {
                        if (addressText(slot.ai.?, out)) |text| {
                            healthy = text;
                            break;
                        }
                        slot.error_name = "address-text";
                    } else {
                        slot.error_name = "connect-hup";
                    }
                } else {
                    slot.error_name = "poll-revents";
                }
                slot.done = true;
                last_error = slot.error_name;
                pfd.fd = -1;
                remaining -= 1;
            }
            if (healthy != null) break;
        } else |perr| {
            last_error = @errorName(perr);
            break;
        }
    }

    for (slots[0..slot_count]) |slot| {
        if (slot.fd >= 0) _ = c.close(slot.fd);
    }
    if (healthy) |text| return .{ .address = text };
    return .{ .failure = last_error orelse "probe-fail" };
}

/// Healthy address per host:port, remembered for a short while.
///
/// A per-item fetch probes the same host once per item, and every probe opens
/// up to eight connections that are closed again, so twenty items mean more
/// than a hundred aborted connections. Remembering the address that answered
/// keeps a batch at one probe per host.
pub const ProbeCache = struct {
    const Entry = struct {
        host: [std.Io.net.HostName.max_len]u8 = undefined,
        host_len: usize = 0,
        port: u16 = 0,
        ip: [probe_text_len]u8 = undefined,
        ip_len: usize = 0,
        at_ns: i128 = 0,
        /// Set when the last probe for this host failed. A recent failure is
        /// handed to the other callers instead of making each of them probe
        /// again in turn.
        failed_at_ns: i128 = 0,
        /// True while one caller probes this host; the others wait for it.
        in_progress: bool = false,
    };

    mutex: std.Io.Mutex = .init,
    /// How many probes this cache actually ran; a parallel batch should add
    /// one per host, not one per caller.
    probe_count: std.atomic.Value(usize) = .init(0),
    /// Signalled when a probe finishes, so the waiters look again.
    probe_done: std.Io.Condition = .init,
    entries: [8]Entry = @splat(.{}),
    ttl_ns: i128 = 30 * std.time.ns_per_s,
    /// How long a failed probe is remembered, so a parallel batch does not
    /// probe a dead host once per caller.
    failure_ttl_ns: i128 = 5 * std.time.ns_per_s,

    fn lookupLocked(
        self: *ProbeCache,
        io: std.Io,
        host: []const u8,
        port: u16,
        out: *[probe_text_len]u8,
    ) ?[]const u8 {
        if (host.len > std.Io.net.HostName.max_len) return null;
        const now = std.Io.Timestamp.now(io, .real).nanoseconds;
        for (&self.entries) |*entry| {
            if (entry.in_progress or entry.ip_len == 0) continue;
            if (entry.host_len != host.len or entry.port != port) continue;
            if (!std.mem.eql(u8, entry.host[0..entry.host_len], host)) continue;
            if (now - entry.at_ns > self.ttl_ns) continue;
            @memcpy(out[0..entry.ip_len], entry.ip[0..entry.ip_len]);
            return out[0..entry.ip_len];
        }
        return null;
    }

    /// Copy a remembered address into out; null when there is none or it has
    /// expired.
    pub fn lookup(
        self: *ProbeCache,
        io: std.Io,
        host: []const u8,
        port: u16,
        out: *[probe_text_len]u8,
    ) ?[]const u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.lookupLocked(io, host, port, out);
    }

    /// Recent failure for host:port, so the callers waiting on a probe that
    /// failed do not each start their own.
    fn recentFailureLocked(self: *ProbeCache, io: std.Io, host: []const u8, port: u16) ?[]const u8 {
        if (host.len > std.Io.net.HostName.max_len) return null;
        const now = std.Io.Timestamp.now(io, .real).nanoseconds;
        for (&self.entries) |*entry| {
            if (entry.in_progress or entry.failed_at_ns == 0) continue;
            if (entry.host_len != host.len or entry.port != port) continue;
            if (!std.mem.eql(u8, entry.host[0..entry.host_len], host)) continue;
            if (now - entry.failed_at_ns > self.failure_ttl_ns) continue;
            return "recent-failure";
        }
        return null;
    }

    fn storeLocked(self: *ProbeCache, io: std.Io, host: []const u8, port: u16, ip: []const u8) void {
        if (host.len > std.Io.net.HostName.max_len or ip.len > probe_text_len) return;
        const now = std.Io.Timestamp.now(io, .real).nanoseconds;

        var slot: ?*Entry = null;
        for (&self.entries) |*entry| {
            if (entry.host_len == host.len and entry.port == port and std.mem.eql(u8, entry.host[0..entry.host_len], host)) {
                slot = entry;
                break;
            }
            if (entry.host_len == 0 and slot == null) slot = entry;
        }
        if (slot == null) {
            // Every slot is taken: evict the oldest one that is not mid-probe.
            for (&self.entries) |*entry| {
                if (entry.in_progress) continue;
                if (slot == null or entry.at_ns < slot.?.at_ns) slot = entry;
            }
            if (slot == null) return;
        }

        @memcpy(slot.?.host[0..host.len], host);
        slot.?.host_len = host.len;
        slot.?.port = port;
        @memcpy(slot.?.ip[0..ip.len], ip);
        slot.?.ip_len = ip.len;
        slot.?.at_ns = now;
        slot.?.failed_at_ns = 0;
    }

    pub fn store(self: *ProbeCache, io: std.Io, host: []const u8, port: u16, ip: []const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.storeLocked(io, host, port, ip);
    }

    pub fn invalidate(self: *ProbeCache, io: std.Io, host: []const u8, port: u16) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (&self.entries) |*entry| {
            if (entry.in_progress) continue;
            if (entry.host_len != host.len or entry.port != port) continue;
            if (!std.mem.eql(u8, entry.host[0..entry.host_len], host)) continue;
            entry.host_len = 0;
            entry.ip_len = 0;
            entry.failed_at_ns = 0;
        }
    }

    /// Claim the entry for host:port so only this caller probes it; null when
    /// another caller is already probing it or every slot is busy.
    fn claimLocked(self: *ProbeCache, host: []const u8, port: u16) ?*Entry {
        if (host.len > std.Io.net.HostName.max_len) return null;

        var free_slot: ?*Entry = null;
        for (&self.entries) |*entry| {
            if (entry.host_len == host.len and entry.port == port and std.mem.eql(u8, entry.host[0..entry.host_len], host)) {
                if (entry.in_progress) return null;
                entry.in_progress = true;
                entry.ip_len = 0;
                entry.failed_at_ns = 0;
                return entry;
            }
            if (entry.host_len == 0 and free_slot == null) free_slot = entry;
        }

        var slot = free_slot orelse blk: {
            var oldest: ?*Entry = null;
            for (&self.entries) |*entry| {
                if (entry.in_progress) continue;
                if (oldest == null or entry.at_ns < oldest.?.at_ns) oldest = entry;
            }
            break :blk oldest orelse return null;
        };

        @memcpy(slot.host[0..host.len], host);
        slot.host_len = host.len;
        slot.port = port;
        slot.ip_len = 0;
        slot.at_ns = 0;
        slot.failed_at_ns = 0;
        slot.in_progress = true;
        return slot;
    }

    /// Address to connect to for host:port: a remembered one, or the result of
    /// a probe this call runs while the other callers wait for it. This keeps a
    /// parallel batch at one probe per host instead of one per worker.
    pub fn resolve(
        self: *ProbeCache,
        io: std.Io,
        host: []const u8,
        port: u16,
        timeout_ms: u64,
        out: *[probe_text_len]u8,
    ) ProbeOutcome {
        // A host that does not fit an entry is probed without the cache.
        if (host.len > std.Io.net.HostName.max_len) {
            return probeHealthyAddress(host, port, timeout_ms, out);
        }

        // A caller that waited for a probe which failed does not start its own;
        // a caller that arrives later still probes, so a retry is not skipped.
        var waited = false;
        while (true) {
            self.mutex.lockUncancelable(io);
            if (self.lookupLocked(io, host, port, out)) |hit| {
                self.mutex.unlock(io);
                return .{ .address = hit };
            }
            if (waited) {
                if (self.recentFailureLocked(io, host, port)) |name| {
                    self.mutex.unlock(io);
                    return .{ .failure = name };
                }
            }
            const slot = self.claimLocked(host, port);
            if (slot == null) {
                // Another caller is probing this host: wait for its result,
                // then look again.
                self.probe_done.waitUncancelable(io, &self.mutex);
                self.mutex.unlock(io);
                waited = true;
                continue;
            }
            self.mutex.unlock(io);

            _ = self.probe_count.fetchAdd(1, .monotonic);
            const outcome = probeHealthyAddress(host, port, timeout_ms, out);

            self.mutex.lockUncancelable(io);
            slot.?.in_progress = false;
            if (outcome == .address) {
                self.storeLocked(io, host, port, outcome.address);
            } else {
                slot.?.failed_at_ns = std.Io.Timestamp.now(io, .real).nanoseconds;
            }
            self.probe_done.broadcast(io);
            self.mutex.unlock(io);
            return outcome;
        }
    }
};

fn getSocketError(fd: std.posix.fd_t) i32 {
    var err: i32 = 0;
    var len: std.c.socklen_t = @sizeOf(i32);
    const rc = std.c.getsockopt(fd, std.c.SOL.SOCKET, std.c.SO.ERROR, @ptrCast(&err), &len);
    if (rc < 0) return 0;
    return err;
}

fn socketErrorName(err: i32) []const u8 {
    // getsockopt returns a raw errno. Compare integers instead of building a
    // std.c.E value: an errno this build does not know would be illegal
    // behaviour in a safe build.
    const e = std.c.E;
    if (err == @backingInt(e.CONNREFUSED)) return "connect-refused";
    if (err == @backingInt(e.HOSTUNREACH)) return "host-unreachable";
    if (err == @backingInt(e.NETUNREACH)) return "network-unreachable";
    if (err == @backingInt(e.TIMEDOUT)) return "connect-timeout";
    if (err == @backingInt(e.CONNRESET)) return "connect-reset";
    if (err == @backingInt(e.ACCES)) return "access-denied";
    return "connect-fail";
}

/// `connectTcpOptions` builds the TLS connection itself and asserts that
/// `client.now` is non-null; `client.request` normally primes the certificate
/// bundle first. Prime it here so a probed connection can be created before the
/// request, mirroring what `request` does for HTTPS.
pub fn ensureTlsReady(client: *std.http.Client) !void {
    if (std.http.Client.disable_tls) return;
    const io = client.io;
    {
        try client.ca_bundle_lock.lockShared(io);
        defer client.ca_bundle_lock.unlockShared(io);
        if (client.now != null) return;
    }
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = std.Io.Clock.real.now(io);
    bundle.rescan(client.allocator, io, now) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return error.CertificateBundleLoadFailure,
    };
    try client.ca_bundle_lock.lock(io);
    defer client.ca_bundle_lock.unlock(io);
    client.now = now;
    std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
}

pub const ProbedRequestError = std.http.Client.RequestError;

/// Open a request on a connection the connect probe validated.
///
/// `timeout_ms` bounds the probe; `cache` is optional and lets a batch of
/// requests to one host probe it once.
pub fn requestProbed(
    client: *std.http.Client,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
    timeout_ms: u64,
    cache: ?*ProbeCache,
) ProbedRequestError!std.http.Client.Request {
    const tls = std.mem.eql(u8, uri.scheme, "https") or std.mem.eql(u8, uri.scheme, "wss");
    const port: u16 = uri.port orelse if (tls) 443 else 80;

    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host_name = std.Io.net.HostName.fromUri(uri, &host_buf) catch return error.UriMissingHost;

    var probe_text: [probe_text_len]u8 = undefined;
    const probed = if (cache) |c|
        c.resolve(client.io, host_name.bytes, port, timeout_ms, &probe_text)
    else
        probeHealthyAddress(host_name.bytes, port, timeout_ms, &probe_text);
    const ip_text = switch (probed) {
        .address => |text| text,
        .failure => return error.Timeout,
    };

    if (tls) ensureTlsReady(client) catch return error.CertificateBundleLoadFailure;
    const conn = client.connectTcpOptions(.{
        .host = .{ .bytes = ip_text },
        .port = port,
        .protocol = if (tls) .tls else .plain,
        .proxied_host = host_name,
        .proxied_port = port,
    }) catch |err| {
        if (cache) |c| c.invalidate(client.io, host_name.bytes, port);
        return err;
    };

    var opts = options;
    opts.connection = conn;
    return client.request(method, uri, opts);
}

test "probeHealthyAddress picks a listening port and requestProbed reports a closed one" {
    const c = std.c;
    const lfd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    try std.testing.expect(lfd >= 0);
    defer _ = c.close(lfd);

    var addr: c.sockaddr.in = .{
        .len = @sizeOf(c.sockaddr.in),
        .family = c.AF.INET,
        .port = 0,
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
        .zero = @splat(0),
    };
    try std.testing.expectEqual(@as(c_int, 0), c.bind(lfd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)));
    try std.testing.expectEqual(@as(c_int, 0), c.listen(lfd, 8));

    var bound: c.sockaddr.in = undefined;
    var bound_len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try std.testing.expectEqual(@as(c_int, 0), c.getsockname(lfd, @ptrCast(&bound), &bound_len));
    const open_port = std.mem.bigToNative(u16, bound.port);

    var text: [probe_text_len]u8 = undefined;
    switch (probeHealthyAddress("127.0.0.1", open_port, 2_000, &text)) {
        .address => |ip| try std.testing.expectEqualStrings("127.0.0.1", ip),
        .failure => return error.TestUnexpectedResult,
    }

    // Bind a second port and release it, so nothing is listening there.
    const cfd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    try std.testing.expect(cfd >= 0);
    try std.testing.expectEqual(@as(c_int, 0), c.bind(cfd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)));
    var closed_bound: c.sockaddr.in = undefined;
    var closed_len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try std.testing.expectEqual(@as(c_int, 0), c.getsockname(cfd, @ptrCast(&closed_bound), &closed_len));
    const closed_port = std.mem.bigToNative(u16, closed_bound.port);
    _ = c.close(cfd);

    // A loopback literal is returned without probing, so the real connect is
    // what reports the closed port — and it does so immediately.
    switch (probeHealthyAddress("127.0.0.1", closed_port, 2_000, &text)) {
        .address => |ip| try std.testing.expectEqualStrings("127.0.0.1", ip),
        .failure => return error.TestUnexpectedResult,
    }

    var client: std.http.Client = .{
        .allocator = std.testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
    };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{closed_port});
    const uri = try std.Uri.parse(url);
    try std.testing.expectError(
        error.ConnectionRefused,
        requestProbed(&client, .GET, uri, .{}, 2_000, null),
    );
}

test "probeHealthyAddress stays inside its budget on a blackholed route" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const t0 = std.Io.Timestamp.now(io, .real).nanoseconds;
    var text: [probe_text_len]u8 = undefined;
    _ = probeHealthyAddress("192.0.2.1", 443, 700, &text);
    const elapsed_ms = @divFloor(std.Io.Timestamp.now(io, .real).nanoseconds - t0, std.time.ns_per_ms);
    try std.testing.expect(elapsed_ms < 3_000);
}

test "probe cache remembers an address per host and forgets it on invalidate" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var cache: ProbeCache = .{};

    var out: [probe_text_len]u8 = undefined;
    try std.testing.expect(cache.lookup(io, "example.com", 443, &out) == null);

    cache.store(io, "example.com", 443, "203.0.113.7");
    const hit = cache.lookup(io, "example.com", 443, &out) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("203.0.113.7", hit);

    // A different port or host is a different entry.
    try std.testing.expect(cache.lookup(io, "example.com", 80, &out) == null);
    try std.testing.expect(cache.lookup(io, "other.example", 443, &out) == null);

    cache.invalidate(io, "example.com", 443);
    try std.testing.expect(cache.lookup(io, "example.com", 443, &out) == null);
}

test "ensureTlsReady primes the certificate bundle and stays idempotent" {
    var client: std.http.Client = .{
        .allocator = std.testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
    };
    defer client.deinit();

    try std.testing.expect(client.now == null);
    try ensureTlsReady(&client);
    try std.testing.expect(client.now != null);

    // The second call must take the fast path and not rescan.
    try ensureTlsReady(&client);
}

test "resolve probes a host once for concurrent callers" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var cache: ProbeCache = .{};

    const Worker = struct {
        cache: *ProbeCache,
        io: std.Io,
        out: [probe_text_len]u8 = undefined,
        ok: bool = false,

        fn run(self: *@This()) void {
            const outcome = self.cache.resolve(self.io, "127.0.0.1", 80, 1_000, &self.out);
            self.ok = outcome == .address;
        }
    };

    var workers: [8]Worker = undefined;
    var threads: [8]std.Thread = undefined;
    for (&workers, &threads) |*worker, *thread| {
        worker.* = .{ .cache = &cache, .io = io };
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
    }
    for (threads) |thread| thread.join();

    for (workers) |worker| try std.testing.expect(worker.ok);
    try std.testing.expectEqual(@as(usize, 1), cache.probe_count.load(.monotonic));
}

test "a caller that waited for a failed probe does not probe again" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var cache: ProbeCache = .{};

    const Worker = struct {
        cache: *ProbeCache,
        io: std.Io,
        out: [probe_text_len]u8 = undefined,
        failed: bool = false,

        fn run(self: *@This()) void {
            // 192.0.2.1 is blackholed, so every probe fails.
            const outcome = self.cache.resolve(self.io, "192.0.2.1", 443, 300, &self.out);
            self.failed = outcome == .failure;
        }
    };

    var workers: [4]Worker = undefined;
    var threads: [4]std.Thread = undefined;
    for (&workers, &threads) |*worker, *thread| {
        worker.* = .{ .cache = &cache, .io = io };
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
    }
    for (threads) |thread| thread.join();

    for (workers) |worker| try std.testing.expect(worker.failed);
    try std.testing.expect(cache.probe_count.load(.monotonic) <= 2);
}
