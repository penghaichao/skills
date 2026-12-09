/*==============================================================
  SQL Server Head Blocker 定位器
  用途：
    - 找到 Blocking Chain 根节点
    - 评估直接和间接影响范围
    - 识别 sleeping 且仍有未提交事务的 Head Blocker

  兼容版本：SQL Server 2016+
  安全性：只读
==============================================================*/

SET NOCOUNT ON;

;WITH blocking_edges AS
(
    SELECT
        CAST(r.session_id AS SMALLINT)          AS waiting_session_id,
        CAST(r.blocking_session_id AS SMALLINT) AS blocking_session_id,
        CAST(r.wait_type AS NVARCHAR(60))       AS wait_type,
        CAST(r.wait_time AS BIGINT)             AS wait_time_ms,
        CAST(r.wait_resource AS NVARCHAR(256))  AS wait_resource
    FROM sys.dm_exec_requests r
    WHERE
        r.blocking_session_id > 0
        AND r.session_id <> @@SPID
),
head_blockers AS
(
    SELECT DISTINCT
        CAST(e.blocking_session_id AS SMALLINT) AS head_blocker_session_id
    FROM blocking_edges e
    WHERE NOT EXISTS
    (
        SELECT 1
        FROM blocking_edges p
        WHERE p.waiting_session_id = e.blocking_session_id
    )
),
descendants AS
(
    SELECT
        CAST(hb.head_blocker_session_id AS SMALLINT) AS head_blocker_session_id,
        CAST(e.waiting_session_id AS SMALLINT)       AS waiting_session_id,
        CAST(e.blocking_session_id AS SMALLINT)      AS blocking_session_id,
        CAST(1 AS INT)                               AS blocking_level,
        CAST(e.wait_type AS NVARCHAR(60))            AS wait_type,
        CAST(e.wait_time_ms AS BIGINT)               AS wait_time_ms,
        CAST(e.wait_resource AS NVARCHAR(256))       AS wait_resource,
        CAST(
            '>' + CAST(hb.head_blocker_session_id AS VARCHAR(11))
            + '>' + CAST(e.waiting_session_id AS VARCHAR(11)) + '>'
            AS VARCHAR(MAX)
        ) AS blocking_path
    FROM head_blockers hb
    INNER JOIN blocking_edges e
        ON hb.head_blocker_session_id = e.blocking_session_id

    UNION ALL

    SELECT
        CAST(d.head_blocker_session_id AS SMALLINT),
        CAST(e.waiting_session_id AS SMALLINT),
        CAST(e.blocking_session_id AS SMALLINT),
        CAST(d.blocking_level + 1 AS INT),
        CAST(e.wait_type AS NVARCHAR(60)),
        CAST(e.wait_time_ms AS BIGINT),
        CAST(e.wait_resource AS NVARCHAR(256)),
        CAST(d.blocking_path + CAST(e.waiting_session_id AS VARCHAR(11)) + '>' AS VARCHAR(MAX))
    FROM descendants d
    INNER JOIN blocking_edges e
        ON e.blocking_session_id = d.waiting_session_id
    WHERE CHARINDEX(
        '>' + CAST(e.waiting_session_id AS VARCHAR(11)) + '>',
        d.blocking_path
    ) = 0
),
impact AS
(
    SELECT
        head_blocker_session_id,
        COUNT(DISTINCT waiting_session_id) AS total_blocked_sessions,
        COUNT(DISTINCT CASE WHEN blocking_level = 1 THEN waiting_session_id END) AS directly_blocked_sessions,
        MAX(blocking_level) AS max_blocking_depth,
        MAX(wait_time_ms) AS max_downstream_wait_time_ms
    FROM descendants
    GROUP BY head_blocker_session_id
),
transaction_info AS
(
    SELECT
        st.session_id,
        MIN(at.transaction_begin_time) AS oldest_transaction_begin_time,
        COUNT(DISTINCT at.transaction_id) AS active_transaction_count
    FROM sys.dm_tran_session_transactions st
    INNER JOIN sys.dm_tran_active_transactions at
        ON st.transaction_id = at.transaction_id
    GROUP BY st.session_id
)
SELECT
    hb.head_blocker_session_id AS session_id,
    i.directly_blocked_sessions,
    i.total_blocked_sessions,
    i.max_blocking_depth,
    i.max_downstream_wait_time_ms,
    CAST(i.max_downstream_wait_time_ms / 1000.0 AS DECIMAL(18,2)) AS max_downstream_wait_seconds,
    s.status AS session_status,
    r.status AS request_status,
    r.request_id,
    c.connection_id,
    r.command,
    DB_NAME(r.database_id) AS database_name,
    COALESCE(s.open_transaction_count, 0) AS session_open_transaction_count,
    COALESCE(r.open_transaction_count, 0) AS request_open_transaction_count,
    ti.active_transaction_count,
    ti.oldest_transaction_begin_time,
    CASE
        WHEN ti.oldest_transaction_begin_time IS NOT NULL
        THEN DATEDIFF(SECOND, ti.oldest_transaction_begin_time, GETDATE())
    END AS transaction_age_seconds,
    r.cpu_time,
    r.logical_reads,
    r.reads,
    r.writes,
    CAST(r.total_elapsed_time / 1000.0 AS DECIMAL(18,2)) AS request_elapsed_seconds,
    s.login_name,
    s.host_name,
    c.client_net_address,
    s.program_name,
    s.login_time,
    s.last_request_start_time,
    s.last_request_end_time,
    /* 当前 Statement 只能使用当前 Request 的文本及对应字节偏移。 */
    CASE
        WHEN r.session_id IS NOT NULL
             AND request_txt.text IS NOT NULL
             AND r.statement_start_offset >= 0
             AND r.statement_start_offset % 2 = 0
             AND r.statement_start_offset < DATALENGTH(request_txt.text)
             AND (
                 r.statement_end_offset = -1
                 OR (
                     r.statement_end_offset >= r.statement_start_offset
                     AND r.statement_end_offset % 2 = 0
                     AND r.statement_end_offset <= DATALENGTH(request_txt.text)
                 )
             )
        THEN CONVERT(NVARCHAR(MAX), SUBSTRING(
            CONVERT(VARBINARY(MAX), request_txt.text),
            CONVERT(BIGINT, r.statement_start_offset) + 1,
            CASE
                WHEN r.statement_end_offset = -1
                     AND r.statement_start_offset >= 0
                     AND r.statement_start_offset < DATALENGTH(request_txt.text)
                    THEN DATALENGTH(request_txt.text) - r.statement_start_offset
                WHEN r.statement_end_offset >= r.statement_start_offset
                     AND r.statement_start_offset >= 0
                    THEN CONVERT(BIGINT, r.statement_end_offset) - r.statement_start_offset + 2
                ELSE 0
            END
        ))
        ELSE NULL
    END AS statement_text,
    /* 保留 batch_text 字段，明确区分当前与最近 Batch。 */
    CASE
        WHEN DATALENGTH(request_txt.text) > 0 THEN request_txt.text
        WHEN DATALENGTH(recent_txt.text) > 0 THEN recent_txt.text
        ELSE NULL
    END AS batch_text,
    CASE
        WHEN DATALENGTH(request_txt.text) > 0 THEN 'CURRENT_REQUEST_BATCH'
        WHEN DATALENGTH(recent_txt.text) > 0 THEN 'MOST_RECENT_BATCH'
        ELSE 'UNAVAILABLE'
    END AS batch_text_source,
    CASE
        WHEN s.status = 'sleeping'
            AND
            (
                ISNULL(s.open_transaction_count, 0) > 0
                OR ISNULL(ti.active_transaction_count, 0) > 0
            )
        THEN N'严重：sleeping Session 仍存在活动事务上下文'
        WHEN i.max_downstream_wait_time_ms >= 20000 AND i.total_blocked_sessions >= 5
            THEN N'严重：长时间 Blocking 且影响多个 Session'
        WHEN i.max_downstream_wait_time_ms >= 20000
            THEN N'高：Blocking 已持续超过 20 秒'
        WHEN i.max_downstream_wait_time_ms >= 5000
            THEN N'中：持续性 Blocking'
        ELSE N'低：短暂 Blocking'
    END AS blocking_risk
FROM head_blockers hb
INNER JOIN impact i
    ON hb.head_blocker_session_id = i.head_blocker_session_id
LEFT JOIN sys.dm_exec_sessions s
    ON hb.head_blocker_session_id = s.session_id
LEFT JOIN sys.dm_exec_requests r
    ON hb.head_blocker_session_id = r.session_id
LEFT JOIN sys.dm_exec_connections c
    ON hb.head_blocker_session_id = c.session_id
   AND (r.session_id IS NULL OR c.connection_id = r.connection_id)
LEFT JOIN transaction_info ti
    ON hb.head_blocker_session_id = ti.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) request_txt
OUTER APPLY sys.dm_exec_sql_text(
    CASE WHEN c.most_recent_session_id = hb.head_blocker_session_id
         THEN c.most_recent_sql_handle END
) recent_txt
ORDER BY
    i.total_blocked_sessions DESC,
    i.max_downstream_wait_time_ms DESC,
    i.max_blocking_depth DESC
OPTION (MAXRECURSION 100);
