/*==============================================================
  SQL Server Blocking 快速摘要
  用途：
    快速查看当前被阻塞请求、锁等待，以及特殊的负数 blocking_session_id。

  兼容版本：SQL Server 2016+
  安全性：只读
==============================================================*/

SET NOCOUNT ON;

SELECT
    GETDATE() AS snapshot_time,
    COUNT(*) AS blocked_request_count,
    COUNT(DISTINCT CASE WHEN r.blocking_session_id > 0 THEN r.blocking_session_id END) AS positive_blocker_count,
    MAX(CASE WHEN r.blocking_session_id > 0 THEN r.wait_time ELSE 0 END) AS max_positive_block_wait_ms,
    SUM(CASE WHEN r.wait_type LIKE 'LCK[_]M[_]%' THEN 1 ELSE 0 END) AS lock_wait_request_count,
    SUM(CASE WHEN r.blocking_session_id < 0 THEN 1 ELSE 0 END) AS special_blocker_request_count
FROM sys.dm_exec_requests r
WHERE r.blocking_session_id <> 0;

SELECT
    r.session_id,
    r.status,
    r.blocking_session_id,
    r.wait_type,
    r.wait_time AS wait_time_ms,
    CAST(r.wait_time / 1000.0 AS DECIMAL(18,2)) AS wait_seconds,
    r.wait_resource,
    DB_NAME(r.database_id) AS database_name,
    s.login_name,
    s.host_name,
    c.client_net_address,
    s.program_name,
    txt.text AS batch_text
FROM sys.dm_exec_requests r
LEFT JOIN sys.dm_exec_sessions s
    ON r.session_id = s.session_id
LEFT JOIN sys.dm_exec_connections c
    ON r.session_id = c.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) txt
WHERE r.blocking_session_id <> 0
ORDER BY r.wait_time DESC;

/*
可能出现特殊 blocking_session_id，例如：
  -2 = 孤立的分布式事务持有资源
  -3 = 延迟恢复事务持有资源
  -4/-5 = latch owner 无法按常规方式确定或跟踪
不要把这些值当作普通 SPID。
*/
SELECT
    r.session_id,
    r.blocking_session_id,
    r.wait_type,
    r.wait_time AS wait_time_ms,
    r.wait_resource,
    DB_NAME(r.database_id) AS database_name
FROM sys.dm_exec_requests r
WHERE r.blocking_session_id < 0
ORDER BY r.wait_time DESC;
