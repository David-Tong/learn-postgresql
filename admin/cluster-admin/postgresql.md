# PostgreSQL 层面的集群管理

本文介绍从 PostgreSQL 主实例查询复制状态和 WAL。Kubernetes 的 Pod、Service 和 Operator 管理见 [Kubernetes 层面的集群管理](cnpg/cloudnative-pg-ha.md)。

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

`pg_stat_replication` 每行对应一个 WAL 发送进程，只显示直接连接到当前主实例的客户端；本实验正常情况下通常能看到两个副本。查询结果中的每个字段如下：

| 字段 | 含义 |
| --- | --- |
| `application_name` | 连接到 WAL 发送进程的客户端名称；本实验中通常用于识别副本实例。 |
| `client_addr` | 该客户端连接使用的 IP 地址；通过本机 Unix socket 连接时为 `NULL`。 |
| `state` | WAL 发送进程的状态：`startup` 为启动中，`catchup` 为副本正在追赶，`streaming` 为追赶后持续发送，`backup` 为发送备份，`stopping` 为停止中。 |
| `sync_state` | 副本的同步状态：`async` 为异步，`potential` 为目前异步但可能成为同步副本，`sync` 为同步副本，`quorum` 为法定数量同步复制的候选副本。 |
| `sent_lsn` | 主实例通过该连接已发送的最新 WAL 位置。LSN 是 WAL 中的位置，通常显示为 `0/12345678` 这样的值。 |
| `write_lsn` | 副本报告的已写入磁盘的最新 WAL 位置；写入不代表已经持久化。 |
| `flush_lsn` | 副本报告的已刷盘、持久化的最新 WAL 位置。 |
| `replay_lsn` | 副本报告的已回放到数据库的最新 WAL 位置；回放后相应变更才能被副本上的查询看到。 |
| `write_lag` | 近期 WAL 在主实例刷盘到主实例收到副本已写入通知之间的时间。 |
| `flush_lag` | 近期 WAL 在主实例刷盘到主实例收到副本已刷盘通知之间的时间。 |
| `replay_lag` | 近期 WAL 在主实例刷盘到主实例收到副本已回放通知之间的时间。对于异步副本，它可近似反映近期事务在副本上变得可见的延迟。 |
| `replay_lag_bytes` | 查询计算出的字节差：`pg_current_wal_lsn()` 返回主实例当前 WAL 写入位置，`pg_wal_lsn_diff(..., replay_lsn)` 计算它与副本报告的回放位置之差。它是 WAL 位置差，不是磁盘占用量或预计追赶时间。 |

三个时间字段包含主实例收到副本反馈的时间，是近期测量值，不是预计追赶完成时间。副本追上且没有新 WAL 时，它们可能在短暂保留最后一次测量值后变为 `NULL`；`NULL` 不等于零或故障。副本反馈或权限不足时，位置和延迟字段也可能为空，位置不可用时字节差为 `NULL`。若没有预期的副本行，请结合 Pod 状态和日志检查连接。详情参见 [PostgreSQL 的 pg_stat_replication 文档](https://www.postgresql.org/docs/17/monitoring-stats.html#MONITORING-PG-STAT-REPLICATION-VIEW)。

在 `psql` 中紧接查询后执行下面的命令，每 5 秒重复上一次查询；按 `Ctrl+C` 停止：

```sql
\watch 5
```

比较多次结果，观察状态及字节差是否持续增长。本实验未指定同步复制，故障时可能丢失尚未复制的事务。输入 `\q` 退出。

### 实际查询结果

下面是一次连接 `lab_admin` 后的实际输出；地址、时间和 LSN 都是当时的快照。密码没有显示在输出中。

```text
$ psql -h 192.168.1.235 -p 30344 -U postgres -d lab_admin -W
Password:

psql (19.0, server 17.5 (Debian 17.5-1.pgdg110+1))
WARNING: Console code page (437) differs from Windows code page (1252)
         8-bit characters might not work correctly. See psql reference
         page "Notes for Windows users" for details.
SSL connection (protocol: TLSv1.3, cipher: TLS_AES_256_GCM_SHA384, compression: off, ALPN: postgresql)
Type "help" for help.

lab_admin=# SELECT pg_is_in_recovery();
 pg_is_in_recovery
-------------------
 f
(1 row)

lab_admin=# SELECT * FROM pg_stat_replication;
 pid | usesysid |      usename      | application_name | client_addr  | client_hostname | client_port |         backend_start         | backend_xmin |   state   | sent_lsn  | write_lsn | flush_lsn | replay_lsn
| write_lag | flush_lag | replay_lag | sync_priority | sync_state |          reply_time
-----+----------+-------------------+------------------+--------------+-----------------+-------------+-------------------------------+--------------+-----------+-----------+-----------+-----------+------------
+-----------+-----------+------------+---------------+------------+-------------------------------
 461 |    16386 | streaming_replica | pg-cluster-2     | 10.0.140.116 |                 |       50112 | 2026-12-05 22:49:56.576013+00 |              | streaming | 0/C000000 | 0/C000000 | 0/C000000 | 0/C000000
|           |           |            |             0 | async      | 2026-12-06 07:22:46.24635+00
 833 |    16386 | streaming_replica | pg-cluster-3     | 10.0.25.55   |                 |       34058 | 2026-12-05 22:51:41.673469+00 |              | streaming | 0/C000000 | 0/C000000 | 0/C000000 | 0/C000000
|           |           |            |             0 | async      | 2026-12-06 07:22:46.301062+00
(2 rows)

lab_admin=# SELECT application_name, client_addr, sent_lsn, write_lsn, flush_lsn, replay_lsn, replay_lsn FROM pg_stat_replication;
 application_name | client_addr  | sent_lsn  | write_lsn | flush_lsn | replay_lsn | replay_lsn
------------------+--------------+-----------+-----------+-----------+------------+------------
 pg-cluster-2     | 10.0.140.116 | 0/C000000 | 0/C000000 | 0/C000000 | 0/C000000  | 0/C000000
 pg-cluster-3     | 10.0.25.55   | 0/C000000 | 0/C000000 | 0/C000000 | 0/C000000  | 0/C000000
```

- `psql (19.0, server 17.5 ...)` 分别是客户端和服务器版本。`SSL connection` 表示本次连接协商了 TLS 1.3；仅凭这行不能确认客户端是否验证了服务器证书和主机名。
- 代码页警告表示终端和 Windows 代码页不同，非 ASCII 字符显示或输入可能受影响；它本身不是复制故障。
- `pg_is_in_recovery()` 返回 `f`，说明查询连接到的实例当时不是恢复中的副本，即这里的主实例。
- 两行分别对应 `pg-cluster-2` 和 `pg-cluster-3` 的 WAL 发送连接；`client_addr` 是当时各连接的客户端地址。两者均为 `streaming`、`async`，`sync_priority` 为 `0`：复制正在进行，但提交不等待这些异步副本。
- 两个副本的发送、写入、刷盘和回放 LSN 均为 `0/C000000`。这表明各报告位置在该次查询时一致；要判断与主实例**当前**写入位置的差距，需运行上面的 `pg_current_wal_lsn()` 字节差查询。异步复制仍可能在后续故障时丢失未复制事务。
- 三个 `*_lag` 字段为空，默认显示表示 `NULL`，不是零。副本追上且一段时间没有新 WAL 时可能出现这种情况；仅凭空值不能判断故障。它与插件示例显示 `00:00:00` 不矛盾，插件格式化方式和采样时间可能不同，不能据此认定 SQL 返回零。
- 最后一条 SQL 把 `replay_lsn` 写了两次，所以结果出现两个相同的列；它们不是两个不同的复制阶段。删除其中一个即可。

`SELECT *` 输出较宽，终端把一行折到下一行；可以在 `psql` 中输入 `\x auto` 自动使用展开显示，或按上面的精简查询选择所需列。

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

**WAL（预写日志）**记录数据库的变更。主实例产生 WAL，副本接收并回放它，从而跟上主实例。PostgreSQL 会回收不再需要的旧 WAL 文件；如果副本暂时断开或落后，所需文件被过早回收，就无法仅靠当前主实例上的 WAL 继续追赶。

**复制槽**是 PostgreSQL 为复制消费者维护的状态记录。物理复制槽记录副本可能仍需要的最早 WAL 位置，帮助主实例保留这些 WAL，让副本恢复连接后继续接收。例如，副本断线一小时期间主实例继续写入，复制槽可以让断线期间所需的 WAL 留在主实例上，供副本重新连接后读取。

这也有代价：如果副本长时间落后或槽不再使用，WAL 可能持续积压并耗尽存储。`max_slot_wal_keep_size` 可以限制复制槽保留的 WAL；达到限制后，所需 WAL 可能被回收，槽可能失效，副本可能需要从归档获取缺失 WAL 或重新建立。复制槽不保证无限保留 WAL，也不是备份。参见 [PostgreSQL 复制槽文档](https://www.postgresql.org/docs/17/warm-standby.html#STREAMING-REPLICATION-SLOTS)。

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

`slot_name` 是复制槽名称，`slot_type` 是槽类型；示例中的两个 `physical` 槽分别用于物理复制。`active = t` 表示槽正被使用。`restart_lsn` 是该槽仍需要保留的最早 WAL 位置；示例中 `retained_bytes = 0` 表示查询时它与主实例当前 WAL 写入位置相同。它不是精确磁盘占用，也不能单独证明副本已回放全部 WAL；回放情况需要查看上一节。

空结果表示当前没有复制槽，`NULL` 表示无法计算。若差值持续增长，应结合副本和磁盘状态排查，不要直接删除复制槽或 WAL 文件。

## 备份与恢复

副本不是备份，本实验的配置没有设置备份。存放重要数据前，应选择并配置适用的物理备份与 WAL 归档方案，检查备份完成状态，并在独立环境定期演练恢复。不要把已有 PVC 删除当作恢复步骤。具体配置和存储要求见 [CloudNativePG 备份文档](https://cloudnative-pg.io/documentation/1.24/backup/)。
