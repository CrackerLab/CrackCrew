# Changelog & Vibe-Coding Iteration Log

CrackCrew 是通过持续人机共创（Vibe Coding）从零打磨而成的原生 macOS SwiftUI 多模型协作桌面应用。以下是完整的关键版本演进与踩坑复盘记录。

---

## v0.5.0 — 品牌定型、用量观测与智能任务板（Current）

### 品牌与视觉打磨
- **更名为 CrackCrew**：重新设计 macOS 风格的「薄脆饼干（Cracker）」吉祥物图标——深石墨底色、探头立体金黄饼干、果冻玻璃质感、彩虹色散玻璃描边，历经 6 轮五官比例迭代最终定型为「左竖长条 + 右眨眼」极简神态，空状态简笔画同步对齐。
- **官方模型品牌头像**：打包 `@lobehub/icons-static-png` 高清品牌图标（Gemini / OpenAI / DeepSeek / Claude / MiniMax / Qwen / Kimi），未知型号优雅回退为 SF Rounded 首字母徽标。
- **iMessage 风格抗锯齿叠放头像**：抛弃会产生黑边锯齿的实色描边方案，改用 `.compositingGroup()` + `.blendMode(.destinationOut)` 月牙镂空裁切。

### 多模型动态调度与防呆
- **实时模型列表与一键切换**：异步读取 `agy models`、`~/.codex/models_cache.json` + `~/.codex/config.toml`、`opencode models`，群成员浮层、总控菜单与设置页均可一键切型号，切换后自动重置该成员旧续聊会话并捕获 CLI 实际运行型号悬停回显。
- **原生思考深度（Reasoning Effort）全打通**：支持 `agy --effort`、`codex -c model_reasoning_effort=...`（按模型动态读取 `low`–`ultra` 支持档位）及 `opencode --variant`。
- **OpenCode / API 厂商隔离防呆**：防止在聚合通道成员下误切异厂商型号导致 API 失效。
- **OpenCode 免费池实时动态同步 + 默认折叠**：零服务器依赖，启动时通过本机 `opencode models` 实时同步全部零费用模型，并在所有选人/选模型入口默认折叠（展开时带旋转箭头与 `ScrollViewReader` 自动滚入视野）。

### 用量统计、前缀缓存优化与隐式 Todo 板
- **QuotaView 风格原生 `Charts` 用量看板（`⌘U`）**：
  - 统一归一化三家 CLI 的真实账单字段（`input / uncached / cache_read / output / thinking`），持久化到独立账本 `~/CrackCrew/usage.json`；
  - 完整 24 小时 / 连续日期横坐标锁定柱宽、单模型一键钻取透视、官方参考单价估算与缓存节省金额、52 周一整年自适应平铺活动点阵热力图、左侧纯头像宽间距横向对比柱图。
- **多 AI 协作前缀缓存优化**：`AGENTS.md` 写入前全文字节比对防无谓重写（保住文件时间戳与 System Prompt 前缀缓存）；续聊时按 `(room, agent)` 记录文件与简报签名，无变动不重复注入。
- **Codex 风格右上角隐式 Todo 进度板**：支持显式 `[[TODO]]...[[/TODO]]`、`notes/TODO.md` 文件以及总控自然语言编号拆步自动提取，同事完成后自动打勾推进，悬停支持一键派发单步任务。
- **联网与共享文档能力**：为 `codex` 开启原生 `--search` 实时联网；支持 `.agents/skills` / `.claude/skills` / `.opencode/skills` 全员软链同步，并附带通用办公 `starter-skills/`。

### 关键实测 Bug 修复
- 修复 Swift 原始字符串 `#"..."#` 中 `\u{4e00}-\u{9fa5}` 导致 ICU 正则静默返回 `nil`、`@mention` 与 `[[NEXT: ...]]` 接力失效的隐蔽缺陷；
- 修复首轮纯寒暄（「你好」）触发自动总结标题被锁死在「待明确具体任务」的问题，增加寒暄过滤、占位词拒绝与启动自愈；
- 修复 OpenCode 多步工具调用时将中间英文过渡独白拼入最终聊天气泡的问题；
- 修复「设置 → AI 成员」窄窗横向溢出与「新任务 ⌄」自定义勾选误预选默认成员的问题。

---

## v0.4.0 — 本地银河记忆星图（Galaxy RAG）与三档沙盒

- **本地单文件混合检索引擎**（`~/CrackCrew/galaxy.db`）：零外部向量数据库依赖，基于 SQLite3 FTS5 BM25（集成 Apple `NLTokenizer` 中英分词）+ 128 维语义向量（`Accelerate vDSP_dotpr` 加速）+ RRF 融合 + 2-hop HippoRAG 2 个性化 PageRank 扩散。
- **三层语义缩放星图画布（`⌘G`）**：星云 → 主星 → 文档卫星三级 LOD + `GalaxyQuadtree` 视口裁切，支持数千至数万节点流畅缩放，合并顶部筛选为液态玻璃下拉胶囊。
- **三档安全沙盒权限管理**：输入框右下角一键切换 `安全 (Default 只读沙盒)` / `自动 (Auto 任务目录沙盒)` / `全权 (Turbo 无沙盒)`。
- **隐式上下文统计与一键压缩**：短对话完全隐藏，超过阈值自动浮现精简提示，一键蒸馏共识至 `notes/BRIEF.md` 并重置长会话。

---

## v0.3.0 — 原生 Apple macOS 26 液态玻璃重塑与极速响应

- **摒弃全窗透明，回归纯正苹果美学**：主对话区采用自适应深/浅色实体画布保证 120fps 清晰阅读，左侧栏使用原生 `.sidebar` 毛玻璃，仅在悬浮顶栏、输入框、气泡浮层上克制使用 macOS 26 `.glassEffect` 液态玻璃。
- **< 1ms 零卡顿新建与切换**：将全部 `git` 快照检测与 `state.json` 落盘迁离 `@MainActor`，彻底消除主线程 I/O 阻塞。
- **原生双栏设置中心（`⌘,`）**：整合外观、默认新任务班底、AI 成员、全局记忆与共享 Skill、存储与关于页面。

---

## v0.2.0 — 多 CLI 协议打通与隐式夜间监工

- **实机验证三大本机 CLI 无头协议**：打通 `agy`（`stream-json`）、`codex`（`exec --json` / `exec resume`）、`opencode`（`run --format json`）与 OpenAI 兼容 SSE 流式直连，并完整保留各 CLI 原生主目录与 Hooks（与 QuotaView 等监控工具天然兼容）。
- **独立共享工作区与静默 Git 撤回**：每个任务群对应 `~/CrackCrew/Tasks/<room>/` 独立子目录，支持文件拖入、变动自动生成可点击文件卡片、每轮改动前静默打本地快照支持一键撤回。
- **隐式夜间定时监工（Watchdog）**：自然语言识别挂机监工意图，内置 `ProcessInfo.beginActivity` 防休眠锁、周期只读体检、确认死循环后硬切断并带纠偏指令干净重启，配最大重启熔断保护。

---

## v0.1.0 — 最初构想与架构确立

- 确立核心产品哲学：**线性星型总控 + 独立共享目录 + 零账号托管**——不走容易互相打架的复杂并行多 Agent 蜂群，而是让非程序员也能像在微信/iMessage 群聊一样，让不同擅长的本机 AI CLI 围绕同一个文件夹接力干活。
