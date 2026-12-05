# 管理 PostgreSQL 数据库和集群

本文继续使用 [CloudNativePG 实验](../provision/cloudnative-pg/README.md)中的 `postgres-lab` 命名空间和 `pg-cluster` 集群，介绍状态检查、建库、基本数据操作以及模拟负载。以下写入操作仅用于测试环境。

## 1. 准备连接

先确认集群已就绪，并准备 `psql` 和 `pgbench` 客户端。Windows 可按照[安装说明](../provision/cloudnative-pg/README.md#安装-psqlwindows)安装 Command Line Tools；在客户端终端检查：

```shell
psql --version
pgbench --version
```

下面以 NodePort `192.168.1.235:30344` 为例；这只是实验输出，实际地址和端口请按[连接说明](../provision/cloudnative-pg/README.md#从集群外通过-nodeport-连接)查询并替换。客户端必须能访问节点和端口。限制网络访问并配置适当的 TLS，不要将数据库直接暴露到公网。

## 2. 检查集群

在能访问 Kubernetes API 的终端中执行：

```shell
kubectl get cluster pg-cluster -n postgres-lab
kubectl describe cluster pg-cluster -n postgres-lab
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -o wide
kubectl get pvc -n postgres-lab -o wide
kubectl get events -n postgres-lab --sort-by=.metadata.creationTimestamp
```

检查 Cluster 的就绪实例数、Pod 状态和 PVC 是否为 `Bound`；遇到异常先看 Cluster 和事件中的原因。不要直接删除 PVC 排查，因为可能导致数据丢失。更多信息见[集群排查](../provision/cloudnative-pg/README.md#排查问题)。

## 3. 查看数据库并创建测试库

本实验启用了 `postgres` 超级用户。使用创建 `postgres-secret` 时设置的密码连接维护数据库：

```shell
psql -h 192.168.1.235 -p 30344 -U postgres -d postgres -W
```

以下命令在 `psql` 提示符中输入：

```sql
\l
\du
CREATE DATABASE lab_admin OWNER appuser;
\l
```

`\l` 列出数据库，`\du` 列出角色；`CREATE DATABASE` 创建一个由已有的 `appuser` 持有的测试库。创建数据库需要超级用户或 `CREATEDB` 权限；如果 `lab_admin` 已存在，先检查其用途，不要删除或覆盖。输入 `\q` 退出超级用户会话；日常操作使用权限较低的账号。

## 4. 创建表并写入数据

用 `appuser` 和创建 `app-secret` 时设置的密码连接测试库：

```shell
psql -h 192.168.1.235 -p 30344 -U appuser -d lab_admin -W
```

在 `psql` 中执行：

```sql
CREATE TABLE lab_events (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    message text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO lab_events (message) VALUES ('first event'), ('second event');
SELECT * FROM lab_events ORDER BY id;
\dt
SELECT pg_size_pretty(pg_database_size(current_database())) AS database_size;
```

这些命令创建表、插入两行、查询数据和表，并查看数据库大小。重复执行建表语句会因表已存在而报错；不要为重新运行而直接删除已有数据。输入 `\q` 退出。

## 5. 检查连接与复制

连接到主实例后，可用以下 SQL 查看当前数据库连接：

```sql
SELECT pid, usename, datname, state, wait_event_type, wait_event
FROM pg_stat_activity
ORDER BY pid;
```

超级用户可在主实例查询复制状态：

```sql
SELECT application_name, state, sync_state, replay_lag
FROM pg_stat_replication;
```

每行代表一个当前连接到主实例的 WAL 发送进程；没有行时需检查副本状态。延迟字段可能为空，不能单独据此判断副本异常。不同角色能看到的会话详情可能不同。

## 6. 使用 pgbench 模拟写入

`pgbench` 是 PostgreSQL 提供的基准测试工具，默认事务会执行查询、更新和插入。先确认测试库和存储有足够空间；它会消耗 CPU、存储和 WAL，并产生复制流量，不要在生产库上随意运行。

**注意：`pgbench -i` 会删除并重建测试库中已有的 `pgbench_accounts`、`pgbench_branches`、`pgbench_history` 和 `pgbench_tellers` 表。** 仅在确认可以覆盖这些表的独立测试库中执行；这里使用上面创建的 `lab_admin`，不要对 `appdb` 或重要数据库执行。

在客户端终端（不是 `psql` 提示符）中执行，按提示输入 `appuser` 密码：

```shell
pgbench -h 192.168.1.235 -p 30344 -U appuser -i -s 1 lab_admin
```

`-i` 初始化测试表，`-s 1` 初始化 100,000 行账户数据。初始化成功后运行一分钟：

```shell
pgbench -h 192.168.1.235 -p 30344 -U appuser -c 2 -j 1 -T 60 -P 10 lab_admin
```

`-c 2` 使用两个并发客户端，`-j 1` 使用一个工作线程，`-T 60` 运行 60 秒，`-P 10` 每 10 秒报告进度。默认事务会向 `pgbench_history` 写入记录；进程结束后数据仍保留。连接数据库后可检查：

```sql
SELECT count(*) FROM pgbench_history;
SELECT pg_size_pretty(pg_database_size(current_database())) AS database_size;
```

在客户端终端按 `Ctrl+C` 可提前停止负载。运行时可在另一个终端检查第 2 节的集群状态及 PVC，或用第 5 节的 SQL 查看连接和复制状态。

## 7. 备份与维护

副本不是备份。本实验没有配置备份；在存放重要数据前，应配置并定期验证备份和恢复。物理备份、WAL 归档及恢复方案见 [CloudNativePG 备份文档](https://cloudnative-pg.io/documentation/1.24/backup/)。调整实例数量、存储或删除数据库前，先评估业务影响和恢复方案。

参考：[PostgreSQL CREATE DATABASE](https://www.postgresql.org/docs/17/sql-createdatabase.html)、[pgbench 文档](https://www.postgresql.org/docs/17/pgbench.html)、[监控统计信息](https://www.postgresql.org/docs/17/monitoring-stats.html)。
