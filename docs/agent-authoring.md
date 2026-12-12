# Writing Adapters With an Agent

This is the loop for getting a working adapter in a few iterations, plus the
rules that silently break an adapter when they are missed. The format reference
is [adapters.md](adapters.md); the step semantics are in [pipeline.md](pipeline.md).

## The loop

1. **Ask for the catalog.** `autocli schema` prints every step with the keys it
   reads, whether it needs a browser, and whether a bare value is accepted.
   Read it instead of guessing key names.
2. **Start from a skeleton.** `autocli new <site> <command>` writes
   `~/.autocli/adapters/<site>/<command>.yaml`; a user adapter overrides the
   built-in one, so nothing in the repository has to change while iterating.
3. **Edit the YAML.**
4. **Lint.** `autocli validate <file>` reports errors and warnings with line
   numbers and exits 1 when there is at least one error. `--json` prints the
   same diagnostics as a JSON array. Directories are walked for `*.yaml`. It
   also checks the step names and keys, duplicate keys, unknown `strategy` and
   argument `type` values, columns no `map` step produces, unterminated template
   markers, and templates that read an argument the adapter does not declare.
5. **Run one item.** `autocli <site> <command> --limit 1 --verbose` prints every
   step and the shape it produced (`-> array[20]`, `-> object[13]`), so a wrong
   path or a missing field shows up immediately.
6. **Repeat** until validate is clean and the output has the expected columns.
7. **Ship it** by moving the file to `adapters/<site>/<command>.yaml` and
   running `zig build test`, which parses every adapter in the repository.

## Finding out what a command takes

Never guess an argument name. Two built-ins answer it offline:

- `autocli find <keyword>...` searches every local adapter by site, command,
  description, column and argument; every keyword must match.
- `autocli describe <site> <command> [--json]` prints the arguments (type,
  required, positional, default, choices), the columns, the strategy, whether a
  browser is needed, and a usage line you can run as it stands.

## Check the shape before spending a request

`autocli <site> <command> --dry-run` renders the pipeline with every template
resolved and prints one line per step, marking the steps that run once per item
of the previous step. No request is sent, so a wrong URL or a misspelled field
costs a few tokens instead of a round trip and a large tool output. Add
`--json` for the same plan as one object.

## Keep the output small

A result goes into a transcript that is sent again on every later turn, so ask
for less:

- `--limit N` bounds the rows.
- `--fields title,url` keeps only those fields, in that order; a name no row
  carries fails with an error that names a field the rows do have.
- `--format json` gives a machine-readable result; `table` is the cheapest to
  read for a person.

A failure is one line: with `--json` it is one JSON object
(`{"error":{"code","name","message","exit"}}`), and the process always exits
non-zero, so a script can tell a failure from an empty result.

## Public API or browser?

- Try the site's JSON API first: `fetch` then `select` / `map` / `filter` /
  `limit`. It needs no browser and is the fastest path.
- Use browser steps only when the data is rendered client side or needs the
  page's cookies: `navigate`, `evaluate`, `click`, `type`, `wait`, `snapshot`,
  `intercept` + `collect`.
- `strategy` is `public` for plain HTTP, `cookie` / `header` / `intercept` when
  authentication is needed, `ui` for a pure browser flow.

## Rules that bite

- A step object must have **exactly one key**, the step name. Two keys in one
  step object is an error.
- `params:` must be a **nested mapping**: indent its keys deeper than `params:`.
  A key at the same indent becomes a sibling of `params` and the query
  parameters are dropped without an error.
- `fetch` reads only `url`, `method`, `body` and `params`. **`headers:` is
  ignored** — authentication headers come from the strategy, not from the step.
- `body` only applies to a per-item fetch, that is, a URL containing
  `${{ item }}`.
- `select` takes a dot path string, `map` an object of templates, `filter` a
  template condition, `sort` a field name or `{by, order}`, `limit` a number or
  a template.
- Every name in `columns` has to be produced by a `map` step, otherwise the
  column is empty.
- The timeout key is `timeout_seconds`; `timeout` and `timeoutSeconds` are
  ignored.
- A per-item fetch runs up to ten items in parallel, and one failing item fails
  the whole step unless the step sets `on_error: skip`, which drops the failed
  items and returns the rest.
- Templates are `${{ args.x }}`, `${{ item.y }}`, `${{ index + 1 }}`; filters
  and functions are listed in [pipeline.md](pipeline.md). An unknown filter
  passes its input through unchanged.
- Anchors (`&name`), aliases (`*name`) and the merge key (`<<: *name`) work,
  including inside `args:` for scalar values. See [adapters.md](adapters.md).

## Reading validate output

```
adapters/demo/search.yaml:12: error: unknown step 'frobnicate'
adapters/demo/search.yaml:12: warning: step 'scroll' does not read key 'times'
adapters/demo/search.yaml: warning: column 'created' is not produced by any map step
checked 1 file(s): 1 error(s), 2 warning(s)
```

`path:line: severity: message`; a diagnostic without a line is printed as
`path: severity: message`. Warnings are usually real: they mean a key or a
column that the pipeline never reads or produces.

# Troubleshooting

| Symptom | What to check |
|---------|---------------|
| Columns are empty | `columns` must match the keys of the last `map` step; `validate` warns about a column no `map` produces. |
| A step produced the wrong shape | Run with `--limit 1 --verbose` and read the `-> array[N]` / `-> object[N]` line after every step; fix the `select` path or the `map` fields. |
| `fetch` fails to parse | The URL is not a JSON API. Use the API endpoint, or switch to browser steps (`navigate` + `evaluate`). |
| Browser step fails with `Pipeline` | No page: run `autocli doctor`, start Chrome with the extension, or set `AUTOCLI_CDP_ENDPOINT`. |
| An argument has no effect | Check the name in `args:` against the template (`args.name`), and whether it is `positional`. `validate` warns about a template that reads an undeclared argument. |
| A request seems to hang | Connect is bounded by the probe and the per-request deadline; `--verbose` prints the probed address, a reused address and every retry. |
| A download row says `failed` | The `size` column carries the reason: `Http` (status or a blocked CDN), `Io` (cannot write), or `yt-dlp not installed`. |
| A template filter does nothing | `validate` warns about an unknown filter name; the engine passes an unknown filter through unchanged. |
| `validate` reports an unknown key | The step does not read it; `autocli schema` lists the keys each step accepts. |
## Checklist

- [ ] `autocli validate <file>` reports 0 errors and every warning is explained.
- [ ] `--limit 1 --verbose` shows the expected shape after every step.
- [ ] `columns` matches the keys of the last `map` step.
- [ ] Arguments agree with the command line: `required`, `positional`,
      `default`, `choices`.
- [ ] The file lives in `adapters/<site>/<command>.yaml` and `zig build test`
      passes.
