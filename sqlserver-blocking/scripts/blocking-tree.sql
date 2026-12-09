/*==============================================================
  SQL Server Blocking Tree（轻量拓扑版）

  用途：
    1. 重建当前完整 Blocking Tree
    2. 自动识别多个 Head Blocker
    3. 区分 HEAD / INTERMEDIATE / LEAF
    4. 支持多层 Blocking
    5. 保留等待时间和等待资源
    6. 不读取所有下游 Session 的 SQL / Batch / IO / 来源详情

  设计原则：
    全量计算拓扑，轻量返回；
    Head Blocker 再由 head-blocker.sql 深入分析。

  兼容版本：SQL Server 2016+
  安全性：只读
==============================================================*/

SET NOCOUNT ON;

;WITH blocking_edges AS
(
    SELECT
        CAST(r.session_id AS SMALLINT)
            AS waiting_session_id,

        CAST(r.blocking_session_id AS SMALLINT)
            AS blocking_session_id,

        CAST(r.wait_type AS NVARCHAR(60))
            AS wait_type,

        CAST(r.wait_time AS BIGINT)
            AS wait_time_ms,

        CAST(r.wait_resource AS NVARCHAR(256))
            AS wait_resource

    FROM sys.dm_exec_requests AS r

    WHERE
        r.blocking_session_id > 0
        AND r.session_id <> @@SPID
),

head_blockers AS
(
    SELECT DISTINCT
        CAST(e.blocking_session_id AS SMALLINT)
            AS head_blocker_session_id

    FROM blocking_edges AS e

    WHERE NOT EXISTS
    (
        SELECT 1
        FROM blocking_edges AS parent_edge
        WHERE
            parent_edge.waiting_session_id
                = e.blocking_session_id
    )
),

blocking_tree AS
(
    /* Head */
    SELECT
        CAST(hb.head_blocker_session_id AS SMALLINT)
            AS head_blocker_session_id,

        CAST(hb.head_blocker_session_id AS SMALLINT)
            AS session_id,

        CAST(NULL AS SMALLINT)
            AS blocking_session_id,

        CAST(0 AS INT)
            AS blocking_level,

        CAST(
            '>'
            + CAST(hb.head_blocker_session_id AS VARCHAR(11))
            + '>'
            AS VARCHAR(MAX)
        ) AS blocking_path,

        CAST(NULL AS NVARCHAR(60))
            AS wait_type,

        CAST(NULL AS BIGINT)
            AS wait_time_ms,

        CAST(NULL AS NVARCHAR(256))
            AS wait_resource

    FROM head_blockers AS hb

    UNION ALL

    /* Descendants */
    SELECT
        CAST(bt.head_blocker_session_id AS SMALLINT),

        CAST(e.waiting_session_id AS SMALLINT),

        CAST(e.blocking_session_id AS SMALLINT),

        CAST(bt.blocking_level + 1 AS INT),

        CAST(
            bt.blocking_path
            + CAST(e.waiting_session_id AS VARCHAR(11))
            + '>'
            AS VARCHAR(MAX)
        ),

        CAST(e.wait_type AS NVARCHAR(60)),

        CAST(e.wait_time_ms AS BIGINT),

        CAST(e.wait_resource AS NVARCHAR(256))

    FROM blocking_tree AS bt

    INNER JOIN blocking_edges AS e
        ON e.blocking_session_id = bt.session_id

    WHERE CHARINDEX(
        '>'
        + CAST(e.waiting_session_id AS VARCHAR(11))
        + '>',
        bt.blocking_path
    ) = 0
),

child_counts AS
(
    SELECT
        blocking_session_id AS session_id,

        COUNT(DISTINCT waiting_session_id)
            AS direct_child_count

    FROM blocking_edges

    GROUP BY
        blocking_session_id
)

SELECT
    /* 属于哪一个 Head */
    bt.head_blocker_session_id,

    /* 当前深度 */
    bt.blocking_level,

    /* 节点角色 */
    CASE
        WHEN bt.blocking_level = 0
            THEN 'HEAD'

        WHEN ISNULL(cc.direct_child_count, 0) > 0
            THEN 'INTERMEDIATE'

        ELSE 'LEAF'
    END AS node_role,

    /* 可读树形显示 */
    REPLICATE('    ', bt.blocking_level)
        + CASE
            WHEN bt.blocking_level = 0
                THEN '[HEAD] '

            WHEN ISNULL(cc.direct_child_count, 0) > 0
                THEN '|-- [MID] '

            ELSE '|-- '
          END
        + CAST(bt.session_id AS VARCHAR(11))
        AS blocking_tree,

    bt.session_id,

    bt.blocking_session_id,

    ISNULL(
        cc.direct_child_count,
        0
    ) AS direct_child_count,

    /* Session / Request 状态 */
    s.status
        AS session_status,

    r.status
        AS request_status,

    r.command,

    DB_NAME(r.database_id)
        AS database_name,

    /* 等待信息：必须保留 */
    bt.wait_type,

    bt.wait_time_ms,

    CAST(
        bt.wait_time_ms / 1000.0
        AS DECIMAL(18,2)
    ) AS wait_seconds,

    bt.wait_resource,

    /* 完整路径 */
    bt.blocking_path

FROM blocking_tree AS bt

LEFT JOIN sys.dm_exec_sessions AS s
    ON bt.session_id = s.session_id

LEFT JOIN sys.dm_exec_requests AS r
    ON bt.session_id = r.session_id

LEFT JOIN child_counts AS cc
    ON bt.session_id = cc.session_id

ORDER BY
    bt.head_blocker_session_id,
    bt.blocking_path

OPTION (MAXRECURSION 100);