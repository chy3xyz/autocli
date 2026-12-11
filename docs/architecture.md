# AutoCLI Architecture

> Zig 0.17.1 rewrite of [AutoCLI](https://github.com/nashsu/AutoCLI). Zero external dependencies, single binary, comptime adapter embedding.

## Overview

AutoCLI is a CLI tool that fetches structured data from 56 websites using declarative YAML adapters. The Zig rewrite replaces the original Rust implementation while maintaining functional parity.

```
User Input
    ↓
main.zig ─── arg parsing, command routing
    ↓
Discovery ── load adapters (builtin comptime + user ~/.autocli/)
    ↓
Route to: builtin command / adapter pipeline / external CLI
    ↓
Pipeline Executor ── sequential step execution
    ├─ fetch    → std.http.Client (blocking)
    ├─ browser  → Daemon WebSocket → Chrome Extension → CDP
    ├─ transform → in-memory data manipulation
    └─ download → std.http.Client
    ↓
Output Renderer ── table / json / yaml / csv / markdown
    ↓
stdout (or --output file)
```

## Module Map

```
src/
├── main.zig              (693)      CLI entry, arg parsing, signal handling
├── core/
│   ├── mod.zig             (44)      Re-exports plus test aggregation
│   ├── command.zig        (139)      CliCommand struct, pipeline type
│   ├── strategy.zig        (47)      Strategy enum (public/cookie/header/intercept/ui)
│   ├── error.zig          (112)      CliError error set, error icons/codes
│   ├── ipage.zig          (157)      IPage vtable interface + options structs
│   ├── argdef.zig          (51)      ArgDef, ArgType enums
│   ├── registry.zig       (254)      CliCommand registry, CLI metadata generation
│   ├── security.zig       (408)      Path traversal protection, URL and SSRF checks
│   ├── env.zig             (66)      Environment lookups, timeout parsing
│   └── http.zig           (149)      HTTP client helpers, logging, timeouts
├── pipeline/
│   ├── mod.zig             (30)      Re-exports plus test aggregation
│   ├── executor.zig       (315)      Pipeline execution engine, metrics
│   ├── context.zig         (59)      PipelineContext struct
│   ├── registry.zig        (66)      StepHandler vtable, StepRegistry
│   ├── steps/
│   │   ├── fetch.zig      (768)      HTTP GET/POST, header/cookie auth
│   │   ├── browser.zig   (1099)      navigate/click/type/wait/evaluate/intercept/...
│   │   ├── transform.zig  (524)      select/map/filter/sort/limit
│   │   └── download.zig   (539)      File/media download
│   └── template/
│       ├── mod.zig       (1699)      ${{ expr | filter }} engine, Pratt parser
│       └── tests.zig      (370)      Template unit tests
├── browser/
│   ├── mod.zig             (29)      Re-exports plus test aggregation
│   ├── daemon.zig         (561)      HTTP daemon + WebSocket bridge
│   ├── page.zig           (604)      DaemonPage — IPage via daemon
│   ├── client.zig         (210)      DaemonClient — HTTP client to daemon
│   ├── cdp.zig            (908)      Direct CDP WebSocket client
│   ├── bridge.zig         (314)      BrowserBridge — auto-select daemon/CDP
│   ├── sandbox.zig        (383)      SandboxPage — mock browser for testing
│   ├── dom.zig            (457)      DOM traversal helpers
│   ├── stealth.zig         (48)      Anti-detection patches
│   └── types.zig           (46)      DaemonCommand, DaemonResult types
├── output/
│   ├── mod.zig              (3)      Re-exports
│   ├── format.zig          (39)      OutputFormat enum
│   ├── render.zig          (69)      render() dispatcher
│   ├── table.zig          (128)      ASCII table renderer
│   ├── json.zig            (10)      JSON pretty-print
│   ├── yaml.zig            (97)      YAML-like output
│   ├── csv.zig            (110)      CSV renderer
│   ├── markdown.zig       (129)      Markdown table renderer
│   └── output_tests.zig   (203)      Renderer unit tests
├── discovery/
│   ├── mod.zig             (16)      Re-exports plus test aggregation
│   ├── yaml.zig          (1332)      YAML → CliCommand parser
│   ├── builtin.zig         (78)      Comptime adapter listing and lookup
│   ├── builtin_adapters.zig (352)    Generated: comptime-embedded adapters
│   └── user.zig           (170)      ~/.autocli/adapters/ loader
├── external/
│   └── mod.zig             (299)      External CLI passthrough
├── ai/
│   ├── mod.zig            (288)      AI explore/synthesize/generate
│   ├── explore.zig       (1342)      Website API exploration
│   ├── generate.zig       (134)      Adapter generation
│   ├── cascade.zig        (284)      Auth strategy detection
│   ├── client.zig         (296)      AI API client
│   ├── config.zig         (203)      AI configuration
│   └── ai_tests.zig       (146)      AI unit tests
├── cli/
│   ├── mod.zig              (6)      Re-exports
│   ├── args.zig           (108)      CLI argument parser
│   ├── commands.zig       (943)      Built-in commands (list/doctor/help/auth/search/generate/read)
│   ├── external.zig        (39)      External CLI detection and passthrough
│   └── i18n.zig            (63)      zh/en/ja message selection
└── tests/
    ├── integration.zig    (428)      Integration tests
    ├── yaml_fuzz.zig      (161)      YAML parser fuzz tests
    └── http_compat.zig    (172)      HTTP compatibility tests
```

**Total: 18,797 lines of Zig** across 61 files, tests and the generated adapter table included.

## Key Design Decisions

### Vtable Interface (IPage)

Zig has no trait/interface system. Browser operations use a vtable + opaque pointer pattern:

```zig
pub const IPage = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        goto: *const fn (*anyopaque, []const u8, ?GotoOptions) Error!void,
        evaluate: *const fn (*anyopaque, []const u8) Error!Value,
        click: *const fn (*anyopaque, []const u8) Error!void,
        // ... 21 methods total
        close: *const fn (*anyopaque) Error!void,
    };
};
```

Three implementations exist:
- **DaemonPage** — communicates with Chrome extension via local daemon
- **CdpPage** — direct Chrome DevTools Protocol WebSocket
- **SandboxPage** — mock browser for testing (parses JS expressions locally)

### Sync I/O + Threads

Zig 0.17 removed async/await. All I/O is blocking:
- HTTP: `std.http.Client` (blocking)
- Browser: WebSocket to daemon (blocking)
- Concurrency: `std.Thread` for parallel fetches

### Comptime Adapter Embedding

`build.zig` scans `adapters/` at compile time and generates `src/discovery/builtin_adapters.zig` as a string literal array.

At run time an adapter is resolved in this order: user adapter in `~/.autocli/adapters/` (nested, then flat), then `adapters/{site}/{command}.yaml` relative to the working directory, then the embedded copy. Because the embedded copy is always present, a built-in command needs no file I/O and works from any directory.

### Memory Management

All heap allocations go through explicit allocators. Debug builds use `std.testing.allocator` (or `std.heap.DebugAllocator`) which tracks leaks. The codebase passes `zig build test` with zero leaks.

Key ownership rules:
- Pipeline steps own their output values (clone when borrowing)
- `freeJsonValue()` recursively frees keys + values + nested structures
- `cloneJsonValue()` deep-copies for independent ownership
- Intermediate pipeline data freed after each step

### Error Handling

Zig error unions replace Rust's `Result`:

```zig
pub const CliError = error{
    BrowserConnect, AdapterLoad, CommandExecution, Config,
    AuthRequired, Timeout, Argument, EmptyResult, Selector,
    Pipeline, Http, Io, Json, Yaml, OutOfMemory,
};
```

## Data Flow Example

```
$ autocli hackernews top --format json

1. main.zig: parse args → site="hackernews", command="top"
2. discovery: find adapter → user override, then adapters/hackernews/top.yaml, then the embedded copy
3. yaml.zig: parse YAML → CliCommand{ strategy=.public, pipeline=[fetch, select, map] }
4. executor: create StepRegistry, register fetch/transform steps (no browser)
5. Step 0 (fetch): GET https://hacker-news.firebaseio.com/v0/topstories → JSON
6. Step 1 (select): extract "data" path → JSON array
7. Step 2 (map): transform each item → {title, url, points, author}
8. output: render as JSON → stdout
```

## Configuration Paths

| Path | Purpose |
|------|---------|
| `~/.autocli/adapters/` | User custom adapters (override builtins) |
| `~/.autocli/config.json` | Auth tokens |
| `~/.autocli/external-clis.yaml` | External CLI registrations |

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `AUTOCLI_VERBOSE` | (unset) | Enable verbose logging (also `OPENCLI_VERBOSE`) |
| `AUTOCLI_DAEMON_PORT` | `19825` | Daemon HTTP+WebSocket port |
| `OPENCLI_DAEMON_PORT` | `19825` | Legacy alias |
| `AUTOCLI_BROWSER_COMMAND_TIMEOUT` | `120` | Per-command timeout in seconds (also `OPENCLI_BROWSER_COMMAND_TIMEOUT`) |
