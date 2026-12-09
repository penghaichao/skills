/*==============================================================
  SQL Server 可疑 Blocker 事务详情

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

SELECT
    s.session_id,
    s.status AS session_status,
    s.open_transaction_count,
    s.login_name,
    s.host_name,
    c.client_net_address,
    c.connection_id,
    s.program_name,
    s.last_request_start_time,
    s.last_request_end_time,
    st.transaction_id,
    st.is_user_transaction,
    st.is_local,
    at.name AS transaction_name,
    at.transaction_begin_time,
    DATEDIFF(SECOND, at.transaction_begin_time, GETDATE()) AS transaction_age_seconds,
    at.transaction_type,
    at.transaction_state,
    dt.database_id,
    DB_NAME(dt.database_id) AS database_name,
    dt.database_transaction_begin_time,
    dt.database_transaction_log_record_count,
    dt.database_transaction_log_bytes_used,
    dt.database_transaction_log_bytes_reserved,
    dt.database_transaction_state,
    txt.text AS most_recent_batch_text
FROM sys.dm_exec_sessions s
LEFT JOIN sys.dm_exec_connections c
    ON s.session_id = c.session_id
LEFT JOIN sys.dm_tran_session_transactions st
    ON s.session_id = st.session_id
LEFT JOIN sys.dm_tran_active_transactions at
    ON st.transaction_id = at.transaction_id
LEFT JOIN sys.dm_tran_database_transactions dt
    ON st.transaction_id = dt.transaction_id
OUTER APPLY sys.dm_exec_sql_text(
    CASE WHEN c.most_recent_session_id = s.session_id
         THEN c.most_recent_sql_handle END
) txt
WHERE s.session_id = @SessionId
ORDER BY at.transaction_begin_time, dt.database_id;
