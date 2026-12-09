# Blocking 诊断规则

这些规则用于生产排障优先级判断，不应理解为不可改变的 SQL Server 定律。

## 一、证据优先级

实时诊断中，较强证据依次包括：

1. 某 Session 在当前阻塞拓扑中明确是 Head Blocker。
2. 多个 Session 直接或间接依赖它。
3. 下游主要等待类型为 `LCK_M_*`。
4. 等待持续存在，而不是几十或几百毫秒的瞬时竞争。
5. Head Blocker 有较老的未提交事务，尤其是 Session 已经 `sleeping`。
6. SQL、Host、Program、Login 能定位到具体业务动作或应用来源。

仅仅“是 Head Blocker”通常不足以直接宣布它是整个数据库卡顿的根因。至少再结合两项相互支持的证据。

## 二、等待时间经验阈值

当前环境可采用以下经验值作为排查优先级：

- `< 1 秒`：很多情况下属于普通锁竞争。
- `1 ~ 5 秒`：观察，结合并发量和业务上下文判断。
- `5 ~ 20 秒`：已经属于持续 Blocking，应开始调查。
- `> 20 秒`：当前环境中的高优先级 Blocking。
- `> 20 秒` 且同时阻塞多个 Session：强烈支持该 blocker 对当前事故有实质影响。

**20 秒是生产经验阈值，不是 SQL Server 对 Deadlock、故障或严重程度的官方定义。**

## 三、Sleeping Head Blocker

以下组合应列为最高优先级之一：

- Session 状态为 `sleeping`；
- 它是 Head Blocker；
- `open_transaction_count > 0`;
- 事务开始时间较早；
- 多个下游 Session 正在等待 `LCK_M_*`。

常见原因是应用开启事务并执行 DML 后，没有及时 COMMIT / ROLLBACK，就进入空闲状态，但锁仍然没有释放。
### 诊断要求

Sleeping Head Blocker 不要求存在 active request。

如果 Blocking Tree 明确指向某个 Session，
但该 Session 不存在于 `sys.dm_exec_requests`，
应继续从 Session、Transaction、Lock 和最近 SQL
四个维度恢复证据，而不是将其排除。

高置信度证据链为：

- 下游 Request 的 `blocking_session_id` 指向该 Session；
- 该 Session 仍存在于 `sys.dm_exec_sessions`；
- Session 为 `sleeping` 或无 active request；
- 存在未完成事务上下文；
- 事务仍处于活动状态；
- Session 仍持有 granted lock；
- 下游 Session 正在等待相同或冲突的锁资源。

如果以上证据能够闭环，可以确认该 Session
虽然没有 active request，但仍是当前 Sleeping Head Blocker。

注意：

`no active request` ≠ `no active transaction`
`session sleeping` ≠ `session harmless`
`not in dm_exec_requests` ≠ `not blocking`

## 四、Blocking 与 Deadlock 的区别

### Blocking

- Session A 等待 Session B 持有的资源；
- 可以持续数秒、数十秒甚至更久；
- 主要通过 `blocking_session_id`、`dm_os_waiting_tasks`、锁 DMV 等观察。

#### Blocking Tree 与 Lock Ownership 的区别

Blocking Tree 与 Lock Ownership Graph 不应视为完全等价。

`blocking_session_id` 用于描述当前 Request 的阻塞依赖关系；
`sys.dm_tran_locks` 用于验证具体锁资源上的 `GRANT` / `WAIT` 状态。

因此：

- **Intermediate Blocker** 是 Blocking Tree 中的拓扑角色；
- **Lock Owner** 是实际持有冲突 `GRANTED` lock 的 Session；
- 两者可能是同一个 Session，也可能不是。

不得仅因为某 Session 在 Blocking Tree 中阻塞下游 Session，
就断定它一定持有下游正在等待资源上的冲突锁。

复杂 Blocking 场景应同时验证：

1. Request Blocking Tree：谁的 `blocking_session_id` 指向谁；
2. Lock Ownership / Wait Relation：具体资源上谁是 `GRANT`，谁是 `WAIT`。

如果两者表现不同，应分别报告，不得强行将 Intermediate Blocker
描述为实际锁持有者。

例如：

A → B → {C, D}

可能出现：

- Blocking Tree 中 B 是 Intermediate Blocker；
- 但同一 KEY 资源上实际只有 A 持有 `X GRANT`；
- B、C、D 都可能处于 `WAIT` 状态。

此时应描述为：

“B 是 Request Blocking Tree 中的 Intermediate Blocker，
但实际冲突锁的 Owner 是 A。”

### Deadlock

- 两个或多个事务形成循环依赖；
- SQL Server Deadlock Monitor 通常会选择一个 victim 并打破循环；
- 应使用 `xml_deadlock_report`、错误 1205 或等价权威证据确认。

原 `sp_who_lock` 的核心逻辑是从 `sysprocesses.blocked` 中找 Blocking Root；它文案中的“死锁”不能单独证明真正 Deadlock。

## 五、负数 blocking_session_id

负数值不能当成普通 SPID 继续追踪。

可能出现的特殊值包括：

- `-2`：孤立的分布式事务持有资源；
- `-3`：延迟恢复事务持有资源；
- `-4 / -5`：与 latch owner 无法正常确定或跟踪有关。

遇到这类值，应单独报告，并切换到对应引擎层诊断，不能构建普通 Session Blocking Tree。

## 六、根因措辞

推荐：

> Session 88 是当前 Head Blocker，直接/间接阻塞 17 个 Session，下游最长锁等待为 43 秒。该 Session 已处于 sleeping，但仍有一个 4 分钟前开启的未提交事务。现有证据强烈支持 Session 88 是本次 Blocking 事故的主要原因。

不推荐：

> Session 88 肯定就是整个 SQL Server 变慢的原因。

除非同时有实例级证据证明 Blocking 是当前最主要的性能瓶颈。

## 七、历史诊断补充

历史 Blocking 的表字段语义和快照查询规则分别见：

- `historical-table-schema.md`
- `historical-snapshot-rules.md`

本文件不重复这些规则，只补充诊断结论要求：

- 历史 Root / Head 必须有真实 Blocking 结构证据，不能仅凭 `root_blocking_session_id` 有值判断；
- 历史状态只能描述 `record_time` 采集时刻的状态，不得写成当前仍然存在；
- Sleeping Head 的判断仍需结合 Root 身份、未提交事务和真实下游 Blocking，不能只看 `status = sleeping`；
- 历史快照未捕获 Blocking 时，只能说明“周期快照未捕获到”，不能表述为“确定没有发生”；
- 历史根因判断仍需结合影响范围、等待、事务、SQL 和来源等多项证据，不能仅凭单一字段下结论。

## 八、SQL 证据与根因归属

SQL 文本选择及降级规则见 `sql-text-resolution.md`。当前 Statement、当前 Batch、最近 Batch 和 Input Buffer 是不同层级的证据；即使准确恢复当前 Statement，也不代表它就是事务中最早取得冲突锁的语句。

Command/Batch 可用于定位关联业务表、操作及应用，但不得单独据此认定实际持锁语句；应结合事务、锁资源及阻塞链，分别描述已确认事实与可能原因。SQL 缺失不影响有充分拓扑证据的 Head 身份判断。

把“下游在等哪个资源”和“根会话为什么迟迟没释放锁”分开判断。即使多条链都在同一索引排队，也只能确认该索引是阻塞放大点；要归因到取锁语句或事务边界，还需对应的锁、事务轨迹或应用证据。只在单次快照看到根会话 `PAGEIOLATCH_SH`，即使当前请求已运行很久，也不能把请求耗时当成该等待的持续时长，更不能据此认定磁盘故障。
