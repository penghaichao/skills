/*==============================================================
  SQL Server Session Input Buffer 兜底查询

  当 DMV 无法可靠恢复当前/最近 SQL 时使用，尤其适合 sleeping Head Blocker。

  执行前设置 @SessionId。
  安全性：只读
==============================================================*/

DECLARE @SessionId SMALLINT = NULL;  -- TODO：填写 Head Blocker SPID

IF @SessionId IS NULL
BEGIN
    RAISERROR(N'请先设置 @SessionId。', 11, 1);
    RETURN;
END;

DBCC INPUTBUFFER(@SessionId) WITH NO_INFOMSGS;
