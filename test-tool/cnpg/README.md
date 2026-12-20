# 持续读写模拟程序

pg_auto_failover ????? [pg_auto_failover ??](../pg_auto/README.md)?

Patroni 对应内容见 [Patroni 文档](../patroni/README.md)。

本实验在 Kubernetes 中启动模拟应用：通过 `pg-cluster-rw` 持续写入，同时独立通过 `pg-cluster-rw`、`pg-cluster-ro` 和 `pg-cluster-r` 查询本次写入的数据。`r` 由 Service 选择任意可用实例；每次新连接可能到达不同节点。它适合在 [switchover](../../switchover/cnpg/cloudnative-pg.md) 或 [failover](../../failover/cnpg/cloudnative-pg.md) 前启动，观察读写可用性、数据可见性和查询耗时。每次操作都建立新连接；它不能模拟长连接、连接池或测量它们的恢复时间。

## 1. 检查当前状态

确保已按 [部署文档](../../provision/cnpg/deploy-postgresql.md)创建 `postgres-lab/pg-cluster` 和 `app-secret`。下面会在 `appdb` 创建实验表，使用专门的测试集群。

```bash
kubectl config current-context
kubectl get cluster pg-cluster -n postgres-lab
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -L cnpg.io/instanceRole
kubectl get endpoints pg-cluster-rw -n postgres-lab -o wide
kubectl get endpoints pg-cluster-ro -n postgres-lab -o wide
kubectl get endpoints pg-cluster-r -n postgres-lab -o wide
kubectl get secret app-secret -n postgres-lab
kubectl get pod pg-read-write -n postgres-lab
```

确认集群健康、三个实例 Ready，`rw` 有主库后端、`ro` 有副本后端。最后一条若显示 NotFound，表示模拟 Pod 尚不存在；若已存在，先确认用途，不要覆盖。Secret 需要包含 `username` 和 `password` 键。镜像拉取和数据库连接还需要集群网络可用。

## 2. 启动模拟程序

在仓库根目录执行：

```bash
kubectl create -f test-tool/cnpg/pod.yaml
kubectl logs -n postgres-lab pg-read-write -f --timestamps
```

### 创建时通过命令行设置负载

也可以在仓库根目录使用下面的管道，在本地生成 Pod 清单并设置环境变量，再创建 Pod，不需要修改 `pod.yaml`：

```bash
kubectl create --dry-run=client -f test-tool/cnpg/pod.yaml -o yaml | \
  kubectl set env --local -f - \
    LOAD_ENABLED=true LOAD_BATCH_ROWS=1000 LOAD_BATCHES=30 \
    LOAD_INTERVAL_SECONDS=1 LOG_SUCCESS=false -o yaml | \
  kubectl create -f -
kubectl logs -n postgres-lab pg-read-write -f --timestamps
```

这些参数由容器在启动时读取；已有同名 Pod 时先确认用途，再停止它并重新创建。这个示例按批次额外写入数据，不逐批输出成功日志；常规读写循环仍在运行。`LOG_SUCCESS=false` 还会隐藏常规成功日志，但保留启动、负载完成、错误和读取检查异常日志。需要观察每次成功读取的延迟和数据新鲜度时，设为 `LOG_SUCCESS=true`。

| 参数 | 默认值 | 作用 |
| --- | --- | --- |
| `LOAD_ENABLED` | `false` | 设为 `true` 时启动额外的写入负载。 |
| `LOAD_BATCH_ROWS` | `1000` | 每批插入的记录数，必须为正整数。 |
| `LOAD_BATCHES` | `30` | 成功写入的批次数，必须为正整数；完成后负载循环停止，常规读写继续。 |
| `LOAD_INTERVAL_SECONDS` | `1` | 每次尝试后等待的秒数，可为 `0`。 |
| `LOG_SUCCESS` | `true` | `false` 时隐藏正常读写成功日志；读取缺失、编号不连续或倒退仍输出。 |

负载写入 `public.cnpg_lab_load`，每行含约 64 字节随机摘要文本，数据库行、索引和 WAL 会占用额外空间；实际 WAL 量无法仅由行数精确推算。该负载独立于可见性测试，批次失败会记录错误并重试同一批；表初始化失败则负载循环停止，检查 `LOAD ERROR stage=create`。即使静默也会持续消耗 CPU、磁盘和网络，应控制批次并监控存储。实验完成并确认表无其他用途后，可删除该实验表。

使用默认 `LOG_SUCCESS=true` 时，等待 `WRITE OK service=pg-cluster-rw` 和三个 Service 各自的 `READ OK` 都连续出现，再打开另一个终端开始切换。静默模式下没有这些成功日志，若需确认基线应先用 `LOG_SUCCESS=true` 验证。`Ctrl+C` 只停止查看日志，程序仍在运行。四个循环独立执行，写入失败不会阻止读测试；日志可能交错。每个读循环每轮查询本次运行的数据，包含总数、最大编号和已确认编号是否存在。刚启动时表可能还没创建，读查询会短暂报错；等待写入初始化完成后再开始实验。

`WRITE ERROR` 表示当次写入失败，程序等待约一秒后重试同一个编号；成功后才进入下一个编号。`INSERT ... ON CONFLICT` 避免在提交成功但客户端未收到确认时重复插入。每次 Pod 重建会使用新的运行 ID。`READ ERROR` 表示对应 Service 的只读查询失败；`ro` 没有可用副本时也可能失败。数据库连接及 SQL 错误会另行输出，结合 Service 名和时间判断。

每条 `READ OK` 包含以下字段：

| 字段 | 含义 |
| --- | --- |
| `service`、`backend`、`in_recovery` | 访问的 Service、实际数据库后端 IP 和角色；`t` 表示处于恢复状态，`f` 表示不是。 |
| `ack_seq` | 查询开始前，写循环最后一次收到成功确认的编号；`0` 表示尚无确认。 |
| `latest_seq`、`seq_lag` | 该实例看到的本次运行最大编号，以及 `ack_seq - latest_seq`。负值表示读取期间出现了比采样确认值更新的写入，并非负复制延迟。 |
| `ack_check` | `visible` 表示查询快照包含采样的已确认编号；`missing` 表示未看到；`no_ack` 表示尚无可检查的确认。 |
| `rows`、`contiguous` | 本次运行可见记录数，以及编号从 1 到最大编号是否连续；`latest_seq=0` 时 `yes` 仅表示没有内部缺口，并不表示已有数据。 |
| `monotonic` | 与该 Service 上一次成功读取相比，最大编号是否倒退；`regressed` 可能由连接切换到不同复制进度的实例引起。 |
| `latest_age_ms` | 查询时数据库时钟减去最新可见记录的写入时间；`none` 表示没有可见记录。它包含写入间隔、事务和复制时间，不是纯粹的复制延迟，节点时钟偏差也会影响它。 |
| `latency_ms` | 从启动 `psql` 到收到结果的客户端耗时，包含新建连接、认证、查询和进程开销，不是纯 SQL 执行时间。 |

例如 `ack_seq=10 latest_seq=9 ack_check=missing seq_lag=1` 表示该次查询没有看到查询开始前已确认的第 10 条。`rw` 上出现 `missing` 需要调查；`r` 和 `ro` 可能因异步复制暂时落后。`visible` 仅证明该编号在这次查询快照中存在，并不证明所有事务或业务数据的一致性。`monotonic` 是同一读循环跨连接的比较，不代表单节点单调读保证。每次查询目标为开始前采样的已确认写入，不是查询结束时的最新写入。

分别记录四个循环最后一次成功、第一次失败、最后一次失败和首次恢复成功的时间。每轮结束后等待一秒，实际间隔还包括连接和查询耗时；采样及连接超时会影响测量精度，没有 `ERROR` 不代表没有短暂中断。SQL 错误、认证或网络问题也会显示为失败，应结合日志排查。


若 Pod 未启动，检查 `kubectl describe pod pg-read-write -n postgres-lab`；若日志持续失败，检查 Secret、集群状态、Service 和网络。不要在日志中输出凭据。

## 3. 检查结果和停止

```bash
kubectl logs -n postgres-lab pg-read-write --timestamps --tail=100
kubectl delete pod pg-read-write -n postgres-lab
```

删除 Pod 会停止读写，表和数据会保留。需要重新运行时再次执行第 2 节的 `kubectl create`。如需检查或清理数据，使用有权限的数据库账号连接 `appdb`，确认表仅用于本实验后查询或删除 `public.cnpg_lab_io`。这些采样检查不能证明故障场景下所有已确认事务都保留，也不是完整的业务一致性测试。
