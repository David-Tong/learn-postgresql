# CloudNativePG 集群管理与主实例选举

pg_auto_failover ????? [pg_auto_failover ??](../pg_auto/pg-auto.md)?

Patroni 对应内容见 [Patroni 文档](../patroni/patroni.md)。

本文以本仓库的 [CloudNativePG 实验](../../../provision/cnpg/deploy-postgresql.md)为例，介绍 1.24 版本如何管理 PostgreSQL 集群。这里的 Cluster 是 Kubernetes 自定义资源，不是另一个 PostgreSQL 数据库软件。

本文先介绍组件和常用查看命令，再解释内部工作方式、故障转移以及维护和排查。执行命令需要相应的 Kubernetes 权限。

## 使用了哪些软件？

- **PostgreSQL** 提供数据库、WAL 和原生物理流复制。本实验期望一个主实例和两个副本。
- **CloudNativePG Operator** 运行在 Kubernetes 中，观察 Cluster 资源和实例状态，协调创建、故障转移及切换。
- **实例管理器**运行在每个 PostgreSQL Pod 内，与 Operator 配合管理本地 PostgreSQL 进程和实例角色。
- **Kubernetes API** 保存集群的期望状态和状态信息；Operator 使用它协调实例和 Service。CloudNativePG 不需要另装 pg_auto_failover、Patroni、repmgr 或独立的 etcd 来管理这个集群。

CloudNativePG 的高可用控制由 Operator 和实例管理器实现；它不是在后台调用 `pg_autoctl`。Kubernetes 自身依赖可用的控制平面和 API，数据库副本数也不能代替 Kubernetes 控制平面的高可用。参见[架构说明](https://cloudnative-pg.io/documentation/1.24/architecture/)和[常见问题](https://cloudnative-pg.io/documentation/1.24/faq/)。

## 检查集群状态

```shell
kubectl get cluster pg-cluster -n postgres-lab
kubectl describe cluster pg-cluster -n postgres-lab
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -o wide
kubectl get pvc -n postgres-lab -o wide
kubectl get events -n postgres-lab --sort-by=.metadata.creationTimestamp
```

检查期望实例数与就绪实例数、Pod 状态和 PVC 是否为 `Bound`。`describe` 和事件有助于定位调度、存储、镜像或数据库启动问题。不要直接删除 PVC 排查，因为可能导致数据丢失。

## 有没有类似 pg_autoctl 的命令？

有。CloudNativePG 提供 `kubectl cnpg` 插件，用于查看和管理 Cluster；它操作 Kubernetes 中的资源，并非 `pg_autoctl` 的兼容命令。插件需要单独安装。在能访问集群且具备相应权限的终端运行：

```shell
kubectl cnpg status pg-cluster -n postgres-lab
kubectl get cluster pg-cluster -n postgres-lab
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -L cnpg.io/instanceRole
kubectl cnpg --help
```

`status` 展示主实例、实例状态和复制信息；`kubectl get cluster` 可在没有插件时查看概况。需要更详细信息时运行 `kubectl cnpg status pg-cluster -n postgres-lab -v`。

### 安装插件

插件不是 `kubectl` 的内置命令。如果提示 `unknown command "cnpg" for "kubectl"`，说明插件未安装或不在 `PATH` 中；这不表示数据库集群有问题。

Windows x64 安装方法：

1. 在 [CloudNativePG 1.24.4 发布页](https://github.com/cloudnative-pg/cloudnative-pg/releases/tag/v1.24.4)下载 `kubectl-cnpg_1.24.4_windows_x86_64.tar.gz`。其他架构请选择对应文件；插件版本应与 Operator 相同或更新。
2. 解压，将 `kubectl-cnpg.exe` 放到 `PATH` 中的目录，例如 `kubectl.exe` 所在目录。
3. 重新打开 Git Bash，验证插件并查看状态：

   ```shell
   kubectl cnpg --help
   kubectl cnpg status pg-cluster -n postgres-lab
   ```

插件安装在运行 `kubectl` 的电脑上，不会安装或修改集群中的 Operator。未安装插件时，仍可使用上面的 `kubectl get` 和 `describe`。更多安装方式见[官方插件文档](https://cloudnative-pg.io/documentation/1.24/kubectl-plugin/)。

### 实际输出示例与分析

下面是一次执行 `kubectl cnpg status pg-cluster -n postgres-lab` 的输出。它是当时的快照，实例角色、LSN 和延迟会随运行变化。

```text
Cluster Summary
Name                 postgres-lab/pg-cluster
System ID:           7715955281604931602
PostgreSQL Image:    ghcr.io/cloudnative-pg/postgresql:17.5
Primary instance:    pg-cluster-1
Primary start time:  2026-12-05 22:48:07 +0000 UTC (uptime 8h52m22s)
Status:              Cluster in healthy state
Instances:           3
Ready instances:     3
Size:                229M
Current Write LSN:   0/C000000 (Timeline: 1 - WAL File: 00000001000000000000000C)

Continuous Backup status
Not configured

Streaming Replication status
Replication Slots Enabled
Name          Sent LSN   Write LSN  Flush LSN  Replay LSN  Write Lag  Flush Lag  Replay Lag  State      Sync State  Sync Priority  Replication Slot
----          --------   ---------  ---------  ----------  ---------  ---------  ----------  -----      ----------  -------------  ----------------
pg-cluster-2  0/C000000  0/C000000  0/C000000  0/C000000   00:00:00   00:00:00   00:00:00    streaming  async       0              active
pg-cluster-3  0/C000000  0/C000000  0/C000000  0/C000000   00:00:00   00:00:00   00:00:00    streaming  async       0              active

Instances status
Name          Current LSN  Replication role  Status  QoS         Manager Version  Node
----          -----------  ----------------  ------  ---         ---------------  ----
pg-cluster-1  0/C000000    Primary           OK      BestEffort  1.24.4           slave3
pg-cluster-2  0/C000000    Standby (async)   OK      BestEffort  1.24.4           slave2
pg-cluster-3  0/C000000    Standby (async)   OK      BestEffort  1.24.4           slave
```

**集群概况：** `postgres-lab/pg-cluster` 表示命名空间和 Cluster 名称；`System ID` 是 PostgreSQL 数据库集群的系统标识，同一物理复制集群的实例共享它。镜像标签为 PostgreSQL `17.5`。当时的主实例是 `pg-cluster-1`，启动时间为 UTC 时间，`uptime` 是查询时的运行时长。`Cluster in healthy state`、`Instances: 3` 和 `Ready instances: 3` 表示当时三个期望实例均已就绪。`Size: 229M` 是插件报告的集群大小指标，不是 PVC 剩余容量或 NFS 后端剩余空间。

`Current Write LSN: 0/C000000` 是主实例当前 WAL 写入位置；括号给出时间线 `1` 和对应 WAL 文件名。时间线用于区分恢复或提升后可能产生的不同 WAL 历史；不能只凭这里的值判断历史上是否发生过故障。

**备份：** `Continuous Backup status: Not configured` 表示没有配置 CloudNativePG 连续备份。这份输出不能证明存在可恢复的独立备份；在存放重要数据前，应配置备份并演练恢复。

**流复制：** 两个副本均显示 `streaming` 和 `async`，且 `Replication Slot` 为 `active`，说明查询时复制连接正在流式传输并使用复制槽。`Sync Priority: 0` 表示没有同步副本优先级；两个副本均是异步副本，主实例提交事务时不等待它们确认，因此故障时仍可能丢失尚未复制的事务。

两行的 `Sent LSN`、`Write LSN`、`Flush LSN`、`Replay LSN` 都与主实例报告的 `0/C000000` 相同，说明这些报告位置在该次采样时一致。三个延迟列显示 `00:00:00`，但这只是插件当时的显示，不能保证未来始终没有延迟，也不能单凭它区分数据库返回的零值与空值；需要时直接运行 [SQL 查询](../postgresql.md#查看-wal-复制延迟)并持续观察。

**实例：** `pg-cluster-1` 是主实例，`pg-cluster-2` 和 `pg-cluster-3` 是异步副本；三个实例均报告 `OK`，实例管理器版本均为 `1.24.4`。它们分别位于 `slave3`、`slave2` 和 `slave`，即当前分布在三个不同 Kubernetes 节点；这本身不能证明节点、电源、网络或 NFS 后端处于独立故障域。`QoS: BestEffort` 是 Kubernetes 的 Pod 服务质量等级，表示该 Pod 的容器没有设置 CPU 或内存 requests 和 limits；资源紧张时属于较易被驱逐的类别。资源配置应结合实际节点容量和工作负载评估。

## 查看主实例和服务

```shell
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -L cnpg.io/instanceRole -o wide
kubectl get svc -n postgres-lab -o wide
kubectl get endpoints pg-cluster-rw -n postgres-lab
```

Pod 标签中的 `primary` 表示当前主实例，`replica` 表示副本。`pg-cluster-rw` 是读写服务，其 endpoints 应包含当前就绪主实例。主实例切换后，服务后端会变化，已有连接可能中断，客户端需要重新连接。若创建了 NodePort，也应检查其选择器与 `pg-cluster-rw` 一致。

## 集群软件怎样工作？

可以把它理解为两条配合的工作路径：**控制路径**负责决定和协调实例的状态，**数据路径**负责处理 SQL 和复制数据库变更。

```text
控制路径：
  管理员 / kubectl cnpg
          │ 创建或修改 Cluster
          ▼
  Kubernetes API ◄────► CloudNativePG Operator
          ▲                       │ 创建和协调 Pod、PVC、Service
          │ 状态和期望角色         ▼
          └──────────── 每个 Pod 的实例管理器
                                  │ 启动、停止和管理
                                  ▼
                              PostgreSQL

数据路径：
  应用 ──► pg-cluster-rw Service ──► PostgreSQL 主实例
                                        │
                              PostgreSQL WAL 流复制
                                   ┌────┴────┐
                                   ▼         ▼
                                 副本       副本
```

图中的箭头表示职责和主要数据流，不表示每条消息都直接经过 Operator。应用的 SQL 和副本的 WAL 流量由 PostgreSQL 处理，不经过 Operator 转发。每个实例使用自己的数据 PVC；本实验的三个 PVC 使用同一个名为 `nfs-client` 的存储类，但实际底层故障域取决于存储和 Kubernetes 部署。

### 声明希望运行的集群

管理员把 [cluster.yaml](../../../provision/cnpg/cluster.yaml) 提交给 Kubernetes API。文件里的 `kind: Cluster` 是 CloudNativePG 定义的资源类型，`spec` 描述期望状态：例如 `instances: 3` 要求三个 PostgreSQL 实例，`bootstrap.initdb` 指定首次初始化的数据库和用户，`storage` 指定每个实例的数据卷配置。它本身不运行数据库，也不是 Kubernetes 自身的集群对象。

Operator 持续观察 Cluster 和相关资源，把实际状态与期望状态比较，并逐步执行需要的操作；这个过程叫**协调**（reconciliation）。例如期望三个实例而实际实例尚未建齐时，Operator 会继续协调创建。协调不是一次命令执行完就结束，遇到资源不足等问题也可能等待并重试。

### 创建实例和初始化数据

Operator 使用自己的控制器管理 PostgreSQL Pod 和 PVC，而不是通过 StatefulSet 管理。Kubernetes 负责调度 Pod、挂载存储；实例的创建与角色由 Operator 协调。本实验通过 `initdb` 初始化第一个 PostgreSQL 实例和 `appdb`，再建立副本。副本需要取得初始数据，之后通过 PostgreSQL 原生物理复制持续接收 WAL；三个实例并不是分别初始化出三份互不相关的数据库。

每个数据库 Pod 的主容器以 CloudNativePG **实例管理器**为 PID 1。它启动并管理该 Pod 内的 PostgreSQL 进程，配合 Operator 执行角色变化，并为 Kubernetes 启动、存活和就绪探针提供检查。探针结果帮助 Kubernetes 和 Operator 判断实例是否可用；具体行为取决于故障类型和配置。



### 正常处理请求和复制

应用通过 `pg-cluster-rw` Service 连接当前主实例。主实例执行写入并产生 WAL；副本通过流复制接收 WAL，在各自的数据目录中回放。Operator 管理 Service 和实例角色，使读写入口在主实例切换后指向新的主实例；切换期间连接可能中断，应用应支持重连。

本实验未配置同步复制，因此主实例提交成功不意味着两个副本都已收到该事务。副本延迟和复制槽可按 [PostgreSQL 集群管理](../postgresql.md#查看-wal-复制延迟)中的查询观察。

### 状态变化和恢复

实例管理器、探针、Kubernetes 资源状态和 PostgreSQL 复制信息提供运行状态；Operator 根据观察结果继续协调。例如副本出现问题时，它会尝试恢复期望的副本状态；主实例故障时则进入下文的故障转移流程。实际恢复能否完成取决于 API、存储、网络和可用副本等条件。

Operator 或 Kubernetes API 暂时不可用时，已经运行的 PostgreSQL 进程可能继续服务，但依赖控制面的协调和自动故障转移会受影响；恢复后 Operator 会重新协调。它不能替代数据库备份、存储可靠性和 Kubernetes 控制平面高可用。

参见 [CloudNativePG 1.24 实例管理器](https://cloudnative-pg.io/documentation/1.24/instance_manager/)、[自定义 Pod 控制器](https://cloudnative-pg.io/documentation/1.24/controller/)和[架构文档](https://cloudnative-pg.io/documentation/1.24/architecture/)。

## 登录 Pod 查看进程和 sidecar

下面以状态输出示例中的 `pg-cluster-1` 为例；实际操作前先确认 Pod 名称和角色，主实例切换后名称可能变化。运行账号需要查看 Pod 和执行 `pods/exec` 的 Kubernetes 权限。

```shell
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -L cnpg.io/instanceRole
kubectl describe pod pg-cluster-1 -n postgres-lab
```

在 `describe` 输出中分别查看 `Init Containers` 和 `Containers`。初始化容器通常在主容器启动前执行初始化任务；`Containers` 列出常规运行容器，其中 `postgres` 是数据库主容器。若还有其他常规容器，可查看它们的名称、镜像和用途，判断是否存在用于日志、代理等工作的 sidecar。具体容器取决于实际 Pod 配置；不要假定每个 Pod 都有 sidecar。CloudNativePG 的实例管理器运行在 `postgres` 主容器内，**不是独立的 sidecar 容器**。

也可以分别列出容器名称：

```shell
kubectl get pod pg-cluster-1 -n postgres-lab -o jsonpath='{.spec.initContainers[*].name}'
kubectl get pod pg-cluster-1 -n postgres-lab -o jsonpath='{.spec.containers[*].name}'
```

以上两条命令分别列出初始化容器和常规容器；输出可能没有末尾换行。如果常规容器列表只有 `postgres`，则没有其他常规 sidecar 容器。初始化容器不应仅因出现在列表里就算作运行中的普通 sidecar；实际状态以 `describe` 为准。

进入 PostgreSQL 容器：

```shell
kubectl exec -it -n postgres-lab pg-cluster-1 -c postgres -- sh
```

在容器的 shell 中查看进程：

```shell
ps -ef
```

通常可看到 PID 1 的 CloudNativePG 实例管理器、由它启动的 PostgreSQL 主进程，以及 `checkpointer`、`walwriter` 等 PostgreSQL 后台进程。进程名和数量随版本、主副本角色及负载变化；不要把 PostgreSQL 后台进程当作独立容器。PID 1 的具体命令可进一步查看：

```shell
tr '\0' ' ' < /proc/1/cmdline
```

本实验的 PostgreSQL 17.5 镜像中，`ps -ef` 返回 `ps: not found`；切换到 `bash` 也不会安装 `ps`。可以在容器内通过 Linux 的 `/proc` 查看进程，无需修改镜像：

```shell
for f in /proc/[0-9]*/cmdline; do
  [ -r "$f" ] || continue
  printf '%s ' "${f%/cmdline}"
  tr '\0' ' ' < "$f"
  printf '\n'
done
```

输出中 `/proc/1` 对应容器内 PID 1，其命令通常包含 `/controller/manager instance run`；其他行可查找 `postgres` 及其后台进程。`cmdline` 可能因权限、进程退出或进程类型而为空或不可读；实际输出以容器为准。

Windows Git Bash 的交互终端如果遇到 TTY 问题，可以用下面的命令进入；`winpty` 是本机工具，须已安装：

```shell
winpty kubectl exec -it -n postgres-lab pg-cluster-1 -c postgres -- sh
```

输入 `exit` 退出容器。若其他镜像已安装 `ps`，也可以直接从本机查看进程，省去交互式 shell：

```shell
kubectl exec -n postgres-lab pg-cluster-1 -c postgres -- ps -ef
```

若发现其他常规容器，使用 `kubectl logs -n postgres-lab pg-cluster-1 -c <容器名称>` 查看其日志，必要时用 `kubectl exec ... -c <容器名称> -- sh` 进入；替换占位符且不要输入尖括号。容器通常有独立的 PID 命名空间，因此在 `postgres` 容器内的 `ps` 不一定能看到其他容器的进程；是否共享取决于 Pod 配置。初始化容器完成后通常无法再用 `exec` 进入，可通过 `describe` 和 `kubectl logs ... -c <初始化容器名称>` 查看状态与日志。

### 实际输出：集群管理和复制进程

下面摘取一次主实例容器中与 CloudNativePG 管理和物理复制直接相关的输出。`/proc/数字` 中的数字是容器 PID，会随重启和连接变化：

```text
/proc/1 /controller/manager instance run --status-port-tls --log-level=info
/proc/19 postgres -D /var/lib/postgresql/data/pgdata
/proc/461 postgres: pg-cluster: walsender streaming_replica 10.0.140.116(50112) streaming 0/C000000
/proc/833 postgres: pg-cluster: walsender streaming_replica 10.0.25.55(34058) streaming 0/C000000
```

- PID `1` 是 CloudNativePG 实例管理器，运行在 PostgreSQL 主容器内，负责本地 PostgreSQL 进程生命周期，并与 Operator 协调角色变化。它不是 Operator 本身，也不是 sidecar。
- PID `19` 是 PostgreSQL 主服务器进程（postmaster）；`-D` 后是数据目录。实例管理器启动并管理它，它再管理 PostgreSQL 的后台进程和连接进程。
- PID `461`、`833` 是 PostgreSQL 的 WAL 发送进程，各服务一个复制连接。`streaming_replica` 是复制连接使用的数据库角色；IP 和括号中的数字是副本连接的客户端地址和端口；`streaming` 表示正在流式发送，`0/C000000` 是进程标题显示的 WAL 位置。这里的 `pg-cluster` 是进程标题中的集群名称，不是另一个进程。

此前的 [SQL 输出](../postgresql.md#实际查询结果)中，相同 PID 和客户端地址分别对应 `pg-cluster-2`、`pg-cluster-3`；这个对应关系仅适用于当时快照。进程存在不代表复制没有延迟，也不能单凭发送位置判断副本已回放；请结合 `pg_stat_replication` 的 `replay_lsn` 等字段观察。归档进程也处理 WAL，但它面向归档和恢复，与复制发送进程不同，见[数据库后台进程](../../db-admin/database-management.md#postgresql-后台进程和连接示例)。

### 实际 Pod 描述示例

一次 `kubectl describe pod pg-cluster-1 -n postgres-lab` 的输出显示：

- **身份与位置：** Pod 属于 `postgres-lab` 命名空间，由 `Cluster/pg-cluster` 控制；当时 `cnpg.io/instanceRole=primary`，运行在节点 `slave3`（节点 IP `192.168.1.157`），Pod IP 为 `10.0.77.25`。这些角色和地址可能变化。
- **运行状态：** Pod 为 `Running`，`Ready`、`ContainersReady` 和 `Initialized` 均为 `True`；数据库容器重启次数为 0，事件列表为空。这是当时的状态快照，不能证明历史上没有故障或之后不会发生故障。
- **初始化容器：** `bootstrap-controller` 使用 CloudNativePG `1.24.4` 镜像，执行 `/manager bootstrap /controller/manager`，状态为 `Completed`、退出码 0。它已完成初始化，不是持续运行的 sidecar。
- **常规容器与进程：** `Containers` 只列出一个 `postgres` 容器，镜像为 PostgreSQL `17.5`；该 Pod 没有其他常规 sidecar。容器启动命令是 `/controller/manager instance run`，即实例管理器启动并管理 PostgreSQL；该输出列的是启动命令，具体进程可按上一节进入容器查看。
- **端口和探针：** 容器声明 5432（PostgreSQL）、9187（指标）和 8000（状态）端口；`Host Ports` 为 0 并不表示外部客户端可以通过节点同号端口访问。启动和存活探针检查 HTTPS `/healthz`，就绪探针检查 `/readyz`；周期均为 10 秒，就绪和存活探针失败阈值为 3，启动探针为 360。它们检查的是不同阶段，不要将阈值直接当作故障切换耗时。
- **存储：** `pgdata` 挂载 PVC `pg-cluster-1`，PostgreSQL 数据目录为 `/var/lib/postgresql/data/pgdata`。`scratch-data` 是随 Pod 生命周期存在的 `emptyDir`；`shm` 是内存型 `emptyDir`，挂载到 `/dev/shm`。服务账号凭据等通过 projected volume 挂载。
- **资源与节点：** `QoS Class: BestEffort` 表示该 Pod 没有 CPU 或内存 requests 和 limits；资源紧张时属于较易被驱逐的类别。两个 `NoExecute` 容忍项允许 Pod 对节点 `not-ready` 和 `unreachable` 污点各容忍 300 秒；这不是故障转移必然等待 300 秒的计时器。

## Operator 如何管理状态和故障转移？

### 状态放在哪里，谁负责什么？

Kubernetes API 保存 `Cluster` 资源：`spec` 是管理员声明的期望配置，例如 `instances: 3`；`status` 是运行期间记录的状态，例如集群阶段、当前主实例和目标主实例。`status` 由控制器等组件维护，可能随协调过程变化，不应当作手工修改的配置。Pod 的就绪状态、角色标签和 Service 等也是 Operator 观察和协调的 Kubernetes 资源。PostgreSQL 实际运行与复制状态则来自实例及其管理器，不能仅凭某一个字段判断整个集群。

Operator 持续通过 Kubernetes API 观察这些资源，在协调循环中比较期望状态与观察到的状态，然后更新资源或安排下一步。每个 Pod 内的实例管理器负责本地 PostgreSQL 的生命周期，并与 Operator 配合；Kubernetes kubelet 执行探针并维护 Pod 状态。Operator 决定集群层面的协调，实例管理器处理本实例的动作，PostgreSQL 负责实际 WAL 复制。状态更新和实际进程动作不是一个瞬间完成的事务，因此中间会出现过渡状态。

下面的只读命令可查看实际字段；字段取值和状态会随着操作变化：

```shell
kubectl get cluster pg-cluster -n postgres-lab -o yaml
kubectl describe cluster pg-cluster -n postgres-lab
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -L cnpg.io/instanceRole -o wide
kubectl get endpoints pg-cluster-rw -n postgres-lab
```

在 YAML 的 `spec` 和 `status` 中查找 `instances`、`currentPrimary`、`targetPrimary`、`phase` 等字段；具体输出以实际版本和状态为准。`currentPrimary` 和 `targetPrimary` 分别反映当前与目标主实例信息，在切换过程中可能不同。`describe` 和事件提供附加线索；`pg-cluster-rw` 的 endpoints 可帮助确认实际就绪后端。状态可能短暂不同步，需要连续观察，不要直接编辑 `status` 来触发切换。

### 示例：主实例所在节点故障

假设 `pg-cluster-1` 是主实例，`pg-cluster-2` 和 `pg-cluster-3` 是副本，主实例所在节点发生故障。以下是 CloudNativePG 1.24 描述的典型流程；每一步需要的时间取决于故障检测、节点、网络和存储状态。

1. **发现异常。** 主 Pod 或 PostgreSQL 无法正常提供服务时，就绪探针可能失败，或者 Kubernetes 将节点和 Pod 标记为不可用。Operator 在协调循环中观察到主实例不健康。短暂故障未必立刻导致切换：`spec.failoverDelay` 是检测到异常后推迟开始故障转移的时间，1.24 默认是 0 秒，不包括探针、节点故障检测和后续切换时间。
2. **进入故障转移。** Operator 将目标主实例标记为 `pending`，Cluster 进入 `Failing over` 阶段。这个中间状态要求旧主实例停止，并防止它重启后继续作为原主实例发送 WAL。能联系到旧主实例时，系统会尝试关闭它；节点完全不可达时不能假定关闭已立即完成，流程可能等待必要的状态确认。
3. **等待并选择副本。** 按官方流程，等待副本的 WAL 接收进程停止后，再进行选举。Operator 基于可用副本的状态和 WAL 进度选择最接近旧主实例的候选者；不是固定选择编号最小的 Pod，也不是三个 PostgreSQL 实例通过 Raft 多数票决定。若没有合适的副本或无法满足安全条件，恢复可能停在中间阶段。
4. **提升与更新入口。** 选中的副本由实例管理器协调提升为 PostgreSQL 主实例。Operator 继续协调 Cluster 状态和 Pod 角色，`pg-cluster-rw` Service 的就绪后端随之指向新主实例。在无可用主实例和后端更新期间，写入不可用，已有连接可能中断；应用需要重连。
5. **恢复旧主实例。** 原节点恢复后，旧实例不能继续作为独立主实例写入。Operator 尝试使它重新跟随新主实例，并可使用 `pg_rewind` 同步分叉的数据；能否自动恢复取决于实际数据、WAL 和存储条件，需要通过状态与日志确认。

关闭旧主实例时，1.24 文档说明会先尝试 PostgreSQL fast shutdown，等待时间由 `spec.switchoverDelay` 控制；超时或失败后可能执行 immediate shutdown。设置会影响恢复时间和数据丢失风险，不能把 `failoverDelay: 0` 理解为零中断。有关细节参见 [CloudNativePG 1.24 自动故障转移](https://cloudnative-pg.io/documentation/1.24/failover/)。

本实验使用异步复制；即使选出最接近的副本，主实例故障前已提交但尚未复制到该副本的事务仍可能丢失。计划内维护应使用下文的 `kubectl cnpg promote` 发起 switchover，而不是删除主 Pod 模拟故障。

### 哪些情况可能无法自动恢复？

如果 Operator 或 Kubernetes API 不可用，原有 PostgreSQL 进程可能继续服务，但依赖控制面的状态协调和自动故障转移可能无法进行。如果所有副本都不可用、节点或网络状态无法确认，或者共享存储发生故障，也不能保证自动切换成功。WAL 存储空间耗尽时，CloudNativePG 1.24 会针对检测到的情况避免触发可能使恢复复杂化的故障转移，需要先处理存储问题；检测依赖存储准确报告容量。参见[实例管理器文档](https://cloudnative-pg.io/documentation/1.24/instance_manager/)。

## 计划内切换主实例

计划维护时，可请求将指定副本提升为主实例：

```shell
kubectl cnpg promote pg-cluster <副本Pod名称> -n postgres-lab
```

该命令会触发实际切换，可能中断连接；先确认备份可恢复、目标副本健康且复制状态正常，并安排维护窗口。将占位符替换为实际副本 Pod 名称，不要输入尖括号。完成后重新运行 `status`，检查新主实例、服务后端和副本，并确认客户端能重新连接。故障转移通常由 Operator 自动处理，不需要运行此命令；不要直接用 `pg_ctl promote` 绕过 Operator。命令详情见[插件文档](https://cloudnative-pg.io/documentation/1.24/kubectl-plugin/)。

## 调整实例数

实例数由 Cluster 的 `spec.instances` 控制，Operator 根据配置协调实例。调整前先确认集群健康、备份可恢复，并检查节点资源和存储容量；本实验每个实例请求一个 1Gi PVC。扩容和缩容都可能影响负载和可用性，缩容前尤其要确认副本及数据保留策略。

```shell
kubectl edit cluster pg-cluster -n postgres-lab
```

在编辑器中调整 `spec.instances` 并保存后，用集群状态检查命令观察协调进度，并[检查复制状态](../postgresql.md#查看-wal-复制延迟)。例如从 `3` 增至 `4` 会增加一个实例及其存储需求。实验的 [cluster.yaml](../../../provision/cnpg/cluster.yaml) 仍记录原来的实例数；如果希望该变更长期保留，应同步更新清单，否则以后重新应用清单可能恢复原值。不要通过手动删除 Pod 或 PVC 代替规划好的缩容。

### 关注存储和 WAL

PVC 为 `Bound` 只说明卷已绑定，不代表后端有足够空间。本实验使用 NFS：在存储服务器检查导出目录所在文件系统的剩余空间、inode 和配额，并关注主实例及副本的使用情况。WAL 会占用空间；复制或归档异常可能使 WAL 积压，磁盘满会影响数据库运行。排查时先确认原因和恢复方案，不要手动删除 WAL 文件或 PVC。

有关部署和进一步排查，参阅[实验说明](../../../provision/cnpg/deploy-postgresql.md)、[自动故障切换](https://cloudnative-pg.io/documentation/1.24/failover/)及 [CloudNativePG 1.24 故障排查文档](https://cloudnative-pg.io/documentation/1.24/troubleshooting/)。

## 排查 Operator 和实例

```shell
kubectl get pods -n cnpg-system
kubectl logs -n cnpg-system deployment/cnpg-controller-manager --all-containers=true --tail=100
kubectl describe pod -n postgres-lab <Pod名称>
kubectl logs -n postgres-lab <Pod名称> --all-containers=true --tail=100
```

将 `<Pod名称>` 替换为实际名称，不要输入尖括号。若容器已重启，可在日志命令中添加 `--previous` 查看上一次运行的日志；未启动的容器可能没有日志。若 PVC 为 `Pending`，用 `kubectl describe pvc -n postgres-lab <PVC名称>` 查看事件。分享日志前移除凭据和敏感信息。

结合 Cluster 的状态、事件、Operator 日志和[复制状态查询](../postgresql.md#查看-wal-复制延迟)判断故障阶段。不要为了验证自动切换直接删除主 Pod；需要演练时，先制定独立测试环境和恢复方案。
