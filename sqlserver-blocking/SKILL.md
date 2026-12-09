---
name: sqlserver-blocking
description: 诊断 SQL Server 当前或历史阻塞问题，重建阻塞链，识别 Head Blocker（包括 sleeping 且存在未提交事务的会话），检查锁、事务和来源，并通过 Extended Events 验证真正的死锁。适用于用户反馈数据库阻塞、锁等待、大量请求处于 suspended、怀疑某个 SPID 阻塞其他会话，或需要确认“谁阻塞了谁”的场景。
---

# SQL Server 阻塞诊断

用于诊断**当前或指定历史时段的 SQL Server Blocking（阻塞）**。首要目标是定位目标时段阻塞链最上游的 **Head Blocker**，并用可验证的证据说明影响范围和关联 SQL。

如果用户只是说“数据库很卡”，但还没有证据表明是 Blocking，应优先使用 `sqlserver-bottleneck-triage`（如已安装）判断当前瓶颈方向；确认存在锁阻塞后，再进入本 Skill 深挖。

## 安全规则

- 默认只执行只读诊断。
- 不自动执行 `KILL`、回滚事务、修改隔离级别、关闭约束、删除索引、修改数据库或服务器配置。
- 不允许仅凭单一指标认定“元凶”，必须构建证据链。
- `sp_who_lock` 是当前环境中经过实战验证的辅助探针，可以用于交叉验证，但它输出文字中的“死锁”不能作为真正 Deadlock 的证明。
- 真正的 Deadlock 应由 `xml_deadlock_report`、错误 1205 或其他权威死锁证据确认。
- 实时 Blocking 已消退时，先用 Doris 同实例、同时间窗的快照还原普通阻塞。只有需要验证死锁时才查 XE / 日志；不要用事后的实时 SPID 或空锁记录补写历史现场。

## 核心概念

- **Waiting Session（等待会话）**：当前请求的 `blocking_session_id` 指向另一个会话。
- **Blocking Edge（阻塞边）**：`waiting_session_id -> blocking_session_id`。
- **Head Blocker（阻塞根节点）**：正在阻塞一个或多个会话，但自己没有被其他正数 SPID 阻塞的会话。Head Blocker 是 Blocking Tree 的根节点。
- **Intermediate Blocker（中间阻塞者）**：当前自己正在被其他 Session 阻塞，同时又阻塞一个或多个下游 Session。它同时具有 Waiting Session 和 Blocker 两种身份。Intermediate Blocker 不能被识别为独立 Head Blocker。Intermediate Blocker 是拓扑身份，不等于 Lock Owner。
- **Leaf Blocked Session（叶子等待会话）**：当前正在被其他 Session 阻塞，但当前没有继续阻塞其他 Session。它是 Blocking Tree 的叶子节点。
- **Sleeping Head Blocker**：没有活动 Request、状态为 `sleeping`，但仍持有未提交事务或锁的 Head Blocker。这是生产事故中的高优先级模式。
- **Deadlock（死锁）**：两个或多个事务形成循环依赖。长期 Blocking 不等于 Deadlock。

## 诊断模式

- 当前/现在/此刻：使用 SQL Server MCP 查询实时 DMV。
- 昨天/某时间段/历史（含给出触发时间的告警）：先查同实例、目标时段的 Doris 快照。先回答该时段的阻塞规模、根 Session 和可用 SQL；用户另问当前状态时才补实时 DMV，单列服务器采样时间，不用实时结果覆盖历史现场。
- 刚才/刚发生、是否恢复不明：并行采集实时 DMV 和 Doris 同实例最近数个快照，以数据库服务器时间划定本轮窗口。上下文若有同实例旧告警，先比对日期；当前报障不自动扩查旧告警，也不把历史告警的指标值当实时阻塞数。实时出现 0 后至少再采一轮，分时点报告；连续为 0 只说明这些采样点未见锁阻塞，不能代替应用侧恢复确认。

历史查询使用：

- `prod_bi.ads_sqlserver_blocking_graph`
- `prod_bi.ods_sqlserver_session_monitor`

Doris 查询通过 `doriscli` 执行，不通过 SQL Server MCP。

## 标准诊断流程

### A. 实时 / 当前 Blocking
#### 0. 确认实例与诊断可见性

通过 SQL Server MCP 原生工具查询已确认的实例；实例别名不明确时先解析，不通过 Shell/Python 代理 MCP。先读取 `sqlserver-mcp-diagnostics`，用 `mcp__sqlserver_http__execute_sql` 直接执行权限探针。已知实例无需先枚举 prompts/resources。紧急卡顿把探针和轻量状态汇总放在同一个只读查询批次：返回服务器名、服务器采样时间、`VIEW SERVER STATE`、可见会话数，并用 `sys.dm_exec_requests` 统计活动请求、正数/负数 blocker、全量 `LCK_M_*`、`THREADPOOL` 和 `HADR_SYNC_COMMIT`，排除 `@@SPID`。先确认权限，再解释计数；重建阻塞树前可先反馈连通性和实测规模。

#### 1. 确认当前是否存在 Blocking，并重建阻塞树

运行：

`scripts/blocking-tree.sql`
- 优先直接使用 Skill 自带的 `scripts/blocking-tree.sql`，不要在已有脚本可用时临时重新生成一套 Recursive CTE。

大型 Blocking Tree 默认只做轻量拓扑分析：
- 必须识别全部 Head Blocker；
- 统计直接阻塞数、总阻塞数、最大深度、下游最长等待；
- 不默认获取所有下游 Session 的完整 SQL / Batch / 事务详情；
- Head Blocker 深入分析，Intermediate 按需分析，Leaf 默认只用于拓扑和影响统计。

判断：

- 返回 0 行：当前快照没有发现普通正数 SPID 阻塞树。继续运行 `scripts/blocking-summary.sql` 检查阻塞边和负数 blocker；另外直接对全部 `sys.dm_exec_requests` 统计 `wait_type LIKE 'LCK[_]M[_]%'`，不附加 `blocking_session_id <> 0`，因为摘要中已过滤的集合不能证明全实例无锁等待，且无根的循环也可能不出现在树结果中。
- 准备报告“当前未发现阻塞”时，按用户要求用 Doris 同实例最近数个快照交叉验证；先读取历史字段与采样规则，分别报告各 `record_time` 的真实被阻塞数和 Head 数，不把历史时点写成当前状态，也不为简单存在性检查扩成全天根因排查。
- 返回一棵或多棵树：记录每个 `head_blocker_session_id`、最大等待时间、下游会话数量和阻塞深度。

不要停留在“哪个 Session 被阻塞”，必须沿链路追到最上游 Head Blocker。
##### Sleeping / 无 Active Request 的 Head Blocker 处理规则

如果某个正数 `blocking_session_id` 指向的 Session
没有出现在 `sys.dm_exec_requests` 中，不得因此认为该 blocker
已经消失、无活动或无法诊断。

`sys.dm_exec_requests` 只表示当前正在执行的 Request；
一个 Session 即使没有 active request，仍可能处于 `sleeping`
状态，并通过未提交事务继续持有锁。

对于这种 Session，必须继续执行以下 fallback：

1. 从 `sys.dm_exec_sessions` 确认 Session 是否仍然存在及其状态；
2. 检查 `open_transaction_count`；
3. 通过事务 DMV 确认该 Session 是否仍关联活动事务；
4. 通过 `sys.dm_tran_locks` 确认其是否仍持有 granted locks；
5. 将其持有的锁资源与下游 Session 的 `wait_resource`
   / waiting lock 进行关联；
6. 执行步骤 5，按 `references/sql-text-resolution.md` 恢复最近 Batch，必要时使用 INPUTBUFFER；最近 SQL 不等于实际持锁语句。

只有完成以上检查后，才能判断该无 Active Request Session
是否为 Sleeping Head Blocker。

不得仅因为 Session 不存在于 `sys.dm_exec_requests`
就排除其 Head Blocker 身份。

#### 2. 按影响范围评估 Head Blocker

运行：

`scripts/head-blocker.sql`

重点关注以下组合证据：

- 直接或间接阻塞大量 Session；
- 下游存在持续的 `LCK_M_*` 等待；
- 最长等待时间明显偏长；
- Head Blocker 存在 Open Transaction；
- 事务开启时间很早；
- Session 已经 `sleeping`，但事务仍未提交；
- `host_name`、`program_name`、`login_name` 能定位到具体应用来源。

如果存在多个 Head Blocker，必须分别报告每个独立 Head，不得只选一个或合并。
每个 Head 至少报告：Session ID、状态、直接/总阻塞数、最大深度、下游最长等待、事务状态、SQL、Host/Program/Login。

注意：**“它是 Head Blocker”是结构事实；“它是本次数据库卡顿的主要原因”是诊断结论，后者还需要影响范围和持续时间等证据支持。**

#### 3. 检查 Head Blocker 的事务
对于 `sleeping`、无 active request，或未出现在
`sys.dm_exec_requests` 中的 Head Blocker，
步骤 3、4、5 为强制诊断步骤，不得因为当前没有 Request 而跳过。

对重要 Head Blocker，在：

`scripts/transaction-detail.sql`

中设置 `@SessionId`。

重点看：

- `open_transaction_count`；
- `transaction_begin_time`；
- `transaction_age_seconds`；
- 事务状态 / 类型；
- 数据库事务日志使用量；
- 是否出现 `sleeping + old open transaction`。

#### 4. 检查锁资源

在：

`scripts/lock-detail.sql`

中设置 `@SessionId`。

重点确认：

- 锁资源类型：`KEY`、`PAGE`、`OBJECT` 等；
- 锁模式：`S`、`U`、`X`、`IX` 等；
- Head Blocker 当前持有哪些已授予锁；
- 能否解析到 database / object / index；
- 对 `KEY: <db_id>:<hobt_id> (<hash>)`，用 `sys.dm_tran_locks` 匹配 `resource_database_id`、`resource_associated_entity_id` 和该 key hash，对照 `GRANT` / `WAIT` / `CONVERT`；在目标库按 `sys.partitions.hobt_id` 解析对象和索引。按 `OBJECT_ID` 过滤只查对象级资源，不能证明 KEY 锁的归属或不存在。
- 从请求树取被阻塞请求/会话数，从锁 DMV 确认具体冲突锁的拥有者；不要用锁记录行数替代会话数。分开采集时标明各自的服务器时间；若现场变动，复核 blocker 身份、事务和等待资源是否仍一致再合并结论。

#### 5. 恢复 Head Blocker 执行过的 SQL

必须读取 `references/sql-text-resolution.md`，按实时 SQL 获取优先级处理 `scripts/head-blocker.sql` 的结果。

优先当前 Statement，缺失或明显残缺时检查当前 Request Batch，再检查最近 Batch，必要时运行 `scripts/session-input.sql`（设置 `@SessionId`，使用 `DBCC INPUTBUFFER`）兜底。必须区分来源，不得将最近 Batch 当作当前 Statement 或直接认定为实际持锁语句。

#### 6. 只有需要时才验证 Deadlock

以下情况才进入 Deadlock 分支：

- 用户明确问是否发生死锁；
- 应用出现错误 1205；
- Blocking 已经自动消失，需要判断是否被 Deadlock Monitor 终止；
- 日志/XE提示 deadlock。

运行：

`scripts/deadlock-history.sql`

只有捕获到 `xml_deadlock_report` 或等价权威证据，才能确认真正 Deadlock。

#### 7. 使用现有 `sp_who_lock` 交叉验证

如果当前实例存在：

```sql
EXEC sp_who_lock;
```

可以作为第二通道快速探针。

它的核心价值是：从 `sysprocesses.blocked` 中找出“阻塞别人但自己没有被阻塞”的上游 SPID，并通过 `DBCC INPUTBUFFER` 查看 SQL。

但要注意：原存储过程把这种 Head Blocker 文案写成“引起数据库死锁”，这个名称不严谨。Skill 必须将其理解为 **Blocking Root / Head Blocker 候选**，真正 Deadlock 仍需 XE 验证。

### B. 历史 / 现场已消失 Blocking

历史 Blocking 由 Agent 根据问题自行生成只读 Doris SQL。

优先使用：

`prod_bi.ads_sqlserver_blocking_graph`

作为 Blocking Graph、Root、影响范围、SQL、事务、锁和来源的主证据。

需要原始 Session、wait、CPU、IO 等信息时，再查询：

`prod_bi.ods_sqlserver_session_monitor`

具体字段含义及禁止误判规则见：

`references/historical-table-schema.md`

采样、时间窗、Incident、Peak 和证据边界见：

`references/historical-snapshot-rules.md`

#### 历史 Head Blocker SQL 恢复

必须读取 `references/sql-text-resolution.md`。对需要分析的 Head 同时检查 ADS 的 `statement_text` 和 `command_text`；Statement 缺失或明显残缺时，按规则补查同一实例、同一 `record_time`、同一 Session 的 ODS，再使用可用的 Command/Batch 作为辅助证据。不得因 Statement 缺失直接报告“未获取到 SQL”。

## 诊断规则

在形成根因判断前读取：
`references/diagnostic-rules.md`

历史 Blocking 诊断时，再读取：
`references/historical-table-schema.md`
`references/historical-snapshot-rules.md`

需要解释锁等待类型时，再读取：
`references/lock-wait-types.md`

## 输出要求

用户只问“现在有没有阻塞”且检查均为空时，简短返回结论、服务器采样时间、被阻塞请求/独立Head/全量锁等待/特殊阻塞数量、权限确认及近期Doris快照结果。区分空集合聚合产生的 NULL 与已确认的0；不凭空补事务或SQL根因，不宣称采样间隔内绝对没有瞬时竞争。

有阻塞需要展开诊断时，结果按以下顺序输出：

1. **当前状态**：
   - 实时模式：说明当前是否存在 Blocking，以及发现多少个独立 Head Blocker；
   - 历史模式：说明指定时间范围的周期快照是否捕获到 Blocking。
2. **Head Blocker 摘要**： 
   - 实时模式：列出当前全部独立 Head Blocker；
   - 历史模式：列出重点 Historical Root / Head Blocker；多个独立 Root 不得无故遗漏。
3. **影响范围**：直接阻塞数、总阻塞数、最大深度、下游最长等待时间、最大 Blocking Depth，历史模式可补充首次/最后观测时间和相关快照数量。
4. **关键证据**：Head 的事务、锁、SQL、host/program/login；历史模式需要时可补充 ODS 中 CPU / IO / elapsed 等信息。SQL 必须按 `references/sql-text-resolution.md` 标注来源、完整性及归因边界；适用于交互诊断及由本 Skill 生成的告警。
5. **关键传播路径**：大型 Blocking Tree 默认展示最长链或重要 Intermediate，不必展开所有 Leaf。
6. **诊断结论**：明确区分事实、推断和证据边界。
7. **下一步操作**：仅提供安全诊断或人工处置建议。


### 实时模式推荐表述

> 事实：Session 88 是当前 Blocking Tree 的 Head Blocker，直接/间接阻塞 17 个 Session，下游最长锁等待为 43 秒。Session 88 当前处于 sleeping 状态，并存在未提交事务。最近一次 SQL 来自 APP03。
>
> 判断：现有证据强烈支持 Session 88 是当前 Blocking 事故的主要原因。

### 历史模式推荐表述

> 事实：Doris 快照在该时间段观察到以 Session 188 为 Root 的 Blocking。峰值快照为 14:30，当时直接/间接影响 73 个 Session，下游最长等待为 96 秒。该快照显示 Session 188 当时为 sleeping，并存在未提交事务。
>
> 判断：现有历史快照证据强烈支持 Session 188 是该时间段 Blocking 的主要原因。`record_time` 表示观察时间，不代表事故精确开始或结束时间。

不要在缺乏证据时输出：

> SQL Server 死锁了。

或：

> Session 88 一定是整个实例变慢的唯一原因。

历史快照未捕获 Blocking 时，不要输出：

> 这个时间段绝对没有发生过 Blocking。

应表述为：

> 周期快照在该时间范围内未捕获到 Blocking。

## 文件说明

- `scripts/blocking-tree.sql`：轻量重建当前完整 Blocking Tree。
- `scripts/head-blocker.sql`：识别并按影响范围分析 Head Blocker。
- `scripts/blocking-summary.sql`：快速查看当前阻塞、锁等待和负数 blocker。
- `scripts/transaction-detail.sql`：分析指定 Session 的事务状态和事务年龄。
- `scripts/lock-detail.sql`：分析指定 Session 当前持有/请求的锁。
- `scripts/session-input.sql`：使用 `DBCC INPUTBUFFER` 恢复 Session 最近输入 SQL。
- `scripts/deadlock-history.sql`：读取 `system_health` 中保存的 Deadlock XML。
- `references/diagnostic-rules.md`：实时和历史 Blocking 证据等级、20 秒经验阈值、结论规则。
- `references/lock-wait-types.md`：常见 SQL Server 锁等待说明。
- `tests/scenarios.md`：Skill 验证场景。
- `references/historical-table-schema.md`：Doris 历史 Blocking 两张表的职责、字段语义和禁止误判规则。
- `references/historical-snapshot-rules.md`：周期采样、时间范围扩展、Incident、Peak Snapshot、SPID 复用及历史证据边界。
- `references/sql-text-resolution.md`：实时/历史 SQL 获取优先级、Command 兜底、完整性、来源和展示规范。
