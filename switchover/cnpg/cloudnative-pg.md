# CloudNativePG 手工 switchover 实验

pg_auto_failover ????? [pg_auto_failover ??](../pg_auto/pg-auto.md)?

Patroni 对应内容见 [Patroni 文档](../patroni/patroni.md)。

本实验对 `postgres-lab/pg-cluster` 进行计划内主实例切换。先阅读 [failover 实验](../../failover/cnpg/cloudnative-pg.md)第 1、2 节，确认独立测试环境、集群健康、插件已安装，并打开状态和日志观察窗口。按照[持续读写模拟程序](../../test-tool/cnpg/README.md)启动客户端并确认连续读写成功，以便观察切换时的中断和恢复。切换会中断连接；确认测试数据和恢复方案可用。
## 1. 观察当前状态

先按 [插件安装说明](../../kubectl-plugin/cnpg/cloudnative-pg.md)安装 `kubectl cnpg`，然后检查集群、实例角色和读写服务的当前状态：

```bash
kubectl config current-context
kubectl cnpg status pg-cluster -n postgres-lab
kubectl get cluster pg-cluster -n postgres-lab
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -L cnpg.io/instanceRole -o wide
kubectl get endpoints pg-cluster-rw -n postgres-lab -o wide
```

确认三个实例 Ready、一个 primary 和两个健康副本，记录当前主实例及 `rw` 后端。按 failover 实验第 1、2 节检查复制并打开观察窗口，状态异常时先排查。

## 2. 手工 switchover

重新检查第 1 节状态和复制，选择一个 Ready、`streaming` 的副本，替换下面的 `pg-cluster-2`（不能是当前主）。

```bash
kubectl cnpg promote pg-cluster pg-cluster-2 -n postgres-lab
```

观察 failover 文档第 2 节的状态和日志；命令接受请求不代表切换已经完成。使用下面的命令验证：`currentPrimary` 最终是所选副本，`rw` endpoints 指向它，SQL 返回 `f`，原主重新加入为副本。记录切换期间连接中断及恢复时间。不要直接运行 `pg_ctl promote`，以免绕过 Operator 的协调。


```bash
kubectl cnpg status pg-cluster -n postgres-lab
kubectl get cluster pg-cluster -n postgres-lab -o yaml
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -L cnpg.io/instanceRole -o wide
kubectl get endpoints pg-cluster-rw -n postgres-lab -o wide
PRIMARY=$(kubectl get cluster pg-cluster -n postgres-lab -o jsonpath='{.status.currentPrimary}')
kubectl exec -n postgres-lab "$PRIMARY" -c postgres -- psql -U postgres -d postgres -c 'SELECT pg_is_in_recovery();'
```

查看 Operator 和目标实例日志：

```bash
kubectl logs -n cnpg-system deployment/cnpg-controller-manager --all-containers=true --timestamps --tail=200
kubectl logs -n postgres-lab pg-cluster-2 -c postgres --timestamps --tail=200
kubectl describe cluster pg-cluster -n postgres-lab
```

将 Pod 名替换为实际目标。记录切换开始和完成时间、主实例变化和连接恢复时间。

## 3. 解读切换中的集群状态

一次切换到 `pg-cluster-1` 的实验中，`kubectl cnpg status pg-cluster -n postgres-lab` 返回了以下状态快照（节选）：

```text
Primary instance:        pg-cluster-1
Primary promotion time:  2026-12-13 15:00:32 +0000 UTC (2s)
Status:                  Switchover in progress Switching over to pg-cluster-1
Instances:               3
Ready instances:         2
Streaming Replication status
Not available yet

Name          Replication role      Status
pg-cluster-1  Primary               OK
pg-cluster-3  Standby (file based)  OK
pg-cluster-2  -                     InternalError
```

当时 `pg-cluster-1` 已被报告为主实例，但 `Switchover in progress` 和 `Ready instances: 2` 表明切换和实例恢复尚未完成。`pg-cluster-3` 当时显示为 `Standby (file based)`，流复制状态尚不可用；这份快照不能证明流复制已经恢复。目标主实例以实际执行的切换命令和现场状态为准。

对 `pg-cluster-2`，完整输出还包含：

```text
failed to get status by proxying to the pod, you might lack permissions to get pods/proxy
... /controller/run/.s.PGSQL.5432 ... connect: no such file or directory
```

插件未能获取该实例的数据库状态，具体错误显示当时 PostgreSQL 的 Unix socket 不存在。实例停止或启动时可能短暂出现这种情况，但也可能有其他原因。`pods/proxy` 权限不足是插件提示的可能原因之一；不能只凭通用提示认定权限不足。若状态持续不恢复，检查该 Pod 的状态、事件、日志和权限：

```bash
kubectl get pod pg-cluster-2 -n postgres-lab -o wide
kubectl describe pod pg-cluster-2 -n postgres-lab
kubectl logs pg-cluster-2 -n postgres-lab -c postgres --timestamps --tail=200
kubectl auth can-i get pods/proxy -n postgres-lab
```

将 Pod 名换成实际报错实例；容器重启过时，可给日志命令加 `--previous` 查看上一次容器日志。最终仍需确认所选目标成为主库、`rw` 后端指向它、三个实例 Ready 且副本流复制恢复。

### 为什么切换时读写会中断

PostgreSQL 集群同一时刻只有一个可写主实例。计划内切换需要让旧主停止承担写入，再提升目标副本，并等待 `pg-cluster-rw` 的可用后端更新及新主接受连接。这些步骤需要时间，期间应用可能遇到连接关闭、拒绝或短暂无可用后端，因此通过 `rw` 的读写会暂时失败。Service 的 ClusterIP 保持不变，并不表示后端始终可以接收连接；已有连接也需要应用重新建立。


## 4. 解读持续读写日志

本次实验中，[持续读写程序](../../test-tool/cnpg/README.md)通过 `rw` 写入，并分别通过 `rw`、`ro`、`r` 读取。下面的时间均为 UTC，是日志中的采样结果。

### 切换时间线

**写入（`rw`）**

| 时间 | 日志显示的情况 |
| --- | --- |
| 15:41:05.652 | 成功写入 `seq=42`。 |
| 15:41:06.809 | 写入 `seq=43` 首次失败；程序保持编号并继续重试。 |
| 15:41:18.415 | 一次 `seq=43` 写入连接超时。 |
| 15:41:19.608 | 重试 `seq=43` 成功。 |

**读取（`rw`、`ro`、`r`）**

三个 Service 的读取目标不同：`rw` 指向当前主实例；`r` 可以指向主实例或可用副本；`ro` 通常只指向可用副本，适合将读取负载从主实例分流。`r` 和 `ro` 都可能读到有复制延迟的数据；需要立即读到主库最新提交的数据时，应使用 `rw`。`r`、`ro` 是路由入口，不代替数据库账号的只读权限控制。

| 时间 | 日志显示的情况 |
| --- | --- |
| 15:41:06.288 | `rw` 读取首次失败，提示数据库正在关闭。 |
| 15:41:13.559 | `ro` 成功读取后端 `10.0.140.121`，但该实例返回 `in_recovery=f`。 |
| 15:41:17.237 | `rw` 读取恢复，连接到 `10.0.140.121`。 |
| 15:41:20.511 | `ro` 读取成功，看到 `seq=43`。 |

所提供的日志中，`r` 的读取采样均成功，切换期间能够看到已确认的 `seq=42`。切换时实例角色和 Service 后端更新存在时间差；本次 `ro` 有一次连接到了已不处于恢复状态的实例，详见下方后端角色分析。

### 读写是否中断

`rw` 的读和写都出现失败。首次读取失败到首次恢复成功约 **10.95 秒**；首次写入失败到首次恢复成功约 **12.80 秒**。读取先恢复，但一次正在进行的写入连接稍后仍然超时，因此不能把首次读成功当作所有写入已经恢复的证据。

`r` 和 `ro` 在这段日志中的每次读取采样都成功。但程序并非持续不断地发起查询，采样之间仍可能存在未观察到的中断；这一结果也不能证明每个副本始终可读。以上时间受采样间隔、连接和查询耗时影响，并非精确的服务中断时长。

### 已确认的写入是否可见

切换期间，写入程序最后确认的编号为 42。`r` 和 `ro` 的成功采样都显示 `ack_seq=42`、`latest_seq=42` 和 `ack_check=visible`，说明它们在各自查询的快照中看到了第 42 条。写入恢复后，`ro` 的采样也看到了第 43 条。

所提供的成功读取均显示 `contiguous=yes` 和 `monotonic=ok`：当前运行中可见的编号没有内部缺口，同一读循环看到的最大编号也没有倒退。这些只是采样检查，不能证明所有事务、所有时间点或业务数据的一致性。

15:41:19.630 的 `rw` 日志中，`ack_seq=42`、`latest_seq=43`、`seq_lag=-1`。读循环在查询开始前采样到确认编号 42；查询执行时，新写入的 43 已经可见。因此负值反映两个循环并发执行时的采样时间差，不是负复制延迟。

### 后端角色为何发生变化

切换前，`rw` 的成功读取连接到 `10.0.77.26`；恢复后的 `rw` 连接到 `10.0.140.121`。后者在 15:41:03 的 `r` 读取中返回 `in_recovery=t`，到 15:41:13 的 `ro` 读取时返回 `f`，随后成为 `rw` 的后端。这与该实例被提升、Service 后端更新存在时间差的过程相符，但日志无法确定控制器更新的确切时序。

这次 `ro` 确实读到了不处于恢复状态的实例。Service 路由不能替代数据库权限控制；如果账号必须严格只读，应限制其数据库写权限。

### 怎样理解时间指标

15:41:19.423 的 `ro` 日志显示 `latest_age_ms=13758`。当时它看到的最新记录仍是 42，而写入 43 尚未恢复成功；这个值包含没有新写入的等待时间，不能直接作为复制延迟。

`latency_ms` 是客户端启动 `psql` 到取得结果的耗时，包含进程启动、连接、认证和查询。恢复后的首次 `rw` 读取记录为 70 ms，但这不是纯 SQL 执行时间。`latest_age_ms` 还会受到节点时钟偏差影响。

下次实验可另开终端观察 endpoints 和 Pod 角色，将后端 IP 与日志对照：

```bash
kubectl get endpoints pg-cluster-rw pg-cluster-ro pg-cluster-r -n postgres-lab -w
```

```bash
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -L cnpg.io/instanceRole -o wide -w
```


## 5. 减少切换对写入的影响

在本实验的单主架构中，旧主停止写入到新主可用之间会有写入暂停，无法保证 PostgreSQL 在整个切换过程中连续处理写请求。可以通过以下方式改善应用体验：

- **自动重连和重试**：应用通过 `pg-cluster-rw` 重新建立连接，设置合理的重试间隔、超时和重试上限。本实验程序在失败时重试同一个编号。实际应用应使用业务唯一 ID 等机制防止重复写入：提交时连接断开，客户端可能无法判断事务是否已经提交；重试需要按事务和业务逻辑设计。
- **暂存写请求**：在应用层或持久化消息队列中保存请求，待数据库恢复后再写入。上游可以继续提交请求，但“已进入队列”不等于“已写入 PostgreSQL”；需处理队列持久性、重复消费及积压。
- **使用连接池**：CloudNativePG 可使用 PgBouncer。计划切换时，可以评估手动暂停连接池、切换后恢复，让部分请求等待，而不是立即失败。暂停仍会影响响应时间；客户端超时、正在执行的事务和连接池配置都会影响结果，不能保证所有请求无感知。具体行为和配置见 [CloudNativePG 1.24 连接池文档](https://cloudnative-pg.io/documentation/1.24/connection_pooling/)。

可保留本次直接连接 `rw` 的结果作为基线，再单独测试应用重试或连接池方案，比较失败次数、请求等待时间、恢复时间和最终数据。不要把这次观测的约 10 秒当作切换耗时保证。

