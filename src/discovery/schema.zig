//! Static description of what an adapter may contain.
//!
//! `autocli validate` lints against this table and `autocli schema` prints it,
//! so an agent can read the exact step names and keys instead of guessing.
//! The table mirrors the step implementations in `src/pipeline/steps/`; keep it
//! in sync when a step starts reading a new key.

const std = @import("std");

pub const StepSpec = struct {
    name: []const u8,
    /// True when the step needs a browser page.
    browser: bool,
    /// Keys the step reads when it is written as an object.
    keys: []const []const u8,
    /// Keys that look plausible but are never read by the step.
    ignored_keys: []const []const u8 = &.{},
    /// True when the object keys are the step's own output fields (`map`).
    open_keys: bool = false,
    /// True when a bare value (`- step: value`) is accepted.
    scalar: bool,
    /// What the step does, in one line.
    summary: []const u8,
};

pub const steps = [_]StepSpec{
    .{ .name = "fetch", .browser = false, .scalar = true, .keys = &.{ "url", "method", "body", "params", "on_error" }, .ignored_keys = &.{"headers"}, .summary = "HTTP request; returns the parsed JSON body. on_error: skip drops a failed per-item request instead of failing the step" },
    .{ .name = "select", .browser = false, .scalar = true, .keys = &.{}, .summary = "Dot path into the current data, for example hits" },
    .{ .name = "map", .browser = false, .scalar = false, .open_keys = true, .keys = &.{}, .summary = "Object of template values; the keys become the output fields" },
    .{ .name = "filter", .browser = false, .scalar = true, .keys = &.{}, .summary = "Template condition; keeps the items it renders true" },
    .{ .name = "sort", .browser = false, .scalar = true, .keys = &.{ "by", "order" }, .summary = "Field name, or {by, order} with order asc or desc" },
    .{ .name = "limit", .browser = false, .scalar = true, .keys = &.{}, .summary = "Number or template string; truncates the array" },
    .{ .name = "download", .browser = false, .scalar = true, .keys = &.{ "tool", "type", "url", "title", "output", "quality", "filename", "content", "items", "subdir", "username", "filenamePrefix" }, .summary = "Metadata only by default; tool: yt-dlp downloads one URL, type: article writes a document, and an items path (or an unknown type) downloads a whole list into output/subdir" },
    .{ .name = "navigate", .browser = true, .scalar = true, .keys = &.{ "url", "settleMs" }, .summary = "Open a URL in the browser page" },
    .{ .name = "click", .browser = true, .scalar = true, .keys = &.{"selector"}, .summary = "Click the first element matching the CSS selector" },
    .{ .name = "type", .browser = true, .scalar = false, .keys = &.{ "selector", "text" }, .summary = "Type text into the element matching the selector" },
    .{ .name = "wait", .browser = true, .scalar = true, .keys = &.{ "time", "selector", "text" }, .summary = "Wait for seconds, for a selector, or for page text" },
    .{ .name = "press", .browser = true, .scalar = true, .keys = &.{}, .summary = "Dispatch a key press, for example Enter" },
    .{ .name = "evaluate", .browser = true, .scalar = true, .keys = &.{}, .summary = "Run a JavaScript expression in the page and return its JSON value" },
    .{ .name = "snapshot", .browser = true, .scalar = true, .keys = &.{ "selector", "include_hidden" }, .summary = "Accessibility tree of the page or of a selector" },
    .{ .name = "screenshot", .browser = true, .scalar = true, .keys = &.{ "full_page", "selector", "path" }, .summary = "Screenshot as base64, optionally written to path" },
    .{ .name = "scroll", .browser = true, .scalar = true, .keys = &.{ "count", "times", "delay", "delayMs" }, .summary = "Scroll down a number of viewports: a bare count, or {count|times, delay|delayMs}" },
    .{ .name = "tap", .browser = true, .scalar = false, .keys = &.{ "store", "action", "capture", "url", "select", "timeout", "args" }, .summary = "Call a Pinia store action and capture the API response; select picks a dot path, timeout is seconds, args is passed to the action" },
    .{ .name = "intercept", .browser = true, .scalar = false, .keys = &.{ "url_pattern", "urlPattern" }, .summary = "Start capturing requests whose URL matches the pattern" },
    .{ .name = "collect", .browser = true, .scalar = false, .keys = &.{"parse"}, .summary = "Return the intercepted requests, optionally mapped by a JS function" },
};

pub fn find(name: []const u8) ?*const StepSpec {
    for (&steps) |*spec| {
        if (std.mem.eql(u8, spec.name, name)) return spec;
    }
    return null;
}

/// Top-level keys of an adapter file.
pub const top_level_keys = [_][]const u8{
    "site",
    "name",
    "command",
    "description",
    "strategy",
    "domain",
    "columns",
    "browser",
    "timeout_seconds",
    "navigate_before",
    "args",
    "pipeline",
};

pub fn isTopLevelKey(key: []const u8) bool {
    for (top_level_keys) |known| {
        if (std.mem.eql(u8, key, known)) return true;
    }
    return false;
}

/// Keys an entry of the `args:` block may carry.
pub const arg_keys = [_][]const u8{
    "name",
    "type",
    "required",
    "positional",
    "description",
    "default",
    "choices",
};

pub fn isArgKey(key: []const u8) bool {
    for (arg_keys) |known| {
        if (std.mem.eql(u8, key, known)) return true;
    }
    return false;
}

test "every step of the registry is described" {
    try std.testing.expectEqual(@as(usize, 19), steps.len);
    try std.testing.expect(find("fetch") != null);
    try std.testing.expect(find("nope") == null);
}
