# PostgreSQL 层面的集群管理

本文介绍从 PostgreSQL 主实例查询复制状态和 WAL。Kubernetes 的 Pod、Service 和 Operator 管理见 [Kubernetes 层面的集群管理](kubernetes.md)。

## 连接主实例

从可以访问读写服务的客户端连接。按实际环境替换示例地址和 NodePort，输入 `postgres-secret` 中的密码：

```shell
psql -h 192.168.1.235 -p 30344 -U postgres -d postgres -W
```

使用管理员账号查看完整复制状态。以下 SQL 在 `psql` 提示符中执行。先确认连接的是主实例：

```sql
SELECT pg_is_in_recovery();
```

结果应为 `false`；若不是，先确认连接的是读写服务。

## 查看 WAL 复制延迟

```sql
SELECT application_name, client_addr, state, sync_state,
       sent_lsn, write_lsn, flush_lsn, replay_lsn,
       write_lag, flush_lag, replay_lag,
       pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS replay_lag_bytes
FROM pg_stat_replication;
```

- 每行表示一个连接到主实例的 WAL 发送进程；本实验正常情况下通常能看到两个副本。
- `state` 通常为 `streaming`；`sync_state` 表示同步或异步复制状态。
- `sent_lsn`、`write_lsn`、`flush_lsn`、`replay_lsn` 分别反映发送、写入、持久化和回放位置。
- `replay_lag` 是最近测得的回放时间延迟；`replay_lag_bytes` 是主实例当前 WAL 写入位置与副本已回放位置的字节差，不是磁盘占用量。

时间延迟字段在空闲等情况下可能为 `NULL`，这不等于零或故障；位置信息不可用时字节差也可能为 `NULL`。若没有预期的副本行，请结合 Pod 状态和日志检查连接。

在 `psql` 中紧接查询后执行下面的命令，每 5 秒重复上一次查询；按 `Ctrl+C` 停止：

```sql
\watch 5
```

比较多次结果，观察状态及字节差是否持续增长。本实验未指定同步复制，故障时可能丢失尚未复制的事务。输入 `\q` 退出。

### 副本名称可见但状态为空

例如，使用 `appuser` 查询时可能看到：

```text
 application_name | state | sync_state | sent_lsn | replay_lsn | replay_lag
------------------+-------+------------+----------+------------+------------
 pg-cluster-2     |       |            |          |            |
 pg-cluster-3     |       |            |          |            |
```

两行显示了对应的 WAL 发送进程，但空字段不能用来判断复制状态。普通角色没有查看其他会话全部统计信息的权限时，这些字段会被隐藏；使用上面的 `postgres` 连接重新查询。不要仅凭空字段判断副本故障或延迟为零。

## 查看复制槽保留的 WAL

在主实例的 `psql` 会话中执行：

```sql
SELECT slot_name, slot_type, active, restart_lsn,
       pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) AS retained_bytes
FROM pg_replication_slots;
```

例如：

```text
     slot_name      | slot_type | active | restart_lsn | retained_bytes
--------------------+-----------+--------+-------------+----------------
 _cnpg_pg_cluster_2 | physical  | t      | 0/B000110   |              0
 _cnpg_pg_cluster_3 | physical  | t      | 0/B000110   |              0
```

两个 `physical` 槽分别用于物理复制；`active = t` 表示槽正被使用。`restart_lsn` 是该槽仍需要保留的最早 WAL 位置；示例中 `retained_bytes = 0` 表示查询时它与主实例当前 WAL 写入位置相同。它不是精确磁盘占用，也不能单独证明副本已回放全部 WAL；回放情况需要查看上一节。

空结果表示当前没有复制槽，`NULL` 表示无法计算。若差值持续增长，应结合副本和磁盘状态排查，不要直接删除复制槽或 WAL 文件。

## 备份与恢复

副本不是备份，本实验的配置没有设置备份。存放重要数据前，应选择并配置适用的物理备份与 WAL 归档方案，检查备份完成状态，并在独立环境定期演练恢复。不要把已有 PVC 删除当作恢复步骤。具体配置和存储要求见 [CloudNativePG 备份文档](https://cloudnative-pg.io/documentation/1.24/backup/)。
