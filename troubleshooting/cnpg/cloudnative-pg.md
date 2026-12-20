# CloudNativePG 集群健康检查与故障排查

pg_auto_failover ????? [pg_auto_failover ??](../pg_auto/pg-auto.md)?

时间线分歧及除重建外的恢复选择见[时间线分歧专题](timeline-divergence.md)。

Patroni 对应内容见 [Patroni 文档](../patroni/patroni.md)。

以下以 PostgreSQL 17、CloudNativePG 1.24 的三实例集群为例；最近一次快照中 `pg-cluster-3` 是主库，`pg-cluster-1` NotReady，`pg-cluster-4` 未恢复流复制。角色和编号会变化，操作前重新核对；命令在 Bash 中运行。

## 当前问题和处理顺序

先确认当前主库稳定并处理 `pg-cluster-1` 的 NotReady，再处理 `pg-cluster-4` 的时间线分歧，最后验证三个实例和应用读写。`Standby (file based)` 表示快照中未显示流复制；`async` 是复制的同步状态，不能单凭缺少 `async` 判定原因。

### `pg-cluster-1` NotReady

此前 Pod 显示 `Running` 但 `Ready: False`，并标记为 `replica`；事件记录 liveness 和 readiness 探针超时、liveness 失败后重启。容器运行和副本标签不证明数据库已就绪或复制正常；累计重启次数也不能全部归因于本次故障。

```bash
kubectl describe pod -n postgres-lab pg-cluster-1
```

```bash
kubectl logs -n postgres-lab pg-cluster-1 -c postgres --tail=200 --timestamps
```

```bash
kubectl logs -n postgres-lab pg-cluster-1 -c postgres --previous --tail=200 --timestamps
```

最后一条查看上一轮容器日志，仅在容器重启过且日志仍存在时有效。此前插件返回数据库正在关闭，错误提示中的可能权限问题不是已确认的原因。根据日志检查关闭、恢复和连接状态；若此前注入过网络延迟，按[故障切换实验清理步骤](../../failover/cnpg/cloudnative-pg.md)核对原 Pod UID 和规则后清理。调试容器运行不证明规则存在，退出容器也不会自动清除规则。确认副本 Ready 并恢复流复制；若持续异常，检查 Operator 日志和事件。

### `pg-cluster-4` 时间线分歧

此前日志反复出现：

```text
End of WAL reached on timeline 9 at 0/34000640.
new timeline 10 forked off current database system timeline 9 before current recovery point 0/34000678
waiting for WAL to become available at 0/34000690
```

副本已在时间线 9 恢复到 `0/34000678`，超过时间线 10 的分叉点，接收器反复到达旧时间线末端。如果最新日志仍持续出现，单纯等待通常无法使其直接跟随新时间线。日志中的 `terminating walreceiver process due to administrator command` 不能单凭字面认定有人手动操作；这些日志也不能证明已提交事务是否丢失。下文提供检查和重建步骤。

**当前两个副本均未确认正常时，不要直接重建实例 4。** 先恢复并确认实例 1 稳定流复制，确认主库是权威数据源、备份可恢复，并评估旧时间线上是否存在需要保留的数据。若无法恢复实例 1，先评估只剩主库时的风险和数据恢复方案。

## 如何判断集群健康

健康需要结合多次采样、应用实际访问和备份验证，不能只看 `healthy` 或 Pod Ready。对于此示例的三实例集群，可以检查：

1. **实例和主库**：期望 3 个实例 Ready，只有一个主库；主库没有反复重启，`pg-cluster-rw` 的就绪 endpoint 指向当前主库。
2. **复制**：两个副本均出现在流复制表，状态为 `streaming`，重放位置持续接近主库且差距不持续扩大。负载下短暂差距正常；容许延迟取决于业务要求。异步复制即使显示零延迟也不保证故障时零数据丢失。
3. **服务**：通过业务探针或适合环境的读写测试，确认写入和各读服务持续成功。
4. **资源和恢复**：Pod 没有持续重启，节点和 PVC 状态正常且有足够容量；备份和 WAL 归档按目标正常运行，并定期通过恢复演练验证。未配置持续备份时，需要确认其他备份及其可恢复范围。

```bash
kubectl cnpg status pg-cluster -n postgres-lab
kubectl get cluster pg-cluster -n postgres-lab
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -o wide
kubectl get endpoints pg-cluster-rw -n postgres-lab -o wide
kubectl get pvc -n postgres-lab -l cnpg.io/cluster=pg-cluster
kubectl get events -n postgres-lab --sort-by=.metadata.creationTimestamp
```

将 endpoint IP 与 Pod IP 比较；若短暂不一致，重复检查，若持续不一致则查看 Service、EndpointSlice、Pod readiness 和 Operator 日志。PVC `Bound` 只说明卷已绑定，不代表磁盘空间充足；空间和存储健康还需结合监控及存储系统检查。

## 状态输出示例与解读

以下是一个状态快照（实际角色和 LSN 会变化）：

```text
Cluster Summary
Name                 postgres-lab/pg-cluster
System ID:           7715955281604931602
PostgreSQL Image:    ghcr.io/cloudnative-pg/postgresql:17.5
Primary instance:    pg-cluster-1
Primary start time:  2026-12-19 03:12:14 +0000 UTC (uptime 39h19m44s)
Status:              Cluster in healthy state
Instances:           3
Ready instances:     3
Size:                742M
Current Write LSN:   0/2E000000 (Timeline: 9 - WAL File: 00000009000000000000002E)

Continuous Backup status
Not configured

Streaming Replication status
Replication Slots Enabled
Name          Sent LSN    Write LSN   Flush LSN   Replay LSN  Write Lag  Flush Lag  Replay Lag  State      Sync State  Sync Priority  Replication Slot
pg-cluster-3  0/2E000000  0/2E000000  0/2E000000  0/2E000000  00:00:00   00:00:00  00:00:00    streaming  async       0              active

Instances status
Name          Current LSN  Replication role      Status  QoS         Manager Version  Node
pg-cluster-1  0/2E000000   Primary               OK      BestEffort  1.24.4           slave3
pg-cluster-3  0/2E000000   Standby (async)       OK      BestEffort  1.24.4           slave
pg-cluster-2  0/2D000000   Standby (file based)  OK      BestEffort  1.24.4           slave2
```

- **集群概况**：`pg-cluster-1` 是当前主库，运行在 `slave3`；3 个实例均 Ready，Operator 报告集群健康。`System ID` 标识 PostgreSQL 数据库集群，镜像为 PostgreSQL 17.5，主库启动时间为 UTC；`Size` 是报告的集群大小。`Timeline: 9` 是当前 WAL 时间线编号，不能单凭它判断最近是否发生切换。
- **备份**：`Continuous Backup status: Not configured` 表示未配置持续备份；它不证明不存在其他方式创建的备份，也不能证明具备时间点恢复能力。
- **流复制**：表格来自主库的复制连接信息，此时只有 `pg-cluster-3` 出现在表中。`Sent`、`Write`、`Flush`、`Replay` 分别表示主库发送、备库写入、刷盘和重放的位置；四者均为 `0/2E000000`，报告的延迟均为零，表示该次采样中它已追上显示的主库位置。`streaming` 表示正在流复制，`async` 和优先级 0 表示它不是同步备库；`active` 表示该复制槽正在使用。启用复制槽不等于配置了备份，也不能消除异步复制的数据丢失风险。
- **实例状态**：`pg-cluster-2` 虽然 `OK` 且 Ready，却显示 `Standby (file based)`，并未出现在主库的流复制连接表中；这表示该快照未看到它通过流复制连接主库，可能正在从可用 WAL 文件恢复或等待 WAL，具体原因需查看日志和接收状态，不能据此断言归档已配置或复制已正常。其已重放 LSN 为 `0/2D000000`，比显示的主库位置落后 `0x1000000`，即 16 MiB 的 WAL 地址空间；这不是落后时间，也不一定是需要传输的数据量。不同字段采样时间不同，比较只能作为快照参考。
- **其他字段**：`BestEffort` 是 Kubernetes Pod QoS 类别；`Manager Version` 是实例管理器版本，不是 PostgreSQL 版本。`Node` 是 Pod 所在 Kubernetes 节点。

## 检查未流复制的副本

因此，虽然集群报告健康，**此快照中只有一个副本处于流复制状态**；另一个副本的复制状态和落后原因需要进一步确认。先持续观察，并检查 `pg-cluster-2`：

1. **持续观察集群状态**：每 5 秒刷新一次状态，比较副本角色、流复制连接和 LSN 的变化；按 `Ctrl+C` 退出。该命令会持续占用当前终端，后续命令可在另一个终端执行。

   ```bash
   watch -n 5 'kubectl cnpg status pg-cluster -n postgres-lab'
   ```

   观察 `pg-cluster-2` 是否重新出现在流复制表中，以及其重放 LSN 是否向主库位置靠近。一次采样不能说明趋势；`watch` 需要在运行命令的环境中已安装。

2. **查看副本日志**：读取 `pg-cluster-2` 的 `postgres` 容器最近 200 行日志，并显示时间戳。

   ```bash
   kubectl logs -n postgres-lab pg-cluster-2 -c postgres --tail=200 --timestamps
   ```

   结合时间查找 WAL 恢复、连接、认证或存储相关信息。如果容器发生过重启，可在命令末尾增加 `--previous` 查看上一次容器的日志；具体原因应以日志内容为准。

3. **检查恢复状态和 WAL 位置**：在副本中查询 PostgreSQL 是否处于恢复模式，以及最近收到和重放的 WAL 位置。

   ```bash
   kubectl exec -n postgres-lab pg-cluster-2 -c postgres -- psql -U postgres -d postgres -c 'SELECT pg_is_in_recovery(), pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn();'
   ```

   `pg_is_in_recovery()` 为 `t` 表示该实例处于恢复模式；`pg_last_wal_receive_lsn()` 是流复制接收并同步到磁盘的最近位置，`pg_last_wal_replay_lsn()` 是已重放的位置。重复查询可观察重放是否前进；接收位置为 `NULL` 不应单独作为故障结论，也不能用它判断从文件恢复的 WAL 进度。

4. **检查 WAL receiver**：查看当前副本的 WAL 接收进程及其位置。

   ```bash
   kubectl exec -n postgres-lab pg-cluster-2 -c postgres -- psql -U postgres -d postgres -c 'SELECT status, receive_start_lsn, written_lsn, flushed_lsn, latest_end_lsn FROM pg_stat_wal_receiver;'
   ```

   `status` 是接收进程状态；`receive_start_lsn` 是当前连接开始流复制的位置，`written_lsn` 和 `flushed_lsn` 分别是已写入和已刷盘的位置，`latest_end_lsn` 是接收器报告的 WAL 末端位置。查询无行表示查询时没有运行中的 WAL receiver，需要结合日志和后续采样判断原因。

结合持续观察与日志确定原因，不要仅凭一次快照手动提升实例或删除数据。

参考 [CloudNativePG 1.24 插件状态说明](https://cloudnative-pg.io/documentation/1.24/kubectl-plugin/)。

## 副本未流复制时如何修复

### 处理 `pg-cluster-4` 显示 `Standby (file based)`

例如，故障转移后状态显示：

```text
pg-cluster-4  0/34000678  Standby (file based)  OK  BestEffort  1.24.4  slave2
```

这表示采样时实例作为副本运行，但插件没有将它显示为流复制副本；`OK` 不保证它已经连接新主库或追上主库。故障转移期间可能暂时出现这一状态，也可能持续等待 WAL 或遇到连接、时间线等问题。不要仅凭这一行重建副本；以下命令中的实例名按实际状态调整。

1. **持续观察切换和复制**。按 `Ctrl+C` 退出；后续命令在另一个终端运行。

   ```bash
   watch -n 5 'kubectl cnpg status pg-cluster -n postgres-lab'
   ```

   确认主库和集群 phase 是否稳定，观察 `pg-cluster-4` 是否出现在流复制表，以及已重放 LSN 是否前进。实例状态来自不同时间的采样；不同时间线上的 LSN 不应直接相减判断复制差距。

2. **检查接收器**。查询时返回零行，表示当时没有运行中的 WAL receiver；有行时查看 `status` 和接收位置是否随时间变化。

   ```bash
   kubectl exec -n postgres-lab pg-cluster-4 -c postgres -- psql -U postgres -d postgres -c 'SELECT status, receive_start_lsn, written_lsn, flushed_lsn, latest_end_lsn FROM pg_stat_wal_receiver;'
   ```

3. **检查恢复位置**。`t` 表示实例在恢复模式；重复查询并结合业务写入判断重放是否前进。没有新 WAL 时位置不变不一定是故障；接收位置也不能证明接收器当前正在运行。

   ```bash
   kubectl exec -n postgres-lab pg-cluster-4 -c postgres -- psql -U postgres -d postgres -c 'SELECT pg_is_in_recovery(), pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn();'
   ```

4. **查看日志和事件**。如果容器重启过，可给日志命令加 `--previous`；结合时间判断错误是否持续出现。

   ```bash
   kubectl logs -n postgres-lab pg-cluster-4 -c postgres --tail=200 --timestamps
   ```

   ```bash
   kubectl describe pod pg-cluster-4 -n postgres-lab
   ```

5. **根据证据处理**：如果正在恢复且位置前进，继续观察；如果日志显示连接或认证失败，检查新主库、网络、DNS、策略和证书，并修复实际问题。如果明确提示时间线分歧或缺失 WAL，参照下面对应的排查与重建步骤。切换尚未结束或旧主仍有注入的网络故障时，先处理和观察切换过程。不要手动提升副本、删除 WAL 或仅因 `file based` 删除 PVC。

恢复后确认集群 phase 正常、三个实例 Ready、两个副本均显示 `streaming` 且追上主库，并验证应用读写；如果状态持续异常，收集副本和 Operator 日志继续定位。

### 日志显示时间线分歧

例如，副本日志中出现：

```text
new timeline 9 forked off current database system timeline 8 before current recovery point 0/2D000000
waiting for WAL to become available at 0/2D000018
```

第一行表示时间线 9 从时间线 8 分叉的位置早于这个副本当前恢复到的 `0/2D000000`：副本已在旧时间线上越过分叉点，不能直接沿新时间线继续恢复。第二行表示它正在等待旧时间线所需的 WAL；单纯等待或提供更多 WAL 不一定能解决这个分歧。日志级别为 `LOG` 不代表复制正常。分叉点和具体差异需要结合时间线历史及切换前后的信息确认，不能仅凭这两行确定是否存在已提交事务丢失。

例如，对该副本执行前面的恢复状态查询，可能得到：

```text
 pg_is_in_recovery | pg_last_wal_receive_lsn | pg_last_wal_replay_lsn
-------------------+-------------------------+------------------------
 t                 | 0/2C1E6000              | 0/2D000000
```

`t` 表示实例仍在恢复模式；`0/2C1E6000` 是通过流复制接收并同步到磁盘的最近位置，`0/2D000000` 是已重放的位置。后者可以更靠前，例如副本也从本地或其他可用 WAL 文件恢复；不能单凭两个位置的大小判断故障原因。结合上面的日志，副本在旧时间线上的恢复位置已超过新时间线的分叉点。接收位置也不能证明 WAL receiver 当前正在运行；应执行前面的 `pg_stat_wal_receiver` 查询，若返回零行，表示查询时没有运行中的 receiver。

先检查当前主库、其他副本和应用是否正常，并保存异常副本及 Operator 日志，确认该信息是否持续出现。不要手动提升副本、运行 `pg_rewind` 或删除数据：若旧时间线上可能有需要保留的事务，应先保全数据并评估恢复方案。若确认当前主库是权威数据源，副本持续无法跟随，需要按 CloudNativePG 管理流程评估重新同步或重建副本；重建会丢弃该副本上的独有数据。参见 [PostgreSQL 对此时间线消息的讨论](https://www.postgresql.org/message-id/CAA5-nLDV5jRF1HWnL9UT%2BC4KyQyYg9fvQi9%2BN1EcBa7jk1et-g%40mail.gmail.com)和 [CloudNativePG 1.24 故障排查](https://cloudnative-pg.io/documentation/1.24/troubleshooting/)。

### 按原因排查

以下以 `pg-cluster-2` 为例，先核对当前主库和异常副本，不要假设实例编号始终对应相同角色。修复前保留日志并确认可用备份；故障切换期间先等待系统稳定，避免同时进行多项变更。

1. **确认是否正在恢复**：重复执行上面的状态和 receiver 查询，检查重放 LSN 是否前进、日志是否仍在恢复 WAL。如果正在前进，继续观察；持续不前进或反复报错时，根据日志采取以下措施。
2. **连接或认证失败**：查看副本日志、主库日志及事件，检查节点和 Pod 网络、DNS、NetworkPolicy、主库服务及证书状态。修复被日志证实的问题，例如恢复网络连通或更正阻断复制的策略，再观察 receiver 和流复制表。不要手工修改 Operator 管理的复制配置或证书。
3. **Pod 或存储异常**：对异常 Pod 运行 `kubectl describe pod -n postgres-lab pg-cluster-2`，查看调度、探针、挂载和重启事件；针对实际原因恢复节点资源或存储。检查磁盘容量及复制槽保留 WAL 的情况，容量不足时按[存储扩容文档](../../dba/db-admin/cnpg/storage-expansion.md)处理，不要手工删除 WAL 文件。
4. **缺失 WAL 或 rewind 失败**：如果日志明确显示所需 WAL 已不存在，先确认能否从已配置的归档恢复；修复归档访问后观察。若确实无法取得所需 WAL，官方文档指出可能需要重建该副本。此操作会删除副本数据并暂时降低冗余：先确认当前主库健康、备份可恢复、目标确为异常副本，核对该实例的所有 PVC 和存储回收策略，再按 [CNPG 1.24 故障排查文档](https://cloudnative-pg.io/documentation/1.24/troubleshooting/)的对应流程操作；不要删除主库 PVC。不同存储配置可能包含独立 WAL 卷，不能照搬其他集群的卷名。

修复后再次执行健康检查，确认两个副本恢复 `streaming`、重放位置追上且读写正常。若问题仍在，收集异常副本、主库和 Operator 日志及事件，结合错误继续定位；不要因为一次采样显示 `file based` 就重建副本。

### 查看副本的 PV 和回收策略

通过 `kubectl get pv`，例如可以看到：

```text
NAME                                       CAPACITY   ACCESS MODES   RECLAIM POLICY   STATUS   CLAIM                       STORAGECLASS
pvc-39bd02e1-3412-4e68-ac96-b376a2242e1d   1Gi        RWO            Delete           Bound    postgres-lab/pg-cluster-3   nfs-client
pvc-46a34d24-aa9c-4781-856b-b1dcf5872241   1Gi        RWO            Delete           Bound    postgres-lab/pg-cluster-2   nfs-client
pvc-ae184d44-1282-435b-9994-c1542a271148   1Gi        RWO            Delete           Bound    postgres-lab/pg-cluster-1   nfs-client
```

通过 `CLAIM` 可知，副本 `pg-cluster-2` 的 PVC 绑定第二行的 PV。`Bound` 表示已绑定，`1Gi` 是声明的卷容量，`RWO` 表示 ReadWriteOnce，`nfs-client` 是存储类；它们不证明空间充足或数据可恢复。其他命名空间的 PV 不属于该 PostgreSQL 集群。

`RECLAIM POLICY: Delete` 表示删除 PVC 后，Kubernetes 会按回收流程删除 PV，并请求存储供应程序处理底层存储；NFS 后端的数据是删除还是归档取决于供应程序配置。**不能把原卷当作保留副本或备份**。重建前确认实例角色、所有关联 PVC、回收策略和数据保留要求，并验证备份可恢复；不要手动删除 PV。

### 修复：重新创建发生时间线分歧的副本

如果 `pg-cluster-4` 持续出现上述时间线分歧，且已决定以当前主库为权威数据源，可以让 Operator 重建这个副本。以下命令适用于 CloudNativePG 1.24 的示例集群；实例编号和名称须按当前状态核对。

**操作会删除目标实例及其关联 PVC，丢弃该副本独有的数据，并在重建期间降低冗余。** 如果旧时间线上可能存在需要保留的事务，先保全数据并评估恢复，不要继续。确保有可恢复的独立备份；此前连续故障转移的原因尚未确认，先确认主库、另一个副本、网络和存储稳定。

1. 确认当前状态和期望实例数：

   ```bash
   kubectl cnpg status pg-cluster -n postgres-lab
   ```

   ```bash
   kubectl get cluster pg-cluster -n postgres-lab -o jsonpath='{.spec.instances}{" desired; current primary: "}{.status.currentPrimary}{"; target primary: "}{.status.targetPrimary}{"\n"}'
   ```

   确认期望实例数为 3，当前主库与目标主库一致，`pg-cluster-4` 仍是异常副本，另一个副本正常流复制。若正在切换、主库不稳定或角色有变化，停止并重新评估。

2. 核对该 Pod 引用的 PVC，包含可能存在的独立 WAL 卷：

   ```bash
   kubectl get pod pg-cluster-4 -n postgres-lab -o jsonpath='{range .spec.volumes[*]}{.name}{"\t"}{.persistentVolumeClaim.claimName}{"\n"}{end}'
   ```

   例如输出 `pgdata  pg-cluster-4` 表示 `pgdata` 卷引用同名 PVC；`scratch-data`、`shm` 和 `kube-api-access-...` 后没有 PVC 名称，表示这些卷不引用 PVC，不代表卷缺失。实际卷类型可通过 `kubectl get pod pg-cluster-4 -n postgres-lab -o yaml` 查看。

   ```bash
   kubectl get pvc -n postgres-lab -o wide
   ```

   ```bash
   kubectl get pv
   ```

   对照 PVC 和 PV 的 `CLAIM` 确认目标与回收策略，核实 NFS 供应程序对删除的处理、可用空间和备份。不要删除主库或其他实例的 PVC。

3. 再次确认实例 4 不是当前或目标主库，且不需要保留其独有数据，然后执行：

   ```bash
   kubectl cnpg destroy pg-cluster 4 -n postgres-lab
   ```

   `4` 是实例编号；该命令删除实例及关联 PVC，不是简单重启 Pod。期望实例数仍为 3 时，Operator 会创建替代副本；新副本可能使用不同编号。参见 [CloudNativePG 1.24 插件文档](https://cloudnative-pg.io/documentation/1.24/kubectl-plugin/)。

4. 等待替代副本创建并追赶：

   ```bash
   watch -n 5 'kubectl cnpg status pg-cluster -n postgres-lab'
   ```

   在另一个终端查看 Pod 和事件：

   ```bash
   kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -o wide
   ```

   ```bash
   kubectl get events -n postgres-lab --sort-by=.metadata.creationTimestamp
   ```

   如果长时间卡住，查看新 Pod 和初始化 Job 的日志、调度及 PVC 事件，针对发现的存储或网络问题处理；不要反复删除实例。

5. 确认集群有 3 个 Ready 实例，两个副本都显示 `streaming`、重放位置追上主库并保持稳定；核对 `pg-cluster-rw` endpoint 指向当前主库，验证应用读写和备份恢复。参考上面的“如何判断集群健康”。副本重建完成不代表此前故障转移根因已解决，也不能证明异步复制期间没有事务丢失。

## 备份未配置时

`Not configured` 本身不会阻止流复制，但副本不能替代独立备份。参考[备份与恢复指南](../../backup/cnpg/cloudnative-pg.md)配置适合环境的备份和 WAL 归档，确认备份成功并实际演练恢复；配置完成不等于已有可用恢复点。

