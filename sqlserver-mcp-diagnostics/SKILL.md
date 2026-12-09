---
name: sqlserver-mcp-diagnostics
description: SQL Server MCP 诊断前提：探 VIEW SERVER STATE，含 42000/4060 排障。
---

# SQL Server MCP 诊断前提与权限排障

## When to Use

经 `sqlserver-http` MCP 做任何 DMV 类诊断之前，或当 DMV 查询返回空/报错、怀疑「看不到」而非「没有」时，用本技能。典型场景：阻塞/锁/等待/会话/性能/索引健康诊断，或诊断脚本返回空结果、42000/4060 报错。同时适用于 TEST（`<TEST_READONLY_LOGIN>` @ <TEST_SQLSERVER_HOST>/tcmis_test）与 PROD（`<PROD_READONLY_LOGIN>`，PROD_TCMIS_DB01=<PROD_SQLSERVER_DB01_HOST> / DB02=<PROD_SQLSERVER_DB02_HOST>）。

**注意**：阻塞诊断里「实时快照抓不到」≠「没有阻塞」还可能是**现场已经消退**（阻塞秒级波动）。若用户说「当时有上百个阻塞」而实时只抓到个位数，走历史回溯：见 `references/blocking-root-cause-history.md`（Doris 快照表 + HADR_SYNC_COMMIT 根因签名）。

## 核心前提：VIEW SERVER STATE

阻塞/锁/等待诊断依赖的 DMV 几乎全部要求服务器级 `VIEW SERVER STATE` 权限。只读业务账号通常没有它，此时表现是**静默收窄**，不是报错：

| DMV | 无 VIEW SERVER STATE 时的表现 |
|---|---|
| `sys.dm_exec_sessions` | 只返回当前会话自己一行（`COUNT(*)=1`），不报错 |
| `sys.dm_exec_requests` | 只返回当前请求自己一行，不报错 |
| `sys.dm_tran_locks` | 42000 拒绝 |
| `sys.dm_exec_connections` | 42000 拒绝 |
| `sys.dm_os_waiting_tasks` | 42000 拒绝 |
| `sys.sysprocesses`（旧视图） | 同样收窄到只剩自己 |
| `sp_who_lock`（若存在） | 229 无 EXECUTE 权限 |

**关键教训**：DMV 返回空或「没有阻塞」，不等于现场没有阻塞——很可能是权限不足看不到。**诊断前先跑权限探针，否则会把「看不到」误判成「没有」并给出错误结论。**

## 权限探针（诊断前必跑，一条 batch）

```sql
SELECT HAS_PERMS_BY_NAME(NULL, NULL, 'VIEW SERVER STATE') AS has_vss;  -- 1=有, 0=无
SELECT IS_SRVROLEMEMBER('sysadmin') AS is_sysadmin;
SELECT COUNT(*) AS session_count FROM sys.dm_exec_sessions;   -- 只有自己(1) → 受限
SELECT COUNT(*) AS request_count FROM sys.dm_exec_requests;   -- 只有自己(1) → 受限
```

判定：`has_vss=0` 且 `session_count=1` → 无法做阻塞/锁/等待诊断。停止并如实报告「该账号看不到阻塞」，不要凭估计断言、不要伪造结论。

## 修复：补最小只读权限（需 DBA 执行）

```sql
GRANT VIEW SERVER STATE TO <TEST_READONLY_LOGIN>;
```

## 常见错误

### 42000「拒绝...VIEW SERVER STATE 权限」
DMV 权限不足。探针确认 `has_vss=0` 后直接报告，不要逐个 DMV 试错。

### 4060「无法打开登录所请求的数据库 ... 登录失败」
**登录能认证，但打不开连接串指定的库**（区别于 18456 密码错误）。最常见于 DBA 改账号时 `DROP LOGIN`+`CREATE LOGIN` 重建导致 SID 变化 → 库里 user 成孤儿（orphaned）。排查/修复：

```sql
-- login 状态与默认库
SELECT name, is_disabled, default_database_name
FROM sys.sql_logins WHERE name = '<TEST_READONLY_LOGIN>';
-- 若默认库已失效，先指回 master 保登录
ALTER LOGIN <TEST_READONLY_LOGIN> WITH DEFAULT_DATABASE = master;
-- 检查库里 user 映射
USE tcmis_test;
SELECT name, sid FROM sys.database_principals WHERE name = '<TEST_READONLY_LOGIN>';
-- 孤儿重绑（user SID 与 login SID 不一致）
ALTER USER <TEST_READONLY_LOGIN> WITH LOGIN = <TEST_READONLY_LOGIN>;
-- 若 user 根本不存在，重建
CREATE USER <TEST_READONLY_LOGIN> FOR LOGIN <TEST_READONLY_LOGIN>;
GRANT CONNECT TO <TEST_READONLY_LOGIN>;
```

### ODBC 类型不支持（`ODBC SQL type -16/-15 is not yet supported`）

网关驱动对 SQL Server 特有类型支持不全，直接 SELECT 会报 `ODBC SQL type -N is not yet supported`（HY106）：

- `-16` = `datetimeoffset`（如 `sys.dm_os_sys_info.sqlserver_start_time`）
- `-15` = `uniqueidentifier`（如 `get_server_info` 里第 10 列）
- `sql_variant`（如 `sys.configurations.value`/`value_in_use`）

规避：`sql_variant` 用 `CAST(value AS int)` 之类转具体类型；`datetimeoffset`/`uniqueidentifier` 列避免直接 SELECT（datetimeoffset 可用 `CONVERT(datetime, ...)` 换成 datetime）。报 `column-index=N type=-N` 时按列号定位是哪个列触发，CAST 掉即可。

### 普通阻塞没有历史（`blocked process threshold (s)` 默认 0）

SQL Server 默认**只把死锁**落 `system_health`（`xml_deadlock_report`），**普通 blocking 不落任何历史**，除非 `blocked process threshold (s)` > 0。查「昨天/历史阻塞」时：

- 先 `SELECT CAST(value AS int) FROM sys.configurations WHERE name='blocked process threshold (s)'`——为 0 时 SQL Server 侧只有死锁证据，普通阻塞的 Head Blocker/峰值无法还原。
- 历史阻塞优先走 Doris 快照表（见 `references/blocking-root-cause-history.md`）；Doris 也没有才落到死锁（死锁查询姿势见 `sqlserver-blocking` 的 deadlock-history 脚本）。
- 要未来能追溯普通阻塞，须 `sp_configure 'blocked process threshold (s)', 5`（需 sysadmin，只影响开启之后）。

### 恢复某 Session 最近 SQL

`most_recent_sql_handle` 在 `sys.dm_exec_connections`（**不是** `sys.dm_exec_sessions`）：

```sql
SELECT c.most_recent_session_id, t.text
FROM sys.dm_exec_connections c
OUTER APPLY sys.dm_exec_sql_text(c.most_recent_sql_handle) t
WHERE c.most_recent_session_id = @SessionId;
```

对 sessions 直接取该列报 207「列名无效」。

## DMV 查询陷阱（阻塞诊断实测，2026-10 生产排障）

以下六个坑都在真实阻塞诊断里踩过，会导致报错或**误判根因**。

### 1. `OBJECT_NAME(resource_associated_entity_id)` 对 KEY/PAGE 锁会溢出（8115）

`sys.dm_tran_locks.resource_associated_entity_id` 对 `KEY`/`PAGE`/`RID` 锁存的是 **hobt_id**（bigint，如 72057595587788800），不是 object_id。直接喂 `OBJECT_NAME()`（参数 int）报：

```
将 expression 转换为数据类型 int 时出现算术溢出错误。 (8115)
```

正确做法是回目标库用 `sys.partitions.hobt_id` 反查（`sys.partitions` 是**当前库视图**，不 `USE tcmis` 就返回 0 行 / `OBJECT_ID()` 返回 null）：

```sql
USE tcmis;
SELECT p.hobt_id, OBJECT_SCHEMA_NAME(p.object_id) sch, OBJECT_NAME(p.object_id) obj, i.name AS idx, p.rows
FROM sys.partitions p JOIN sys.indexes i ON i.object_id = p.object_id AND i.index_id = p.index_id
WHERE p.hobt_id IN (<从 wait_resource 抠出的 hobt_id>);
```

`OBJECT` 锁的 `resource_associated_entity_id` 才是真 object_id，可以 `OBJECT_NAME`。

### 2. `OUTER APPLY` 引用了后面才 JOIN 的别名（4104）

```sql
-- 错：APPLY 写在 JOIN 之前，r/c 还没进作用域
FROM sys.dm_exec_sessions s
OUTER APPLY sys.dm_exec_sql_text(COALESCE(r.sql_handle, c.most_recent_sql_handle)) t
LEFT JOIN sys.dm_exec_requests r    ON r.session_id = s.session_id
LEFT JOIN sys.dm_exec_connections c ON c.session_id = s.session_id
```

报 `无法绑定由多个部分组成的标识符 "r.sql_handle"` (4104)。**所有 JOIN 必须写在 APPLY 之前**：

```sql
FROM sys.dm_exec_sessions s
LEFT JOIN sys.dm_exec_requests r    ON r.session_id = s.session_id
LEFT JOIN sys.dm_exec_connections c ON c.session_id = s.session_id
OUTER APPLY sys.dm_exec_sql_text(COALESCE(r.sql_handle, c.most_recent_sql_handle)) t
```

### 3. `transaction_begin_time` 不在 `dm_exec_sessions`（207）

`sys.dm_exec_sessions` 只有 `open_transaction_count`，没有 `transaction_begin_time`。取事务开始时间要 join 事务 DMV：

```sql
LEFT JOIN sys.dm_tran_session_transactions st ON st.session_id = s.session_id
LEFT JOIN sys.dm_tran_active_transactions  at ON at.transaction_id = st.transaction_id
-- at.transaction_begin_time
```

### 4. 长事务 ≠ 长语句：`total_elapsed_time` 只算「单次请求」

实测症状：`elapsed_ms=10`、`cpu_ms=10`、`rows_done=0`，但 `open_transaction_count=1`、事务已开 26 分钟、`last_request_start_time` 就在刚刚。

这不是「一条跑了 26 分钟的语句」，而是**应用在一个事务里循环发多条请求**（.NET 常见：BeginTransaction 后按门店/单据循环 INSERT，最后才 Commit）。判据组合：

- `total_elapsed_time` 很小（毫秒级）
- 但 `transaction_begin_time` 很早、`open_transaction_count > 0`
- `last_request_start_time` 持续刷新

→ 结论是「应用层循环 + 长事务」，处置方向是**拆批提交**，不是「优化这条 SQL」。若只按 `total_elapsed_time` 排序找慢查询，会完全漏掉这类元凶。

### 5. 锁升级（lock escalation）的识别

同一 `resource_associated_entity_id` 上出现**数千个 KEY X**，且同时存在 `OBJECT` + `X` 锁 → 已升级为**表级 X 锁**（默认阈值约 5000 锁；表有 2 个索引时约 2500 行触发）。

```sql
-- 某会话在某表上的 KEY X 锁数
SELECT resource_associated_entity_id, COUNT(*) AS key_x
FROM sys.dm_tran_locks
WHERE request_session_id = @spid AND resource_type='KEY' AND request_mode='X' AND request_status='GRANT'
GROUP BY resource_associated_entity_id;
-- 是否已升级为表级 X
SELECT resource_type, request_mode FROM sys.dm_tran_locks
WHERE request_session_id = @spid AND resource_type='OBJECT' AND request_mode='X';
-- 表的锁升级设置
SELECT name, lock_escalation_desc FROM sys.tables WHERE name = '<表>';
```

一旦升级成表级 X，该表所有读写（S/IX/X）瞬间全堵；下游再撞上 `sys_getid` 取号热点就放大成数百会话。止血=让长事务提交/回滚；长期=拆批 + 评估 `LOCK_ESCALATION = DISABLE`。

**止血要停批处理，不是单杀会话。** 实测同一批处理按单据循环：KILL/提交掉一个长事务后约 10 分钟，**换一个新 SPID、新单据号原样复现**（76 → 449），第二波照样涨到 112+ 阻塞。判断方法：比较两轮的 `host_name` / `login_name` / 语句模板（`moditime` 字面量随事务开始时间变化，`shopid`/`tid` 不同但结构一致）。报告里必须写「这是批处理在逐单据重演，需应用方停任务或改分批提交」，否则运维杀掉一个会话就以为完事，第二轮继续爆。

### 6. 单点抓到的 SQL 不等于全貌

`dm_exec_sql_text` 只给**当下这一条**。一个长事务若循环多模板，单点抓取会漏（实测同一事务至少 3 种 INSERT 模板）。核对完整语句去 Doris 的 `ods_sqlserver_session_monitor.command_text`，见 `sqlserver-blocking-history`。注意 ADS 表的 `statement_text` / `query_hash` / `transaction_begin_time` 基本全 NULL，**只有 ODS 的 `command_text` 有完整 SQL**。

### 7. 多语句 batch 里一条权限不足会整批失败

`xp_readerrorlog`（229 无 EXECUTE 权限）混进诊断 batch，会让**整批**返回错误，前面已经执行完的结果集也一起拿不到。诊断脚本要么把「可能没权限」的语句单独发，要么拆成多个独立调用——别把读错误日志和 DMV 探测塞进同一条 batch。

### 8. 大结果集会落盘，别重发

阻塞树动辄 300–400 行（实测 411 行 / 250KB），MCP 会把完整结果持久化到 `~/AppData/Local/hermes/cache/spillover/*.txt`，只回一个预览。此时**不要重新请求远端**：用 `execute_code` 读该文件解析。注意文件内容是 `{"result": "<JSON 字符串>"}`，需要二次 `json.loads`；然后按 `head_id` 分组，汇总子树规模 / 直接阻塞数 / 深度 / 最长等待，只输出精简结论。

## 相关技能

- `sqlserver-blocking`（用户自建）：阻塞诊断七步流程，本技能是它的权限前提。
- `sqlserver-index-maintenance`：索引健康分析，同样受该账号权限约束。

## 参考

- `references/permission-matrix.md`：本次实测的权限边界、探针结果与错误原文。
- `references/blocking-root-cause-history.md`：阻塞历史峰值回溯 + 根因判定（HADR_SYNC_COMMIT 签名、Doris 快照表、hobt_id→表名）。实时阻塞现场消退、或用户说「当时有上百个阻塞」而实时只抓到个位数时，先读这个。
- `references/deadlock-history-query.md`：查「某天/时段是否死锁」的 XE 查询姿势（object_name 过滤、无 timestamp_utc、~117s 全量扫、ring_buffer 滚动）。
