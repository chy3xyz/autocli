# AutoCLI Zig 架构文档 (ard.md)

> 本文档在编码前起草，现已按实现更新。逐文件行数见 [docs/architecture.md](docs/architecture.md)，实现状态与已知限制见 [docs/design/implementation-status.md](docs/design/implementation-status.md)。

## 1. 项目概述

将 Rust 实现的 AutoCLI 重写为 Zig 0.17.1：单一可执行文件、零运行时依赖、零第三方包，用声明式 YAML 适配器把网站变成命令行命令。

当前实现：

- 66 个 Zig 文件，22,302 行（含测试与生成的适配器表）
- 13 个测试套件、194 个测试，`zig build test` 全部通过且零泄漏
- 345 个 YAML 适配器，分布在 56 个站点目录
- 19 种 pipeline 步骤、34 个模板过滤器、8 个模板函数、5 种输出格式

## 2. 模块分解

对应 Rust 的 workspace crates，Zig 项目使用以下模块结构：

```
src/
├── main.zig           # CLI 入口，参数解析，命令路由，信号处理
├── cli/
│   ├── args.zig       # 命令行解析（位置参数、具名参数、全局选项）
│   ├── commands.zig   # 内置命令：list/doctor/completion/help/auth/search/generate/read
│   ├── external.zig   # 外部 CLI 检测与透传
│   ├── i18n.zig       # zh/en/ja 文案选择
│   └── mod.zig
├── core/
│   ├── command.zig    # CliCommand 结构体、navigate_before、freeCliCommand
│   ├── argdef.zig     # ArgDef、ArgType
│   ├── strategy.zig   # public/cookie/header/intercept/ui
│   ├── registry.zig   # 命令注册表与元数据
│   ├── error.zig      # CliError 错误集、图标与错误码
│   ├── ipage.zig      # IPage vtable 与选项结构
│   ├── env.zig        # 环境变量读取、超时解析
│   ├── http.zig       # HTTP 客户端封装、日志、超时
│   ├── security.zig   # 路径穿越防护、URL 与 SSRF 检查
│   └── mod.zig
├── pipeline/
│   ├── executor.zig   # 步骤执行引擎、重试、指标
│   ├── context.zig    # PipelineContext
│   ├── registry.zig   # StepHandler vtable 与 StepRegistry
│   ├── steps/
│   │   ├── fetch.zig      # HTTP 请求、查询参数编码、并发 per-item fetch
│   │   ├── browser.zig    # navigate/click/type/wait/press/evaluate/snapshot/screenshot/scroll/tap/intercept/collect
│   │   ├── transform.zig  # select/map/filter/sort/limit
│   │   └── download.zig   # 媒体与文章下载
│   └── template/
│       ├── mod.zig        # 表达式解析（Pratt）、求值、过滤器、函数
│       └── tests.zig      # 模板单元测试
├── browser/
│   ├── daemon.zig     # HTTP daemon (port 19825) + WebSocket
│   ├── client.zig     # daemon HTTP 客户端
│   ├── cdp.zig        # 直连 CDP 的 WebSocket 客户端
│   ├── page.zig       # DaemonPage
│   ├── bridge.zig     # BrowserBridge：选择 daemon 或 CDP
│   ├── sandbox.zig    # SandboxPage：测试用模拟浏览器
│   ├── dom.zig        # DOM 工具（JS 生成、XSS 转义）
│   ├── stealth.zig    # 反检测补丁
│   └── types.zig      # DaemonCommand、DaemonResult
├── output/
│   ├── format.zig     # OutputFormat、RenderOptions
│   ├── render.zig     # render 分发
│   ├── table.zig / json.zig / yaml.zig / csv.zig / markdown.zig
│   └── output_tests.zig
├── discovery/
│   ├── yaml.zig       # YAML → CliCommand 解析
│   ├── user.zig       # ~/.autocli/adapters/ 加载
│   ├── builtin.zig    # 内置适配器列举与查找
│   └── builtin_adapters.zig   # 构建期生成，勿手改
├── external/
│   └── mod.zig        # 外部 CLI 注册表与透传执行
├── ai/
│   ├── explore.zig    # 网站 API 探测（`autocli explore <url>`）
│   ├── cascade.zig    # 认证策略探测（库，无 CLI 入口）
│   ├── generate.zig   # 适配器生成（调用 autocli.ai）
│   ├── client.zig     # autocli.ai HTTP 客户端
│   ├── config.zig     # ~/.autocli/config.json 读写
│   └── ai_tests.zig
└── tests/
    ├── integration.zig  # 沙箱 pipeline、指标、全部适配器解析校验
    ├── yaml_fuzz.zig    # YAML 解析器模糊测试
    └── http_compat.zig  # std.http 行为兼容性测试
```

## 3. 关键设计决策

### 3.1 Trait → Vtable

Zig 没有 trait，浏览器操作使用 vtable + opaque pointer：

```zig
// core/ipage.zig
pub const IPage = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        goto: *const fn (*anyopaque, []const u8, ?GotoOptions) CliError!void,
        evaluate: *const fn (*anyopaque, []const u8) CliError!json.Value,
        click: *const fn (*anyopaque, []const u8) CliError!void,
        // ... 共 21 个方法
        close: *const fn (*anyopaque) CliError!void,
    };
};
```

三个实现：`DaemonPage`（经本地 daemon 与 Chrome 扩展通信）、`CdpPage`（直连 CDP）、`SandboxPage`（测试用模拟浏览器）。

### 3.2 async/await → 同步 I/O + 线程

Zig 0.17.1 已移除 async/await：

- HTTP 请求使用阻塞式 `std.http.Client`
- 浏览器操作通过 HTTP/WebSocket 与 daemon 或 CDP 同步通信
- 只有 per-item fetch 使用 `std.Thread` 并发，每个线程一个独立 client（`std.http.Client` 不是线程安全的）；其余步骤顺序执行

### 3.3 构建期嵌入适配器

`build.zig` 在构建时递归扫描 `adapters/`，排序后生成 `src/discovery/builtin_adapters.zig`（字符串字面量数组），替代 Rust 的 `build.rs` + `include!`。

运行时的适配器查找顺序（命中即用）：

1. `~/.autocli/adapters/<site>/<command>.yaml`
2. `~/.autocli/adapters/<site>_<command>.yaml`
3. 相对当前工作目录的 `adapters/<site>/<command>.yaml`
4. 构建期嵌入的那一份

嵌入副本让内置命令在仓库目录之外也能执行且无需读文件；但被执行的适配器 YAML 仍在运行时解析，`list` 走的是只读元数据的快速路径。

### 3.4 JSON Value 类型

使用 `std.json.Value` 作为动态数据类型，替代 `serde_json::Value`。对象键由调用方拥有：`ObjectMap.put` 只保存键切片，因此需要长期持有的键必须先 `dupe`，释放时逐键 `free`。

### 3.5 错误处理

Zig 的错误联合类型替代 Rust 的 `thiserror`：

```zig
pub const CliError = error{
    BrowserConnect, AdapterLoad, CommandExecution, Config,
    AuthRequired, Timeout, Argument, EmptyResult, Selector,
    Pipeline, Http, Io, Json, Yaml, OutOfMemory,
};
```

代码库不使用 `@panic`；错误在 `main.zig` 统一渲染为「图标 + 错误码 + 消息」。

### 3.6 手写解析器

YAML 解析器只覆盖适配器用到的子集，模板表达式用手写 Pratt parser，CDP 与 daemon 的 WebSocket 帧解析、HTTP daemon 全部基于标准库手写，因此项目零外部依赖。

## 4. 数据流

```
User Input
    ↓
main.zig（parseArgs：站点、命令、位置参数、具名参数、全局选项）
    ↓
内置命令？→ list / doctor / completion / help / auth / search / generate / read
    ↓ 否
外部 CLI 透传？（gh、docker、kubectl、obsidian、readwise、gws 与用户注册项）
    ↓ 否
适配器查找（用户 → 仓库 → 嵌入）
    ↓
yaml.zig → CliCommand
    ↓
参数绑定与校验（位置参数、默认值、具名覆盖、类型转换、required、choices）
    ↓
StepRegistry 注册 19 种步骤
    ↓
需要浏览器？→ BrowserBridge（daemon 或 CDP）或 SandboxPage；必要时预导航
    ↓
Pipeline Executor（顺序步骤、超时、浏览器步骤重试、逐步指标）
    ├─ fetch     → std.http.Client
    ├─ browser   → daemon / CDP
    ├─ transform → 内存内数据变换
    └─ download  → std.http.Client
    ↓
Output Renderer（table/json/yaml/csv/markdown）
    ↓
stdout 或 --output 文件
```

## 5. 依赖选择

| Rust 依赖 | Zig 替代方案 | 说明 |
|-----------|-------------|------|
| clap | 手写参数解析 | `src/cli/args.zig` |
| serde_json | std.json | Zig 0.17.1 内置 JSON 解析/序列化 |
| serde_yaml | 手写 YAML 解析器 | 仅解析适配器 YAML 子集 |
| reqwest | std.http.Client | 标准库 HTTP 客户端 |
| tokio | std.Thread | 同步 I/O + 按需线程 |
| pest | 手写 Pratt Parser | 模板表达式语法简单 |
| axum | std.http.Server | daemon 使用 |
| tungstenite | 手写 WebSocket | CDP 与 daemon 通信 |
| tracing | std.log | 标准库日志 |

**结论**: 零外部依赖，全部使用 Zig 标准库 + 手写解析器。

## 6. Pipeline Steps（19 种）

| Step | Category | Params | Browser |
|------|----------|--------|---------|
| fetch | HTTP | URL string / {url, method, headers, body, params} | No |
| navigate | Browser | URL string / {url, settleMs} | Yes |
| evaluate | Browser | JS expression string | Yes |
| click | Browser | CSS selector string | Yes |
| type | Browser | {selector, text} | Yes |
| press | Browser | key | Yes |
| wait | Browser | seconds / {time, selector, text} | Yes |
| snapshot | Browser | options | Yes |
| screenshot | Browser | options | Yes |
| scroll | Browser | {times, direction} | Yes |
| intercept | Browser | {pattern} | Yes |
| tap | Browser | {store, action, capture, select, timeout} | Yes |
| collect | Browser | {pattern, parse, keep} | Yes |
| select | Transform | dotted path string | No |
| map | Transform | object with template values | No |
| filter | Transform | condition string | No |
| sort | Transform | field string / {by, order} | No |
| limit | Transform | number / template string | No |
| download | Download | {items, output, subdir, filenamePrefix, tool} | 视来源而定 |

每个步骤在 YAML 中是一个只含单个键的对象，键即步骤名。未知步骤名会让 pipeline 失败。

## 7. Template 表达式语法

使用手写 Pratt parser 替代 pest PEG parser。

**语法支持**:
- 变量: `args.limit`、`item.title`、`index`、`data`
- 属性访问: `item.author.name`
- 数组索引: `data[0].name`、`args['video-id']`
- 算术: `+`, `-`, `*`, `/`, `%`
- 比较: `>`, `<`, `>=`, `<=`, `==`, `!=`
- 逻辑: `&&`, `||`, `!`
- 三元: `condition ? true_expr : false_expr`
- 函数调用: `Math.min(a, b)`、`default(x)`、`len(x)`
- 管道过滤器: `expr | filter`，参数可写成 `| f: a, b`、`| f a b` 或 `| f(a)`

**34 个内置过滤器**:
`abs`, `basename`, `ceil`, `contains`, `default`, `endsWith`, `ext`, `first`, `float`, `floor`, `int`, `join`, `json`, `keys`, `last`, `length`, `lower`, `lowercase`, `replace`, `reverse`, `round`, `sanitize`, `slugify`, `split`, `startsWith`, `str`, `string`, `trim`, `truncate`, `unique`, `upper`, `uppercase`, `urldecode`, `urlencode`

**8 个函数**: `Math.min`、`Math.max`、`Math.abs`、`Math.floor`、`Math.ceil`、`default`、`length`、`len`。

未知的过滤器名原样透传输入值（不报错）；三元 true 分支里的 `:` 优先作为分支结束符。

## 8. Browser Bridge 架构

```
CLI Process
    ├─ spawn daemon subprocess (--daemon)
    └─ BrowserBridge (HTTP client)
            ↓ HTTP (port 19825)
    Daemon (std.http.Server)
            ↓ WebSocket
    Chrome Extension (CDP)
            ↓ chrome.debugger API
    Chrome Browser
```

设置 `AUTOCLI_CDP_ENDPOINT` 时跳过 daemon，由 `CdpPage` 直连 CDP。

**IPage 方法（21 个）**: goto, url, title, content, evaluate, wait_for_selector, wait_for_navigation, wait_for_timeout, click, type_text, cookies, set_cookies, screenshot, snapshot, auto_scroll, tabs, switch_tab, close, intercept_requests, get_intercepted_requests, get_network_requests

## 9. CLI 层

**内置命令**: `list [site]`、`doctor`、`completion [--shell]`、`help`、`auth [token]`、`search <url>`、`generate <url> [goal=]`、`read <url> [format=] [output=]`，以及 `--daemon`。

**全局选项**: `--format/-f`、`--limit/-l`、`--output/-o`、`--verbose`、`--sandbox`、`--step`、`--version/-v`、`--help/-h`。

**适配器参数规则**:
- 裸值按声明顺序绑定到 `positional: true` 的参数
- `key=value` 与 `--key=value` 设置具名参数，后者覆盖前者
- 值按声明类型转换；`int`、`number`、`bool` 无法解析时报错
- 缺少 `required` 参数或取值不在 `choices` 内时，在 pipeline 执行前失败
- 未提供的参数使用适配器 `default`

**退出码**: 0 成功；1 一般错误（适配器缺失、解析失败、参数错误等）；130 被信号中断。

## 10. 适配器 YAML 能力

顶层键：`site`、`name`（或别名 `command`）、`description`、`strategy`、`domain`、`browser`、`timeout_seconds`、`navigate_before`、`args`、`columns`、`pipeline`。

- `columns`：内联 `[a, b]` 或块列表
- `args`：map 形式（`limit:` + 属性）或 list 形式（`- name: limit` + 属性）；属性有 `type`、`required`、`positional`、`default`、`choices`、`description`
- `timeout_seconds`：pipeline 超时；环境变量 `AUTOCLI_BROWSER_COMMAND_TIMEOUT` 优先
- `navigate_before`：`true`（默认，按 `domain` 预导航）、`false`（跳过）或具体 URL；pipeline 以 `navigate` 开头时不预导航
- 块标量 `|`、`|-`、`|+`、`>` 用于多行 JS

## 11. 配置和环境

**环境变量**（`AUTOCLI_` 与 `OPENCLI_` 两种前缀都认）：
- `AUTOCLI_VERBOSE` - 启用详细输出
- `AUTOCLI_DAEMON_PORT` - Daemon 端口（默认 19825）
- `AUTOCLI_CDP_ENDPOINT` - 直接 CDP 端点
- `AUTOCLI_BROWSER_COMMAND_TIMEOUT` - pipeline 超时（默认 120 秒）
- `AUTOCLI_BROWSER_CONNECT_TIMEOUT` - 连接预算（默认 30 秒）
- `AUTOCLI_BROWSER_EXPLORE_TIMEOUT` - 探索预算（默认 120 秒）
- `AUTOCLI_LANG` - 界面语言（zh/en/ja）
- `AUTOCLI_API_BASE` - autocli.ai 接口地址（仅 HTTPS）

**配置路径**:
- `~/.autocli/adapters/` - 用户自定义适配器
- `~/.autocli/config.json` - autocli.ai token 与可选 LLM 配置
- `~/.autocli/external-clis.yaml` - 追加外部 CLI 注册

## 12. 测试策略

`zig build test` 运行 13 个套件、194 个测试，零泄漏：

| 套件 | 覆盖 |
|------|------|
| core_tests | strategy、error、command、argdef、registry、env |
| security_tests | 路径穿越、URL/SSRF 检查 |
| pipeline_tests | 模板引擎、fetch、download |
| output_render_tests | 五种渲染器 |
| discovery_tests | YAML 解析（args 属性、块标量、嵌套映射、锚点/别名/合并键）、adapter lint |
| browser_tests | DOM 工具与页面辅助 |
| ai_tests | 配置解析、URL 构造、User-Agent |
| i18n_tests | 语言判定 |
| cli_tests | validate / new / schema 的纯函数 |
| integration_tests | 沙箱 pipeline、指标、全部 345 个适配器解析 |
| yaml_fuzz_tests | YAML 解析器健壮性 |
| http_compat_tests | 固定 Zig 版本下 std.http 的行为 |
| output_tests | `src/output/mod.zig`（仅 re-export，无测试块） |

每个模块根都带一个聚合 `test` 块，把子文件的单元测试纳入 `zig build test`；新增带测试的文件时必须挂到对应模块根上，否则测试不会执行。

## 13. 二进制体积与发布

实测 `zig build -Doptimize=ReleaseSafe`（未 strip）：

| 目标 | 体积 |
|------|------|
| aarch64-macos | 2.7 MB（strip 后 2.4 MB） |
| x86_64-macos | 3.0 MB |
| x86_64-windows-gnu | 3.1 MB（另加 7.5 MB 的 `.pdb`） |
| aarch64-linux-musl | 12.7 MB |
| x86_64-linux-musl | 13.1 MB |

`scripts/build-release.sh <version>` 构建上述五个目标；`scripts/install.sh` 从源码构建安装（需要 `git`、`curl`、Zig）。

## 14. 已知限制

- 没有异步 I/O：除 per-item fetch 外，步骤顺序执行
- YAML 解析器只覆盖适配器子集：多文档、复杂 flow 集合不支持（锚点、别名、merge key 已支持）
- 未知过滤器名静默透传，写错过滤器名不会报错
- 同一时间只有一个 Chrome 扩展持有命令槽（最新连接的生效）
- Windows 目标可编译并在 CI 跑测试，但未做完整认证
- `cascade` 只有库实现，没有 CLI 入口；`generate` 直接把 URL 与 goal 交给 autocli.ai，不做本地浏览器探索
