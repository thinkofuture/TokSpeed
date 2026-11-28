# TokSpeed 本地历史用量与速度

## 用户看到什么

TokSpeed 菜单栏面板右下角增加「历史」图标。点击后打开独立窗口，按工具和日期筛选，切换「Token 用量」和「Token 速度」。工具指 Codex、Claude Code、Antigravity 等来源。日志能识别模型时，可以继续按模型查看。日期按本机时区显示。

| 页面 | 展示内容 | 统计口径 |
| --- | --- | --- |
| Token 用量 | 输入、输出、缓存 Token 和按天趋势 | 统计能从本机日志确认的用量。日志缺少缓存明细时显示缺失，避免把未知当成零。 |
| Token 速度 | 样本数、中位数、P90、速度趋势，以及有记录时的首 Token 耗时 | 用有效测速样本统计。流式、请求到完成和整轮速度分别计算。Cursor Hook 的整轮耗时包含工具执行。 |

同一次调用只有 Token 数，也可以计入用量。Token 速度需要可靠的输出数和对应时长。用量总计按来源规则处理推理 Token 和缓存 Token，避免把已包含的字段再加一次。

## 全本地边界

TokSpeed 从各工具的本地日志、原始数据库和本地 Hook 取数。历史功能离线可用。采集器是随 TokSpeed 一起编译的 Swift 代码，不附带 Node 运行时、JavaScript 解析器或按需下载组件。

- 以 Vibe Usage 的本地日志发现、格式解析、去重、增量读取和用量聚合规则为参考，用 Swift 重新实现；其 MIT 版权与许可声明见仓库根目录的 `THIRD_PARTY_LICENSES.md`。
- 可执行入口只接入明确审核过的本地采集器。发行包剔除 Vibe Usage 的账号、凭据读取、云端查询、上传、订阅配额、官方更新及运行时下载路径；Vibe Usage 不需要安装，TokSpeed 也不读写它的配置、同步状态或解析缓存。
- Cursor 使用 TokSpeed 已有的本地数据或 Hook。Vibe Usage 的 Cursor 云端采集路径从构建中移除。Antigravity 优先读取本地 SQLite，包括 T3 的 provider 实例目录。
- TokSpeed 只维护一个历史数据库，路径为 `~/Library/Application Support/TokSpeed/history.sqlite`。各工具原有的日志和数据库由各工具管理，TokSpeed 只读。Vibe Usage 的配置、同步状态和解析缓存退出数据链路。SQLite 自带的 WAL 和 SHM 属于同一个数据库。

## 采集与存储

### Token 用量

六个 Swift 采集器直接在后台按来源增量读取 Codex、Claude Code、OpenCode、Antigravity、Hermes 和 Cursor 的本地数据，不启动辅助进程。首次扫描按时间顺序推进，每次每个 JSONL 文件最多读取 4 MiB，已有日志的留存范围决定最早可查看的日期。

同一来源范围和时间桶使用由本机原始字段算出的稳定键，重复扫描、复制到归档目录、进程重启都不会重复入账。调用身份优先用日志里的原生标识：Codex 用会话、时间、模型、Token 数与累计 Token 数；Claude 用 `message.id` 与 `requestId`（旧日志回退到行 `uuid`）；OpenCode 用会话与消息 ID；Antigravity 用 response/provider/message ID 或步骤索引；Hermes 用 Hook 的 session/request 或日志键；Cursor 用 conversation/generation 或 stop 事件时间。

完整性优先于数值大小：流式早期部分行或截断副本不能替换已完成的调用。Hermes 的 Hook 与旧日志同时描述一次调用时，按完成时间和 Token 数配对，只入账一次；只有日志的调用仍可补入。检查点记录文件 inode、偏移、修改时间和偏移前 4 KiB 的摘要；纯追加可以继续，同 inode 重写或截断后重新读取。数据与检查点在同一事务提交，扫描中断时不会越过尚未入库的数据。日志轮转、临时不可读或只读到一部分时，已经入库的历史保持不变。

Codex 的 fork 与 sub-agent 会重放父会话的 Token 记录；TokSpeed 保守跳过带 `forked_from_id`、`parent_thread_id`、`thread_source: "subagent"` 或 `source.subagent` 标记的 rollout，避免把父会话历史以新时间戳重复计入。Apple 的 Compression 框架不支持 Zstandard，因此只有 `.jsonl.zst` 而没有还原出 `.jsonl` 的旧会话暂不计入；Codex 还原纯文本后按稳定键补入，不会重复。

### Token 速度

在 TokSpeed 现有 Swift Reader 组装图表数据之前，取出完整的已完成调用样本。沿用原有轮询和读取范围，每次读到的有效样本按统一字段入库。保留来源、模型、完成时间、输出 Token、测速时长和口径，有记录时再保存首 Token 耗时。这样现有的 60 点图表窗口可以继续服务实时面板，长期历史由 SQLite 保存。

### SQLite 表

| 表 | 存储内容 | 写入规则 |
| --- | --- | --- |
| `usage_buckets` | 工具、模型、项目或来源范围、分桶起点及 Token 数 | 同一来源范围和时间桶使用稳定键；完整性优先，只有更完整的副本才会替换已有记录。 |
| `speed_samples` | 逐次调用测速样本、测量口径和可选时延 | 使用工具和稳定样本 ID 去重。历史速度按日期、工具、模型及口径查询。 |
| `ingest_checkpoints` | 来源位置、文件或数据库读取进度及解析版本 | 对应数据提交成功后推进。 |

历史窗口打开时再在后台查询和聚合。窗口关闭时继续增量采集，有新数据才写库。用量和速度各自查询，避免把不同覆盖范围的 Token 总量和耗时相除。

## 实施顺序

1. 建立共享的 SQLite 存储和历史窗口，先让 TokSpeed 现有 Reader 写入测速样本，验证跨重启持久化及测速口径。
2. 接入 Codex、Claude Code、OpenCode、Antigravity 和 Hermes 的本地用量解析，以及 Cursor 本地来源。优先验收本机同时使用的 Codex 和 T3 Antigravity，再逐个接入其他来源。每个来源均以本机可取得的字段为准。
3. 完成用量与速度切换、工具和日期筛选、趋势与缺失状态。用同一个 TokSpeed 安装包验收两条数据路径。

## 验收

- 在未安装 Vibe Usage、没有其配置或凭据的环境下断网启动 TokSpeed，完成本地采集、查询和重启恢复。产物及采集进程没有 Vibe Usage 的登录、同步、云端接口或升级入口。
- 新增 T3 Antigravity provider 并生成本地会话后，下一次采集能发现它。原始日志保持只读。重复扫描、旧路径副本和进程重启均不会重复计数。
- 工具日志轮转或暂时不可读时，已入库历史仍可查看。模拟采集中断后恢复，检查点不会越过尚未提交的数据。
- 一条只有 Token 数的调用出现在用量统计中，同时没有对应速度样本。流式和整轮测速样本可以按同一日期范围分别查出，汇总保持各自口径。
- TokSpeed 只创建一个历史 SQLite 数据库。两页可按工具和日期出数，并与已解析的本地样本核对。
