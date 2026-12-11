<p align="center">
  <img src="assets/icon.png" width="128" height="128" alt="CrackCrew Icon" />
</p>

<h1 align="center">CrackCrew</h1>

<p align="center">
  <strong>多模型 AI 群聊与本地多 Agent 协作桌面应用——把 Claude、GPT、Gemini、DeepSeek 拉进像 iMessage / 飞书 / 微信一样的协作群，共用一个文件夹接力干活。</strong><br/>
  <sub>Multi-agent group chat desktop app for Claude, GPT, Gemini, DeepSeek & local coding agents — an iMessage / Slack / Feishu-style AI team chat sharing one local folder, memory, and skills (local-first, native macOS).</sub>
</p>

<p align="center">
  <a href="assets/crackcrew-home.png"><img src="assets/crackcrew-hero.jpg" width="1080" alt="CrackCrew 主界面：居中 iMessage 群头、多模型星型接力、可折叠思考链与右侧任务摘要视图（⌘I）。" /></a>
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

- **One room, one shared workspace**: `@mention` models to collaborate, delegate, or cross-review files, docs, and code with a switchable lead orchestrator and structured handoffs (`[[NEXT]]`, implicit Todo board).
- **Safe & reversible by default**: OS-level sandboxing (`Safe` / `Auto` / `Full`), silent local Git checkpoints with one-click file/turn rollback preview, and zero cloud backend or telemetry.
- **Built-in observability & local memory**: collapsible thinking chains, real billing-grade token/cache-hit analytics (`⌘U`), shared `MEMORY.md` & Agent Skills, and an offline hybrid SQLite FTS5 + vector + PageRank knowledge graph (`⌘G`).

---

## 核心特性

### 1. iMessage 风格多模型群聊与动态热插拔
- **1:1 居中群头 + 宽屏贴边画布**：居中大总控头像配自适应环绕小气泡，点击一键切总控或热插拔群成员；主对话与输入区随窗口自适应贴边舒展，告别窄列留白。
- **原生驱动直连**：开箱支持 `agy`（Gemini Neon/Carbon/Hydrogen、Claude Opus/Sonnet）、`codex`（GPT Sol/Astra/Luna，自动开启 `--search` 实时联网）、`opencode`（DeepSeek 及各家 BYOK + 实时同步免费模型池，内置 `--pure` 极速隔离启动）、自定义本机 CLI 与 OpenAI 兼容 SSE API。
- **1 秒切型号 + 思考深度 + 思考链**：自动拉取本机 CLI 真实可用模型清单，群成员浮层内直接一键切换型号与思考深度（`Low / Med / High / XHigh / Max / Ultra`）；全驱动统一支持可折叠思考链、实时读秒与 Token 速率条，悬停气泡即可核实实际运行型号。

### 2. 任务摘要视图（`⌘I`）、检查点回退（`↩`）与安全沙盒
- **右侧滑出式任务摘要面板（`⌘I`）**：零额外 Token 消耗，一屏汇总当前任务的 Todo 进度与共识简报、参与同事的轮次/耗时/缓存命中率、工作区交付文件及本地银河关联记忆。
- **一任务一目录 + 检查点双模式回退（`↩`）**：每个任务群独占 `~/CrackCrew/Tasks/<room>/`，拖入文件全员可读，AI 落盘自动生成可点击文件卡片；每轮改动前静默打本地 Git 快照，点击撤回先预览确切文件变更清单，支持**「撤回文件 + 本轮对话」**（同步更新星图索引）或**「仅撤回文件改动」**。
- **Codex 风格右上角隐式 Todo 进度板**：单轮闲聊零占位；拆解 ≥2 步多步任务时自动浮现（同时兼容 `[[TODO]]` 协议、`notes/TODO.md` 及自然语言编号拆步），展示预分配模型、接力完成自动打勾，并支持悬停一键派发单步。
- **三档安全沙盒**：输入框右下角自由切换 `安全（只读沙盒）` / `自动（任务目录沙盒）` / `全权（无沙盒）`。
- **隐式夜间定时监工（Watchdog）**：支持自然语言触发（如「每隔 1 小时让 `@gpt` 检查进度」），内置防休眠锁、周期只读巡检、死循环切断重启与最大重启熔断保护。

### 3. 本地银河记忆星图（Galaxy RAG，`⌘G`）
- **零外部依赖混合检索**：单文件 `~/CrackCrew/galaxy.db` 集成 SQLite3 FTS5 BM25（Apple `NLTokenizer` 中英分词）+ 128 维语义向量（`Accelerate vDSP`）+ RRF 融合 + 2-hop HippoRAG 2 PageRank 扩散。
- **三层语义缩放（LOD）+ Quadtree 视口裁切**：星云 → 主星 → 文档卫星，万级节点依然流畅；自动在后台召回相关历史任务线索，并支持按类型下拉筛选。

### 4. 用量统计、前缀缓存优化与 52 周热力图（`⌘U`）
- **原生 Apple `Charts` 用量看板**：直接采集三家 CLI 真实账单级 Token（常规输入 / 缓存命中 / 输出 / 深度思考），支持 `今日 24h / 近 7 天 / 全部`、**总览与单模型一键钻取**、官方参考单价估算与缓存节省金额、以及 **52 周一整年自适应点阵热力图**。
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
  - **OpenCode CLI (`opencode`)**：安装即可通过 `opencode models` 自动同步官方免费模型池；如需接入 DeepSeek 等自有 Key，运行 `opencode auth login`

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

---

## 隐私、数据与免责声明

CrackCrew 保持由群主协调、成员按序接力的本地工作方式。无序并行蜂群、云端数据同步和内置账号或 API Key 均在项目范围之外。

- **100% 本地数据**：所有聊天记录、记忆文件、用量账本和星图索引仅保存在你本地的 `~/CrackCrew/` 目录，CrackCrew 没有任何自建服务器或遥测上报。
- **关于 OpenCode 免费模型池**：CrackCrew 会通过你本机的 `opencode models` 实时同步 OpenCode 官方免费模型。免费/预览模型的可用性、限流规则与数据留存政策均以 OpenCode 官方当时条款为准；**请勿将商业机密、合同原件、账号密码或个人敏感数据发送给免费预览模型**，涉密任务请使用你的主力付费账号。
- **第三方品牌图标声明**：应用内置的模型品牌图标来源于 MIT 开源项目 [`@lobehub/icons-static-png`](https://github.com/lobehub/lobe-icons)，相关商标与品牌标识版权归各自原厂所有，仅用于客户端内模型识别展示。

---

## License

本项目采用 [MIT License](LICENSE) 开源。欢迎 Issue、PR 与 Fork！
