# AutoCLI (Zig Rewrite)

> A Zig 0.17.1 rewrite of [AutoCLI](https://github.com/nashsu/AutoCLI) (Rust) — fetch structured data from 56 sites with 345 bundled YAML adapters, from one binary with zero external dependencies.

**[中文文档](README.zh.md)**

## What is AutoCLI?

AutoCLI turns a website into a command-line command. Each command is a declarative YAML adapter: an authentication strategy, a pipeline of steps that fetch and reshape data, output columns, and typed arguments. This repository is a complete rewrite of the original Rust implementation in Zig.

What ships here:

- **345 adapters across 56 site directories** in `adapters/` (including 8 fixtures under `test/`)
- **19 pipeline step types** — HTTP, browser automation, in-memory transforms, download
- **34 template filters and 8 functions** for `${{ expression | filter }}` data shaping
- **5 output formats** — table, JSON, YAML, CSV, Markdown
- **Browser bridge** — a local daemon plus a Chrome extension, or direct CDP
- **External CLI passthrough** — `gh`, `docker`, `kubectl`, `obsidian`, `readwise`, `gws`, plus your own via `~/.autocli/external-clis.yaml`
- **AI helpers** — `auth`, `search` and `generate` against the autocli.ai API (token required)

Zig-specific properties:

- **Zero external dependencies** — only the Zig standard library; the YAML parser, template engine, WebSocket client and HTTP daemon are hand-written
- **Single binary** — no runtime dependencies, nothing to install alongside it
- **Explicit memory management** — every allocation is owned and freed; the test suite runs leak-checked
- **No `@panic`** — failures travel as `CliError` values and are reported with an icon and error code

## Quick Start

### Prerequisites

- Zig 0.17.1 or newer (`zig version`). `build.zig` refuses older toolchains.

### Build

```bash
zig build
```

The binary lands in `zig-out/bin/autocli`.

### Run

```bash
# Every site and command
./zig-out/bin/autocli list

# One site
./zig-out/bin/autocli list hackernews

# Public API, no browser needed (requires network access)
./zig-out/bin/autocli hackernews top --limit 5 --format json

# Browser + logged-in cookie required
./zig-out/bin/autocli bilibili search "zig programming"

# Positional argument, browser required
./zig-out/bin/autocli youtube transcript "dQw4w9WgXcQ"

# Environment diagnostics
./zig-out/bin/autocli doctor
```

Public adapters need network access. Browser adapters need the daemon and the Chrome extension (see below); `--sandbox` substitutes a mock browser, which is handy when you only want to exercise an adapter's transform steps.

### Test

```bash
zig build test
```

13 test suites, 194 tests, leak-checked. `zig fmt --check src build.zig` must stay clean.

## Built-in Commands

| Command | Description |
|---------|-------------|
| `autocli list [site] [--json]` | List sites and commands; an optional site narrows the output, `--json` prints the catalog as JSON |
| `autocli describe <site> <command> [--json]` | Print one command's arguments, columns, strategy and a usage line |
| `autocli find <keyword>... [--json]` | Search the local adapters by keyword (offline, no token) |
| `autocli doctor` | Check Chrome, daemon, extension, external CLIs, config file and a sample of adapters |
| `autocli completion [--shell bash\|zsh\|fish]` | Print a shell completion script (bash by default) |
| `autocli help` | Usage summary, also `--help`; text follows `AUTOCLI_LANG` / `LANG` (zh, en, ja) |
| `autocli auth [token]` | Show the masked autocli.ai token, or save one to `~/.autocli/config.json` |
| `autocli search <url>` | Search autocli.ai for adapters matching a URL (token required) |
| `autocli generate <url> [goal=...]` | Ask autocli.ai to generate adapter YAML (token required) |
| `autocli explore <url>` | Probe a site with a live browser and report endpoints found; offline analysis of the page's own traffic, no token required |
| `autocli read <url> [format=] [output=]` | Extract an article over Chrome CDP; `format` is `markdown`, `text`, `html` or `json` |
| `autocli validate <path>... [--json]` | Lint adapter files or directories with line numbers; exits 1 on an error |
| `autocli new <site> <command> [--force]` | Write an adapter skeleton to `~/.autocli/adapters/<site>/<command>.yaml` |
| `autocli schema` | Print the step and key catalog as JSON |
| `autocli --daemon` | Start the browser bridge daemon on port 19825 |

`read` drives Chrome directly and expects it to be running with `--remote-debugging-port=9222`.

### Global Options

| Flag | Description |
|------|-------------|
| `--format <fmt>`, `-f` | `table`, `json`, `yaml`, `csv`, `md` |
| `--limit <n>`, `-l` | Always sets the `limit` argument |
| `--output <file>`, `-o` | Write to a file instead of stdout (relative paths only) |
| `--verbose` | Verbose logging; also `AUTOCLI_VERBOSE=1` |
| `--sandbox` | Use the mock browser instead of connecting to Chrome |
| `--step` | Prompt before each pipeline step |
| `--fields a,b,c` | Keep only these fields, in this order |
| `--dry-run`, `--plan` | Print the rendered pipeline without sending any request |
| `--json` | Report a failure as one JSON object on stderr |
| `--version`, `-v` | Version and the Zig toolchain that built it |

## Adapter Arguments

Adapters declare typed arguments; the CLI binds, validates and converts them before the pipeline runs.

```bash
autocli bilibili search "zig programming"         # positional, in declaration order
autocli bilibili search query="zig programming"    # named
autocli bilibili search --query="zig programming"  # named
autocli hackernews top --limit 5                   # global flag, always sets `limit`
```

- Bare values bind to arguments declared `positional: true`, in declaration order.
- `key=value` and `--key=value` set named arguments; the last one wins.
- Values are converted to the declared `type`; `int`, `number` and `bool` reject input that does not parse.
- A missing `required` argument, or a value outside `choices`, fails before the pipeline starts.
- Arguments you do not pass fall back to the adapter's `default`.

## Architecture

See [ard.md](ard.md) for the architecture document and [docs/](docs/) for the detailed references.

```
src/
├── main.zig              # CLI entry: argument parsing, routing, signal handling
├── cli/                  # argument parser, built-in commands, i18n, external passthrough
├── core/                 # CliCommand, ArgDef, Strategy, CliError, IPage vtable, env, HTTP helpers, security
├── pipeline/             # executor, step registry, context
│   ├── steps/            # fetch, browser (12 steps), transform, download
│   └── template/         # ${{ expression | filter }} engine and its tests
├── browser/              # daemon, daemon client, CDP client, pages, sandbox, DOM helpers
├── discovery/            # YAML adapter parser, user adapters, embedded built-ins
├── external/             # external CLI loading and passthrough
├── output/               # table, JSON, YAML, CSV, Markdown renderers
├── ai/                   # explore, synthesize, cascade, autocli.ai client, config
└── tests/                # integration, YAML fuzz, HTTP compatibility
```

### Key Design Decisions

| Decision | Rationale |
|----------|-----------|
| **Vtable interface (IPage)** | Zig has no traits; a vtable plus opaque pointer gives runtime polymorphism across the daemon, CDP and sandbox pages |
| **Sync I/O + threads** | Zig 0.17 removed async/await, and `std.http.Client` is blocking |
| **Build-time adapter embedding** | `build.zig` scans `adapters/` and generates `src/discovery/builtin_adapters.zig`, so a built-in command works from any directory without file I/O; the YAML of the command being run is still parsed at run time |
| **Hand-written Pratt parser** | The `${{ expression \| filter }}` grammar is small enough that a parser is lighter than a dependency |
| **`std.json.Value`** | The dynamic JSON type replaces `serde_json::Value` |

### Pipeline Steps (19 types)

| Step | Category | Description |
|------|----------|-------------|
| `fetch` | HTTP | GET/POST with headers, body, query params, cookie or header auth |
| `navigate` | Browser | URL navigation with settle time |
| `evaluate` | Browser | JavaScript evaluation in page context |
| `click` | Browser | CSS selector click |
| `type` | Browser | Text input into form fields |
| `press` | Browser | Key press |
| `wait` | Browser | Wait by time, selector or text |
| `snapshot` | Browser | Capture a page snapshot |
| `screenshot` | Browser | Capture a screenshot |
| `scroll` | Browser | Scroll the page |
| `intercept` | Browser | Network request interception |
| `tap` | Browser | State-management bridge (store actions) |
| `collect` | Browser | Collect intercepted or captured data |
| `select` | Transform | Dot-path data extraction |
| `map` | Transform | Template-based field mapping |
| `filter` | Transform | Condition-based filtering |
| `sort` | Transform | Sort by field, ascending or descending |
| `limit` | Transform | Result count limiting |
| `download` | Download | Media and article download |

### Template Expressions

Pipeline values use `${{ expression | filter }}`: variables (`args.limit`, `item.title`, `index`, `data`), property access, array indexing, arithmetic, comparison, logic, ternaries, function calls and filters.

```yaml
- map:
    rank: ${{ index + 1 }}
    title: ${{ item.title | truncate(60) }}
    tag: ${{ item.tags | join(', ') | default('none') }}
```

Filters (34): `abs`, `basename`, `ceil`, `contains`, `default`, `endsWith`, `ext`, `first`, `float`, `floor`, `int`, `join`, `json`, `keys`, `last`, `length`, `lower`, `lowercase`, `replace`, `reverse`, `round`, `sanitize`, `slugify`, `split`, `startsWith`, `str`, `string`, `trim`, `truncate`, `unique`, `upper`, `uppercase`, `urldecode`, `urlencode`.

Functions (8): `Math.min`, `Math.max`, `Math.abs`, `Math.floor`, `Math.ceil`, `default`, `length`, `len`.

An unknown filter passes its input through unchanged. Details and argument forms are in [docs/pipeline.md](docs/pipeline.md).

## Browser Extension

Browser adapters reach Chrome through a local daemon:

```
autocli --daemon  →  HTTP + WebSocket on 127.0.0.1:19825  →  Chrome extension  →  chrome.debugger (CDP)
```

`extension/` holds the Chrome extension (TypeScript, unchanged from upstream). Build it, then load the `extension/` directory itself as an unpacked extension — `manifest.json` sits at its root and references `dist/background.js`:

```bash
cd extension
npm install
npm run build      # emits dist/background.js
```

Setting `AUTOCLI_CDP_ENDPOINT` bypasses the daemon and talks to Chrome over CDP directly.

## Adapters

An adapter YAML file defines one command: `site`, `name` (or the alias `command`), `description`, `strategy`, `args`, `columns` and `pipeline`. Optional keys are `domain`, `browser`, `timeout_seconds` and `navigate_before`.

`adapters/hackernews/top.yaml`:

```yaml
site: hackernews
name: top
description: Hacker News top stories
domain: news.ycombinator.com
strategy: public
browser: false

args:
  limit:
    type: int
    default: 20
    description: Number of stories

pipeline:
  - fetch:
      url: https://hacker-news.firebaseio.com/v0/topstories.json
  - limit: "${{ Math.min((args.limit ? args.limit : 20) + 10, 50) }}"
  - map:
      id: ${{ item }}
  - fetch:
      url: https://hacker-news.firebaseio.com/v0/item/${{ item.id }}.json
  - filter: item.title && !item.deleted && !item.dead
  - map:
      rank: ${{ index + 1 }}
      title: ${{ item.title }}
      score: ${{ item.score }}
      author: ${{ item.by }}
      comments: ${{ item.descendants }}
      url: ${{ item.url }}
  - limit: ${{ args.limit }}

columns: [rank, title, score, author, comments]
```

### Lookup Order

A command resolves its adapter in this order, first hit wins:

1. `~/.autocli/adapters/<site>/<command>.yaml`
2. `~/.autocli/adapters/<site>_<command>.yaml`
3. `adapters/<site>/<command>.yaml` relative to the working directory
4. the copy embedded in the binary at build time

So a user adapter overrides a built-in one, and a built-in command still works outside a repository checkout.

### Adding an Adapter

- **Without rebuilding:** drop a YAML file into `~/.autocli/adapters/<site>/`.
- **Bundled:** add `adapters/<site>/<command>.yaml` and run `zig build`; `build.zig` regenerates the embedded table.

The format is documented in [docs/adapters.md](docs/adapters.md).

## Configuration

| Path | Purpose |
|------|---------|
| `~/.autocli/adapters/` | User adapters, which override built-ins |
| `~/.autocli/config.json` | autocli.ai token and optional LLM settings |
| `~/.autocli/external-clis.yaml` | Extra external CLIs to pass through |

### Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `AUTOCLI_VERBOSE` | unset | Verbose logging; `OPENCLI_VERBOSE` also works |
| `AUTOCLI_DAEMON_PORT` | `19825` | Daemon port; `OPENCLI_DAEMON_PORT` also works |
| `AUTOCLI_CDP_ENDPOINT` | unset | Direct CDP endpoint (`ws://`, `http://host:port` or `host:port`), skipping the daemon; `OPENCLI_CDP_ENDPOINT` also works |
| `AUTOCLI_BROWSER_COMMAND_TIMEOUT` | `120` | Pipeline timeout in seconds; `OPENCLI_BROWSER_COMMAND_TIMEOUT` also works |
| `AUTOCLI_BROWSER_CONNECT_TIMEOUT` | `30` | Daemon and extension connect budget in seconds |
| `AUTOCLI_BROWSER_EXPLORE_TIMEOUT` | `120` | Browser explore budget in seconds |
| `AUTOCLI_LANG` | from `LANG` | Interface language: `zh`, `en` or `ja` |
| `AUTOCLI_API_BASE` | `https://www.autocli.ai` | API base for `search` and `generate`; HTTPS only |

## Development

```bash
zig build                                        # debug binary
zig build test                                   # all suites
zig fmt --check src build.zig                     # formatting gate
zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl
./scripts/build-release.sh v0.1.0                 # five release targets into release/
```

`scripts/install.sh` clones the repository and builds from source, so it needs `git`, `curl` and Zig. Measured ReleaseSafe binaries run from about 2.7 MB on Apple Silicon macOS to about 13 MB for musl Linux.

## Documentation

| Document | Contents |
|----------|----------|
| [ard.md](ard.md) | Architecture document |
| [docs/architecture.md](docs/architecture.md) | Module map, design decisions, data flow |
| [docs/pipeline.md](docs/pipeline.md) | Steps, expressions, filters, functions |
| [docs/adapters.md](docs/adapters.md) | Adapter YAML reference |
| [docs/agent-authoring.md](docs/agent-authoring.md) | Edit / lint / run loop for writing adapters, plus the rules that bite |
| [docs/cli-reference.md](docs/cli-reference.md) | Commands, flags, output formats, exit codes |
| [docs/browser.md](docs/browser.md) | Daemon, extension and CDP bridge |
| [docs/design/](docs/design/) | Implementation status and Zig architecture notes |
| [COMPLETENESS.md](COMPLETENESS.md) | Parity notes against the Rust original |

## License

MIT — see [LICENSE](LICENSE). Most bundled adapters are derived from [OpenCLI](https://github.com/jackwener/opencli) by jackwener (Apache-2.0); see [NOTICE](NOTICE) for third-party attributions.
