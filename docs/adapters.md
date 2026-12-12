# Adapter Format Reference

Writing one with an agent? See [agent-authoring.md](agent-authoring.md) for the edit / lint / run loop and the rules that silently break an adapter.

Adapters are YAML files that define how to scrape a website. They are the core of AutoCLI's extensibility.

## File Locations

An adapter is looked up in this order; the first hit wins:

| Order | Location | Description |
|-------|----------|-------------|
| 1 | `~/.autocli/adapters/{site}/{command}.yaml` | User adapter, nested layout |
| 2 | `~/.autocli/adapters/{site}_{command}.yaml` | User adapter, flat layout |
| 3 | `adapters/{site}/{command}.yaml` | Repository checkout, relative to the working directory |
| 4 | compiled into the binary | Every built-in adapter is embedded by `build.zig` |

Step 4 is why a built-in command runs from any working directory: the adapter
text is in the binary even when the repository is not on disk. The flat layout
applies to user adapters only; built-ins are always `{site}/{command}.yaml`.

## Schema

```yaml
# Required
site: string          # Site name (subcommand group)
name: string          # Command name (subcommand); `command:` is accepted as an alias
strategy: string      # Auth strategy: public | cookie | header | intercept | ui

# Optional
description: string   # Human-readable description
domain: string        # Base domain for browser pre-navigation
columns: string[]     # Output column names, inline `[a, b]` or a block list
browser: boolean      # Force browser mode (auto-detected from pipeline)
timeout_seconds: int  # Pipeline timeout for this command; an env var overrides it
navigate_before: bool | string
                      # Pre-navigation before the pipeline runs:
                      #   true  (default) → https://<domain>
                      #   false           → no pre-navigation
                      #   <url>           → that exact URL
                      # Skipped when the pipeline already starts with a navigate step

# Arguments — list form
args:                 # User-provided parameters
  - name: string      #   Argument name
    description: string
    required: boolean
    positional: boolean   # Bound from bare command-line arguments, in order
    type: string      #   str | string | int | number | bool | boolean
    default: any      #   Default value
    choices: string[] #   Allowed values

# Arguments — map form (equivalent)
args:
  limit:
    type: int
    default: 20

# Pipeline (required)
pipeline:             # Ordered list of steps
  - step_name: params
  - step_name:        # or an indented block of parameters
      param1: value1
      param2: value2
```

## YAML Subset

The adapter parser is a line-based reader, not a general YAML engine. What it
understands:

- nested mappings under a step key (`params:` followed by deeper-indented
  `key: value` lines)
- block lists (`- item`) and inline lists (`[a, b]`)
- block scalars (`|`, `>`, with `-` and `+` chomping)
- anchors (`key: &name`), aliases (`key: *name`) and the merge key
  (`<<: *name`, `<<: [*a, *b]`)

An anchor has to be declared before it is used, and an alias is a copy: every
step owns its own nodes. A merge key adds the entries of the referenced
mapping without overriding keys the step already sets; in a sequence of
aliases the earlier one wins. An unknown alias, or an alias that is not the
whole value, fails the adapter with `AdapterLoad`.

```yaml
defaults: &d
  accept: application/json

pipeline:
  - fetch:
      url: https://api.example.com/one
      params: &page
        page: 1
        limit: 20
  - fetch:
      url: https://api.example.com/two
      <<: *d
      params: *page
```

Inside `args:` the same tokens work on property values (`type`, `default`,
`description`, `choices` and the choice items), but an args anchor has to be a
scalar on the same line.

Not supported: flow mappings (`{a: b}`), tags and multi-document files.

## Arguments

Argument properties are enforced when the command runs:

| Property | Effect |
|----------|--------|
| `type` | The CLI value is converted to that type. `int`, `number` and `bool` reject values that do not parse. Unknown type names fall back to `str`. |
| `required` | A missing argument with no `default` fails before the pipeline starts. |
| `positional` | Bare command-line arguments bind to positional args in declaration order. |
| `default` | Fills the argument when it is not provided, converted with the declared `type`. |
| `choices` | The provided value must match one of the listed values. |
| `description` | Shown in help output. |

Values reach an argument from these sources, later ones winning:

1. bare positional arguments, bound to `positional: true` args in order
2. `default:`
3. `key=value` or `--key=value` on the command line
4. `-l/--limit`, which always sets `limit`

Inside templates the value keeps its declared type, so `${{ args.limit }}`
with `type: int` renders as a number rather than a string.

## Auth Strategies

### `public`

No authentication required. The default strategy.

```yaml
strategy: public
```

### `cookie`

Attaches stored cookies to HTTP requests. Cookies are loaded from `~/.autocli/config.json`.

```yaml
strategy: cookie
```

### `header`

Injects `Authorization` header from stored tokens.

```yaml
strategy: header
```

### `intercept`

Captures cookies from a browser session by intercepting network requests. Requires browser mode.

```yaml
strategy: intercept
```

### `ui`

Requires user interaction in browser (e.g., login). Opens browser and waits for manual action.

```yaml
strategy: ui
```

## Complete Examples

### Simple HTTP API

```yaml
site: hackernews
name: top
description: Hacker News top stories
strategy: public
domain: news.ycombinator.com
columns:
  - title
  - url
  - points
  - author
  - comments
args:
  - name: limit
    description: Number of stories
    type: number
    default: 30
pipeline:
  - fetch: https://news.ycombinator.com
  - evaluate: |
      [...document.querySelectorAll('.athing')].slice(0, ${{ args.limit }}).map(row => {
        const titleEl = row.querySelector('.titleline a');
        const sub = row.nextElementSibling;
        return {
          title: titleEl?.textContent || '',
          url: titleEl?.href || '',
          points: parseInt(sub?.querySelector('.score')?.textContent) || 0,
          author: sub?.querySelector('.hnuser')?.textContent || '',
          comments: parseInt(sub?.querySelector('a:last-child')?.textContent) || 0,
        };
      })
  - select: data
```

### Browser-Based with Authentication

```yaml
site: bilibili
name: favorites
description: Bilibili user favorites
strategy: cookie
domain: www.bilibili.com
browser: true
columns:
  - title
  - bvid
  - author
args:
  - name: uid
    description: User ID
    required: true
    positional: true
    type: string
pipeline:
  - navigate: "https://space.bilibili.com/${{ args.uid }}/favlist"
  - wait:
      selector: ".fav-list"
  - evaluate: |
      [...document.querySelectorAll('.fav-list .item')].map(el => ({
        title: el.querySelector('.title')?.textContent?.trim() || '',
        bvid: el.querySelector('a')?.href?.match(/BV\w+/)?.[0] || '',
        author: el.querySelector('.author')?.textContent?.trim() || '',
      }))
  - select: data
```

### REST API with Pagination

```yaml
site: github
name: repos
description: List user repositories
strategy: header
columns:
  - name
  - description
  - language
  - stars
args:
  - name: user
    description: GitHub username
    required: true
    type: string
  - name: limit
    type: number
    default: 30
pipeline:
  - fetch:
      url: "https://api.github.com/users/${{ args.user }}/repos"
      headers:
        Accept: application/vnd.github.v3+json
      params:
        sort: updated
        per_page: "${{ args.limit }}"
  - select: data
  - map:
      name: "${{ item.name }}"
      description: "${{ item.description | default: '' }}"
      language: "${{ item.language | default: 'N/A' }}"
      stars: "${{ item.stargazers_count }}"
```

### Download Pipeline

```yaml
site: bilibili
name: download
description: Download Bilibili video
strategy: cookie
browser: true
args:
  - name: bvid
    required: true
    type: string
pipeline:
  - navigate: "https://www.bilibili.com/video/${{ args.bvid }}"
  - wait:
      selector: "video"
  - evaluate: |
      document.querySelector('video')?.src || ''
  - select: data
  - download:
      tool: yt-dlp
      url: "${{ data }}"
      output: "${{ args.bvid }}.mp4"
```

## Pipeline Step Quick Reference

| Step | Params | Returns | Browser? |
|------|--------|---------|----------|
| `fetch` | URL string or `{url, method, body, params, on_error}` | Response body string | No |
| `navigate` | URL string or `{url, settleMs}` | Previous data (pass-through) | Yes |
| `evaluate` | JS expression string | Evaluated JSON value | Yes |
| `click` | CSS selector string | Previous data | Yes |
| `type` | `{selector, text}` | Previous data | Yes |
| `wait` | Seconds, `{time}`, `{selector}`, or `{text}` | Previous data | Yes |
| `press` | Key name string (e.g. "Enter", "Escape") | Previous data | Yes |
| `snapshot` | (none) or `{selector, include_hidden}` | A11y tree as JSON | Yes |
| `screenshot` | (none) or `{full_page, selector, path}` | Base64 PNG string | Yes |
| `scroll` | Count (default: 3) | Previous data | Yes |
| `tap` | `{store, action, capture}` | Captured API response | Yes |
| `intercept` | `{url_pattern}` | Previous data | Yes |
| `collect` | `{parse}` (optional JS function) | Intercepted requests | Yes |
| `select` | Dot-path string | Extracted value (cloned) | No |
| `map` | Object with template values | Mapped array | No |
| `filter` | Template condition string | Filtered array | No |
| `sort` | Field string or `{by, order}` | Sorted array | No |
| `limit` | Number or template string | Truncated array | No |
| `download` | `{tool: yt-dlp, url, output}`, `{type: article, url, output}`, or `{url}` | See below | No |

`download` has three modes: `tool: yt-dlp` runs yt-dlp as a subprocess,
`type: article` writes the fetched document to disk, and the default mode
returns metadata only, without writing a file.

## Current Adapter Count

The repository contains **345 YAML adapters** across **56 sites** including:

`antigravity`, `apple-podcasts`, `arxiv`, `barchart`, `bbc`, `bilibili`, `bloomberg`, `boss`, `chaoxing`, `chatgpt`, `chatwise`, `codex`, `coupang`, `ctrip`, `cursor`, `devto`, `discord`, `douban`, `doubao`, `facebook`, `google`, `grok`, `hackernews`, `huggingface`, `instagram`, `jike`, `jimeng`, `linkedin`, `linux-do`, `lobsters`, `medium`, `notion`, `reddit`, `reuters`, `sinablog`, `sinafinance`, `smzdm`, `stackoverflow`, `steam`, `substack`, `tiktok`, `twitter`, `v2ex`, `weibo`, `weixin`, `weread`, `wikipedia`, `xiaohongshu`, `xiaoyuzhou`, `xueqiu`, `yahoo-finance`, `yollomi`, `youtube`, `zhihu`
