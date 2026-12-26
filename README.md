<p align="center">
  <img src="assets/icon.png" width="128" height="128" alt="CrackCrew Icon" />
</p>

<h1 align="center">CrackCrew</h1>

<p align="center">
  <strong>多模型 AI 群聊与本地多 Agent 协作桌面应用——把 Claude、GPT、Gemini、DeepSeek 拉进像 iMessage / 飞书 / 微信一样的协作群，共用一个文件夹接力干活。</strong><br/>
  <sub>Multi-agent group chat desktop app for Claude, GPT, Gemini, DeepSeek & local coding agents — an iMessage / Slack / Feishu-style AI team chat sharing one local folder, memory, and skills (local-first, native macOS).</sub>
</p>

<p align="center">
  <a href="assets/crackcrew-home.png"><img src="assets/crackcrew-hero.jpg" width="1080" alt="CrackCrew 主界面：居中 iMessage 群头、多模型星型接力、可折叠进度与右侧任务摘要视图（⌘I）。" /></a>
</p>

<p align="center">
  <a href="https://github.com/CrackerLab/CrackCrew/releases/latest">下载最新版</a> · <a href="assets/crackcrew-home.png">查看原始截屏</a> · <a href="CHANGELOG.md">更新日志</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-15%2B%20%2F%20Tahoe%20Liquid%20Glass-000000?style=flat-square&logo=apple" alt="macOS" />
  <img src="https://img.shields.io/badge/Swift-6%20%2F%20SwiftUI-F05138?style=flat-square&logo=swift&logoColor=white" alt="SwiftUI" />
  <img src="https://img.shields.io/badge/Zero%20Backend-100%25%20Local%20First-30D158?style=flat-square" alt="Local First" />
  <img src="https://img.shields.io/badge/License-MIT-0A84FF?style=flat-square" alt="MIT License" />
</p>

---

## 为什么做 CrackCrew？

如果你正在找一款**多模型群聊 / 多 Agent 协作桌面应用**，希望像在微信、飞书、Slack 或 iMessage 里拉工作群一样，让 **Claude、GPT、Gemini、DeepSeek** 等多个 AI 同时为你干活：
- 有的模型擅长联网调研与方案审美，有的擅长严谨代码审计与排错，有的免费极速适合起草初稿；
- 但平时在多个网页窗口和终端 CLI（**Codex (`codex`)**、**Antigravity (`agy`)**、**OpenCode (`opencode`)** 等）之间来回切换、手动复制粘贴上下文、同步本地文件非常割裂。

**CrackCrew** 是一个 **100% 本地运行、零第三方后端** 的多模型 AI 群聊工作台（原生 macOS SwiftUI 编译）：
它把你本机已登录的多个 AI Agent 和兼容 API 拉进同一个「任务群」，共用一个隔离任务文件夹、共享长期记忆（`MEMORY.md`）与共享 Skill 库，像跟几位各有所长的真实同事拉群协作一样——**你只管像平时聊天一样提需求或 `@` 某位成员，总控拆步、同事接力、互相审阅，产出直接落盘成可点击的文件卡片。**

> **核心理念：线性星型总控（Star Orchestration）**  
> 与其让多个 Agent 无序并行改崩同一份文件，不如由一位随时可切换的「总控」拆解步骤，各家模型围绕同一工作区按序接力、互相审阅，稳、省额度、且每一步都可预览并撤回。

---

## Overview (English)

**CrackCrew** is an open-source, **local-first multi-agent group chat app** (native macOS). Instead of juggling separate tabs or terminals for **Claude, GPT (Codex), Gemini (Antigravity), DeepSeek, OpenCode, or OpenAI-compatible APIs**, CrackCrew puts your AI models into one **iMessage / Slack / Feishu-style group chat** backed by a shared local task folder:

- **Room collaboration**. Mention a member to review work or hand off a task. Each room keeps its own lead and member list.
- **Task navigation**. Use `⌘K` to find rooms by title or member and filter for drafts, pending decisions or active tasks. Use `⌘F` to search messages in the current room.
- **Queue control**. Review waiting recipients, withdraw an unsent message or move it to an empty composer. Stop the current turn while keeping later requests, or stop all requests in that room. Recovering text never sends it.
- **Local workspace**. Preview Git checkpoints and choose whether to undo file changes alone or include the associated turn.
- **Live replies**. Three animated dots indicate an active reply. Expand public progress summaries and tool steps independently of the answer. Availability depends on the driver and model. Use ⌘F for room history, ⌘⇧K for a compression preview and ⌘U for reported usage and estimates.

---

## 核心特性

### 1. iMessage 风格多模型群聊与动态热插拔
- **1:1 居中群头 + 宽屏贴边画布**：居中大总控头像配自适应环绕小气泡，点击一键切总控或热插拔群成员；主对话与输入区随窗口自适应贴边舒展，告别窄列留白。
- **驱动与成员**　支持 `agy`、`codex`、`opencode`、自定义本机 CLI 和 OpenAI 兼容 API。每个群独立保留成员和总控。型号、思考深度、可见事件与用量字段依赖驱动、模型和服务商。
- **回复进度**　等待、思考、使用工具或输入时，头像旁的回复下方会出现三个点。驱动发出公开进度、可展示的摘要或工具事件时，正文上方会显示独立气泡。未收到公开进度时只显示等待状态。结束或停止后，三个点会消失。
- **查看步骤**　等待正文时默认显示最近三步，点「查看更早」展开其余步骤。开始显示正文时，步骤自动收起。点「进度」可以随时回看。每条回复最多保留最近 32 步，长进度会缩短。可在「设置 → 通用 → 回复进度」关闭自动展开。启用系统的「减弱动态效果」时三个点保持静止。
- **正文和进度分开**　只有正文参与后续对话和任务指令解析。公开进度随该条消息保存，不会另发一轮请求。新消息不会展示或保存模型的内部推理文本。部分 Codex 版本没有标注阶段，前一段可能要等到下一条消息或工具事件出现后才会归入进度。
- **最近一页**　长对话按需加载。打开、追加或点「回到最新」后，如果最末气泡没有进入窗口，应用会重新排版最近的消息，最多 16 条。长回复优先按需加载，单条回复仍保留全文。点顶部的「加载更早消息」可以继续翻阅，不会删除会话记录。
- **回看与新消息**　上翻后会暂停跟随。调整窗口大小时，跟随状态下会重新对齐底部，回看时会尽量保留正在阅读的消息。主动滚动会取消待执行的定位。正在生成的正文完全离开可见区域下方后，应用可以暂停绘制该气泡，继续接收文字。回滚到附近就显示当前内容。两个窗口看同一房间时可以分别上翻、跟随和填写选项卡。启用旁白时，仍在列表中的气泡保持更新。其他成员继续回复时，已加载消息的起点保持不变，「回到最新」会显示这段时间新增的消息数。点它或滚动到底部可以继续跟随。新增数按消息条目计算，正在生成的同一条回复更新多次只计一次。
- **群内查找**　按 `⌘F` 查找本群历史，可按发言人和日期筛选。回车或 `⌘↓` 前往下一条，`⌘↑` 返回上一条，`Esc` 回到原位置。按 `⌘⇧K` 查看压缩范围、批次及输入估算，确认后才调用模型。已完成的批次可在条件未变时继续使用。

**多任务与排队**

- `⌘K` 或点侧栏的放大镜，按任务名、成员名或 `@账号` 查找。可同时输入多个词，也可以筛出「等你决定」「有草稿」「进行中」。↑↓ 选择，回车打开，Esc 取消。这里不会搜索草稿正文或消息内容。
- `⌘N` 新建任务。右键点侧栏中的任务可重命名，名称最多 80 个字符。任务目录和成员的 CLI 会话不随名称变更。
- 在已有正文的开头或中间键入 `@`，用 ↑↓ 切换候选，按 Tab 或回车完成点名。再次回车发送，Shift 加回车换行。`⌘Z` 和 `⌘⇧Z` 撤销与重做编辑。点击已结束回复右上角的复制图标，复制含 Markdown 的正文，不带附件或进度。
- 成员正在处理任务时，新消息会排队。点输入框上方的「排队中」，再点「核对全文」查看所有收件人与原文。核对时队列仍会继续。撤回未开始的消息会保留记录。「取回编辑」只在输入框为空时可用，取回后需要手动发送。有排队消息时，点「停止」可以只停本轮，或一并撤回本任务中的排队请求。
- 拖入附件后，先等文件导入这个任务，再发送消息。切换任务不会改变附件的去向。请拖入普通文件，目录和文件链接不会复制。部分失败时请核对提示和文件卡，原文件仍在原处。
- 关闭窗口或退出时会检查未发草稿，退出还会检查执行中、排队、附件导入和文件回退。草稿仅保留在当前窗口内，确认丢弃并退出后无法恢复。已有成员成功接收的请求请先核对回执，避免重复执行。

**一次返回大段内容时**

当你正在跟随最新回复，CrackCrew 会分段呈现刚收到的大段正文。点「显示全文」可以立即读完。连续出字时按模型返回的节奏显示。长文优先复用已经排好的段落，完成后合并成一份可选文本。超长回复含组合表情或复杂文字时，仍可连续选择和复制多个段落。超长回复、历史、错误、中止、回看旧消息或使用旁白、减弱动态效果时直接显示。分段呈现只影响画面，不延迟保存和成员间交接。在「设置 → 通用 → 回复进度」可以关闭「分段显示一次收到的长回复」。

**让成员等你拍板**

- 例如输入 `@check 请审核 @edit 的表格`。明确要求只读复核时，应用只派发给复核员。请用任务里实际的成员账号替换示例账号。
- 成员需要你选择时，回答下方可出现「等你决定」。选一项或直接写补充要求，核对「本轮交给」与权限，再点发送。一次只交给一个成员，带上原答复供核实。超出 32 KiB 的答复保留开头和结尾并注明省略。
- 卡片默认只读。需要在任务目录写入时，除选择同意外还要单独勾选。安全模式、只读选项和纯 API 成员不提供写入勾选框。确认只对下一轮有效，全局设置保持不变。这是 CrackCrew 的后续任务确认，不会接管终端或系统弹窗。
- 如果模型在 A、B 两行选项之后写「请回复 A 或 B」，卡片会保留字母和选项说明。仅列可选方案、没有要求回复时仍显示正文。模型主动返回明确的 `[[ASK: ...]]` 格式最可靠。
- 点输入框上方的「等你决定」集中处理多个问题。答复一张只会关闭这一张。「稍后处理」收起问题，「跳过」会关闭它。待答期间自动巡检暂停。
- 直接发送新的普通消息前，应用会提示你核对已有问题。至少一位成员成功回复后才会关闭这批问题。排队后新出现的问题、撤回和全员失败都不会误清其他待答卡。卡片提交失败后可以修改再发，写入权限需要重新确认。
- 支持的模型可在正文最后单独一行给出 `[[ASK: 下一步怎么做？ | 保留原表 | 交给 @edit 汇总]]`。问题最多 180 字，2 至 5 个不同选项，每项最多 120 字。需要明确接手人时，每个选项只写一个有效成员账号。有冲突时先问用户，不同时自动接力或确认已完成。
- 模型没有返回标记时，应用会尝试识别文末直接提出的中文二选一、带问题的简短列表、明确的授权或后续动作询问，例如「你想先看全文，还是只看差异？」「需要我排版吗？」。普通说明、事实核对和含义模糊的文字保留在原文中。没有出现卡片时仍可点名回复。历史记录不会自动补卡。

自定义 CLI 默认保留普通文本和缩进。普通文本可以在换行前显示，具体取决于程序何时刷新标准输出。开启 JSON 事件后，可按行输出以下内容。同一进度 ID 的 `text` 更新整条内容，`delta` 追加片段。工具参数和内部思考字段不应作为公开进度发送。

```jsonl
{"type":"progress","id":"check","text":"正在核对三张表"}
{"type":"progress","id":"check","text":"三张表已核对"}
{"type":"text","delta":"合计 36 项。"}
```

### 2. 任务摘要视图（`⌘I`）、检查点回退（`⌘⌥Z`）与安全沙盒
- **右侧滑出式任务摘要面板（`⌘I`）**：零额外 Token 消耗，一屏汇总当前任务的 Todo 进度与共识简报、参与同事的轮次/耗时/缓存命中率、工作区交付文件及本地银河关联记忆。
- **一任务一目录 + 检查点双模式回退（`⌘⌥Z`）**：每个任务群独占 `~/CrackCrew/Tasks/<room>/`，拖入文件全员可读，AI 落盘自动生成可点击文件卡片；每轮改动前静默打本地 Git 快照，点击撤回先预览确切文件变更清单，支持**「撤回文件 + 本轮对话」**（同步更新星图索引）或**「仅撤回文件改动」**。
- **任务清单**　可以在同一群中发起计划、确认后派发指定步骤，并查看当前执行状态。停止、失败或尚未派发的请求单独标注。
- **三档安全沙盒**：输入框右下角自由切换 `安全（只读沙盒）` / `自动（任务目录沙盒）` / `全权（无沙盒）`。
- **隐式夜间定时监工（Watchdog）**：支持自然语言触发（如「每隔 1 小时让 `@gpt` 检查进度」），内置防休眠锁、周期只读巡检、死循环切断重启与最大重启熔断保护。

### 3. 本地银河记忆星图（Galaxy RAG，`⌘G`）
- **零外部依赖混合检索**：单文件 `~/CrackCrew/galaxy.db` 集成 SQLite3 FTS5 BM25（Apple `NLTokenizer` 中英分词）+ 128 维语义向量（`Accelerate vDSP`）+ RRF 融合 + 2-hop HippoRAG 2 PageRank 扩散。
- **跨群引用**　在 `⌘I` 任务摘要中选择允许引用的来源群。未选择来源时，其他群的历史不会自动进入本次提示词。全局记忆和共享技能有独立的适用范围。

### 4. 用量统计、前缀缓存优化与 52 周热力图（`⌘U`）
- **用量看板**　汇总驱动返回的输入、缓存、输出和思考用量，区分没有报告用量的调用。金额按可用的参考单价估算，最终费用请向服务商核对。
- **面向多 AI 的前缀缓存保护**：每位 AI 在每间房间保持独立原生续聊会话 ID；`AGENTS.md` 字节级比对防重写、续聊增量去重，最大程度保住各家 Prompt Caching 命中率。

### 5. 统一全局记忆与共享 Skill 库
- 维护一份 `~/CrackCrew/MEMORY.md` 和 `~/CrackCrew/Skills/`，自动软链同步到每间房间的 `.agents/skills`、`.claude/skills`、`.opencode/skills`，一次配置全员共享。
- 仓库内置 [`starter-skills/`](starter-skills/)（通用办公 PDF/Word/Excel/PPT 读写、商务写作、反营销交叉调研）。

---

## 系统架构

```mermaid
flowchart LR
    UI["CrackCrew Native macOS App<br/>SwiftUI · Liquid Glass · Charts"] --> Store["OrchestratorStore<br/>线性星型总控 · @路由 · 接力 · Todo · 监工"]
    Store --> Runner["CLIRunner<br/>原生流式解析 · Token/缓存采集 · 三档沙盒"]
    Store --> WS["WorkspaceManager<br/>隔离目录 · AGENTS.md 防重写 · 静默 Git 撤回"]
    Store --> RAG["GalaxyRAGEngine<br/>SQLite FTS5 + vDSP 向量 + RRF + 2-hop PPR"]

    Runner --> AGY["agy CLI<br/>Gemini / Claude"]
    Runner --> Codex["codex CLI<br/>GPT + --search"]
    Runner --> OC["opencode CLI<br/>DeepSeek / BYOK / 免费池"]
    Runner --> API["OpenAI 兼容 API"]

    WS --> Dir["~/CrackCrew/<br/>Tasks · MEMORY.md · Skills · crew.sqlite3 · galaxy.db"]
```

---

## 快速开始（Quick Start）

### 安装预编译版本

从 [GitHub Releases](https://github.com/CrackerLab/CrackCrew/releases/latest) 下载最新版的 `CrackCrew-*-arm64.zip`。适用于 Apple Silicon 和 macOS 15+。升级时先退出旧版，再解压并打开新版应用。应用会沿用本机任务目录，并保留旧版 JSON 记录。

发布包使用 Ad-hoc 签名，尚未经过 Apple 公证。

首次打开若被 macOS 拦截，确认应用来自本仓库发布页后，进入「系统设置 → 隐私与安全性」，选择「仍要打开」。也可在核对安装包后，仅对这个应用执行 `xattr -dr com.apple.quarantine /Applications/CrackCrew.app`。 [Apple 打开应用说明](https://support.apple.com/zh-cn/102445)

升级后，系统可能要求重新授权读取钥匙串中的 API Key。本机 CLI 的登录由各工具管理。

### 环境要求
- macOS 15+（推荐 macOS 26 Tahoe 以获得完整原生 Liquid Glass 体验，Apple Silicon / Swift 6）
- Xcode Command Line Tools（`xcode-select --install`）
- 至少安装并登录以下任意一个本机 CLI（**CrackCrew 不内置任何账号或 API Key，全部复用你本机已登录的官方 CLI**）：
  - **Antigravity CLI (`agy`)**：安装并完成登录
  - **Codex CLI (`codex`)**：安装并完成 ChatGPT / OpenAI 登录
  - **OpenCode CLI (`opencode`)**：通过 `opencode models` 同步可用模型，并按标识分组；如需接入 DeepSeek 等自有 Key，运行 `opencode auth login`

### OpenCode 成员和费用提示

OpenCode 的同一供应商目录中有普通模型和限时免费模型。CrackCrew 仅将 `opencode/` 下名称以 `-free` 结尾的单段模型和 `opencode/big-pickle` 归入免费组。免费期、限额与计费以 [OpenCode 官方模型目录](https://opencode.ai/docs/console/models/) 和账户记录为准。计费条件可能发生变化，建议在邀请新模型前核对。应用不会根据列表顺序猜测 CLI 默认模型。

如果旧版把普通模型自动添加到免费组，新版会暂停该自动成员，保留聊天、代号和任务关联。在成员编辑页确认计费方式后重新启用，就能作为手动成员使用。已经手动创建的普通成员仍由你管理。

删除任务群需要确认。确认后会停止该群正在执行的任务及定时监工，应用中的消息和未提交草稿会被移除，任务文件夹保留。

### Codex 的版本与模型

在「设置 → AI 成员」查看实际选用的 Codex 版本，指针悬停在版本上可查看路径。点击「重新检测」只检查本机文件和标准安装位置的 `codex --version`，不会请求模型。留空路径时优先使用版本较高的已识别安装，同版本优先独立版。显式指定的路径会保留。本机版本检测超时时，每轮扫描最多多试一次 `--version`，不会因此重发消息。自定义脚本不会因打开菜单而执行，界面可能显示「版本未知」。

用 ChatGPT 账户登录时，GPT-6.3 Astra 要求 Codex CLI 0.177.1 及以上，GPT-6.2 Astra 和 Sol 要求 0.166.0 及以上。详见 [OpenAI 的版本说明](https://help.openai.com/en/articles/20001275-chatgpt-work-and-codex)。本机缓存里的模型不一定对当前账户开放。

- 已知版本不足时，输入区会显示受影响的成员。可在更新 CLI 后重新检测，或切换该成员采用的路径或模型。切换会重置该成员在各个任务里的 CLI 会话，保留聊天记录，需手动发送。
- 最近一条回复报告模型不可用时，可在输入区选择其他模型。上轮仅有一个失败收件人、原问题仍与失败回复相邻且输入框为空时，可点「取回原问题」。群发、选项卡答复和来源不明确的消息不提供取回操作。核对收件人与权限后再发送。
- 在「任务摘要」查看当前成员配置和历史结果。概览里的上下文按有效消息计数，已纳入简报的消息不再逐条计入。失败或停止的请求在成员栏单独统计。将指针悬停在型号上可核对上次的型号和耗时。用量后面的星号表示还存在未上报用量的调用。
- 窗口较矮时，顶部头像和成员名称排在一行。窄窗口展开概览时会暂时收起任务栏，关闭概览即可回到原有布局。也可用左上角按钮直接切回任务栏。
- 输入框支持回车发送、Shift 加回车换行。新任务与原任务各有独立草稿，退出应用前仍需自行保留未发送的文字。

### 一键编译并运行

```bash
git clone https://github.com/CrackerLab/CrackCrew.git
cd CrackCrew
bash scripts/build_app.sh
open CrackCrew.app
```

使用 `swift test` 运行隔离回归。也可以通过 `bash scripts/run-regression-checks.sh --filter <测试名称>` 单独运行测试。

如果使用 Command Line Tools 时提示找不到 `Testing`，可用 `bash scripts/run-regression-checks.sh` 补齐该工具链的框架搜索路径。

> 可选：如果想让所有模型（包括 OpenCode 免费模型）都能直接读写并生成规范中文排版的 PDF / Word / Excel / PPT，可将 [`starter-skills/`](starter-skills/) 复制到 `~/CrackCrew/Skills/` 并安装轻量隔离文档依赖：
> ```bash
> cp -R starter-skills/* ~/CrackCrew/Skills/
> python3 -m venv ~/CrackCrew/.venv
> ~/CrackCrew/.venv/bin/pip install pypdf pdfplumber python-docx openpyxl python-pptx "reportlab==4.2.5"
> ```

---

## 迭代历程（Vibe Coding Journey）

本项目通过密集的人机共创迭代完成，主要阶段见 [`CHANGELOG.md`](CHANGELOG.md)。
1. **v0.1.0 架构定型**：放弃易冲突的并行蜂群，确立「线性星型总控 + 独立共享目录 + 零后端」路线；
2. **v0.2.0 协议打通**：实机联调 `agy`、`codex`、`opencode` 无头 JSON 流式协议，补齐隐式夜间监工与静默 Git 撤回；
3. **v0.3.0 苹果原生质感**：告别全局透明卡顿，采用深浅自适应实体画布 + 局部液态玻璃控件，将全部磁盘/Git I/O 迁离主线程实现 `< 1ms` 切换；
4. **v0.4.0 本地银河 RAG 与沙盒**：纯本地 SQLite FTS5 + Accelerate 向量 + PageRank 扩散星图，加上三档安全沙盒与隐式上下文压缩；
5. **v0.5.0 全面打磨开源**：6 轮精修薄脆饼干吉祥物图标、全 CLI 型号与思考深度动态切换、前缀缓存保护、QuotaView 风格原生 Charts 与 52 周热力图、Codex 风格隐式 Todo 进度板。
6. **v0.6.1 稳定性更新**：按任务轮次管理停止与撤回，聊天和用量使用 SQLite 保存，银河索引按变更更新，并修复长文本导致的启动和搜索闪退。
7. **v0.6.2 协作可靠性**：修正 Git 撤回范围、长对话压缩、跨房间监工和 Todo 完工判定，补齐用量历史和文件索引更新。
8. **v0.6.3 思考链、调度提速与全驱动根治**：上线全驱动可折叠思考链与实时读秒/速率条、多 `@` 接力去重提速、底层 `Subprocess` 环境变量/路径隔离根治、Todo 与审查条防重合、中文 `@` 联想及用量看板精修。
9. **v0.6.4 任务摘要视图、检查点回退与架构根治**：新增零额外 Token 右侧任务摘要面板（`⌘I`）、带文件预览的双模式检查点回退（`↩`）与星图强刷、1:1 iMessage 混合居中群头与宽屏贴边气泡、全模型持久化容错解码器、OpenCode `--pure` 极速纯净启动与复核判定收紧。
10. **v0.6.5 回退与协作稳定性**：检查点隔离 Git 暂存区，回退前核对文件与权限。接力保持各自的请求上下文，新增本地数据写入保护和文件清单缓存。
11. **v0.6.6 窗口交互与审阅改进**：窗口拖拽限于顶栏留白，关键控件支持激活首击。更新审阅证据契约，启用 Swift 6 并发检查。
12. **v0.7.0 紧凑顶栏与核心架构拆分**：恢复顶栏布局，将应用界面与 `GlassCrewCore` 分离。使用 `swift test` 运行隔离回归，加入 CLI 登录提示和接力冷却。
13. **v0.7.1 安全防护、稳定性与局部性能优化**：统一工作区文件安全打开与自定义 CLI 环境变量传参防注入，给 `MEMORY.md` 编辑器加上加载态与并发写保护；修复子进程组残留、管道占用误标红、夜间监工刷屏与防休眠泄漏、免费模型手动关闭被重置及 90 天趋势柱图截断，并完成流式解析增量扫描、银河 FTS5 `rowid` 删除与用量看板快照缓存。
14. **v0.7.2 房间总控、会话续接与驱动稳定性**：房间独立保存总控，提示词按回合更新职责。续接前校验会话来源，完善 OpenCode 无头权限和直连流式 API 兼容性。
15. **v0.8.0 本地版**　新增可折叠进度气泡和三点输入提示、群内查找与分批压缩预览，改进中断恢复、接力、撤回和用量统计。
16. **v0.8.1 本地版**　降低全屏输入与等待负载，优化只读复核和跨成员交接，增加选择卡、正文分段显示和进度自动收起。
17. **v0.8.2 本地版**　补充中文口语二选一、排版请求和带问题的方案列表，完善单轮读写确认。
18. **v0.8.3 本地版**　补充 Codex 版本检查与失败恢复，减少输入时的界面更新，修复快速连续发送和重连状态。纠正 OpenCode 成员与默认模型的误标，增加草稿保护和任务删除确认，修复小窗口自动变大及顶栏遮挡。
19. **[v0.8.4](https://github.com/CrackerLab/CrackCrew/releases/tag/v0.8.4) 多任务协作与输入体验**　增加任务切换与重命名、排队消息管理、集中答复和正文复制，改进输入、附件、退出保护与普通文本流式显示。

---

## 隐私、数据与免责声明

CrackCrew 保持由群主协调、成员按序接力的本地工作方式。无序并行蜂群、云端数据同步和内置账号或 API Key 均在项目范围之外。

- **本地存储与模型调用**　默认将聊天、工作区文件、用量和索引保存在 `~/CrackCrew/`。API 密钥由系统钥匙串管理。调用模型时，所选 CLI 或 API 可能会向服务商传送任务内容和相关上下文。请自行确认服务条款、资料范围和费用。
- **关于 OpenCode 免费模型池**：CrackCrew 会通过你本机的 `opencode models` 同步模型列表。免费/预览模型的可用性、限流规则与数据留存政策均以 OpenCode 官方当时条款为准；**请勿将商业机密、合同原件、账号密码或个人敏感数据发送给免费预览模型**，涉密任务请使用你的主力付费账号。
- **第三方品牌图标声明**：应用内置的模型品牌图标来源于 MIT 开源项目 [`@lobehub/icons-static-png`](https://github.com/lobehub/lobe-icons)，相关商标与品牌标识版权归各自原厂所有，仅用于客户端内模型识别展示。

---

## License

本项目采用 [MIT License](LICENSE) 开源。欢迎 Issue、PR 与 Fork！
