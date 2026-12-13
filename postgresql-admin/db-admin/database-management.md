# 管理 PostgreSQL 数据库

本文继续使用 [CloudNativePG 实验](../../postgresql-provision/cloudnative-pg/deploy-postgresql.md)中的 `postgres-lab` 命名空间和 `pg-cluster` 集群，介绍建库、基本数据操作以及模拟负载。集群管理见 [Kubernetes 层](../cluster-admin/cloudnative-pg-ha.md)及 [PostgreSQL 层](../cluster-admin/postgresql.md)的文档。以下写入操作仅用于测试环境。

有关磁盘容量和动态扩容，参阅[存储动态扩容](storage-expansion.md)。

## 1. 准备连接

先确认集群已就绪，并准备 `psql` 和 `pgbench` 客户端。Windows 可按照[安装说明](../../postgresql-provision/cloudnative-pg/deploy-postgresql.md#安装-psqlwindows)安装 Command Line Tools；在客户端终端检查：

```shell
psql --version
pgbench --version
```

下面以 NodePort `192.168.1.235:30344` 为例；这只是实验输出，实际地址和端口请按[连接说明](../../postgresql-provision/cloudnative-pg/deploy-postgresql.md#从集群外通过-nodeport-连接)查询并替换。客户端必须能访问节点和端口。限制网络访问并配置适当的 TLS，不要将数据库直接暴露到公网。

## 2. 查看数据库并创建测试库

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

## 3. 创建表并写入数据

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

## 4. 检查连接

连接到主实例后，可用以下 SQL 查看该实例上的数据库连接：

```sql
SELECT pid, usename, datname, state, wait_event_type, wait_event
FROM pg_stat_activity
ORDER BY pid;
```

例如，查询结果可能包含以下行：

```text
 pid  |      usename      |  datname  | state  | wait_event_type | wait_event
------+-------------------+-----------+--------+-----------------+------------
   22 |                   |           |        |                 |
  461 | streaming_replica |           |        |                 |
  833 | streaming_replica |           |        |                 |
 1822 | appuser           | lab_admin | active |                 |
```

`appuser` 的 `active` 行通常是执行查询的会话；可运行 `SELECT pg_backend_pid();` 确认。`streaming_replica` 行通常是副本的复制连接。其他行的字段为空可能是后台进程，或因为当前角色权限不足而隐藏了其他会话的详情。`wait_event` 为空表示该进程当时没有报告等待事件。

不同角色能看到的会话详情可能不同；需要更多详情时，可在可信环境中使用 `postgres` 管理员账号查询。复制状态的检查见 [PostgreSQL 集群管理文档](../cluster-admin/postgresql.md#查看-wal-复制延迟)。

### PostgreSQL 后台进程和连接示例

下面摘取同一次在 PostgreSQL Pod 内查看 `/proc` 的输出，说明一般数据库运行相关的进程。PID、客户端地址和状态都是当时的快照：

```text
/proc/14215 postgres: pg-cluster: postgres lab_admin 10.0.219.64(22390) idle
/proc/15314 sh
/proc/15325 bash
/proc/19 postgres -D /var/lib/postgresql/data/pgdata
/proc/20 postgres: pg-cluster: logger
/proc/22 postgres: pg-cluster: checkpointer
/proc/23 postgres: pg-cluster: background writer
/proc/28 postgres: pg-cluster: walwriter
/proc/29 postgres: pg-cluster: autovacuum launcher
/proc/30 postgres: pg-cluster: archiver last was 00000001000000000000000B
/proc/31 postgres: pg-cluster: logical replication launcher
```

| 进程 | 作用 |
| --- | --- |
| `postgres -D ...` | PostgreSQL 主服务器进程（postmaster），启动和管理后台进程及客户端连接进程；`-D` 指向数据目录。 |
| `postgres ... postgres lab_admin ... idle` | 一个客户端会话进程：数据库角色为 `postgres`，数据库为 `lab_admin`，后面是客户端地址和端口。`idle` 表示当时等待客户端的下一条命令，不表示连接已经断开。 |
| `sh`、`bash` | 用户进入容器时启动的 shell，不是数据库后台进程。 |
| `logger` | 收集 PostgreSQL 日志的进程；日志的去向取决于配置。 |
| `checkpointer` | 执行检查点，将所需的脏数据页等写入持久存储，以限制崩溃恢复所需的工作。 |
| `background writer` | 在后台逐步写出脏数据页，帮助减少前台进程等待空闲缓冲区。 |
| `walwriter` | 后台写入并按配置刷盘 WAL；事务提交等情况也可能触发 WAL 刷盘。 |
| `autovacuum launcher` | 根据数据库活动安排自动清理和统计信息维护工作，按需启动 worker。 |
| `archiver` | PostgreSQL 的 WAL 归档进程；`last was ...` 是进程标题显示的上一次归档 WAL 文件名。它不证明存在完整、可恢复的备份，也不代表当前归档配置和状态一定正常。 |
| `logical replication launcher` | 管理逻辑复制订阅的 worker；该进程存在不代表一定配置了逻辑复制订阅。 |

这些是 PostgreSQL 进程，并非各自独立的 Pod 或容器。WAL 归档和逻辑复制也可能参与高可用或数据分发；这里按数据库运维用途介绍。CloudNativePG 实例管理器和物理复制发送进程见[集群管理进程](../cluster-admin/cloudnative-pg-ha.md#实际输出集群管理和复制进程)。

## 5. 使用 pgbench 模拟写入

`pgbench` 是 PostgreSQL 自带的基准测试工具。在 Git Bash 终端（不是 `psql` 提示符）中，先初始化第 2 节创建的测试库，按提示输入 `appuser` 密码：

```shell
pgbench -h 192.168.1.235 -p 30344 -U appuser -i -s 1 lab_admin
```

`-i` 创建测试表，`-s 1` 是最小规模，包含 100,000 行账户数据。**初始化会删除并重建同名 `pgbench` 测试表**，只在确认可以覆盖这些表的独立测试库中运行。

本实验每个实例请求 1Gi 存储；初始化还会产生索引、WAL 和复制流量。先确认主实例和副本的存储后端有足够剩余空间，空间紧张时不要运行。PVC 的请求量不代表实际剩余空间，NFS 后端也不一定限制用量。

初始化成功后，运行 20 个测试事务：

```shell
pgbench -h 192.168.1.235 -p 30344 -U appuser -n -t 20 lab_admin
```

`-n` 跳过测试前的默认清理，`-t 20` 指定默认单个客户端执行 20 个事务。命令输出显示完成的事务数和每秒事务数；重复运行会继续写入数据。

### 查看已用空间

在客户端连接测试库：

```shell
psql -h 192.168.1.235 -p 30344 -U appuser -d lab_admin -W
```

在 `psql` 中执行：

```sql
SELECT pg_size_pretty(pg_database_size('lab_admin')) AS database_size;
SELECT pg_size_pretty(pg_total_relation_size('pgbench_accounts')) AS accounts_total_size;
```

第一条查看整个 `lab_admin` 数据库的大小；第二条查看账户表及其索引等关联存储的大小。可以在测试前后分别查询，比较变化。数据库大小不包含全部 WAL，也不是 NFS 后端的总占用或剩余空间。

要查看 NFS 文件系统的实际使用量和剩余空间，在 NFS 服务器上执行，将占位符替换为实际导出目录，不要输入尖括号：

```shell
df -h <NFS导出目录>
df -i <NFS导出目录>
```

`df -h` 的 `Used` 和 `Avail` 分别是文件系统已用量和剩余量，`df -i` 查看 inode。结果可能包含其他 PVC 的数据，也不一定反映配额；不要用 PVC 的容量字段当作实际剩余空间。

## 6. 备份与维护

副本不是备份。本实验没有配置备份；在存放重要数据前，应配置并定期验证备份和恢复。物理备份、WAL 归档及恢复方案见[集群管理文档](../cluster-admin/postgresql.md#备份与恢复)。删除数据库前，先评估业务影响和恢复方案。

参考：[PostgreSQL CREATE DATABASE](https://www.postgresql.org/docs/17/sql-createdatabase.html)、[pgbench 文档](https://www.postgresql.org/docs/17/pgbench.html)、[监控统计信息](https://www.postgresql.org/docs/17/monitoring-stats.html)。
