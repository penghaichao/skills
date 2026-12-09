# 实测权限边界与错误原文（2026-09-28 会话）

账号：`<TEST_READONLY_LOGIN>` @ `<TEST_SQLSERVER_HOST>/tcmis_test`（经 sqlserver-http MCP，ODBC Driver 18）。

## 探针输出

| 探测 | 结果 |
|---|---|
| `HAS_PERMS_BY_NAME(NULL,NULL,'VIEW SERVER STATE')` | **0**（无此权限） |
| `IS_SRVROLEMEMBER('sysadmin')` | 0 |
| `sys.dm_exec_sessions` COUNT | 1（只有自己） |
| `sys.dm_exec_requests` COUNT | 1（只有自己） |
| `sys.dm_tran_locks` COUNT | 42000 拒绝 |
| `sys.dm_exec_connections` COUNT | 42000 拒绝 |
| `sys.dm_os_waiting_tasks` COUNT | 42000 拒绝 |
| `sys.sysprocesses` COUNT | 1（spid 76，blocked=0，只有自己） |
| `EXEC sp_who_lock` | 229 无 EXECUTE 权限 |

## 错误原文

**42000（DMV 权限不足，批量里的第 5/6 条 SELECT 会让整个批提前终止，前几条结果集仍会返回）**

```
[42000] [Microsoft][ODBC Driver 18 for SQL Server][SQL Server]
拒绝了对对象 'server' (数据库 'master')的 VIEW SERVER STATE 权限。 (300)
```

**229（存储过程无执行权）**

```
拒绝了对对象 'sp_who_lock' (数据库 'tcmis_test'，架构 'dbo')的 EXECUTE 权限。 (229)
```

**4060（改账号后出现：登录能认证，但打不开连接串指定库）**

```
无法打开登录所请求的数据库 "tcmis_test"。登录失败。 (4060) (SQLDriverConnect)
```

## 关键结论

1. `sys.dm_exec_sessions` / `sys.dm_exec_requests` **不报错、只静默收窄到当前会话自己**——这是最坑的地方：跑阻塞诊断脚本会得到「没有阻塞」的假阴性，而不是权限报错。**必须先跑权限探针**。
2. `sys.dm_tran_locks` / `sys.dm_exec_connections` / `sys.dm_os_waiting_tasks` 是**硬拒绝**（42000）。
3. 旧兼容视图 `sys.sysprocesses` 同样被收窄（不能当绕行通道）。
4. 改账号时 `DROP LOGIN`+`CREATE LOGIN` 会换 SID，导致库里 user 孤儿 → 登录 4060。修：`ALTER USER <u> WITH LOGIN = <l>`（或重建 user）。

## 授权最小集（只读、不违背「只诊断不修改」）

```sql
GRANT VIEW SERVER STATE TO <TEST_READONLY_LOGIN>;
-- 若只用 sp_who_lock 探针：
GRANT EXECUTE ON dbo.sp_who_lock TO <TEST_READONLY_LOGIN>;  -- 其内部大概率仍需 VIEW SERVER STATE
```
