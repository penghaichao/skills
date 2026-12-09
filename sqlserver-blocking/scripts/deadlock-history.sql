/*==============================================================
  从 system_health Event File 读取 SQL Server Deadlock 历史

  优先使用 event_file，避免 ring_buffer 滚动覆盖导致漏报。
  兼容版本：SQL Server 2016+
  安全性：只读
==============================================================*/

SET NOCOUNT ON;

DECLARE @CurrentFile NVARCHAR(4000);
DECLARE @FilePattern NVARCHAR(4000);

-- 找到 system_health 当前 event_file
SELECT
    @CurrentFile =
        CAST(t.target_data AS XML).value(
            '(/EventFileTarget/File/@name)[1]',
            'nvarchar(4000)'
        )
FROM sys.dm_xe_session_targets AS t
INNER JOIN sys.dm_xe_sessions AS s
    ON s.address = t.event_session_address
WHERE s.name = N'system_health'
  AND t.target_name = N'event_file';

IF @CurrentFile IS NULL
BEGIN
    THROW 50001,
          'system_health event_file target not found.',
          1;
END;

-- 转成目录 + system_health*.xel，读取保留的全部滚动文件
SET @FilePattern =
    LEFT(
        @CurrentFile,
        LEN(@CurrentFile)
        - CHARINDEX('\', REVERSE(@CurrentFile))
        + 1
    )
    + N'system_health*.xel';

;WITH X AS
(
    SELECT
        CAST(event_data AS XML) AS event_xml,
        file_name,
        file_offset
    FROM sys.fn_xe_file_target_read_file(
        @FilePattern,
        NULL,
        NULL,
        NULL
    )
    WHERE object_name = N'xml_deadlock_report'
)
SELECT
    event_xml.value(
        '(event/@timestamp)[1]',
        'datetime2(3)'
    ) AS event_time_utc,

    event_xml.query(
        '(event/data[@name="xml_report"]/value/deadlock)[1]'
    ) AS deadlock_xml,

    file_name,
    file_offset
FROM X
ORDER BY event_time_utc DESC;