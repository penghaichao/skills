/*==============================================================
  SQL Server 可疑 Blocker 锁详情

  执行前设置 @SessionId。
  兼容版本：SQL Server 2016+
  安全性：只读
==============================================================*/

DECLARE @SessionId SMALLINT = NULL;  -- TODO：填写 Head Blocker SPID

IF @SessionId IS NULL
BEGIN
    RAISERROR(N'请先将 @SessionId 设置为待分析的 Head Blocker SPID。', 11, 1);
    RETURN;
END;

;WITH lock_rows AS
(
    SELECT
        tl.request_session_id,
        tl.resource_type,
        tl.resource_subtype,
        tl.resource_database_id,
        tl.resource_associated_entity_id,
        tl.resource_description,
        tl.request_mode,
        tl.request_type,
        tl.request_status,
        tl.request_owner_type,
        tl.request_owner_id,
        tl.lock_owner_address
    FROM sys.dm_tran_locks tl
    WHERE tl.request_session_id = @SessionId
)
SELECT
    l.request_session_id AS session_id,
    DB_NAME(l.resource_database_id) AS database_name,
    l.resource_type,
    l.resource_subtype,
    l.request_mode,
    l.request_status,
    l.request_type,
    l.request_owner_type,
    l.request_owner_id,
    l.resource_description,
    l.resource_associated_entity_id,
    CASE
        WHEN l.resource_type = 'OBJECT'
            THEN OBJECT_SCHEMA_NAME(CONVERT(INT, l.resource_associated_entity_id), l.resource_database_id)
        ELSE OBJECT_SCHEMA_NAME(p.object_id, l.resource_database_id)
    END AS schema_name,
    CASE
        WHEN l.resource_type = 'OBJECT'
            THEN OBJECT_NAME(CONVERT(INT, l.resource_associated_entity_id), l.resource_database_id)
        ELSE OBJECT_NAME(p.object_id, l.resource_database_id)
    END AS object_name,
    p.index_id,
    i.name AS index_name,
    l.lock_owner_address
FROM lock_rows l
LEFT JOIN sys.partitions p
    ON l.resource_associated_entity_id = p.hobt_id
LEFT JOIN sys.indexes i
    ON p.object_id = i.object_id
   AND p.index_id = i.index_id
ORDER BY
    CASE l.request_status WHEN 'WAIT' THEN 0 ELSE 1 END,
    l.resource_database_id,
    l.resource_type,
    l.request_mode;

/* 当前被该 Session 阻塞的等待请求 */
SELECT
    r.session_id AS waiting_session_id,
    r.blocking_session_id,
    r.wait_type,
    r.wait_time AS wait_time_ms,
    CAST(r.wait_time / 1000.0 AS DECIMAL(18,2)) AS wait_seconds,
    r.wait_resource,
    DB_NAME(r.database_id) AS database_name,
    s.host_name,
    s.program_name,
    txt.text AS waiting_batch_text
FROM sys.dm_exec_requests r
LEFT JOIN sys.dm_exec_sessions s
    ON r.session_id = s.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) txt
WHERE r.blocking_session_id = @SessionId
ORDER BY r.wait_time DESC;
