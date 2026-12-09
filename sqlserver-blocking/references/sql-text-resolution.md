# SQL 文本获取与降级规则

适用于实时及历史 Head Blocker 诊断，包括由本 Skill 生成的告警。目标是尽可能获得可用于定位业务操作的 SQL，同时保持来源准确、证据可追溯；不改变 Blocking 的识别与影响范围计算。

## 1. 来源与证据边界

| 来源 | 含义 | 证据边界 |
|---|---|---|
| 当前 Statement | 当前 Request 的 Batch 中按有效偏移提取的语句 | 当前执行语句，不一定是事务中最早取得锁的语句 |
| 当前 Request Batch | 当前 `sql_handle` 对应的完整文本，可能含参数声明、多语句或存储过程定义 | 可定位当前请求涉及的操作，未必能确认当前 Statement |
| 最近 Batch | `most_recent_sql_handle` 对应的最近执行文本 | 仅用于关联业务和应用来源，不能认定为当前或实际持锁语句 |
| Input Buffer | Session 最近输入的命令，可能为 RPC、过程调用或截断文本 | 辅助证据，不等同于当前 Statement |
| 历史 `command_text` | 采集时优先当前 Batch，否则最近 Batch | 未独立记录来源；不得直接认定为当前 SQL |

`statement_text` 为 NULL 不等于没有执行过 SQL，也不等于该 Session 不是 Head Blocker。事务管理请求（如 `TM REQUEST`）或系统诊断请求可能没有可恢复的业务 SQL。不得为了提高获取率虚构文本。

## 2. 实时 SQL 获取顺序

只针对目标 Head 和必要的 Intermediate 获取详情，不批量加载所有 Leaf 的 SQL。

1. 执行 `scripts/head-blocker.sql`。优先使用完整的 `statement_text`（当前 Request）。该脚本单独读取当前和最近 SQL handle，只有当前 Request 的有效字节偏移才能用于提取 Statement。
2. Statement 为 NULL、空白、明显残缺或工具输出已截断时，检查 `batch_text` 及 `batch_text_source`：`CURRENT_REQUEST_BATCH` 表示当前 Batch，`MOST_RECENT_BATCH` 表示最近 Batch，`UNAVAILABLE` 表示均不可用。优先当前 Batch。对当前 Batch 内无法确认的 Statement，不得按猜测的偏移重新截取。
3. 当前 Batch 也无法提供有效业务文本时，使用最近 Batch。若 `head-blocker.sql` 未返回该来源，可从同一 Session 的 `scripts/transaction-detail.sql` 中获取 `most_recent_batch_text`，或按需查询对应连接的 `most_recent_sql_handle`。有活动 Request 时应匹配 `connection_id`；最近文本应属于目标 Session。不得用当前 Request 的 Offset 截取最近 Batch。
4. 仍然缺失或无法确认时，执行 `scripts/session-input.sql`，设置目标 `@SessionId`，使用 `DBCC INPUTBUFFER`；如返回内容受长度限制或只含 RPC/过程名，明确标注，不声称已经恢复完整语句。重新查询实时证据时核对 Session 身份和现场状态，避免 SPID 复用或请求变化。
5. Sleeping / 无 Active Request 的 Head 跳过当前 Statement，直接检查最近 Batch 和 Input Buffer，同时按主流程验证事务、锁和下游等待。无可用 SQL 时继续分析其他证据，不得排除该 Head。

同一 Session 若有多条 Request 或连接记录，应分别保留候选及其来源；不能随意选择其中一条并认定为实际持锁 SQL。对于重要冲突，按 `request_id` / `connection_id` 和事务、锁证据复核。

## 3. 历史 SQL 获取顺序

以选定的 Root / Head 和快照为准。历史 SQL 通过 `doriscli` 查询，不通过 SQL Server MCP 读取历史 SPID 的当前文本。

1. 查询 ADS Root 行时，同时获取 `statement_text` 和 `command_text`，以及 `instance_name`、`record_time`、`session_id`、`status`、`command`、等待、事务和应用来源等相关字段。优先使用有效 ADS Statement。
2. ADS Statement 缺失、明显残缺或 Root 行缺失时，必须尝试查询 ODS 中同一实例、同一快照时间、同一目标 Session 的记录，检查两个 SQL 字段及相关来源信息。若 ADS 缺失 Root 行，ODS 仅用于恢复已知目标 SPID 的证据，不得据此虚构完整 Root 图或影响范围。
3. 优先采用能够明确关联目标的有效 ODS Statement。若 ODS 有多行且内容不同，结合 `query_hash`（若可用）、数据库、命令类型、状态、事务及其他一致的元数据判断；不能唯一匹配时保留候选并注明不确定，不得任取一条或把多个 Request 的 SQL 拼成一条。即使 ODS 中有完整 SQL，也不能把它当作 ADS 所选 Request 的确定 Statement，除非有充分匹配证据。
4. ADS/ODS 的 Statement 均不能可靠使用时，必须检查 ADS/ODS 的 `command_text`。优先使用能匹配目标 Session 和快照、完整且与诊断证据相符的 Command；若多个 Command 内容不一致且无法确定，报告候选及冲突。不得仅因为 Statement 为 NULL 或残缺，就在有有效 Command 时输出“未获取到 SQL”。
5. 历史 `command_text` 的来源标记固定为“历史快照 Command（当前/最近 Batch 来源未区分）”，并注明 ADS 或 ODS。即使 `status=running` / `suspended`、`command=UPDATE`，也不能据此证明 Command 来自当前 Request；无当前命令且 Sleeping 时可注明可能是最近执行 Batch。
6. 两表均没有可用 SQL 时，报告“未获取到可用 SQL 文本”，继续根据等待类型、锁资源、事务状态、阻塞链、应用来源进行诊断。工具查询失败或结果被截断时应注明证据不完整，不得等同于源字段为空。

最小补查示例（将变量替换为已确认的目标值；实例名使用 Doris 实际名称，时间精确到原快照）：

```sql
SELECT record_time, instance_name, session_id, status, command,
       query_hash, database_id, login_name, program_name, host_name,
       blocking_session_id, wait_type, open_transaction_count,
       statement_text, command_text,
       CHAR_LENGTH(statement_text) AS statement_length,
       CHAR_LENGTH(command_text) AS command_length
FROM prod_bi.ods_sqlserver_session_monitor
WHERE instance_name = '<Doris实例名>'
  AND record_time = '<目标快照时间>'
  AND session_id = <目标Head SPID>;
```

不得仅按 SPID 查询最近一条记录替代目标快照，不得用下游被阻塞 SQL 替代 Head SQL。邻近快照或 XE 证据若另行获取，必须单独标明时间与关联限制，不混为同一快照。

## 4. SQL 完整性判断及处理

- NULL、空字符串、纯空白不可作为有效 Statement；旧采集版本可能由于字节偏移处理错误，导致 SQL 从字段名、单词、`AND` 等中间开始，或者缺少后半部分。明显残缺时进入降级流程。
- 不以长度短、Statement 比 Batch 短、不以 SELECT/UPDATE 开头或存在参数占位符为单独的异常判断条件。合法语句可能是 CTE（`WITH`/`;WITH`）、IF、EXEC、DECLARE、SET、FETCH、MERGE、注释开头等。
- 结合原始 Batch、语句结构、源字段长度和工具返回长度判断。不要将正常的单语句截取误判为残缺；也不要尝试用简单字符串切割或按分号分割来解析复杂 SQL。
- 对历史错误片段，只在 Command 中可明确识别出唯一完整参数化业务语句时，展示其正文。可以去掉纯参数声明前缀，但保留 SQL 正文、参数占位符及语义；不得补写未知条件、推测参数值或重新构造不存在的 SQL。
- 如果 Batch 含多个语句、控制流、存储过程定义或多个候选操作，标记为 Batch，必要时展示相关片段并注明为候选；不得任意选一条当作当前或实际持锁 Statement。完整 Batch 不等于完整的当前 Statement。

## 5. 输出规范

每个需深入分析的 Head 报告 SQL 时，提供：

- SQL 来源：实时当前 Statement / 当前 Request Batch / 最近 Batch / Input Buffer，或历史 ADS/ODS Statement / 历史 ADS/ODS Command（来源未区分）。
- 完整性：完整单语句、完整 Batch、残缺片段、展示截断或未获取；如工具截断导致无法判断，标注未确认。
- SQL 内容：优先保留操作类型、表名、字段、JOIN、WHERE 条件及参数占位符。使用代码块，保留原文，不要求模型改写 SQL。输出前脱敏凭据、个人信息等敏感字面值；参数占位符保留。不得输出未脱敏的敏感数据。
- 归因边界：区分当前执行、关联业务与实际持锁语句。只有锁、事务、阻塞链等证据支持时才能提高归因置信度。

默认单条 SQL 在脱敏后不超过 2000 字符时完整展示，不做 200 字摘要；超过时优先保留开头与关键条件，若省略中段需明确标记省略，注明原始长度（可获取时）及“展示已截断”，不得伪装为完整 SQL。多语句 Batch 不默认将整段文本发到告警；可展示相关候选片段及操作摘要并标记 Batch/节选。若外层通知有更严格的长度限制，遵守该限制并显式标注截断，保留最关键的业务定位信息。

示例：旧历史 Statement 为 `atus] = @1 WHERE [taskid]=@2`，而同一目标行的 Command 为 `(@1 varchar(8000),@2 varchar(8000))UPDATE [pool_mjs_task] set [task_status] = @1 WHERE [taskid]=@2`，应优先检查 ODS Statement；若仍残缺，使用 Command 正文：

```sql
UPDATE [pool_mjs_task] set [task_status] = @1 WHERE [taskid]=@2
```

标记“历史快照 Command（当前/最近 Batch 来源未区分）；完整单语句正文，省略参数声明”，描述为关联更新操作，不仅凭该 SQL 就断言它取得了冲突锁。
