# 使用 perf 和 eBPF 排查 PostgreSQL 性能问题

本文适用于运行在 Linux 上的 PostgreSQL，命令在数据库所在主机执行；SQL 在目标实例的 `psql` 中执行。排查时先记录故障时间、实例、业务影响和正常基线，再将数据库会话与操作系统证据按时间关联。示例中的 PID、设备和路径均需替换。

## 准备工作

- `perf` 来自 Linux perf 工具包；eBPF 示例使用 BCC 的 `offcputime`、`biolatency`、`runqlat`。不同发行版的命令可能叫 `offcputime-bpfcc` 等，也可能位于 `/usr/share/bcc/tools/`；先用 `command -v` 和 `--help` 确认本机版本及参数。
- 通常需要 root 或合适的 perf/BPF 权限、内核支持和相应内核符号；部分 BCC 安装还需要匹配的内核头文件。权限受 `perf_event_paranoid` 和内核配置影响。不要为了排查盲目放宽生产环境安全策略。
- SQL 建议使用具有 `pg_read_all_stats` 权限的账号，否则可能看不到其他会话的查询详情。活动 SQL 和采样文件可能包含敏感信息，应限制访问并按规定清理。
- 以下采样尽量限定 PID 和时长；系统级 BCC 命令会观察整台主机。采样有开销，先短时间执行并关注业务影响。命令输出是采样窗口内的证据，不代表历史全貌。

## 实验环境与约定

下面以独立的 Ubuntu 24.04 Linux 测试机为例，直接在主机安装单机 PostgreSQL，不使用 Kubernetes 或容器。不要在生产环境制造负载。安装需要 sudo 权限和软件包仓库访问权限；其他发行版需替换包名和安装命令。

### 安装并启动

在 Linux shell 中执行：

```bash
sudo apt update
sudo apt install -y postgresql postgresql-contrib sysstat linux-tools-common linux-tools-generic bpfcc-tools linux-headers-$(uname -r)
sudo systemctl enable --now postgresql
sudo systemctl status postgresql --no-pager
```

确认数据库和工具可用：

```bash
sudo -u postgres psql -c 'SELECT version();'
pidstat -V
perf --version
command -v offcputime-bpfcc biolatency-bpfcc runqlat-bpfcc
```

如果 `perf --version` 提示缺少当前内核对应工具，请按提示安装匹配 `uname -r` 的 `linux-tools` 包。BCC 可能需要与运行内核匹配的头文件；虚拟机或特殊内核缺少对应包时，需先解决内核和工具的匹配问题。以下 BCC 命令使用 Ubuntu 的 `-bpfcc` 后缀。

创建专用实验数据库：

```bash
sudo -u postgres createdb perf_ebpf_lab
sudo -u postgres psql -d perf_ebpf_lab -c 'SELECT current_database(), version();'
```

如果数据库已存在，先确认用途或换名，并同步修改后续连接命令。实验通过本机 Unix socket 使用 `postgres` 系统账户连接，无需设置 TCP 密码。每个需要运行 SQL 的终端都执行 `sudo -u postgres psql -d perf_ebpf_lab`；退出 psql 后才能在该终端运行 shell 命令。PostgreSQL 和观测工具运行在同一主机的同一 PID 命名空间中，`pg_stat_activity.pid` 可直接用于 `pidstat`、`perf` 和 BCC。

实验使用三个终端：A、B 运行负载，C 进行 SQL 和主机观测，必要时可另开 shell。各终端的 `psql` 连接必须指向同一个实例和数据库；可执行 `SELECT inet_server_addr(), inet_server_port(), current_database();` 核对。Unix socket 连接时地址和端口为空属正常现象。下面 SQL 代码块在 `psql` 交互会话中执行，bash 代码块在 Linux shell 执行。

实验 1 会使一个逻辑 CPU 接近满载，实验 2 会持有行锁并阻塞另一个事务。建议预留至少 3 分钟观测时间；随时可在负载终端按 `Ctrl+C` 取消当前 SQL。示例使用单独的 `perf_ebpf_lab` schema；如果同名 schema 已存在，请先确认用途，换名后再执行。采样命令假设已安装并具备执行权限，无法使用 perf/BCC 时 SQL 部分仍可单独验证。

## 场景 1：PostgreSQL CPU 100%，不知道在执行什么

### 实验：制造持续 CPU 计算

脚本 `troubleshooting/postgresql-perf-cpu.sql` 的内容如下：

```sql
\set ON_ERROR_STOP on

-- 设置会话名称，方便在 pg_stat_activity 中查找。
SET application_name = 'perf_lab_cpu';

-- 禁用并行查询，让负载主要由一个 backend 执行。
SET max_parallel_workers_per_gather = 0;

-- 单条语句最多运行 180 秒。
SET statement_timeout = '180s';

-- 输出当前连接对应的 PostgreSQL backend PID。
SELECT pg_backend_pid();

-- 对一亿个整数计算 MD5，制造 CPU 负载。
SELECT sum(length(md5(g::text)))
FROM generate_series(1, 100000000) AS g;
```

在仓库根目录下，终端 A 的 Linux shell 执行：

```bash
sudo -u postgres psql -d perf_ebpf_lab < troubleshooting/postgresql-perf-cpu.sql
```

命令中，`sudo -u postgres` 以 Linux 的 `postgres` 系统用户运行程序；`psql` 是 PostgreSQL 命令行客户端；`-d perf_ebpf_lab` 指定连接的数据库。末尾的 `<` 由当前 shell 读取 SQL 文件，并将其内容作为 `psql` 的标准输入；路径相对于当前目录，所以这里需要在仓库根目录执行。

脚本中的语句依次完成以下工作：

1. `\set ON_ERROR_STOP on` 是 `psql` 命令，遇到 SQL 错误时停止执行脚本。
2. `SET application_name = 'perf_lab_cpu'` 为会话设置名称，方便在 `pg_stat_activity` 中找到它。
3. `SET max_parallel_workers_per_gather = 0` 禁用该会话的并行查询，让负载主要由一个 backend 执行。
4. `SET statement_timeout = '180s'` 限制每条后续语句最多运行 180 秒；超时后 PostgreSQL 会取消该语句。
5. `SELECT pg_backend_pid()` 输出当前数据库连接对应的 backend 进程 PID，可用于后续观测。
6. `generate_series(1, 100000000)` 生成一亿个整数；查询将每个整数转成文本并计算 MD5，再求各结果长度的总和，以制造 CPU 计算负载。

脚本会先输出 backend PID，再反复计算 MD5 以产生 CPU 负载。`statement_timeout` 将单条语句限制为 180 秒，关闭并行查询使负载主要落在单个 backend，便于 PID 对照。持续时间取决于机器，查询可能提前完成，也可能因超时而报错退出。负载结束后 `psql` 自动退出；若采样来不及，可重新运行脚本或修改脚本中的数值。若负载过重，可按 `Ctrl+C` 取消，或减小 `generate_series` 的上限。

查询过程中使用终端 C 完成下面步骤。预期 `pidstat` 中该 backend 接近一个逻辑 CPU 的 100%，整机 CPU 百分比不一定达到 100%；SQL 快照可看到 `perf_lab_cpu` 和正在执行的 `generate_series`。采样应在查询结束前完成，若错过则重新运行。

### 1. 找到消耗 CPU 的进程

在数据库所在 Linux 主机执行：

```bash
# 按进程查看，观察多个间隔；100% 通常表示占满一个逻辑 CPU。
pidstat -u -p ALL 1 5
# 或交互式查看进程及线程
top -H
```

记录高 CPU 的 PostgreSQL PID。先区分是某个 backend、并行 worker，还是 autovacuum、checkpointer 等后台进程；多个进程可能共同占满 CPU。CPU 指标还需结合主机核心数解读。

#### 什么是 `pg_stat_activity`？

`pg_stat_activity` 是 PostgreSQL 提供的系统视图，用于查看当前实例中的连接和后台进程及其活动状态，并非存放业务数据的表。通常每行对应一个服务器进程，例如客户端连接的 backend、并行 worker 或 autovacuum 进程。常用字段包括：

- `pid`：服务器进程 ID，可用于关联 Linux 进程。
- `datname`、`usename`：数据库名和用户名；部分后台进程可能没有对应值。
- `application_name`：客户端设置的会话名称，本实验设为 `perf_lab_cpu`。
- `backend_type`、`leader_pid`：进程类型以及并行 worker 对应的 leader PID。
- `state`：会话状态，如 `active`、`idle` 或 `idle in transaction`。
- `query`、`query_start`：当前查询，或会话不活跃时最近一条查询及其开始时间。
- `wait_event_type`、`wait_event`：采样时报告的等待事件；为空不代表进程一定正在使用 CPU。

该视图反映当前活动快照，不是完整的 SQL 执行历史。可以多次查询观察变化，并结合 `pidstat`、`perf` 等工具分析；查看其他会话的详细信息可能需要 `pg_read_all_stats` 等权限。

在终端 C 的 Linux shell 中连接实验数据库：

```bash
sudo -u postgres psql -d perf_ebpf_lab
```

看到 `perf_ebpf_lab=#` 提示符后，即进入 `psql`。重复执行以下查询，将示例中的 `8651` 替换为观察到的 PostgreSQL 进程 PID：

```sql
SELECT pid, backend_type, leader_pid, usename, datname, application_name,
       client_addr, state, wait_event_type, wait_event,
       now() - query_start AS query_age, query
FROM pg_stat_activity
WHERE pid = 8651;
```

例如，查询返回：

```text
 pid  |  backend_type  | leader_pid | usename  |    datname    | application_name | client_addr | state  | wait_event_type | wait_event |    query_age    |                  query
------+----------------+------------+----------+---------------+------------------+-------------+--------+-----------------+------------+-----------------+------------------------------------------
 8651 | client backend |            | postgres | perf_ebpf_lab | perf_lab_cpu     |             | active |                 |            | 00:01:34.074735 | SELECT sum(length(md5(g::text)))        +
      |                |            |          |               |                  |             |        |                 |            |                 | FROM generate_series(1, 100000000) AS g;
(1 row)

(END)
```

这份快照可以这样解读：

- `pid = 8651` 是执行实验 SQL 的 PostgreSQL backend 进程，可在同一主机用作 `pidstat` 和 `perf` 的目标 PID；实际实验应使用自己的 PID。
- `backend_type = client backend` 表示客户端连接对应的后端进程；`leader_pid` 为空表示该进程不是并行 worker。
- `usename`、`datname` 和 `application_name` 表明这是 `postgres` 用户连接 `perf_ebpf_lab` 数据库、名称为 `perf_lab_cpu` 的会话。`client_addr` 为空与本实验通过 Unix socket 本地连接一致。
- `state = active` 表示会话正在执行命令。`wait_event_type` 和 `wait_event` 为空表示取快照时未报告等待事件；单凭这一点不能证明进程正在使用 CPU，应结合 `pidstat` 和 `perf` 的采样结果。
- `query_age` 约为 1 分 34 秒，是查询开始至本次观察的经过时间，并非 CPU 时间；`query` 显示正在执行的 MD5 负载。行尾的 `+` 是 `psql` 对多行字段的显示标记。

如果结果底部显示 `(END)`，说明 `psql` 正在使用分页器，按 `q` 返回 `psql` 提示符；这不会退出数据库连接。

完成 SQL 观察后，在 `psql` 中输入 `\q` 返回 Linux shell，再执行后面的 `perf` 命令。

结论：PID 8651 的会话正在执行实验中的 MD5 查询。结合 `pidstat` 确认 CPU 使用情况，再用 `perf` 分析热点。短查询可能在采样前结束；若目标 PID 是后台进程，则结合 `backend_type`、日志和维护任务分析。旧版本 PostgreSQL 可能没有 `leader_pid` 列。

### 2. 用 perf 查看 CPU 热点

在负载仍运行时，将 `PID` 换成当前 **PostgreSQL 进程 PID**，采集 30 秒；若负载已结束，先重新运行脚本并使用新的 PID：

```bash
PID=9122
sudo perf record -F 99 -g -p "$PID" -- sleep 30
sudo perf report --stdio --sort comm,dso,symbol | head -80
```

`perf.data` 写在当前目录；`perf report` 的百分比是所采样 CPU 样本占比，并非查询总耗时占比。重点看 PostgreSQL 自身、扩展、libc 和内核中的热点及调用链：例如排序、表达式计算、正则或扩展函数热点可以作为进一步检查 SQL 和执行计划的线索，而不能仅凭函数名确定根因。检查多个高 CPU PID，尤其是并行 worker。

#### 本次实验输出分析

下面摘录了本次 `perf report` 的结果，保留主要调用链；原命令中的 `head -80` 只显示报告开头，并非完整报告：

```text
# Total Lost Samples: 0
# Samples: 2K of event 'task-clock:ppp'
# Event count (approx.): 29616161320
#
# Children      Self  Command   Shared Object          Symbol
    82.44%     0.00%  postgres  [unknown]              [.] 0x00002b4000000003
            |
            ---0x2b4000000003
               |
               |--69.13%--0x7d57735672b5
               |          |
               |           --68.96%--md5_text
               |                     |
               |                     |--65.18%--pg_md5_hash
               |                     |          |
               |                     |          |--28.85%--pg_cryptohash_init
               |                     |          |          |
               |                     |          |           --20.60%--EVP_MD_fetch
```

结果说明：

- `Samples: 2K` 表示约采集到 2000 个 `task-clock:ppp` 事件样本，`Total Lost Samples: 0` 表示报告中记录的丢失样本数为零。`task-clock` 是软件事件，结果反映此次采样窗口中目标进程的 CPU 时间分布。
- 调用链中出现 `md5_text`、`pg_md5_hash` 和 `pg_cryptohash_init`，与实验 SQL 反复执行 `md5(g::text)` 的行为一致。`EVP_MD_fetch` 等符号显示调用链还涉及 OpenSSL 的摘要算法获取过程。
- `Children` 包含自身及后代调用的样本开销，`Self` 表示归到该符号自身的样本开销。顶层未知地址的 `82.44% Children` 和 `0.00% Self` 不代表这个未知地址自身消耗了 82.44% 的 CPU。调用链中的百分比相互包含，不能直接相加；它们不是整机 CPU 使用率或 SQL 总耗时占比。
- `[unknown]` 和十六进制地址说明部分符号或调用栈没有解析出来；`0.00% Self` 也不能证明该地址没有执行。输出经过截断，因此不能仅凭这一段判断完整热点排名。

**结论：这次采样支持 CPU 时间主要花在实验中的 MD5 相关调用路径上，与 `pg_stat_activity` 中观察到的 SQL 一致。** 如果要进一步区分具体函数的自身开销，可先不使用 `head` 查看完整报告，并检查匹配的 PostgreSQL、OpenSSL 调试符号和栈展开方式。

符号显示为地址或调用链不完整时，检查 PostgreSQL 二进制及扩展是否有匹配的调试符号、内核符号权限和栈展开支持；可视环境尝试 `--call-graph dwarf`，但它可能产生更高开销和更大的文件。性能计数器不可用时，可检查本机 `perf list` 及权限；不要把无样本直接解释为没有负载。

确定 SQL 后，在合适的环境检查计划：

```sql
EXPLAIN (ANALYZE, BUFFERS) SELECT ...;
```

`ANALYZE` 会实际执行语句并增加负载；写操作可能改变数据。先评估影响，优先在可复现环境执行，不能安全执行时先用不带 `ANALYZE` 的 `EXPLAIN`。结合实际行数、估算偏差、扫描、排序和缓冲区访问决定是否调整 SQL、索引或统计信息。

### 实验结束与验证

等待查询完成或在终端 A 按 `Ctrl+C`。脚本结束后连接自动关闭，会话设置也随之失效。再次运行 `pidstat -u -p PID 1 3`（替换为实际 PID）；脚本退出后 PID 消失是预期结果。`perf.data` 保存在采样时所在目录，确认不再需要后删除。

### 可选：使用 `pg_stat_statements` 查看 SQL 统计

`pg_stat_statements` 是 PostgreSQL 扩展，用于汇总 SQL 的执行次数、累计和平均执行时间等统计。它和查看当前活动快照的 `pg_stat_activity` 不同：参数值不同但结构相同的 SQL 通常会归一化后合并统计，数据从统计重置开始累计，并非当前 CPU 排名。排查故障时应比较故障窗口前后的增量。

本节配置可能需要重启 PostgreSQL，应在完成 CPU 采样后进行。先在 Linux shell 执行 `sudo -u postgres psql -d perf_ebpf_lab`，进入实验数据库，再检查扩展是否可用、是否已预加载：

```sql
SELECT name, default_version, installed_version
FROM pg_available_extensions
WHERE name = 'pg_stat_statements';

SHOW shared_preload_libraries;
```

例如，本次实验的检查结果为：

```text
        name        | default_version | installed_version
--------------------+-----------------+-------------------
 pg_stat_statements | 1.12            |
(1 row)

 shared_preload_libraries
--------------------------

(1 row)
```

这表示扩展文件已可用，默认版本为 `1.12`，但 `installed_version` 为空，说明尚未在当前数据库创建扩展；`shared_preload_libraries` 为空，说明还未配置预加载。按下面步骤设置预加载、重启 PostgreSQL，再在 `perf_ebpf_lab` 数据库中创建扩展。

若查询不到扩展，需先安装与当前 PostgreSQL 版本匹配的扩展文件；本实验的 Ubuntu 安装步骤包含 `postgresql-contrib`。若 `shared_preload_libraries` 已包含 `pg_stat_statements`，直接在 `perf_ebpf_lab` 数据库中执行 `CREATE EXTENSION IF NOT EXISTS pg_stat_statements;`。

若尚未预加载，需配置并重启实例。本实验使用独立测试机；在 `shared_preload_libraries` 当前值为空时，可在 `psql` 中执行：

```sql
ALTER SYSTEM SET shared_preload_libraries = 'pg_stat_statements';
```

如果当前值不为空，必须保留原有项目并加入 `pg_stat_statements`；`ALTER SYSTEM SET` 会覆盖整个设置。然后输入 `\q` 退出，在 Linux shell 重启并重新连接：

```bash
sudo systemctl restart postgresql
sudo -u postgres psql -d perf_ebpf_lab
```

重启会断开现有连接，请先结束实验负载。连接后检查预加载配置并在当前数据库创建扩展：

```sql
SHOW shared_preload_libraries;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
```

如果查询时报 `relation "pg_stat_statements" does not exist`，确认连接的是 `perf_ebpf_lab`，并在该数据库执行上面的 `CREATE EXTENSION`；扩展对象需要在每个要查询的数据库中分别创建。若报 `pg_stat_statements must be loaded via shared_preload_libraries`，检查预加载配置并确认实例已重启。

启用后，可按累计和平均执行时间寻找高成本 SQL：

```sql
SELECT queryid, calls, total_exec_time, mean_exec_time, rows, query
FROM pg_stat_statements
ORDER BY total_exec_time DESC
LIMIT 20;
```

`calls` 是执行次数，`total_exec_time` 和 `mean_exec_time` 分别是累计和平均执行时间，单位为毫秒。扩展启用前的执行不会补入统计；可重新运行实验负载后查询，运行中的语句需结束后才会计入执行统计。列名因 PostgreSQL/扩展版本而异。连接池可能改变客户端与后端的对应关系。

例如，本次实验得到以下结果：

```text
       queryid        | calls | total_exec_time | mean_exec_time | rows |                                query
----------------------+-------+-----------------+----------------+------+---------------------------------------------------------------------
 -1118924422343236163 |     1 |      100.596479 |     100.596479 |    0 | CREATE EXTENSION IF NOT EXISTS pg_stat_statements
 -6958305418817088184 |     2 |        0.215144 |       0.107572 |    9 | SELECT queryid, calls, total_exec_time, mean_exec_time, rows, query+
                      |       |                 |                |      | FROM pg_stat_statements                                            +
                      |       |                 |                |      | ORDER BY total_exec_time DESC                                      +
                      |       |                 |                |      | LIMIT $1
  6523976577614373293 |     1 |        0.023905 |       0.023905 |    0 | SET max_parallel_workers_per_gather = $1
  1118601638405551409 |     1 |         0.02093 |        0.02093 |    0 | SET statement_timeout = $1
 -4078663784810584269 |     1 |        0.020128 |       0.020128 |    1 | SELECT pg_backend_pid()
 -2837621813649206874 |     1 |        0.012624 |       0.012624 |    0 | SHOW shared_preload_libraries
 -6638236131011848862 |     1 |        0.011852 |       0.011852 |    0 | SET application_name = $1
```

这份结果中累计耗时最长的是创建扩展的语句，执行一次约 100.60 毫秒；查询统计视图的语句执行了两次，累计约 0.215 毫秒、平均约 0.108 毫秒，累计返回 9 行。其余会话设置和 PID 查询各执行一次，耗时均低于 0.03 毫秒。`LIMIT $1` 等占位符表示语句中的常量被归一化，便于汇总结构相同的 SQL。

**结论：结果中尚未出现 MD5 负载查询，因此不能据此分析该查询的累计耗时。** 查询仍在运行、在扩展启用前运行，或者因超时、取消等错误结束，都可能导致它没有出现在这里；失败或取消的语句通常不会计入成功执行统计。先在另一个 `psql` 会话中检查：

```sql
SELECT pid, state, wait_event_type, wait_event, query
FROM pg_stat_activity
WHERE application_name = 'perf_lab_cpu';
```

如果没有该会话，检查运行脚本的终端是否显示超时或取消错误。可以暂时减小脚本中 `generate_series` 的上限，重新运行，等查询正常结束后再查看统计。实际需要的上限取决于机器性能。

## 场景 2：查询慢，但 CPU 不高

### 实验：用行锁制造慢查询

先在终端 C 执行 `sudo -u postgres psql -d perf_ebpf_lab` 连接数据库，再创建实验数据。若 schema 已存在，`CREATE SCHEMA` 会报错，停止并检查后换名；不要继续使用已有对象。

```sql
CREATE SCHEMA perf_ebpf_lab;
CREATE TABLE perf_ebpf_lab.accounts (id integer PRIMARY KEY, balance integer NOT NULL);
INSERT INTO perf_ebpf_lab.accounts VALUES (1, 100);
```

终端 A 运行 `sudo -u postgres psql -d perf_ebpf_lab` 连接相同数据库，然后持有行锁，不要退出或提交：

```sql
SET application_name = 'perf_lab_blocker';
BEGIN;
UPDATE perf_ebpf_lab.accounts SET balance = balance + 1 WHERE id = 1;
SELECT pg_backend_pid();
-- 保持事务打开；此时等待终端 B 和 C 完成观察。
```

终端 B 同样运行 `sudo -u postgres psql -d perf_ebpf_lab` 连接数据库，开启计时并尝试更新同一行：

```sql
SET application_name = 'perf_lab_waiter';
SET statement_timeout = '180s';
SET lock_timeout = '0';
\timing on
SELECT pg_backend_pid();
UPDATE perf_ebpf_lab.accounts SET balance = balance + 10 WHERE id = 1;
```

B 的 UPDATE 应保持等待，直到 A 释放锁或 180 秒超时。现在在终端 C 执行以下检查，重复观察，并记录 waiter 的 PID：

```sql
SELECT pid, application_name, state, wait_event_type, wait_event,
       pg_blocking_pids(pid) AS blocking_pids, query
FROM pg_stat_activity
WHERE application_name IN ('perf_lab_blocker', 'perf_lab_waiter');
```

预期 waiter 为 `active`、`wait_event_type = Lock`，`blocking_pids` 包含 blocker 的 PID；blocker 通常为 `idle in transaction`。waiter 的具体锁事件可能随版本和执行路径变化。通过 Linux 终端运行 `pidstat -u -p <waiter的PID> 1 5`（替换 PID，勿输入尖括号），其 CPU 通常很低；接着在等待期间运行下文的 `offcputime` 和阻塞链查询。如果 B 超时，先检查 A 的事务仍打开，然后重新运行 B 的 UPDATE。该实验验证锁等待，不会保证产生磁盘或调度延迟。

保持终端 A 的事务打开、终端 B 继续等待，先完成下面的锁等待和 off-CPU 观察。需要运行 Linux 命令时，可另开终端，或在终端 C 退出 `psql` 后执行。

### 通用排查

低 CPU 可能是锁、存储、网络、调度或客户端等待，也可能是单核繁忙被整机平均值掩盖。先在慢查询发生时多次检查活动会话：

```sql
SELECT pid, usename, application_name, state,
       now() - query_start AS query_age,
       wait_event_type, wait_event, pg_blocking_pids(pid) AS blocking_pids,
       query
FROM pg_stat_activity
WHERE state = 'active'
ORDER BY query_start;
```

等待事件是瞬时快照；反复采样才能了解主要等待。常见方向：`Lock` 检查阻塞链；`IO` 检查数据文件和 WAL I/O；`LWLock` 检查内部共享资源竞争；`Client` 检查客户端读取和网络。具体事件含义以对应 PostgreSQL 版本文档为准。

### 1. 排查锁等待

```sql
SELECT blocked.pid AS blocked_pid, blocked.wait_event,
       now() - blocked.query_start AS blocked_query_age,
       blocked.query AS blocked_query,
       blocker.pid AS blocking_pid, blocker.state AS blocking_state,
       now() - blocker.xact_start AS blocking_transaction_age,
       blocker.query AS blocking_query
FROM pg_stat_activity AS blocked
CROSS JOIN LATERAL unnest(pg_blocking_pids(blocked.pid)) AS b(pid)
JOIN pg_stat_activity AS blocker ON blocker.pid = b.pid
ORDER BY blocked.query_start;
```

检查阻塞事务、应用和事务持续时间，尤其是 `idle in transaction`。阻塞会话显示的 SQL 可能只是其最近一条语句，不一定是取得锁的语句。先与业务方确认再处理事务；不要直接终止会话。

### 2. 用 eBPF 观察 off-CPU 栈

```bash
# BCC Python 版示例：统计指定 PostgreSQL PID 的 30 秒离 CPU 时间
sudo offcputime-bpfcc -p 12345 30
```

输出按栈聚合，数值通常为微秒总量，不是单次延迟或 CPU 使用率。关注占比高的栈：例如磁盘相关栈、锁/等待原语或 socket 等待，再与 PostgreSQL 等待事件关联。off-CPU 时间也可能包含可运行但尚未获调度的时间；栈只能提供线索，不能直接证明具体 SQL 或根因。部分版本参数、符号和用户态栈支持不同，以本机 `--help` 为准。

### 3. 区分存储延迟和调度延迟

```bash
# 块设备 I/O 延迟直方图：每 1 秒输出一次，共 10 次；单位毫秒
sudo biolatency-bpfcc -m 1 10
# CPU 运行队列等待时间直方图：每 1 秒输出一次，共 10 次；默认微秒
sudo runqlat-bpfcc 1 10
```

这两个示例是**主机级**统计，不限定 PostgreSQL；块 I/O 不包含所有文件系统、网络存储或缓存路径，延迟也不等于单条 SQL 的耗时。与同一时间的 `iostat -xz 1`、设备映射及 PostgreSQL I/O 等待结合，确认是否为目标数据目录或 WAL 所在设备；关注尾延迟和基线差异。`runqlat` 高说明任务等待 CPU 调度，结合主机负载判断；系统平均 CPU 低并不能排除单核瓶颈。

行锁实验用于观察锁等待，不保证产生明显的磁盘或调度延迟；这两条命令主要用于排查其他慢查询场景。

如果数据库端没有明显等待，检查连接池排队、网络往返、客户端消费结果速度和应用侧计时。必要时在安全环境用 `EXPLAIN (ANALYZE, BUFFERS)` 复现，并检查实际执行计划与缓冲区访问。将 PostgreSQL 快照、eBPF 直方图及应用时间线对齐后再验证改动效果。

### 实验结束与清理

观察结束后，在终端 A 执行 `ROLLBACK;` 释放锁。终端 B 的 UPDATE 应立即完成并显示包含等待时间的耗时；它在默认自动提交模式下会提交自己的更新。终端 C 再检查 `pg_blocking_pids` 是否为空，确认实验无其他用途后执行 `DROP SCHEMA perf_ebpf_lab CASCADE;`。退出 A、B、C 的 `psql`。若中途取消，先在 A 执行 `ROLLBACK;`，必要时在 B 取消等待，然后再清理 schema；不要在仍被锁阻塞时执行清理。

确认整个实验数据库不再需要后，可在 shell 中执行 `sudo -u postgres dropdb perf_ebpf_lab`；这会删除该数据库中的所有对象。

## 参考资料

- [PostgreSQL 统计与等待事件](https://www.postgresql.org/docs/current/monitoring-stats.html)、[pg_blocking_pids](https://www.postgresql.org/docs/current/functions-info.html)
- [pg_stat_statements](https://www.postgresql.org/docs/current/pgstatstatements.html)
- [perf record 手册](https://man7.org/linux/man-pages/man1/perf-record.1.html)、[perf report 手册](https://man7.org/linux/man-pages/man1/perf-report.1.html)
- BCC：[offcputime 示例](https://github.com/iovisor/bcc/blob/master/tools/offcputime_example.txt)、[biolatency 示例](https://github.com/iovisor/bcc/blob/master/tools/biolatency_example.txt)、[runqlat 示例](https://github.com/iovisor/bcc/blob/master/tools/runqlat_example.txt)
