pub const Strategy = @import("strategy.zig").Strategy;
pub const CliCommand = @import("command.zig").CliCommand;
pub const freeCliCommand = @import("command.zig").freeCliCommand;
pub const freeJsonValue = @import("command.zig").freeJsonValue;
pub const Registry = @import("registry.zig").Registry;
pub const CliError = @import("error.zig").CliError;
pub const IPage = @import("ipage.zig").IPage;
pub const ArgDef = @import("argdef.zig").ArgDef;
pub const ArgType = @import("argdef.zig").ArgType;
pub const NavigateBefore = @import("command.zig").NavigateBefore;

// Re-export page types
pub const GotoOptions = @import("ipage.zig").GotoOptions;
pub const CookieOptions = @import("ipage.zig").CookieOptions;
pub const Cookie = @import("ipage.zig").Cookie;
pub const SnapshotOptions = @import("ipage.zig").SnapshotOptions;
pub const ScrollDirection = @import("ipage.zig").ScrollDirection;
pub const AutoScrollOptions = @import("ipage.zig").AutoScrollOptions;
pub const WaitOptions = @import("ipage.zig").WaitOptions;
pub const TabInfo = @import("ipage.zig").TabInfo;
pub const NetworkRequest = @import("ipage.zig").NetworkRequest;
pub const InterceptedRequest = @import("ipage.zig").InterceptedRequest;
pub const ScreenshotOptions = @import("ipage.zig").ScreenshotOptions;
pub const errorIcon = @import("error.zig").errorIcon;
pub const errorCode = @import("error.zig").errorCode;
pub const castToCliError = @import("error.zig").castToCliError;
pub const requestWithTimeout = @import("http.zig").requestWithTimeout;
pub const probe = @import("probe.zig");
pub const http_util = @import("http.zig");
pub const isSafePathComponent = @import("security.zig").isSafePathComponent;
pub const validateFetchUrl = @import("security.zig").validateFetchUrl;
pub const env = @import("env.zig");

// Pull the unit tests of every core file into `zig build test`.
// `security.zig` has its own suite in build.zig, so it is not repeated here.
test {
    _ = @import("strategy.zig");
    _ = @import("error.zig");
    _ = @import("command.zig");
    _ = @import("argdef.zig");
    _ = @import("registry.zig");
    _ = @import("env.zig");
    _ = @import("http.zig");
    _ = @import("probe.zig");
    _ = @import("ipage.zig");
}
