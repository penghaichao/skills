# Historical Blocking 表结构与字段语义

本文件只定义 Doris 两张历史表的**职责、关键字段语义和不可违反的数据约束**。  
时间窗、Incident、Peak、采样边界等规则见 `historical-snapshot-rules.md`。

## 1. 数据源职责

### `prod_bi.ads_sqlserver_blocking_graph`
历史 Blocking **主证据表**。已完成单快照 Blocking Graph 加工，用于：

- 判断 Blocking 结构；
- 识别 Head / Intermediate / Leaf；
- 分析 Root、Path、Depth、影响范围和下游等待；
- 查看事务、锁、SQL、来源及图完整性。

默认不要从 ODS 重新递归构造 Blocking Graph，除非明确怀疑 ADS 加工异常。

### `prod_bi.ods_sqlserver_session_monitor`
原始 Session 快照表，主要用于：

- 交叉验证 `blocking_session_id`、wait；
- 补充 CPU / IO / elapsed / duration；
- 补充 Session、事务、SQL、锁和来源信息。

ODS 是辅助证据，不替代 ADS 的 Blocking Graph。

## 2. ADS 关键字段

| 字段 | 含义 / 使用方式 |
|---|---|
| `record_time` | 快照采集时间，不是事故精确起止时间 |
| `instance_name` | Doris 快照实例名 |
| `session_id` | 当前节点 SPID；SPID 会复用 |
| `blocking_session_id` | 直接 blocker；`>0` 表示被普通 Session 阻塞 |
| `root_blocking_session_id` | 图加工得到的 Root SPID；**有值不等于存在 Blocking** |
| `blocking_depth` | 距 Root 的层数，Root 通常为 0 |
| `blocking_path` | 当前节点 → Root |
| `blocking_path_reverse` | Root → 当前节点 |
| `direct_blocked_count` | 当前节点直接阻塞数，单快照值 |
| `total_blocked_count` | 当前节点全部下游数，单快照/当前子树值 |
| `max_downstream_wait_seconds` | 当前节点下游最大等待时长 |
| `is_blocked` | 当前节点是否被阻塞 |
| `is_blocker` | 当前节点是否阻塞下游 |
| `is_root_blocker` | 当前节点是否为真实 Head / Root |
| `root_status` | Root 追溯状态，如 `ROOT_FOUND` / `MISSING_PARENT` / `CYCLE` |
| `has_cycle` / `cycle_path` | 图算法检测到的循环线索 |
| `missing_parent_session_id` | 当前快照缺失的上游 blocker |
| `wait_type` / `wait_time_seconds` / `wait_resource` | 快照时的等待状态 |
| `open_transaction_count` / `transaction_begin_time` | 快照时事务信息 |
| `lock_mode` / `lock_resource` / `lock_count` / `locked_object_name` | 代表性锁信息 |
| `query_hash` / `statement_text` / `command_text` | SQL 证据；具体语义见 4.6 |
| `host_name` / `login_name` / `client_net_address` / `program_name` | 应用来源 |
| `graph_process_time_ms` / `graph_version` | 图加工元数据，不用于判断业务严重程度 |

### 节点角色

```text
HEAD         : is_root_blocker = 1
INTERMEDIATE : is_blocked = 1 AND is_blocker = 1
LEAF         : is_blocked = 1 AND is_blocker = 0
```

## 3. ODS 关键字段

| 字段 | 含义 / 使用方式 |
|---|---|
| `record_time` / `instance_name` / `session_id` | 快照标识 |
| `blocking_session_id` | 原始直接 blocker，`>0` 是重要交叉验证证据 |
| `wait_type` / `wait_time_seconds` / `wait_resource` | 原始等待快照 |
| `cpu_time_seconds` | 请求累计 CPU |
| `logical_reads` / `reads` / `writes` | IO 指标 |
| `elapsed_time_seconds` / `duration_seconds` | 请求/会话时长信息 |
| `last_request_end_time` / `login_time` | Session 时间信息 |
| `open_transaction_count` / `transaction_begin_time` | 事务信息 |
| `command_text` / `statement_text` / `query_hash` | SQL 信息；具体语义见 4.6 |
| `lock_mode` / `lock_resource` / `lock_count` / `locked_object_name` | 代表性锁信息 |
| `host_name` / `login_name` / `client_net_address` / `program_name` | 应用来源 |
| `database_id` / `database_name` | 数据库信息 |

## 4. 不可违反的数据约束

### 4.1 self-root 不代表 Blocking

实际数据中，无 Blocking 的普通 Session 也可能出现：

```text
root_blocking_session_id = session_id
```

因此禁止单独使用：

```sql
root_blocking_session_id > 0
```

判断“发生 Blocking”。真实 Blocking 应结合：

```text
is_blocked = 1
is_blocker = 1
is_root_blocker = 1
blocking_session_id > 0
direct_blocked_count > 0
total_blocked_count > 0
```

普通 self-root 常表现为以上字段均为 0。

### 4.2 影响字段是单快照值

`direct_blocked_count`、`total_blocked_count` 都不是全天或 Incident 累计值。  
比较 Root 影响范围时，应优先使用 **Root 行**的 `total_blocked_count`。

### 4.3 Blocking Tree 不等于 Lock Ownership Graph

`blocking_session_id` / Path 描述 Request Blocking 拓扑；ADS/ODS 的锁字段只是代表性快照。  
Intermediate Blocker 不一定是实际冲突锁 Owner。

### 4.4 `has_cycle = 1` 不等于 Deadlock

`has_cycle` 只表示图算法发现循环。真正 Deadlock 必须由 `xml_deadlock_report`、错误 1205 或等价权威证据确认。

### 4.5 NULL 不要自动当 0

例如 `open_transaction_count`、事务/SQL/锁字段可能为 `NULL`。  
`NULL` 表示快照中没有对应值或无法确认，不应未经依据自动解释成 0 / 不存在。

### 4.6 SQL 字段语义与关联约束

- `statement_text`：从当前 Request Batch 按 SQL Server 字节偏移提取的语句。无活动 Request 或文本/偏移不可用时可为 NULL；旧采集版本可能保存残缺片段或空字符串。
- `command_text`：采集时优先保存 `request_batch_text`，否则保存 `most_recent_batch_text`。现有历史表未保存这两种来源的独立标记，也未保存原始 Statement Offset，不能仅凭 `status`、`command` 或 `query_hash` 反推出确定来源或精确边界。
- ADS 和 ODS 的 SQL 字段使用同一采集逻辑；ODS 可以补充同一 Session 的其他采集行，但不保证能恢复源端缺失的 SQL。ODS 可能存在同一 Session 的多行，不能任选一条作为确定的 Head SQL。
- SQL 恢复时必须匹配同一 `instance_name`、`record_time`、`session_id`；不得使用其他快照、其他 Session 或其他实例的 SQL 冒充目标 SQL。
- 选择、降级、完整性、展示规则统一见 `sql-text-resolution.md`。
