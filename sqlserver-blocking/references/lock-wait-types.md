# SQL Server 常见锁等待

只有在已经确认存在 Blocking 后，再使用本参考，不要看到单个 wait type 就直接判定根因。

- `LCK_M_S`：等待获取 Shared Lock（共享锁）。
- `LCK_M_U`：等待获取 Update Lock（更新锁）。
- `LCK_M_X`：等待获取 Exclusive Lock（排他锁）。
- `LCK_M_IS`：等待获取 Intent Shared Lock（意向共享锁）。
- `LCK_M_IU`：等待获取 Intent Update Lock（意向更新锁）。
- `LCK_M_IX`：等待获取 Intent Exclusive Lock（意向排他锁）。
- `LCK_M_SCH_S`：等待 Schema Stability Lock，可能与 DDL / Schema Modification 活动冲突。
- `LCK_M_SCH_M`：等待 Schema Modification Lock，冲突范围通常较广，可能造成明显影响。

解释锁等待时，应一起检查：

- `blocking_session_id`；
- `wait_resource`；
- Head Blocker 的事务年龄；
- blocker 当前持有的 granted locks；
- blocker SQL；
- Host / Program / Login 等应用来源。

**正在等待锁的 SQL 很多时候只是“受害者”，真正需要追的是最上游 Head Blocker。**
