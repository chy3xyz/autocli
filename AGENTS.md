# AGENTS.md

## Project Overview

- **Goal**: a Zig 0.17.1 rewrite of [AutoCLI](https://github.com/nashsu/AutoCLI) (Rust), a CLI that turns websites into commands through declarative YAML adapters
- **Current state**: implemented and building. 69 Zig files (about 23,700 lines), 194 tests in 13 suites, 345 adapters across 56 site directories
- **Upstream reference**: the Rust original at the URL above. There is no copy of the Rust source in this repository

## Critical Rules

1. **Zig version** — build and test against Zig 0.17.1 or newer. `build.zig` fails fast on older toolchains; `build.zig.zon` pins `.minimum_zig_version = "0.17.1"`.
2. **Zero external dependencies** — standard library only. Do not add third-party Zig packages; the YAML parser, template engine, WebSocket client and HTTP daemon are hand-written on purpose.
3. **No `@panic`** — failures travel as `CliError` values and are reported with an icon and error code.
4. **Formatting gate** — `zig fmt --check src build.zig` must stay clean.
5. **Docs and code move together** — when behaviour changes, update `docs/`, `README.md`, `README.zh.md` and `ard.md` in the same change. Numbers in documentation must be measured, not estimated.
6. **Do not hand-edit `src/discovery/builtin_adapters.zig`** — `build.zig` regenerates it from `adapters/`.
7. **Commit only when asked.**

## Layout

```
src/
├── main.zig              # entry: argument parsing, routing, signal handling
├── cli/                  # args.zig parser, commands.zig built-ins, i18n.zig, external.zig
├── core/                 # command, argdef, strategy, error, ipage, registry, env, http, security
├── pipeline/             # executor, registry (step vtable), context
│   ├── steps/            # fetch.zig, browser.zig (12 steps), transform.zig, download.zig
│   └── template/         # mod.zig engine + tests.zig
├── browser/              # daemon, client, cdp, page, bridge, sandbox, dom, stealth, types
├── discovery/            # yaml.zig parser, user.zig, builtin.zig, builtin_adapters.zig (generated)
├── external/             # external CLI registry and passthrough
├── output/               # format, render, table, json, yaml, csv, markdown, output_tests
├── ai/                   # explore, synthesize, cascade, generate, client, config
└── tests/                # integration.zig, yaml_fuzz.zig, http_compat.zig
adapters/                # 345 YAML adapters, 56 site directories
extension/               # Chrome extension (TypeScript, not part of the rewrite)
```

## Key Architecture Patterns

- **IPage vtable** — browser access goes through a vtable plus opaque pointer, with three implementations: `DaemonPage`, `CdpPage`, `SandboxPage`.
- **Step registry** — 19 step types registered by `registerFetchSteps`, `registerTransformSteps`, `registerBrowserSteps` and `registerDownloadSteps`; browser steps retry, HTTP steps do not.
- **Template engine** — hand-written Pratt parser for `${{ expression | filter }}`, 34 filters in `applyFilter`, 8 functions in `callFunction`. An unknown filter passes its input through unchanged.
- **Adapter resolution** — user `~/.autocli/adapters/<site>/<command>.yaml`, then the flat `<site>_<command>.yaml` form, then `adapters/<site>/<command>.yaml` from the working directory, then the copy embedded at build time.
- **Arguments** — bare positionals bind to `positional: true` args in declaration order; `key=value` and `--key=value` set named args; values are coerced to the declared type; `required` and `choices` are enforced before the pipeline runs.
- **Sync I/O** — Zig 0.17 has no async/await; HTTP and browser calls block.
- **i18n** — built-in messages in zh, en and ja, selected by `AUTOCLI_LANG`, `OPENCLI_LANG`, `LC_ALL`, `LANG` or `LANGUAGE`.

## Environment Variables

Every variable accepts the `AUTOCLI_` prefix and the legacy `OPENCLI_` prefix.

```
AUTOCLI_VERBOSE                  # verbose logging
AUTOCLI_DAEMON_PORT=19825        # daemon port
AUTOCLI_CDP_ENDPOINT             # bypass the daemon, talk CDP directly
AUTOCLI_BROWSER_COMMAND_TIMEOUT  # pipeline timeout, seconds (default 120)
AUTOCLI_BROWSER_CONNECT_TIMEOUT  # daemon + extension connect budget, seconds (default 30)
AUTOCLI_BROWSER_EXPLORE_TIMEOUT  # browser explore budget, seconds (default 120)
AUTOCLI_LANG                     # zh | en | ja
AUTOCLI_API_BASE                 # autocli.ai base URL, HTTPS only
```

## Config Paths

```
~/.autocli/adapters/          # user adapters, override built-ins
~/.autocli/config.json        # autocli.ai token, optional LLM settings
~/.autocli/external-clis.yaml # extra external CLIs to pass through
```

## Commands

```bash
zig version                                  # must be 0.17.1 or newer
zig build                                    # debug binary in zig-out/bin/
zig build test                               # 13 suites, leak-checked
zig build validate                           # lint every adapter under adapters/
zig fmt --check src build.zig                # formatting gate
zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl
./scripts/build-release.sh <version>         # five release targets into release/
```

## Before Claiming Work Is Done

- `zig build test` passes with no leaks.
- `zig fmt --check src build.zig` is clean.
- Any number quoted in documentation was re-measured after the change.
- Adapter YAML and the Chrome extension were left alone unless the task said otherwise.

## Excluded from Rewrite

- `extension/` — the Chrome extension stays TypeScript, unchanged from upstream.
- `adapters/` — the YAML adapters are reused as they are; fix one only when it is actually broken, and say so in the commit message.
