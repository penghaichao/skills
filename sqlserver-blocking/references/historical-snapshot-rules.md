# Historical Blocking Snapshot 规则

本文件只定义历史快照的**查询和解释规则**。字段含义见 `historical-table-schema.md`。

## 1. 基本查询原则

- 历史 Blocking 主查 `prod_bi.ads_sqlserver_blocking_graph`；ODS 按需补证。
- Agent 根据问题自行生成最小必要的只读 Doris SQL，不要求固定执行某个模板脚本。
- Doris SQL 通过 `doriscli` 执行，不发送到 SQL Server MCP。
- 用户指定实例和时间范围后，默认不要自动扩展到其他实例或更早日期。

## 2. 实例映射

优先根据以下 Alias Index 将用户提供的实例名称、简称、主机名或 IP
映射为 Doris `instance_name`。

| Environment | Doris instance_name | Aliases |
|---|---|---|
| production | `TCMIS-DB01` | `PROD_TCMIS_DB01`, `TCMIS_DB01`, `prod db01`, `生产 db01`, `<PROD_SQLSERVER_DB01_HOST>` |
| production | `TCMIS-DB02` | `PROD_TCMIS_DB02`, `TCMIS_DB02`, `prod db02`, `生产 db02`, `<PROD_SQLSERVER_DB02_HOST>` |

`instance_name`、主机名、IP、`db01/db02` 等标识只用于定位实例，
不能据此推断该实例当前是 AG Primary、Secondary、同步副本或异步副本。
除非当前上下文或通过sqlserver mcp明确查询获知实例角色。

## 3. 周期采样边界

Doris 是**周期快照**，不是连续事件日志。

- 实际采样间隔应根据相邻 `record_time` 判断，不写死为 3 分钟或 5 分钟；
- 单个快照只证明采样时刻观察到相应状态；
- 连续多个快照可增强“持续 Blocking”的证据；
- `first_seen` / `last_seen` 是首次/最后观测时间，不是精确起止时间；
- 短于采样间隔的 Blocking 可能未被捕获。

## 4. 时间范围缓冲

历史排障默认允许在用户时间范围**向后扩约 5 分钟**作为证据扫描缓冲：

```text
用户范围 : [START_TIME, END_TIME)
扫描范围 : [START_TIME, END_TIME + 5m)
```

目的只是避免采集时间偏移造成边界漏查。输出仍应展示实际 `record_time`；边界外但缓冲区内的重要快照应说明其位置。

## 5. Blocking 存在性

判断 Blocking 时遵守 `historical-table-schema.md` 的字段语义，尤其：

```text
root_blocking_session_id > 0 ≠ 存在 Blocking
```

优先依据 ADS 的真实 Blocking 角色/影响字段；必要时用 ODS 的 `blocking_session_id > 0`、wait、事务等交叉验证。用以下口径从实例级趋势下钻到热点：

1. 按 `record_time` 统计 `COUNT(DISTINCT IF(is_blocked=1,session_id,NULL))`、`COUNT(DISTINCT IF(is_root_blocker=1,session_id,NULL))` 和 `MAX(IF(is_root_blocker=1,total_blocked_count,NULL))`。分别报告实例被阻塞会话数、根数、最大单链；不要把它们与实时请求数或告警表达式的窗口增量直接等同。
2. 对命中快照按 `root_blocking_session_id, wait_type, wait_resource` 统计去重会话数和最长等待，先找最集中的下游锁资源。对 `KEY: <db_id>:<hobt_id> (<hash>)`，通过 SQL Server 在对应数据库以 `sys.partitions.hobt_id` 联接 `sys.indexes` 反查表和索引；按已确认的 HoBT 重新去重统计同一索引上的等待，避免把不同键的队列漏算或把同一个会话重复计入。当前元数据能辅助识别历史等待对象，不能证明当时的物理锁持有者。

如果 ADS 与 ODS 明显冲突，应报告数据不一致并降低结论置信度。

## 6. Incident 归并

不是所有历史查询都需要 Incident。只有用户要求“发生几次、最大一次、是否同一场事故”等问题时才归并。

默认工程规则：

```text
同 instance_name
+ 同 root_blocking_session_id
+ 相邻 Blocking 快照间隔 <= 10 分钟
= 同一 Historical Blocking Incident
```

相邻间隔 `> 10 分钟` 默认开启新 Incident。

注意：

- 10 分钟是工程规则，不是 SQL Server 官方事件边界；
- SPID 会复用，不能仅凭相同 SPID 跨长时间合并；
- 若采样周期明显变化，应重新评估该阈值。

## 7. Peak Snapshot

需要选 Incident 中影响最大的快照时，建议按：

1. Root `total_blocked_count DESC`
2. `max_downstream_wait_seconds DESC`
3. 最大 `blocking_depth DESC`
4. `record_time ASC`

优先使用 Root 行的影响数。Root 行缺失时，不得把 Intermediate / Leaf 的值包装成完整 Root 影响范围；只能说明已观察到的影响下界。

## 8. 不完整图与 Deadlock

- `root_status=ROOT_FOUND`：Root 追溯完整；
- `root_status=MISSING_PARENT`：上游 blocker 缺失，不能伪造 Root 的 SQL/事务/锁/来源；
- `root_status=CYCLE` 或 `has_cycle=1`：仅为 Deadlock 线索，必须继续用 XE / 1205 等权威证据确认。

## 9. Historical Sleeping Head

历史快照中，若 Root 同时具有：

```text
is_root_blocker = 1
status = sleeping
open_transaction_count > 0
transaction_begin_time 明显早于 record_time
并存在下游真实 Blocking
```

且等待、锁、SQL/来源相互支持，可描述为“该快照强烈符合 Sleeping Head Blocker 模式”。

历史结论必须使用过去时，不能把快照状态写成当前仍然存在。

## 10. “未发现 Blocking”的结论

推荐：

> 周期快照在该时间范围内未捕获到 Blocking。

如果采样覆盖正常、存在实际业务流量，且 ADS/ODS 均无矛盾证据，可进一步说：

> 现有历史快照证据强烈支持该时间范围内不存在持续性 Blocking。

禁止绝对表述：

> 该时间范围绝对没有发生过任何 Blocking。

## 11. 查询深度

按问题逐层展开，避免一次加载过多上下文：

```text
有没有 Blocking
→ Root / 影响范围
→ 必要时 Incident / Peak
→ Root 事务、锁、SQL、来源（SQL 恢复按 sql-text-resolution.md）
→ 必要时 ODS CPU / IO / elapsed
→ Deadlock 线索才进入 XE
```

大型 Blocking Tree 默认 Head 深挖、Intermediate 按需、Leaf 只做拓扑和影响统计。
