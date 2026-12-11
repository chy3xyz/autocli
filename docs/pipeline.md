# Pipeline Engine

The pipeline engine is AutoCLI's core execution model. Each adapter defines a pipeline — a sequence of steps that transform raw web data into structured output.

## Execution Model

```zig
pub fn executePipeline(
    allocator: std.mem.Allocator,
    io: std.Io,
    page: ?IPage,                    // null for non-browser pipelines
    pipeline: []const json.Value,    // step definitions from YAML
    args: std.StringHashMap(json.Value),  // user-provided + default args
    registry: *const StepRegistry,   // step handler lookup
    options: PipelineOptions,        // timeout, step-mode
    metrics: ?*ExecutionMetrics,     // optional timing/stats
) CliError!json.Value
```

Steps execute sequentially. Each step receives the previous step's output as input. The final step's output is the pipeline result.

```
data = null
for each step in pipeline:
    data = step.execute(allocator, io, page, params, data, args)
return data
```

Intermediate values are freed after each step. All transform steps clone their outputs to ensure the pipeline owns every value independently.

## Step Registry

Steps register via a vtable pattern:

```zig
pub const StepHandler = struct {
    ptr: *anyopaque,
    vtable: *const struct {
        name: *const fn (*anyopaque) []const u8,
        execute: *const fn (*anyopaque, Allocator, Io, ?IPage, json.Value, json.Value, StringHashMap) CliError!json.Value,
        isBrowserStep: *const fn (*anyopaque) bool,
    },
};
```

Four registration functions:

| Function | Steps | Browser? |
|----------|-------|----------|
| `registerFetchSteps()` | `fetch` | No |
| `registerTransformSteps()` | `select`, `map`, `filter`, `sort`, `limit` | No |
| `registerBrowserSteps()` | `navigate`, `evaluate`, `click`, `type`, `wait`, `press`, `snapshot`, `screenshot`, `scroll`, `tap`, `intercept`, `collect` | Yes |
| `registerDownloadSteps()` | `download` | No |

## Step Types

### HTTP Steps

#### `fetch`

Performs HTTP requests via `std.http.Client`.

```yaml
# Simple GET
- fetch: https://api.example.com/data

# Full request
- fetch:
    url: https://api.example.com/data
    method: POST
    headers:
      Content-Type: application/json
      Authorization: "Bearer ${{ args.token }}"
    body: '{"query": "${{ args.q }}"}'
    params:
      page: "1"
```

**Auth strategies:**
- `public` — no auth headers
- `cookie` — attaches stored cookies
- `header` — injects `Authorization` header from config
- `intercept` — captures cookies from browser session

**Returns:** Response body as string (HTML, JSON, etc.)

### Browser Steps

All browser steps require a connected browser (Chrome extension via daemon, or direct CDP).

#### `navigate`

```yaml
- navigate: https://example.com
# or
- navigate:
    url: https://example.com
    settleMs: 2000  # wait after navigation
```

#### `evaluate`

Executes JavaScript in the page context.

```yaml
- evaluate: "document.title"
# or complex expressions
- evaluate: |
    [...document.querySelectorAll('.item')].map(el => ({
      title: el.querySelector('h2').textContent,
      link: el.querySelector('a').href
    }))
```

**Returns:** The evaluated JavaScript value (parsed as JSON).

#### `click`

```yaml
- click: ".load-more-button"
```

#### `type`

```yaml
- type:
    selector: "#search-input"
    text: "${{ args.q }}"
```

#### `wait`

```yaml
- wait: 2                    # wait 2 seconds
- wait:
    selector: ".results"     # wait for element
- wait:
    text: "Loading complete" # wait for text
```

#### `press`

Dispatch keyboard events on the page.

```yaml
- press: Enter
- press: Escape
- press: ArrowDown
```

#### `snapshot`

Capture the accessibility tree of the page (or a subset via selector). Returns JSON.

```yaml
- snapshot                 # full page A11y tree
- snapshot:
    selector: ".main"      # scope to element
    include_hidden: false
```

#### `screenshot`

Capture a screenshot. Returns base64-encoded PNG string.

```yaml
- screenshot                          # viewport screenshot
- screenshot:
    full_page: true                   # full page
    selector: ".chart"                # element only
    path: "/tmp/shot.png"            # save to file
```

#### `scroll`

Auto-scroll the page to trigger lazy loading. Defaults to 3 scrolls.

```yaml
- scroll: 5               # scroll 5 times
- scroll                  # default: 3 scrolls, 300ms delay
```

#### `tap`

Invoke a Pinia/Vuex store action and intercept the resulting API response. Used for SPAs where data comes from internal state management, not the DOM.

```yaml
- tap:
    store: userStore       # Pinia store name
    action: fetchItems     # store action to call
    capture: "/api/"       # URL pattern to capture
```

#### `intercept`

Set up network request interception pattern.

```yaml
- intercept:
    url_pattern: "https://api.example.com/graphql"
```

#### `collect`

Retrieve intercepted network requests. Optionally apply a JS parse function.

```yaml
- collect                          # raw intercepted data
- collect:
    parse: "data.map(r => JSON.parse(r.body))"
```

### Transform Steps

All transform steps operate on in-memory JSON data. No network or browser access.

#### `select`

Extracts a value using dot-path notation.

```yaml
- select: data.items           # nested access
- select: "0.title"            # array index + field
- select: data                 # pass-through
```

Returns a cloned value (deep copy) so the pipeline owns the result.

#### `map`

Applies template expressions to each array item.

```yaml
- map:
    title: "${{ item.title | uppercase }}"
    url: "${{ item.url }}"
    score: "${{ item.score | default: '0' }}"
```

#### `filter`

Filters array items by condition.

```yaml
- filter: "${{ item.score > 10 }}"
- filter: "${{ item.title | contains: 'Zig' }}"
```

#### `sort`

Sorts array items.

```yaml
- sort: points                      # ascending by default
- sort:
    by: points
    order: desc
```

#### `limit`

Limits result count.

```yaml
- limit: 10
- limit: "${{ args.limit }}"
```



### Download Steps

#### `download`

Downloads files/media from URLs.

```yaml
- download:
    url: "${{ item.download_url }}"
    output: "${{ item.filename }}"
```

## Template Expressions

The template engine parses `${{ expression | filter }}` syntax using a hand-written Pratt parser.

### Expression Types

| Type | Example | Result |
|------|---------|--------|
| Literal | `42`, `1.5`, `'hi'`, `"hi"`, `true`, `null` | The literal value |
| Identifier | `args`, `data`, `item`, `index` | Variable lookup; an unknown name is `null` |
| Property access | `item.title` | Dot-path traversal |
| Index access | `args['video-id']`, `items.0` | Bracket or numeric index |
| Arithmetic | `a + b`, `a - b`, `a * b`, `a / b`, `a % b` | Number |
| Comparison | `a == b`, `a != b`, `a < b`, `a <= b`, `a > b`, `a >= b` | Bool |
| Logic | `a && b`, `a \|\| b`, `!a` | Bool |
| Ternary | `cond ? a : b` | `a` or `b` |
| Function call | `Math.min(a, b)`, `default(x)`, `len(x)` | Function result |
| Pipe filter | `item.name \| uppercase` | Filtered value |

### Filter Arguments

A filter takes arguments in any of these forms:

```
expr | filter: arg1, arg2     # colon, comma separated
expr | filter arg1 arg2       # whitespace separated
expr | filter(arg1)           # parenthesised
```

Inside the true branch of a ternary a `:` ends the branch and is not read as
a filter-argument separator, so `a ? b : c` keeps working.

### Built-in Filters (34)

| Filter | Args | Description |
|--------|------|-------------|
| `upper`, `uppercase` | — | Uppercase a string |
| `lower`, `lowercase` | — | Lowercase a string |
| `trim` | — | Strip surrounding whitespace |
| `truncate` | length (default 50) | Cut a string and append `...` |
| `replace` | old, new | Replace every occurrence |
| `slugify` | — | Lowercase alphanumerics joined by `-` |
| `sanitize` | — | Drop HTML tags |
| `ext` | — | File extension including the dot |
| `basename` | — | Text after the last `/` |
| `string`, `str` | — | Convert to string |
| `int` | — | Convert to integer, `0` when unparsable |
| `float` | — | Convert to float, `0.0` when unparsable |
| `abs` | — | Absolute value |
| `round`, `ceil`, `floor` | — | Round a float |
| `join` | separator (default `,`) | Join an array into a string |
| `split` | separator (default `,`) | Split a string into an array |
| `keys` | — | Object keys as an array |
| `first`, `last` | — | First or last array element |
| `reverse` | — | Reverse an array or a string |
| `unique` | — | Deduplicate an array by string form |
| `json` | — | JSON stringify |
| `urlencode`, `urldecode` | — | Percent-encode or decode |
| `default` | fallback | Used when the value is null, empty or false |
| `length` | — | String length, array length or object key count |
| `contains` | needle | Substring check, or array membership |
| `startsWith`, `endsWith` | affix | Prefix or suffix check |

An unknown filter name passes the value through unchanged.

### Functions

| Function | Description |
|----------|-------------|
| `Math.min(a, b)`, `Math.max(a, b)` | Smaller or larger of two numbers |
| `Math.abs(x)`, `Math.floor(x)`, `Math.ceil(x)` | Numeric helpers |
| `default(x)` | `x`, or `null` when called without an argument |
| `length(x)`, `len(x)` | String, array or object size |

### Template Context

Each template evaluation has access to:

| Variable | Description |
|----------|-------------|
| `args` | User-provided + default arguments |
| `data` | Current pipeline data (output of previous step) |
| `item` | Current array item (inside `map`/`filter`) |
| `index` | Current array index (inside `map`/`filter`) |

## Execution Metrics

When enabled, the pipeline tracks:

```zig
pub const ExecutionMetrics = struct {
    total_steps: usize,
    total_duration_ms: u64,
    browser_retries: usize,
    step_counts: std.StringHashMap(usize),  // step_name → count
};
```

Use `--step` flag for interactive step-by-step execution (prompts before each step).

## Retry Logic

Browser steps retry up to 3 times on failure. The limit is the compile-time constant `MAX_BROWSER_ATTEMPTS` in `src/pipeline/executor.zig`; there is no environment override. Non-browser steps execute once. Retries are tracked in `ExecutionMetrics.browser_retries`.

## Timeout

Global pipeline timeout defaults to 120 seconds (`DEFAULT_TIMEOUT_MS`). Configurable via `AUTOCLI_BROWSER_COMMAND_TIMEOUT` or `OPENCLI_BROWSER_COMMAND_TIMEOUT` environment variable (in seconds). Checked before each step execution.
