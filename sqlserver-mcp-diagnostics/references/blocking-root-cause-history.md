# SQL Server 阻塞：历史峰值回溯与根因判定（Doris 快照表）

## 何时用

实时 `blocking-tree` 只抓到个位数阻塞、但用户说"当时有上百个阻塞"时，不要怀疑用户或自己的查询——**阻塞是秒级波动的**。实测 PROD_TCMIS_DB01 峰值 419 个被阻塞会话，4 分钟后实时快照只剩 8 个。

生产实例（PROD_TCMIS_DB01=<PROD_SQLSERVER_DB01_HOST> / PROD_TCMIS_DB02=<PROD_SQLSERVER_DB02_HOST>）有采集任务把阻塞图和会话快照落 Doris `prod_bi` 库，约每 3 分钟一次。用它们查历史峰值和根因。

**回答口径（用户明确要求）**：直接给「那个时间点」的三点——①真实阻塞数量、②原因、③谁造成阻塞。不要发散到长期趋势/逐月峰值分布；用户给这两张表就是为了锁定刚才那个时间点的真相。

## 两张表（doriscli 查）

- `prod_bi.ads_sqlserver_blocking_graph`：只记**阻塞链参与**会话。关键字段：`record_time, instance_name, session_id, blocking_session_id, root_blocking_session_id, blocking_depth, is_blocked, is_blocker, is_root_blocker, wait_type, wait_time_seconds, wait_resource, total_blocked_count, direct_blocked_count, statement_text, command_text`。
- `prod_bi.ods_sqlserver_session_monitor`：**全量会话**快照。关键字段：`record_time, instance_name, session_id, wait_type, wait_time_seconds, blocking_session_id, lock_mode, lock_count, locked_object_name, open_transaction_count, command_text, statement_text, database_name`。

实例名 `TCMIS-DB01` / `TCMIS-DB02`。查询：`doriscli --env prod sql "SELECT ... FROM prod_bi.<表> ..."`（doriscli 用法见 `doris-cli-diagnostics` skill）。

## 查峰值

```sql
SELECT record_time, COUNT(*) AS blocked_cnt
FROM prod_bi.ads_sqlserver_blocking_graph
WHERE instance_name='TCMIS-DB01' AND is_blocked=1
GROUP BY record_time ORDER BY blocked_cnt DESC LIMIT 20;
```

## 查根因（关键一步）

```sql
SELECT wait_type, COUNT(*) AS root_cnt, SUM(total_blocked_count) AS total_blocked
FROM prod_bi.ads_sqlserver_blocking_graph
WHERE instance_name='TCMIS-DB01' AND record_time='<峰值时刻>' AND is_root_blocker=1
GROUP BY wait_type ORDER BY total_blocked DESC;
```

## HADR_SYNC_COMMIT 根因签名

若根阻塞者 `wait_type` 全是 `HADR_SYNC_COMMIT` → 根因是 **Always On 可用性组同步提交延迟**（主副本提交事务要等辅助副本同步日志），**不是锁热点**。判定特征：

- 被阻塞会话等的锁**散布在多张业务表**，不是单一热点。
- 时间线：HADR 等待会话数与阻塞数**严格同升同降**（案例 0→100→216 vs 0→82→419）。
- 根节点 `lock_count` 常为 0（采集脚本抓不到 HADR 提交中会话的锁），但下游仍等它的锁——别被 lock_count=0 误导。
- 下一步定位 HADR 慢的根：查 `sys.dm_hadr_database_replica_states` 的 `log_send_queue_size` / `redo_queue_size` + 辅助副本负载。

次级/常态热点别当主因：`sys_getid` 取号表（`UPDATE sys_getid SET num=num+@1 WHERE id=@2`）在 HADR 恢复后仍在竞争，实时快照往往只抓到它，会误判为单一取号热点。

## wait_resource 的 hobt_id → 表名

`KEY: 5:<hobt_id>` 里的 hobt_id 全局唯一，用 SQL Server MCP 解析：

```sql
USE tcmis;
SELECT p.hobt_id, OBJECT_SCHEMA_NAME(p.object_id), OBJECT_NAME(p.object_id), p.index_id, i.name
FROM sys.partitions p JOIN sys.indexes i ON p.object_id=i.object_id AND p.index_id=i.index_id
WHERE p.hobt_id IN (...);
```

已知映射：`72057595587788800`=sys_getid、`72057595391836160`=pool_mjs_task（配送任务）、`72057595313127424`=rep_largescreendata（大屏）、`72057595299627008`=bike_point、`72057595334361088`=deli_pool。

## 案例 2026-10-10 11:51 DB01

419 个会话被阻塞（历史峰值）。43 个根节点全 `HADR_SYNC_COMMIT`，锁散布 pool_mjs_task(144)/sys_getid(77)/rep_largescreendata(45)/bike_point(10)/deli_pool。来源 `tcsoft_app`（.Net SqlClient，WEBSERVICE-14/17/18 集群）。11:48 HADR 同步变慢 → 11:51 峰值 → 11:54 恢复。生产阻塞是真实的（HADR 延迟），区别于 TEST 环境多为人为测试。
