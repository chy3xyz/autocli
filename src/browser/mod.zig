const std = @import("std");

pub const DaemonCommand = @import("types.zig").DaemonCommand;
pub const DaemonResult = @import("types.zig").DaemonResult;
pub const DaemonStatus = @import("types.zig").DaemonStatus;
pub const DaemonClient = @import("client.zig").DaemonClient;
pub const DaemonPageState = @import("page.zig").DaemonPageState;
pub const makeIPage = @import("page.zig").makeIPage;
pub const BrowserBridge = @import("bridge.zig").BrowserBridge;
pub const Daemon = @import("daemon.zig").Daemon;
pub const CdpPage = @import("cdp.zig").CdpPage;
pub const CdpClient = @import("cdp.zig").CdpClient;
pub const discoverCdpWsUrl = @import("cdp.zig").discoverCdpWsUrl;
pub const dom = @import("dom.zig");
pub const stealth = @import("stealth.zig");
pub const SandboxPage = @import("sandbox.zig").SandboxPage;

// Pull the unit tests of every browser file into `zig build test`.
test {
    _ = @import("dom.zig");
    _ = @import("sandbox.zig");
    _ = @import("cdp.zig");
    _ = @import("page.zig");
    _ = @import("client.zig");
    _ = @import("daemon.zig");
    _ = @import("bridge.zig");
    _ = @import("stealth.zig");
    _ = @import("types.zig");
}
