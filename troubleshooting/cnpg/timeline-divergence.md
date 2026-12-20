# CloudNativePG 时间线分歧：除重建实例外的恢复选择

pg_auto_failover ????? [pg_auto_failover ??](../pg_auto/timeline-divergence.md)?

本文讨论 PostgreSQL 17、CloudNativePG 1.24 中副本出现时间线分歧的情况。示例名称来自一次快照：`pg-cluster-3` 是主库，`pg-cluster-1` 已恢复流复制，`pg-cluster-4` 仍有分歧。实例角色会变化，执行任何操作前重新确认。

## 1. 确认问题

```bash
kubectl cnpg status pg-cluster -n postgres-lab
```

```bash
kubectl logs -n postgres-lab pg-cluster-3 -c postgres --tail=200 --timestamps
```

以下是此前 `pg-cluster-4` 的历史日志示例，并非上面命令查询 `pg-cluster-3` 必然得到的输出：

```text
End of WAL reached on timeline 9 at 0/34000640.
new timeline 10 forked off current database system timeline 9 before current recovery point 0/34000678
waiting for WAL to become available at 0/34000690
```

副本已在旧时间线 9 上越过时间线 10 的分叉点，无法直接接续新主的历史。`file based` 和 Ready 本身不能证明存在这种分歧，必须结合日志和持续观察。LSN 差值不是丢失的事务数，也不能证明是否发生已提交数据丢失。时间线基础见[故障切换实验](../../failover/cnpg/cloudnative-pg.md)。

## 2. 先保护数据和确认权威主库

确认当前主库与目标主库一致、应用状态稳定、另一副本正常，查看日志和事件，保存证据：

```bash
kubectl get cluster pg-cluster -n postgres-lab -o jsonpath='{.spec.instances}{" desired; current primary: "}{.status.currentPrimary}{"; target primary: "}{.status.targetPrimary}{"; phase: "}{.status.phase}{"\n"}'
```

```bash
kubectl get events -n postgres-lab --sort-by=.metadata.creationTimestamp
```

确认独立备份和恢复能力。若旧分支可能包含需要保留的事务，先使用受支持的存储快照或备份流程保全相关数据及 WAL、时间线历史，并在隔离环境调查；不要将旧副本提升或让它接收生产写入。是否存在需要找回的业务数据，必须结合应用记录与一致性检查判断。没有可恢复备份、没有其他正常副本或主库仍在切换时，先评估数据保护方案。

## 3. 恢复选择

### 等待 Operator 自动处理

切换期间短暂的 `file based`、`pg_rewind` 或等待 WAL 不必立即重建。移除本次实验的网络故障，观察状态、日志和 WAL 重放位置。如果旧主处于 `pg_rewind` 且日志有进展，等待它完成。CloudNativePG 1.24 文档说明，旧主 PVC 可用时 Operator 会尝试使用 `pg_rewind` 重新同步。

本例 `pg-cluster-1` 已经通过这一过程恢复流复制；这**不保证** Operator 会对仍作为副本运行的 `pg-cluster-4` 自动启动相同流程。它反复报告已越过分叉点，等待网络或更多 WAL 不能撤销已经重放的旧分支。

### 修复阻止恢复的外部条件

如果日志显示连接、认证、存储空间或 WAL 归档访问失败，针对实际错误恢复网络、服务、证书、存储或归档访问，再观察 Operator 日志和复制进度。如果所需 WAL 只是暂时不可访问，恢复其访问可能使正在进行的恢复或 rewind 继续；但**提供 WAL 本身不能回退已经越过分叉点的数据目录**。没有配置归档时，不能假定旧 WAL 可从归档取回。

### 评估 `pg_rewind`

PostgreSQL 的 `pg_rewind` 可以将分歧后的目标数据目录重新同步到同一集群的权威源；它会改变目标数据，可能覆盖旧分支独有内容，不能把它当成保全数据的操作。PostgreSQL 17 要求目标在相关历史中启用了 data checksums 或 `wal_log_hints`，且 `full_page_writes` 为 `on`，还需要分歧点附近的目标 WAL 和后续恢复所需的源 WAL。目标必须干净关闭；执行失败后目标数据目录可能无法恢复，需要重新复制。

以下命令按当前需要查询 `pg-cluster-3`，仅用于收集线索，不会执行 rewind。此前快照中它是主库，不能将其当作 rewind 目标；实例名称和角色以当前集群状态为准。如果 PostgreSQL 不接受连接，SQL 查询会失败，应查看日志并由管理员结合保全的数据目录进行离线检查。

1. **检查当前主库和目标角色**：确认目标不是当前或目标主库。

   ```bash
   kubectl cnpg status pg-cluster -n postgres-lab
   ```

   ```bash
   kubectl get cluster pg-cluster -n postgres-lab -o jsonpath='{.status.currentPrimary}{"\n"}{.status.targetPrimary}{"\n"}{.status.phase}{"\n"}'
   ```

2. **查看所选实例当前的校验和与 WAL 设置**：

   ```bash
   kubectl exec -n postgres-lab pg-cluster-3 -c postgres -- psql -U postgres -d postgres -c 'SHOW data_checksums;'
   ```

   ```bash
   kubectl exec -n postgres-lab pg-cluster-3 -c postgres -- psql -U postgres -d postgres -c 'SHOW wal_log_hints;'
   ```

   ```bash
   kubectl exec -n postgres-lab pg-cluster-3 -c postgres -- psql -U postgres -d postgres -c 'SHOW full_page_writes;'
   ```

   记录每项的 `on` 或 `off`；通常需要校验和或 `wal_log_hints` 至少一项启用，以及 `full_page_writes` 启用。**当前值不能证明分歧前及所需 WAL 历史期间的条件一直满足**；结合初始化记录、配置历史和 PostgreSQL 日志核实。故障发生后才修改配置，不能补齐之前缺失的 WAL 信息。

3. **检查所选实例可见的 WAL 和归档配置**：

   ```bash
   kubectl exec -n postgres-lab pg-cluster-3 -c postgres -- psql -U postgres -d postgres -c 'SHOW data_directory;'
   ```

   ```bash
   kubectl exec -n postgres-lab pg-cluster-3 -c postgres -- psql -U postgres -d postgres -c 'SHOW restore_command;'
   ```

   查看所选实例 `pg_wal` 中的文件名和时间线历史文件（不要删除或修改）：

   ```bash
   kubectl exec -n postgres-lab pg-cluster-3 -c postgres -- sh -c 'ls -l "$PGDATA/pg_wal"'
   ```

   `restore_command` 非空不等于归档可用；需要分别在实际目标和源上结合归档配置、备份系统和日志核对所需 WAL 是否完整可读。只检查实例 3 无法证明实例 4 的 rewind 条件；文件列表本身也不能证明 WAL 内容完整或覆盖所需范围。本例先前状态显示持续备份未配置，不能假定归档存在。

4. **查看数据库和 Operator 的恢复日志**：

   ```bash
   kubectl logs -n postgres-lab pg-cluster-3 -c postgres --tail=200 --timestamps
   ```

   ```bash
   kubectl get deployments -A | grep cnpg
   ```

   将下面命令中的命名空间和 Deployment 名称替换为实际结果：

   ```bash
   kubectl logs -n cnpg-system deployment/cnpg-controller-manager --all-containers=true --tail=200 --timestamps
   ```

   查找是否已有 rewind、缺少 WAL 或访问失败的记录。`kubectl get pod` 的 `Running`、`Ready` 或一次 SQL 查询**不能证明目标已干净关闭**；真实执行前须由受支持的离线流程确认 PostgreSQL 完全停止及数据目录状态。以上检查均不构成执行许可或成功保证。

对于 CloudNativePG 管理的实例，优先使用 Operator 已支持的自动恢复流程，查看实例管理器和 Operator 日志，确认是否正在 rewind、失败原因及所需 WAL 是否可用。**本案例没有证据表明 CNPG 1.24 会对这个仍运行的副本提供一个可直接触发 rewind 的受支持命令**；不要在运行中的 Pod 内手动执行 `pg_rewind`、修改 `PGDATA` 或恢复配置，也不要假设重启 Pod 一定触发 rewind。若要考虑非自动的离线恢复，应先保全数据，并针对实际 CNPG 版本、存储和拓扑与维护方确认受支持的流程；单纯有 PostgreSQL 命令不等于它可安全用于 Operator 管理的实例。

### 隔离恢复与数据核对

若怀疑旧分支有需要找回的事务，可将已保全的数据交给有经验的 PostgreSQL 管理人员，在隔离环境中分析，结合业务日志确认需要恢复的内容，再通过经过验证的业务流程合并到权威主库。这不是把两个时间线自动合并，也不能保证一定找回事务。检查前不要删除原 PVC 或覆盖旧数据。

### 重新建立副本

如果无法安全或受支持地 rewind，且已确定不需要保留目标独有数据，重建副本是可行方案：从当前权威主库重新复制。`kubectl cnpg destroy` 会删除目标实例及关联 PVC，并可能触发底层存储回收；它不是删除 Kubernetes 节点。执行前确认目标确为副本、其他副本和备份正常、所有关联 PVC 与回收策略已核对。具体命令和恢复验证见[实验文档的实例 4 小节](../../failover/cnpg/cloudnative-pg.md)。

## 4. 验证恢复

确认集群 phase 稳定、三个实例 Ready，两个副本持续 `streaming`，重放进度接近主库；核对 `rw` 后端和应用读写，并验证独立备份可恢复。`healthy` 和 Ready 不能代替复制与数据验证。若未配置持续备份，按[备份指南](../../backup/cnpg/cloudnative-pg.md)配置并演练恢复。

参考：[CloudNativePG 1.24 故障模式](https://cloudnative-pg.io/documentation/1.24/failure_modes/)、[CloudNativePG 1.24 故障排查](https://cloudnative-pg.io/documentation/1.24/troubleshooting/)、[PostgreSQL 17 pg_rewind](https://www.postgresql.org/docs/17/app-pgrewind.html)。
