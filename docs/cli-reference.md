# CLI Reference

## Usage

```
autocli <site> <command> [options]
autocli <builtin> [options]
```

## Built-in Commands

### `list`

List all available sites and commands.

```bash
autocli list              # List all sites
autocli list hackernews   # List commands for a site
```

Uses fast metadata path — no YAML parsing, just reads adapter names.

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

### `generate`

Ask autocli.ai to generate an adapter YAML file. Requires a token (`autocli auth <token>`); the generated YAML is printed.

```bash
autocli generate https://example.com
autocli generate https://example.com goal=hot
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
| `--version` | `-v` | Show version |
| `--format <fmt>` | `-f` | Output format: `table`, `json`, `yaml`, `csv`, `md` |
| `--limit <n>` | `-l` | Limit number of results |
| `--output <file>` | `-o` | Write output to file instead of stdout |
| `--verbose` | | Enable verbose logging (or set `AUTOCLI_VERBOSE=1`) |
| `--sandbox` | | Use mock browser (no real browser needed) |
| `--step` | | Interactive step-by-step pipeline execution |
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
| 1 | General error (adapter not found, parse error, etc.) |
| 130 | Interrupted by signal (SIGINT/SIGTERM) |
