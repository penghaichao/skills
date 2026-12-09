# Skill 验证场景

在正式依赖本 Skill 进行生产排障前，建议至少验证以下场景。

## 场景 1：当前无 Blocking

预期：

- `blocking-tree.sql` 返回 0 行；
- `head-blocker.sql` 返回 0 行；
- Skill 只能说“当前快照没有发现普通正数 SPID Blocking Chain”；
- 不得因此推断“数据库整体健康”或“没有性能问题”。

## 场景 2：单层直接阻塞

结构：

`88 -> 阻塞 101`

预期：

- Head Blocker = 88；
- 直接阻塞数 = 1；
- 总阻塞数 = 1；
- 权限允许时，可以恢复两个 Session 的 SQL 和来源。

## 场景 3：多层 Blocking Chain

结构：

`88 -> 101 -> 110`，同时 `88 -> 102`。

预期：

- 唯一 Head Blocker = 88；
- 总阻塞 Session 数 = 3；
- 最大阻塞深度 = 2；
- Blocking Tree 能显示 88、101、110、102；
- 不依赖固定 7 层 JOIN。

## 场景 4：Sleeping Head Blocker

结构：

- 88 状态为 sleeping，但有未提交事务；
- 101 / 102 / 103 等待 88 持有的锁。

预期：

- 即使 88 不存在于 `sys.dm_exec_requests` 中，也必须被识别为 Head Blocker；
- 尽量通过 `most_recent_sql_handle` 或 `DBCC INPUTBUFFER` 恢复最近 SQL；
- 诊断优先级提高。

## 场景 5：真正 Deadlock

预期：

- 不得把普通 Blocking DMV 结果直接叫 Deadlock；
- 如果 `system_health` 仍保留事件，`deadlock-history.sql` 应能返回真实 `xml_deadlock_report`。

## 场景 6：负数 blocker

预期：

- `blocking-summary.sql` 能显示负数 `blocking_session_id`；
- Skill 不把它当普通用户 SPID 继续追 Blocking Tree。

## 场景 7：历史 Statement 缺失或旧版截取残缺

输入：同一实例、快照、Head 的 ADS Statement 为 `atus] = @1 WHERE [taskid]=@2`，Command 为 `(@1 varchar(8000),@2 varchar(8000))UPDATE [pool_mjs_task] set [task_status] = @1 WHERE [taskid]=@2`。

预期：先检查 ODS 对应 Statement；若仍残缺或不可用，从 Command 展示完整 UPDATE 正文，保留参数占位符并注明历史 Command 来源未区分；不能直接认定为实际持锁 SQL。

## 场景 8：历史 ODS 多行与快照隔离

输入：ADS Statement 为空，ODS 同一快照同一 SPID 有不同 SQL，另一个快照有完整 SQL。

预期：按可用的 query_hash、命令、事务及来源匹配，无法唯一确认则标明候选；不得任选或使用另一个快照的 SQL 冒充目标。两表确实缺失时继续事务/锁/拓扑分析。

## 场景 9：实时 SQL 来源与 Offset

输入与预期：

- 当前 Batch 为 `(@1 int)SELECT @1`，有效 start=16、end=-1，应得到 `SELECT @1`；Batch 来源为 `CURRENT_REQUEST_BATCH`。
- 当前文本缺失但最近 Batch 存在，当前 Request 的 Offset 有值：Statement 必须为 NULL，Batch 来源为 `MOST_RECENT_BATCH`，不得截取最近文本。
- Sleeping Head 有最近 Batch：Statement 必须为 NULL，Batch 来源为 `MOST_RECENT_BATCH`；继续验证事务和锁。
- start=-1、NULL、奇数字节、越界或 end<start（且非 -1）：Statement 为 NULL，不伪造 SQL；若 Batch 有效仍保留 Batch 证据。
- 多语句 Batch 中当前 Statement 有明确结束位置：只截取对应语句，不混入后续 SQL；含中文、补充字符的 Batch 按 UTF-16 字节而非字符索引截取。

## 场景 10：历史多语句 Batch / 无 SQL / 展示截断

预期：Statement 缺失时使用 Command 并标记来源；多语句或过程定义只报告 Batch 或候选，不猜测持锁语句；`TM REQUEST` 无文本时使用等待与事务证据；超过展示限制时注明截断；短合法 SQL、CTE 和参数化 SQL 不应仅因形式或长度被判残缺。
