# AutoCLI（Zig 重写版）

> [AutoCLI](https://github.com/nashsu/AutoCLI)（Rust）的 Zig 0.17.1 重写版 —— 用一条命令从 56 个站点获取结构化数据，仓库内置 345 个 YAML 适配器，单一可执行文件、零外部依赖。

**[English](README.md) | 中文**

## 这是什么

AutoCLI 把一个网站变成一条命令行命令。每条命令都是一个声明式 YAML 适配器：认证策略、抓取并整形数据的 pipeline 步骤、输出列，以及带类型的参数。本仓库是原 Rust 实现的完整 Zig 重写。

仓库内包含：

- **345 个适配器，分布在 56 个站点目录**（`adapters/`，其中 `test/` 下是 8 个测试用适配器）
- **19 种 pipeline 步骤** —— HTTP、浏览器自动化、内存内变换、下载
- **34 个模板过滤器 + 8 个函数**，用于 `${{ expression | filter }}` 数据整形
- **5 种输出格式** —— table、JSON、YAML、CSV、Markdown
- **浏览器桥接** —— 本地 daemon + Chrome 扩展，或直连 CDP
- **外部 CLI 透传** —— `gh`、`docker`、`kubectl`、`obsidian`、`readwise`、`gws`，也可通过 `~/.autocli/external-clis.yaml` 自定义
- **AI 辅助命令** —— `auth`、`search`、`generate`，调用 autocli.ai 接口（需要 token）

Zig 版的特性：

- **零外部依赖** —— 只用 Zig 标准库；YAML 解析器、模板引擎、WebSocket 客户端、HTTP daemon 全部手写
- **单一二进制** —— 无运行时依赖，无需额外安装
- **显式内存管理** —— 每块分配都有明确归属并被释放，测试全程开启泄漏检查
- **不使用 `@panic`** —— 失败以 `CliError` 传递，输出图标与错误码

## 快速开始

### 前置条件

- Zig 0.17.1 或更新版本（`zig version`）；`build.zig` 会拒绝更旧的工具链

### 构建

```bash
zig build
```

产物位于 `zig-out/bin/autocli`。

### 运行

```bash
# 列出全部站点与命令
./zig-out/bin/autocli list

# 只看一个站点
./zig-out/bin/autocli list hackernews

# 公开 API，不需要浏览器（需要外网）
./zig-out/bin/autocli hackernews top --limit 5 --format json

# 需要浏览器与登录 Cookie
./zig-out/bin/autocli bilibili search "zig programming"

# 位置参数，需要浏览器
./zig-out/bin/autocli youtube transcript "dQw4w9WgXcQ"

# 环境诊断
./zig-out/bin/autocli doctor
```

公开适配器需要外网；浏览器适配器需要 daemon 与 Chrome 扩展（见下文）。`--sandbox` 会替换为模拟浏览器，适合只验证适配器的变换步骤。

### 测试

```bash
zig build test
```

13 个测试套件、194 个测试用例，带泄漏检查。`zig fmt --check src build.zig` 必须保持干净。

## 内置命令

| 命令 | 说明 |
|------|------|
| `autocli list [站点] [--json]` | 列出站点与命令；给出站点名时只列该站点，`--json` 以 JSON 输出目录 |
| `autocli describe <站点> <命令> [--json]` | 输出该命令的参数、列、策略与一行可直接使用的用法 |
| `autocli find <关键词>... [--json]` | 在本地适配器中按关键词搜索（离线，不需要 token） |
| `autocli doctor` | 检查 Chrome、daemon、扩展、外部 CLI、配置文件，并抽检内置适配器 |
| `autocli completion [--shell bash\|zsh\|fish]` | 输出 shell 补全脚本（默认 bash） |
| `autocli help` | 用法说明，等同 `--help`；文案随 `AUTOCLI_LANG` / `LANG` 切换（zh、en、ja） |
| `autocli auth [token]` | 显示脱敏后的 autocli.ai token，或写入 `~/.autocli/config.json` |
| `autocli search <url>` | 按 URL 向 autocli.ai 搜索适配器（需要 token） |
| `autocli generate <url> [goal=...]` | 让 autocli.ai 生成适配器 YAML（需要 token） |
| `autocli explore <url>` | 用真实浏览器探测站点、汇报发现的接口；离线分析页面自身流量，无需 token |
| `autocli read <url> [format=] [output=]` | 通过 Chrome CDP 抽取文章正文；`format` 为 `markdown`、`text`、`html`、`json` |
| `autocli validate <路径>... [--json]` | 对适配器文件或目录做 lint 并给出行号；有错误时退出码为 1 |
| `autocli new <站点> <命令> [--force]` | 在 `~/.autocli/adapters/<站点>/<命令>.yaml` 写入适配器骨架 |
| `autocli schema` | 以 JSON 输出步骤与键目录 |
| `autocli --daemon` | 在 19825 端口启动浏览器桥接 daemon |

`read` 直连 Chrome，要求它以 `--remote-debugging-port=9222` 启动。

### 全局选项

| 选项 | 说明 |
|------|------|
| `--format <fmt>`、`-f` | `table`、`json`、`yaml`、`csv`、`md` |
| `--limit <n>`、`-l` | 总是写入 `limit` 参数 |
| `--output <file>`、`-o` | 输出到文件（仅相对路径） |
| `--verbose` | 详细日志；也可用 `AUTOCLI_VERBOSE=1` |
| `--sandbox` | 使用模拟浏览器，不连接真实 Chrome |
| `--step` | 每个 pipeline 步骤执行前提示确认 |
| `--fields a,b,c` | 只保留这些字段，顺序照给 |
| `--dry-run`、`--plan` | 打印渲染后的流程，不发任何请求 |
| `--json` | 失败时在 stderr 输出一个 JSON 对象 |
| `--version`、`-v` | 版本号与构建所用的 Zig 版本 |

## 适配器参数

适配器声明带类型的参数；CLI 在 pipeline 执行前完成绑定、校验与类型转换。

```bash
autocli bilibili search "zig programming"         # 位置参数，按声明顺序绑定
autocli bilibili search query="zig programming"    # 具名参数
autocli bilibili search --query="zig programming"  # 具名参数
autocli hackernews top --limit 5                   # 全局选项，总是写入 limit
```

- 裸值按声明顺序绑定到 `positional: true` 的参数。
- `key=value` 与 `--key=value` 设置具名参数，重复时后者生效。
- 值会按声明的 `type` 转换；`int`、`number`、`bool` 遇到无法解析的值会报错。
- 缺少 `required` 参数，或取值不在 `choices` 内，会在 pipeline 开始前失败。
- 未传入的参数回退到适配器的 `default`。

## 架构

架构文档见 [ard.md](ard.md)，细节参考 [docs/](docs/)。

```
src/
├── main.zig              # CLI 入口：参数解析、路由、信号处理
├── cli/                  # 参数解析器、内置命令、i18n、外部 CLI 透传
├── core/                 # CliCommand、ArgDef、Strategy、CliError、IPage vtable、env、HTTP 工具、安全检查
├── pipeline/             # 执行器、步骤注册表、上下文
│   ├── steps/            # fetch、browser（12 种步骤）、transform、download
│   └── template/         # ${{ expression | filter }} 引擎及其测试
├── browser/              # daemon、daemon 客户端、CDP 客户端、页面实现、沙箱、DOM 工具
├── discovery/            # YAML 适配器解析、用户适配器、嵌入的内置适配器
├── external/             # 外部 CLI 加载与透传
├── output/               # table、JSON、YAML、CSV、Markdown 渲染器
├── ai/                   # explore、synthesize、cascade、autocli.ai 客户端、配置
└── tests/                # 集成测试、YAML 模糊测试、HTTP 兼容性测试
```

### 关键设计决策

| 决策 | 原因 |
|------|------|
| **vtable 接口（IPage）** | Zig 没有 trait；vtable + opaque 指针为 daemon、CDP、沙箱三种页面实现提供运行时多态 |
| **同步 I/O + 线程** | Zig 0.17 移除了 async/await，`std.http.Client` 是阻塞式的 |
| **构建期嵌入适配器** | `build.zig` 扫描 `adapters/` 并生成 `src/discovery/builtin_adapters.zig`，因此内置命令在任何目录都能执行且无需读文件；但被执行的适配器 YAML 仍在运行时解析 |
| **手写 Pratt 解析器** | `${{ expression \| filter }}` 语法足够小，手写比引入依赖更轻 |
| **`std.json.Value`** | 用标准库动态 JSON 类型替代 `serde_json::Value` |

### Pipeline 步骤（19 种）

| 步骤 | 类别 | 说明 |
|------|------|------|
| `fetch` | HTTP | GET/POST，支持请求头、请求体、查询参数、Cookie 或 Header 认证 |
| `navigate` | 浏览器 | 导航到 URL，可指定稳定等待时间 |
| `evaluate` | 浏览器 | 在页面上下文执行 JavaScript |
| `click` | 浏览器 | 按 CSS 选择器点击 |
| `type` | 浏览器 | 向表单输入文本 |
| `press` | 浏览器 | 按键 |
| `wait` | 浏览器 | 按时间、选择器或文本等待 |
| `snapshot` | 浏览器 | 获取页面快照 |
| `screenshot` | 浏览器 | 截图 |
| `scroll` | 浏览器 | 滚动页面 |
| `intercept` | 浏览器 | 拦截网络请求 |
| `tap` | 浏览器 | 状态管理桥接（store action） |
| `collect` | 浏览器 | 收集被拦截或捕获的数据 |
| `select` | 变换 | 按点路径提取数据 |
| `map` | 变换 | 基于模板的字段映射 |
| `filter` | 变换 | 按条件过滤 |
| `sort` | 变换 | 按字段升序或降序排序 |
| `limit` | 变换 | 限制结果数量 |
| `download` | 下载 | 下载媒体与文章 |

### 模板表达式

pipeline 中的值使用 `${{ expression | filter }}`：变量（`args.limit`、`item.title`、`index`、`data`）、属性访问、数组下标、算术、比较、逻辑、三元、函数调用与过滤器。

```yaml
- map:
    rank: ${{ index + 1 }}
    title: ${{ item.title | truncate(60) }}
    tag: ${{ item.tags | join(', ') | default('none') }}
```

过滤器（34 个）：`abs`、`basename`、`ceil`、`contains`、`default`、`endsWith`、`ext`、`first`、`float`、`floor`、`int`、`join`、`json`、`keys`、`last`、`length`、`lower`、`lowercase`、`replace`、`reverse`、`round`、`sanitize`、`slugify`、`split`、`startsWith`、`str`、`string`、`trim`、`truncate`、`unique`、`upper`、`uppercase`、`urldecode`、`urlencode`。

函数（8 个）：`Math.min`、`Math.max`、`Math.abs`、`Math.floor`、`Math.ceil`、`default`、`length`、`len`。

未知的过滤器名会原样透传输入值。参数写法与细节见 [docs/pipeline.md](docs/pipeline.md)。

## 浏览器扩展

浏览器适配器通过本地 daemon 驱动 Chrome：

```
autocli --daemon  →  127.0.0.1:19825 上的 HTTP + WebSocket  →  Chrome 扩展  →  chrome.debugger（CDP）
```

`extension/` 是 Chrome 扩展（TypeScript，保持上游原样）。构建后请把 `extension/` 目录本身作为「已解压的扩展程序」加载 —— `manifest.json` 在该目录根部，引用 `dist/background.js`：

```bash
cd extension
npm install
npm run build      # 生成 dist/background.js
```

设置 `AUTOCLI_CDP_ENDPOINT` 可跳过 daemon，直连 CDP。

## 适配器

一个适配器 YAML 定义一条命令：`site`、`name`（或别名 `command`）、`description`、`strategy`、`args`、`columns`、`pipeline`；可选键有 `domain`、`browser`、`timeout_seconds`、`navigate_before`。

`adapters/hackernews/top.yaml`：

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

### 查找顺序

命令按以下顺序解析适配器，命中即用：

1. `~/.autocli/adapters/<站点>/<命令>.yaml`
2. `~/.autocli/adapters/<站点>_<命令>.yaml`
3. 相对当前工作目录的 `adapters/<站点>/<命令>.yaml`
4. 构建期嵌入二进制的那一份

因此用户适配器会覆盖内置适配器，而内置命令在仓库目录之外同样可用。

### 新增适配器

- **不重新编译：** 把 YAML 放进 `~/.autocli/adapters/<站点>/`。
- **随仓库分发：** 新增 `adapters/<站点>/<命令>.yaml` 后执行 `zig build`，`build.zig` 会重新生成嵌入表。

格式说明见 [docs/adapters.md](docs/adapters.md)。

## 配置

| 路径 | 用途 |
|------|------|
| `~/.autocli/adapters/` | 用户适配器，优先级高于内置 |
| `~/.autocli/config.json` | autocli.ai token 与可选 LLM 配置 |
| `~/.autocli/external-clis.yaml` | 追加可透传的外部 CLI |

### 环境变量

| 变量 | 默认值 | 说明 |
|------|--------|------|
| `AUTOCLI_VERBOSE` | 未设置 | 详细日志；也认 `OPENCLI_VERBOSE` |
| `AUTOCLI_DAEMON_PORT` | `19825` | daemon 端口；也认 `OPENCLI_DAEMON_PORT` |
| `AUTOCLI_CDP_ENDPOINT` | 未设置 | 直连 CDP 端点（`ws://`、`http://host:port` 或 `host:port`），跳过 daemon；也认 `OPENCLI_CDP_ENDPOINT` |
| `AUTOCLI_BROWSER_COMMAND_TIMEOUT` | `120` | pipeline 超时（秒）；也认 `OPENCLI_BROWSER_COMMAND_TIMEOUT` |
| `AUTOCLI_BROWSER_CONNECT_TIMEOUT` | `30` | daemon 与扩展的连接预算（秒） |
| `AUTOCLI_BROWSER_EXPLORE_TIMEOUT` | `120` | 浏览器探索预算（秒） |
| `AUTOCLI_LANG` | 取自 `LANG` | 界面语言：`zh`、`en`、`ja` |
| `AUTOCLI_API_BASE` | `https://www.autocli.ai` | `search` 与 `generate` 的接口地址，仅允许 HTTPS |

## 站点与命令

下表按 `adapters/` 目录统计，共 56 个站点、345 个命令。「策略」列是各适配器 YAML 中声明的 `strategy`，未声明时为 `public`。是否需要浏览器由 `browser` 标记、策略以及 pipeline 中的浏览器步骤共同决定。

<details>
<summary>展开查看全部 56 个站点</summary>

| 站点 | 命令数 | 声明的策略 |
|------|--------|------------|
| antigravity | 9 | ui |
| apple-podcasts | 3 | public |
| arxiv | 2 | public |
| barchart | 4 | cookie |
| bbc | 1 | public |
| bilibili | 12 | cookie |
| bloomberg | 10 | cookie / public |
| boss | 14 | cookie |
| chaoxing | 2 | cookie |
| chatgpt | 6 | public |
| chatwise | 9 | ui |
| codex | 11 | ui |
| coupang | 2 | cookie |
| ctrip | 1 | cookie |
| cursor | 12 | ui |
| devto | 3 | public |
| discord-app | 7 | ui |
| douban | 7 | cookie |
| doubao-app | 7 | ui |
| doubao | 5 | cookie |
| facebook | 10 | 未声明 |
| google | 4 | public |
| grok | 1 | cookie |
| hackernews | 8 | public |
| hf | 1 | public |
| instagram | 14 | 未声明 |
| jike | 10 | cookie / ui |
| jimeng | 2 | cookie |
| linkedin | 1 | header |
| linux-do | 6 | 未声明 |
| lobsters | 4 | public |
| medium | 3 | cookie |
| notion | 8 | ui |
| reddit | 15 | cookie |
| reuters | 1 | cookie |
| sinablog | 4 | cookie / public |
| sinafinance | 1 | public |
| smzdm | 1 | cookie |
| stackoverflow | 4 | public |
| steam | 1 | public |
| substack | 3 | cookie / public |
| test | 8 | public |
| tiktok | 15 | 未声明 |
| twitter | 24 | cookie / intercept |
| v2ex | 11 | public |
| weibo | 2 | 未声明 |
| weixin | 1 | cookie |
| weread | 7 | cookie / public |
| wikipedia | 4 | public |
| xiaohongshu | 11 | cookie / intercept |
| xiaoyuzhou | 3 | public |
| xueqiu | 7 | 未声明 |
| yahoo-finance | 1 | cookie |
| yollomi | 12 | cookie / public |
| youtube | 6 | cookie |
| zhihu | 4 | cookie |

合计：345 个命令。`test` 站点是测试用适配器，不对应真实网站。

</details>

## 开发

```bash
zig build                                        # 调试版二进制
zig build test                                   # 全部测试套件
zig fmt --check src build.zig                     # 格式检查
zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl
./scripts/build-release.sh v0.1.0                 # 五个发布目标，输出到 release/
```

`scripts/install.sh` 会克隆仓库并从源码构建，因此需要 `git`、`curl` 与 Zig。实测 ReleaseSafe 体积从 Apple Silicon macOS 的约 2.7 MB 到 musl Linux 的约 13 MB 不等。

## 文档索引

| 文档 | 内容 |
|------|------|
| [ard.md](ard.md) | 架构文档 |
| [docs/architecture.md](docs/architecture.md) | 模块清单、设计决策、数据流 |
| [docs/pipeline.md](docs/pipeline.md) | 步骤、表达式、过滤器、函数 |
| [docs/adapters.md](docs/adapters.md) | 适配器 YAML 参考 |
| [docs/cli-reference.md](docs/cli-reference.md) | 命令、选项、输出格式、退出码 |
| [docs/browser.md](docs/browser.md) | daemon、扩展与 CDP 桥接 |
| [docs/design/](docs/design/) | 实现状态与 Zig 架构说明 |
| [COMPLETENESS.md](COMPLETENESS.md) | 与 Rust 原版的对照说明 |

## 致谢与许可证

本项目重写自 [AutoCLI](https://github.com/nashsu/AutoCLI)（Rust），内置适配器大多派生自 [OpenCLI](https://github.com/jackwener/opencli)（作者 jackwener，Apache-2.0）。

本仓库以 MIT 许可发布，见 [LICENSE](LICENSE)；第三方署名见 [NOTICE](NOTICE)。
