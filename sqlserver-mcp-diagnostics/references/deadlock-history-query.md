# 死锁历史查询（system_health Extended Events）

查「某天/某时段是否发生死锁」的正解。普通阻塞（blocking）不落 XE（除非开了 blocked process threshold），这里只查死锁。

## 事件文件路径

```sql
SELECT CAST(t.target_data AS varchar(max)) AS target_data
FROM sys.dm_xe_session_targets t
JOIN sys.dm_xe_sessions s ON t.event_session_address = s.address
WHERE s.name = 'system_health' AND t.target_name = 'event_file';
-- 返回 <File name="D:\tcdata\MSSQL13...\Log\system_health_0_<filetime>.xel"/>
-- DB01 路径是 D:\DATA\...，DB02 是 D:\tcdata\...，各实例不同，务必先查。
```

## `fn_xe_file_target_read_file` 返回列

只有 `event_data`、`file_name`、`file_offset`、`object_name`。**没有 `timestamp_utc` 列**（用它报 207「列名无效」）。时间戳在 `event_data` XML 里，需 `CAST(event_data AS xml)` 解析。

## 查某天死锁（推荐：全量 + WHERE 时间过滤）

```sql
SELECT CONVERT(varchar(30), CAST(fd.event_data AS xml).value('(event/@timestamp)[1]','datetime2'),120) AS t_utc,
       CAST(fd.event_data AS xml).value('(event/data/value/deadlock/victim-list/victimProcess/@id)[1]','varchar(30)') AS victim
FROM sys.fn_xe_file_target_read_file(N'D:\...\Log\system_health_0_*.xel', NULL, NULL, NULL) fd
WHERE fd.object_name = 'xml_deadlock_report'
  AND CAST(fd.event_data AS xml).value('(event/@timestamp)[1]','datetime2') >= '<UTC 起点>'
  AND CAST(fd.event_data AS xml).value('(event/@timestamp)[1]','datetime2') < '<UTC 终点>'
ORDER BY t_utc DESC;
```

- `object_name` 是列，用它过滤比逐 event CAST XML 再取 `@name` 快得多。
- 时间戳是 **UTC**；北京某天 00:00–24:00 = UTC 前一天 16:00 – 当天 16:00。
- 全量扫 `*.xel` 实测 ~117s，逼近 MCP 120s 上限，**必须 `timeout=120`**；单文件读仅 ~1.3s；带时间过滤的 WHERE 查询 ~27s。
- 返回 0 行 = 该时段无死锁（死锁是 XE 唯一默认落盘的类型，可信）。

## 参与进程 spid/host/SQL

```sql
SELECT CONVERT(varchar(30), dl.dl.value('(event/@timestamp)[1]','datetime2'),120) AS t_utc,
       p.p.value('@spid','int') AS spid, p.p.value('@hostname','varchar(40)') AS host,
       p.p.value('@loginname','varchar(40)') AS login,
       LEFT(p.p.value('(executionStack/frame)[1]','varchar(400)'),180) AS sql_text
FROM (SELECT CAST(event_data AS xml) AS dl FROM sys.fn_xe_file_target_read_file(N'...\system_health_0_<file>.xel',NULL,NULL,NULL)) dl
CROSS APPLY dl.dl.nodes('event/data/value/deadlock/process-list/process') p(p)
WHERE dl.dl.value('(event/@name)[1]','varchar(100)')='xml_deadlock_report';
```

- `executionStack/frame` 常是 `unknown`（死锁时 SQL 文本未捕获），别指望一定能拿到 SQL；spid/host/login 已够定位到应用侧。
- 多个 spid 反复出现在不同死锁里 = 同一批应用事务反复互相锁死，是「死锁风暴」信号（曾见 1 小时内 50+ 死锁集中爆发）。

## 已知坑

- `initial_file_name` 必须与 `initial_offset` 成对（错 25719），且 `initial_offset=0` 无效（错 25722）——想「跳文件读」很麻烦，直接用全量 + WHERE 时间过滤更省事。
- `ring_buffer`（`target_name='ring_buffer'`）会被滚动覆盖，查历史死锁常 0 行，不代表没有，去 event_file。
- 只读账号（非 sysadmin）`xp_dirtree` 列目录静默返回 0 行；`sys.dm_os_enumerate_filesystem` 是 2017+，2016 没有——文件清单只能靠 event_file 的 target_data 或估 filetime。
