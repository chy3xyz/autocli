# CLI Reference

## Usage

```
autocli <site> <command> [options]
autocli <builtin> [options]
```

Write a bare flag (`--json`, `--dry-run`, `--fields a,b`) after the subcommand, not
before it: `autocli --json list` reads `--json` as the site name. Inside a
command, flags may appear anywhere; `--key=value` always works.

## Built-in Commands

### `list`

List all available sites and commands.

```bash
autocli list              # List all sites
autocli list hackernews   # List commands for a site
autocli list --json       # The same catalog as JSON: {"total":N,"sites":[{"site":…,"commands":[…]}]}
```

Uses fast metadata path — no YAML parsing, just reads adapter names.

### `describe`

Print what one command takes and what it returns, so a caller does not have to
guess an argument name or read the adapter file.

```bash
autocli describe hackernews search           # text
autocli describe hackernews search --json    # one JSON object
```

The JSON object carries `site`, `command`, `description`, `source`
(`user`, `repository` or `builtin`), `strategy`, `browser`, `args`
(each with `name`, `type`, `required`, `positional`, `description`,
`default`, `choices`), `columns` and a ready-to-paste `usage` line. The
adapter is loaded exactly as the command runner loads it, so what is described
is what will run. Exit code 1 when there is no such adapter.

### `find`

Search the local adapters — built-in and user — by keyword. Every keyword must
match somewhere in the site, the command, the description, a column or an
argument name or description. Offline; no token required, unlike `search`,
which asks autocli.ai.

```bash
autocli find hacker news          # commands matching both words
autocli find podcast --json       # [{"site":…,"command":…,"description":…}]
```

### `doctor`

Run environment diagnostics.

```bash
autocli doctor
```

Checks:
- Chrome or Chromium running
- Daemon reachable on the configured port
- Extension connected to the daemon
- External CLIs on `PATH`: `gh`, `docker`, `kubectl`, `obsidian`, `readwise`, `gws`
- CDP endpoint, when one is configured
- Config file `~/.autocli/config.json`
- A sample of three embedded adapters parses

### `help`

Show help message.

```bash
autocli help
autocli --help
```

### `completion`

Generate shell completions (defaults to bash).

```bash
autocli completion                    # Bash completions
autocli completion --shell zsh       # Zsh completions
autocli completion --shell fish      # Fish completions
```

### `search`

Search autocli.ai for adapters matching a URL. Requires a token (`autocli auth <token>`); the raw API response is printed.

```bash
autocli search https://www.bilibili.com
autocli search bilibili.com
```

### `auth`

Manage AI authentication token.

```bash
autocli auth                    # Show current token (masked)
autocli auth <token>            # Set AI API token
```

Token is stored in `~/.autocli/config.json`.

### `read`

Extract article content from a URL using Chrome CDP. Renders as markdown by default.

```bash
autocli read https://example.com/article
autocli read https://example.com/article format=text    # plain text
autocli read https://example.com/article format=json    # structured JSON
autocli read https://example.com/article format=html    # raw HTML content
autocli read https://example.com/article output=article.md  # save to file
```

`read` takes `format=` and `output=` as named arguments; the global `--format`
and `--output` flags are not used by this command.

### `explore`

Probe a site without an adapter: open the page in a live browser, watch its
network traffic and report the endpoints and capabilities found. Works offline
against the page's own traffic; no autocli.ai token required. The explore
budget is `AUTOCLI_BROWSER_EXPLORE_TIMEOUT` (default 120 seconds).

```bash
autocli explore https://example.com
autocli explore https://example.com --format json
```

A live page is required: `explore` connects through the daemon bridge and
falls back to the sandbox page when the bridge is unavailable.

### `generate`

Ask autocli.ai to generate an adapter YAML file. Requires a token (`autocli auth <token>`); the generated YAML is printed.

```bash
autocli generate https://example.com
autocli generate https://example.com goal=hot
```

### `validate`

Lint adapter files. Parses each file with line-numbered diagnostics and checks
the result against the step catalog.

```bash
autocli validate adapters/hackernews/top.yaml   # one file
autocli validate adapters                        # every *.yaml in a tree
autocli validate adapters --json                 # machine-readable output
```

Errors: unknown step, a step object with more than one key, an object where the
step needs a bare value, a missing `site` or `name`, an unknown alias, a
duplicate argument, an unterminated `${{ ` template marker. Warnings: a key
the step does not read (`fetch` ignores `headers`), an unknown top-level key
(`timeoutSeconds`), a duplicate top-level key, an unknown `strategy` or
argument `type`, an unknown `args` property, a column no `map` step produces,
a default outside its `choices`, a `fetch` URL without an http(s) scheme, an
`on_error` that is not `fail` or `skip`, an unknown template filter, and a
template that reads an argument the adapter does not declare. Template markers are also checked for an unterminated
string, an unbalanced bracket and an expression that stops on an operator. Exit code 1 when there is at least one error.
`zig build validate` runs the same lint over `adapters/`, and CI runs it too.

When a command fails, the error names the step it stopped at, for example
`pipeline failed at step 3 (fetch)`.

### `new`

Write an adapter skeleton to `~/.autocli/adapters/<site>/<command>.yaml`.

```bash
autocli new hackernews best --force   # --force overwrites an existing file
```

### `schema`

Print the step catalog as JSON: every step with its keys, ignored keys,
whether it needs a browser and whether a bare value is accepted, plus the
top-level adapter keys and the `args` property keys.

```bash
autocli schema
```

## Adapter Arguments

Arguments declared by an adapter are passed on the command line:

```bash
autocli bilibili search "zig programming"      # positional, bound in declaration order
autocli bilibili search query="zig programming" # named
autocli bilibili search --query="zig programming"
autocli hackernews top limit=5                  # named
autocli hackernews top --limit 5                # global flag, always sets `limit`
```

Rules:

- Bare values bind to the adapter's `positional: true` arguments in declaration order.
- `key=value` and `--key=value` set named arguments; the last one wins.
- A value is converted to the declared `type`; `int`, `number` and `bool` reject values that do not parse.
- A missing `required` argument, or a value outside `choices`, fails before the pipeline runs.
- Arguments that are not provided fall back to the adapter's `default`.

## Global Options

| Flag | Short | Description |
|------|-------|-------------|
| `--help` | `-h` | Show help |
| `--version` | `-v` | Show version: `autocli <version> (zig <toolchain>)`, built from `build.zig`'s `package_version` |
| `--format <fmt>` | `-f` | Output format: `table`, `json`, `yaml`, `csv`, `md` |
| `--limit <n>` | `-l` | Limit number of results |
| `--output <file>` | `-o` | Write output to file instead of stdout |
| `--verbose` | | Enable verbose logging (or set `AUTOCLI_VERBOSE=1`) |
| `--sandbox` | | Use mock browser (no real browser needed) |
| `--step` | | Interactive step-by-step pipeline execution |
| `--fields a,b,c` | | Keep only these fields, in this order; a name no row carries is an error that names a field the rows do have |
| `--dry-run`, `--plan` | | Print the rendered pipeline (every step with its resolved parameters, and whether it runs once per item) without sending any request |
| `--json` | | Report a failure as one JSON object on stderr: `{"error":{"code","name","message","exit"}}` |
| `--daemon` | | Start browser bridge daemon on port 19825 |

## Daemon Mode

```bash
autocli --daemon                    # Start daemon on default port (19825)
AUTOCLI_DAEMON_PORT=8080 autocli --daemon   # Custom port
```

The daemon is required for browser-based adapters. It bridges CLI commands to the Chrome extension via WebSocket.

## Output Formats

### `table` (default)

ASCII table with column alignment.

```
┌─────────────────────┬──────────────────────────┬────────┬──────────┐
│ title               │ url                      │ points │ author   │
├─────────────────────┼──────────────────────────┼────────┼──────────┤
│ Show HN: Zig 0.17   │ https://ziglang.org      │ 342    │ andrewrk  │
│ Why Rust is slow    │ https://example.com      │ 127    │ steve     │
└─────────────────────┴──────────────────────────┴────────┴──────────┘
```

### `json`

Pretty-printed JSON array.

```json
[
  {
    "title": "Show HN: Zig 0.17",
    "url": "https://ziglang.org",
    "points": 342,
    "author": "andrewrk"
  }
]
```

### `yaml`

YAML-like output (not spec-compliant, uses Zig's custom renderer).

```yaml
- title: Show HN: Zig 0.17
  url: https://ziglang.org
  points: 342
  author: andrewrk
```

### `csv`

RFC 4180 compliant CSV with header row.

```csv
title,url,points,author
"Show HN: Zig 0.17","https://ziglang.org",342,andrewrk
```

### `markdown`

Markdown table.

```markdown
| title | url | points | author |
|-------|-----|--------|--------|
| Show HN: Zig 0.17 | https://ziglang.org | 342 | andrewrk |
```

## Examples

```bash
# Basic usage
autocli hackernews top
autocli bilibili hot --limit 5
autocli youtube transcript "dQw4w9WgXcQ"

# JSON output
autocli hackernews top --format json

# Save to file
autocli hackernews top --format csv --output stories.csv

# Verbose mode
AUTOCLI_VERBOSE=1 autocli hackernews top

# Sandbox mode (no browser)
autocli --sandbox test hn_simple

# Step-by-step debugging
autocli --step bilibili hot
```

## Exit Codes

| Code | Meaning |
|------|---------|
| 0 | Success |
| 1 | A reported failure: adapter not found, a bad argument, a failed step, a render error |
| 2 | Usage error from a built-in command (a missing site or command) |
| 130 | Interrupted by signal (SIGINT/SIGTERM) |

A failure is never silent: once one has been reported the process exits non-zero,
and with `--json` the line on stderr is one JSON object instead of a decorated
message.
