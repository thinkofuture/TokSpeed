# TokSpeed 演进路线图

本文档记录 TokSpeed 的整体优化与功能演进规划，涵盖底层短板修复、界面体验升级、新平台扩展、进阶分析功能及发布工程。

## 产品定位与不变边界

后续所有迭代均严格遵循以下原则：

- **零外网请求**：不发起任何互联网请求，不做云端同步、不做自动联网检查更新、不在线拉取定价表。
- **零外部运行时与零第三方包依赖**：维持纯 Swift + macOS 系统框架（AppKit / SQLite3 / CryptoKit / ServiceManagement 等），不捆绑 Node / Python / Homebrew，也不在 `Package.swift` 中引入第三方依赖（例如不为了 Codex `.jsonl.zst` 引入 `zstd` 库）。
- **只读优先、显式授权**：新平台优先接入零配置、只读本地日志或 SQLite 的来源；若个别高价值工具必须通过本地 Hook / 插件才能获取准确计时（延续 Cursor / Hermes 模式），必须在「设置 → 集成」中由用户显式点击安装，绝不静默修改第三方配置。所有来源日志始终保持只读。
- **口径诚实**：流式（Streaming）、端到端（End to end）、整轮（Whole turn）严格分离；日志未提供的字段（输入、缓存、项目归属、未知模型定价）明确标注为「缺失 / 未定价」，绝不伪装为 `0`；推理 Token 与缓存 Token 不与总计重复累加。
- **原生轻量与多语言同步**：菜单栏保持 `NSMenu` 与纯 AppKit 原生轻量体验；独立窗口继续采用纯 AppKit 实现以统一手感与测试链路。每个里程碑新增的 UI 文案同步补齐全部 8 种语言 `Localizable.strings`（由 `CoreAndPanelTests` 校验）。

---

## 现状核查与核心短板

基于当前代码实现，已识别出以下需优先解决的问题：

1. **Claude 用量采集存在 80 文件硬上限**：`UsageCollector.swift` 中 `ClaudeUsageCollector` 按路径字母序仅截取 `files.prefix(80)` 且未按 `needsScan` 排序，用户累计超过 80 个会话 JSONL 后新对话可能长期漏采。
2. **Antigravity 用量采集存在重复 I/O**：`AntigravityUsageCollector` 每次扫描都会遍历全部历史会话并读取 `steps` 表，缺少基于文件/WAL 时间戳的未变跳过机制。
3. **现有数据源可补齐字段**：`OpenCodeUsageCollector` 当前硬编码 `cachedInput: nil`，需核查 SQLite 中缓存 Token 字段；`CodexUsageCollector` 对 fork/sub-agent rollout 整文件跳过，虽避免了父历史重放重复计数，但同时丢失了子代理自身产生的新增调用。
4. **History 查询性能与展示短板**：`HistoryWindow.swift` 在主线程同步查询 SQLite 且每次全表反序列化到内存聚合，用量明细硬截断末尾 200 条且按时间正序排列；柱图缺少 X/Y 轴刻度、缺省日期补零与 Hover 明细。
5. **首次安装缺少历史测速回填**：目前历史用量会回溯扫描已有本地日志，但 `speed_samples` 仅记录运行 TokSpeed 后的实时轮询结果。
6. **菜单栏多工具扩展瓶颈与操作深度**：`SpeedPanelView` 固定 `360px` 单行均分卡片，超过 6 个可见平台后排版拥挤；切换趋势图/详情列表需进设置窗口；底栏 History 无快捷键；诊断仍使用模态 `NSAlert`。

---

## 分阶段里程碑

### M1：底层地基、历史测速回填与核心界面重塑

**目标**：先把采集正确性、SQLite 性能与历史看板做到和主图表同一水准。

#### 1.1 P0 采集器与存储底座修复
- **Claude 增量调度修复**：参照 Codex 采集器，按 `needsScan` 与文件修改时间排序分批扫描，移除字母序前 80 文件的死区限制。
- **Antigravity 增量跳过**：基于会话 `.db` 与 `.db-wal` 变更指纹跳过未更新的历史对话，避免每分钟重复读旧 `steps`。
- **OpenCode & Codex 精度补齐**：
  - 核查 OpenCode SQLite（V1 / V2）的 `cache.read` / `cache.write` 字段并写入 `cached_input_tokens`；
  - 改进 Codex sub-agent rollout 处理：跳过重放的父会话历史记录，保留子代理自身新增调用并以稳定键防重。
- **HistoryStore 异步化与 SQL 聚合**：
  - 将历史查询迁移至后台串行队列，避免阻塞主线程；
  - 补充 SQL 侧按天、按工具、按模型聚合与分页查询接口，移除明细 200 条硬截断，改为时间倒序加载。
- **历史测速样本回填**：
  - 后台采集器扫描本地历史日志与数据库时，顺带提取具备可靠计时的历史调用，按 `(source, sample_id)` 幂等写入 `speed_samples`，让新装用户立即看到历史速度趋势。

#### 1.2 History 窗口纯 AppKit 原生分析看板
- **顶部导航重排**：改用 macOS 原生 Segmented Control 切换「Token 速度 / Token 用量」与快捷时间段（今天 / 7 天 / 30 天 / 全部），收整工具、模型、口径下拉筛选；工具下拉仅展示已安装或已有历史数据的来源。
- **KPI 指标卡片区**：等宽数字 + `K / M / B` 紧凑格式（悬停显示完整精确值），展示总 Token、输入/输出、**缓存命中率**、**推理占比**、中位速度、P90、首 Token 中位数（TTFT）。
- **交互式图表（纯 AppKit CoreGraphics，视觉对齐 `CallHistoryView`）**：
  - 补全 Y 轴刻度、X 轴日期标签、空日期补零、Hover 竖线与浮窗明细；
  - **Token 用量页**：支持按工具/模型分色堆叠柱状图，及可选的每日活跃热力图；
  - **Token 速度页**：严格按测量口径分离趋势展示，支持同口径样本均值/中位数趋势观察。
- **多维视图切换**：
  - **调用明细**：时间倒序、支持点击列头排序、无 200 条截断、异步加载状态；
  - **模型 × 工具横向对比榜**：同口径下直接对比各模型在不同平台的样本数、中位速度、P90 与 TTFT；
  - **按工具汇总 / 按天汇总**视图。

#### 1.3 菜单栏、下拉面板与诊断体验升级
- **下拉面板底栏提效**：
  - 底栏左下角展示极简「今日总 Token」可点击摘要（点击直达 History「今天 + Token 用量」）；
  - 右侧新增「趋势图 / 详情列表」一键切换按钮；
  - 为 History 补充菜单快捷键（如 `⌘Y`）。
- **菜单栏空闲态可选增强**：
  - 默认行为保持不变（空闲时仅显示闪电图标，零视觉干扰）；
  - 在设置中提供可选「空闲时显示今日 Token」及多工具并发活跃时的状态提示（Tooltip 列出全部活跃工具，可选并发数提示）。
- **诊断面板升级**：
  - 将模态 `NSAlert` 替换为可滚动的独立诊断窗口或设置子页；
  - 补充展示速度/用量采集器状态与最近扫描时间、`history.sqlite` 路径与体积、已入库速度样本与用量记录数；
  - 增加「在 Finder 中显示数据库」「复制诊断信息」「立即重新扫描」操作。

---

### M2：多工具自适应布局与首批新平台

**目标**：解除 6 工具布局上限，优先接入零配置、本地数据质量最高的终端 Agent 与本地推理引擎。

#### 2.1 多工具排版与来源注册重构
- **卡片自适应折行**：当可见工具超过 5～6 个时，`SpeedPanelView` 趋势图卡片自动折行为对齐的多行网格（同步适配跨行拖拽排序与 VoiceOver 移动操作），防止数值截断。
- **色板与图标扩展**：为 10+ 平台扩展高对比度暗/亮色动态曲线色板与单色模板 SVG Logo。
- **数据源元数据收敛**：将 `SourceMode`、安装检测、颜色、Reader、UsageCollector 的注册信息集中管理，降低后续接入新平台的改动面。

#### 2.2 首批新平台接入（接入前均以本机真实日志核验口径）
- **Gemini CLI**：只读 `~/.gemini/tmp/*/chats/` 会话 JSON，提取 input / output / cached / thoughts Token 与可用测速口径。
- **LM Studio**：只读 `~/.lmstudio/conversations/*.json`，直接读取本地落盘的 `tokensPerSecond`、`timeToFirstTokenSec`、`predictedTokensCount` 等精确本地推理指标。
- **Pi / Qwen Code**：只读 `~/.pi/agent/sessions/*.jsonl` 与 `~/.qwen/` 会话日志，补齐新一代轻量终端 Agent。

---

### M3：进阶高感知功能与开放生态

**目标**：在不破坏轻量气质的前提下，释放本地历史数据库的决策与自动化价值。

#### 3.1 本地离线等价 API 费用估算
- 内置离线主流模型公开 API 单价表（区分 input / cache read / cache write / output / reasoning），并支持在 `~/Library/Application Support/TokSpeed/pricing.json` 自定义新增或覆盖模型单价与币种（USD / CNY 及本地汇率）。
- 界面明确标注为「按 API 估算等价成本」，未命中单价的模型显示「未定价」而非 `0`，同时在汇总中标明未计价调用占比。

#### 3.2 数据导出与 CLI 开放能力
- **History 导出**：支持按当前筛选条件一键导出 **CSV / JSON**，以及一键复制 **Markdown 日报 / 周报摘要**。
- **CLI 扩展**：新增 `--usage`、`--speed`、`--summary`、`--range`、`--source` 与 `--json` 输出，便于接入 Raycast、SketchyBar、tmux、Starship 及自定义脚本。

#### 3.3 按项目 / 代码仓库维度统计
- 通过向后兼容的 SQLite Schema 迁移，为 `usage_buckets`（及可选 `speed_samples`）增加可空 `project` 列与索引。
- 从各来源本地路径提取项目标识（Claude `projects/` 编码目录、Codex `session_meta.cwd`、OpenCode `session.directory` 等），无法识别时归为「未归类」。
- History 用量页新增「按项目汇总」视图与项目筛选，导出时可选路径脱敏（仅保留仓库名）。

#### 3.4 长回合完成本地通知（默认关闭）
- 复用后台 1 秒轮询的 `inFlightStart` 状态机，在「设置」中提供默认关闭的本地通知开关与持续时长阈值（例如 ≥ 60 秒）。
- 仅在用户主动启用开关时请求 `UNUserNotificationCenter` 权限，在长回合结束时发送本地通知（含工具名、耗时与本次测速）。

---

### M4：第二批 IDE 插件生态与开源发布工程

**目标**：拓展 IDE 扩展生态，完善面向外部用户的分发流水线。

#### 4.1 第二批 IDE / 编辑器平台
- **Cline / Roo Code / Kilo Code**：只读 VS Code `globalStorage` 下任务目录的 `ui_messages.json` / `api_conversation_history.json`，按稳定任务与请求键提取 Token 用量与计时。
- **Windsurf / Copilot CLI / Goose 专项调研与接入**：按本机实际可观测边界落地——若仅存在可靠 Token 记录而缺乏可验证计时，则只接入 Token 用量，不强行估算测速。

#### 4.2 自动化发布与分发
- 新增 GitHub Release 工作流（tag 触发）：自动构建 Universal Binary（`arm64` + `x86_64`），打包 `.dmg` / `.zip` 并发布 SHA256 校验文件（预留开发者签名与公证配置入口）。
- 提供 Homebrew Cask 配方与对应文档更新，方便用户一键安装与升级。

---

## 数据结构演进摘要（SQLite 向后兼容）

继续坚持单一历史库 `~/Library/Application Support/TokSpeed/history.sqlite`，所有表结构变更为增量 `ALTER TABLE` 兼容迁移：

| 阶段 | 变更表 | 变更内容 |
| --- | --- | --- |
| M1 | `speed_samples` / `usage_buckets` | 补充复合查询索引（如 `(source, model, completed_at)`、`(source, model, bucket_start)`）以支撑 SQL 侧聚合与倒序分页。 |
| M1 | `ingest_checkpoints` | 新增历史测速回填检查点命名空间（与用量检查点解耦），以及 Antigravity 会话 DB 指纹记录。 |
| M3 | `usage_buckets` | 新增 `project TEXT` 列（可空，旧记录自然归为未归类）及对应索引。 |
| M3 | 本地配置文件 | 可选读取 `~/Library/Application Support/TokSpeed/pricing.json` 覆盖内置离线单价表，不写回任何第三方目录。 |

---

## 明确不做（Out of Scope）

- 云端账号体系、跨设备云同步、遥测上报或在线拉取价格/更新。
- 静默写入第三方 IDE / Agent 的配置文件或 Hook。
- 在菜单栏/下拉面板中引入高开销常驻动画或重型跨端框架。
- 为缺失字段（无计时日志的测速、未知模型定价、未上报的缓存 Token）捏造默认值。

---

## 阶段验收标准

- **M1**：超过 80 个 Claude 会话文件全部收敛采集；万级记录下打开/筛选 History 窗口主线程无明显卡顿；首次运行即可在历史速度页看到从旧日志回填的样本；亮/暗色预览与 8 语种测试全部通过 `bash scripts/test.sh`。
- **M2**：7～10 个同时启用的工具在下拉面板折行显示无文字截断且可拖拽重排；Gemini CLI / LM Studio / Pi·Qwen Code 在真实或夹具日志下通过单元测试，重复扫描不重复入账。
- **M3**：断网环境下离线费用估算与自定义 `pricing.json` 生效且未知模型不误报 `$0`；CLI `--json` 与 CSV/JSON 导出结果与 UI 聚合一致；按项目维度准确归类；通知默认关闭且不弹窗索权。
- **M4**：IDE 插件系采集只读安全且不重复计数；Release 工作流可产出可用的 Universal `.dmg` 与校验和。
