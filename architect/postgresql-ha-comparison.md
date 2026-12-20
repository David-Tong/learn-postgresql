# Patroni、pg_auto_failover 和 CloudNativePG 在 Kubernetes 上的高可用方案对比

本文将三种方案都放在 Kubernetes 中比较：建立一个包含主库和副本的 PostgreSQL 集群，观察主库故障时的 failover，以及维护时的 switchover。它们都使用 PostgreSQL 物理流复制，但集群状态的保存、选主和写入入口的管理方式不同。

本文以直接部署 Patroni、直接部署 pg_auto_failover、使用 CloudNativePG Operator 为例。前两者也可以由其他 Operator 或 Helm chart 封装，其资源名称和操作方式取决于具体发行版；下文中的资源名称是示意，不是现成安装包。命令中的 `postgres-lab` 为示例命名空间。

## 一、整体架构

| 比较项 | Patroni | pg_auto_failover | CloudNativePG |
| --- | --- | --- | --- |
| 数据库 Pod | 每个 Pod 运行 Patroni 和 PostgreSQL | 每个 Pod 运行 keeper（`pg_autoctl`）和 PostgreSQL | 每个 Pod 运行实例管理器和 PostgreSQL |
| 集群协调 | Patroni 可通过 Kubernetes API 使用 Endpoints 或 ConfigMap 作为 DCS | 单独的 monitor PostgreSQL 实例运行状态机 | Operator 与实例管理器通过 Kubernetes API 和 Lease 协调 |
| 建群入口 | 创建数据库工作负载、Service、配置、Secret 和 RBAC | 创建 monitor 和数据库工作负载、Service、配置及 Secret | 创建 `Cluster` 自定义资源，由 Operator 创建相关资源 |
| 自动 failover | leader 租约失效后，合格副本竞争 leader 锁 | monitor 根据健康检查及 keeper 状态驱动切换 | Operator 检测故障并协调副本提升 |
| 手动 switchover | `patronictl switchover` | `pg_autoctl perform switchover` | `kubectl cnpg promote` |
| 写入入口 | 需要配置与 leader 联动的 Service 或代理 | 需要额外实现主库发现和路由 | Operator 管理 `<cluster>-rw` Service |

三种方案都依赖 Kubernetes 的调度、网络和存储；使用 Kubernetes API 作为协调存储时，还直接依赖 API 的可用性。每个 PostgreSQL 实例需要自己的持久卷，多个 Pod 也需要分布到不同节点或可用区，否则节点故障可能同时影响所有副本。

## 二、如何建立集群

### 1. Patroni：用 Kubernetes API 保存集群状态

Patroni 的 DCS（Distributed Configuration Store，分布式配置存储）保存集群配置、成员状态和 leader 锁。在 Kubernetes 中，Patroni 可以直接使用 Kubernetes 对象作为 DCS，无须再单独部署 etcd；这里使用的是 Kubernetes 控制面提供的 API，控制面自身仍需要高可用。Patroni 支持通过 Endpoints 或 ConfigMap 保存状态，见[官方 Kubernetes 文档](https://patroni.readthedocs.io/en/latest/kubernetes.html)。

一个典型部署包含：

1. 构建或选择包含 PostgreSQL、Patroni 和 Kubernetes 客户端依赖的镜像。
2. 创建 ServiceAccount 和 RBAC，允许 Patroni 在本命名空间读取及更新所需 Pod 和 Endpoints 或 ConfigMap。权限应按所选模式和版本配置。
3. 创建配置和 Secret，指定相同的集群 `scope`、Kubernetes 命名空间和标签选择器；每个 Pod 使用唯一成员名及可访问的地址。Endpoints 模式还需要配置 Pod IP 和端口。
4. 创建 StatefulSet、每实例独立 PVC、节点间发现用的 Service，以及应用写入入口。StatefulSet 提供稳定身份和存储，不负责选主。
5. Patroni 通过 Kubernetes API 协调初始化：一个节点获得初始化权，默认执行 `initdb`；其他节点通常通过 `pg_basebackup` 克隆并跟随主库。

Endpoints 模式可以在同一次更新中维护 leader 信息和指向主库的地址。ConfigMap 模式下，leader 状态和连接入口的更新是不同操作，需要正确配置角色标签和 Service，或使用能检查 Patroni REST API 的代理。不要假定普通 Service 会自动识别 PostgreSQL 主库。

例如，假设 StatefulSet 名为 `patroni`，容器中有配置文件 `/etc/patroni/patroni.yml`：

```shell
kubectl -n postgres-lab get pods,pvc
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml list
```

实际 Pod、容器和配置路径以部署为准。首次初始化后，`bootstrap.dcs` 的动态配置已写入 DCS；后续修改这段本地配置不会自动更新已有集群，应使用 `patronictl edit-config` 等方式。

### 2. pg_auto_failover：在 Kubernetes 中运行 monitor 和 keeper

pg_auto_failover 的 monitor 是带 `pgautofailover` 扩展的独立 PostgreSQL 实例，负责保存节点注册信息并运行状态机。每个业务数据库 Pod 内的 keeper 负责管理本地 PostgreSQL，并向 monitor 报告状态。monitor 并不保存业务数据库的副本。参见[架构文档](https://pg-auto-failover.readthedocs.io/en/main/architecture.html)。

一个直接部署的典型过程是：

1. 创建包含所需 PostgreSQL、`pg_autoctl` 和 monitor 扩展的镜像，准备认证和 TLS Secret。
2. 将 monitor 作为独立工作负载运行，提供持久卷和稳定的 Kubernetes Service。Service 负责定位 monitor，并不自动复制或恢复 monitor 的数据库状态。
3. 将数据库节点部署为 StatefulSet，每个 Pod 使用独立 PVC 和稳定的、其他节点能解析访问的地址。keeper 连接 monitor 并注册到同一个 formation；第一个节点初始化，后续节点克隆并加入复制。
4. 配置主库发现和写入路由，例如由外部代理查询角色，或由可靠的控制器维护仅指向当前主库的 Service。不能让普通 Service 随机选中所有数据库 Pod。
5. 单独设计 monitor 故障恢复、旧 monitor 隔离、备份、跨故障域调度和网络策略。monitor 不可用时已有 PostgreSQL 连接可能继续工作，但无法正常协调新的自动切换。

官方为容器和 Kubernetes 环境提供声明式节点配置 `pg_autoctl_node.ini`；具体可用命令和字段依版本而定，见[节点配置文档](https://pg-auto-failover.readthedocs.io/en/main/ref/configuration.html)。下面仅展示如何在已有部署中查看状态，假设数据库 StatefulSet 为 `pgaf`，PGDATA 为 `/data/pg`：

```shell
kubectl -n postgres-lab get pods,pvc
kubectl -n postgres-lab exec pgaf-0 -- pg_autoctl show state --pgdata /data/pg
```

StatefulSet 重建 monitor Pod 不等于 monitor 本身已经高可用。尤其是永久丢失 monitor 后重建 monitor，需要先隔离旧 monitor 并按[官方恢复流程](https://pg-auto-failover.readthedocs.io/en/main/operations.html)重新注册节点。

### 3. CloudNativePG：创建 Cluster 自定义资源

先安装与 Kubernetes 兼容的 CloudNativePG Operator，准备 StorageClass、网络和足够的资源，然后声明 PostgreSQL 集群：

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: pg-demo
  namespace: postgres-lab
spec:
  instances: 3
  storage:
    size: 10Gi
```

```shell
kubectl apply -f cluster.yaml
kubectl -n postgres-lab get cluster pg-demo
kubectl -n postgres-lab get pods,pvc -l cnpg.io/cluster=pg-demo
kubectl -n postgres-lab cnpg status pg-demo
```

Operator 根据 `Cluster` 创建数据库 Pod、PVC、Secret 和 Service；默认通过 `initdb` 初始化，再建立副本。也可以从备份恢复或通过 `pg_basebackup` 引导。应用连接 `pg-demo-rw`，由 Operator 管理的 Service 指向当前可写主库。`kubectl cnpg` 是单独安装的插件。生产环境还需要配置存储类、故障域、安全、备份和监控。参见 [CNPG bootstrap](https://cloudnative-pg.io/docs/current/bootstrap/) 和本仓库的[部署实验](../provision/cnpg/deploy-postgresql.md)。

#### CloudNativePG 怎么管理集群状态？

CNPG 使用 Kubernetes API 保存并协调集群状态，主要由以下组件配合：

- **`Cluster.spec` 是期望状态**：用户声明实例数量、存储、PostgreSQL 配置等。例如 `instances: 3` 表示希望有三个实例。
- **`Cluster.status` 记录观察到的状态**：Operator 持续更新当前主实例、目标主实例、就绪实例数和集群阶段等信息。`currentPrimary` 与 `targetPrimary` 在切换过程中可以不同；这些字段由控制器维护，不应手动修改。
- **Operator 负责协调**：它观察 `Cluster`、Pod 等资源以及实例状态，通过不断执行调谐（reconciliation），创建或调整 Kubernetes 资源，并推进故障转移等操作。
- **每个数据库 Pod 的实例管理器负责本地执行**：它监控并管理本地 PostgreSQL，按照集群状态执行启动、停止、提升和跟随等操作。
- **Kubernetes Service 提供连接入口**：Operator 管理 `pg-demo-rw` 等 Service，使新的写连接指向主实例。Service 不保存数据库数据，也不负责选主。

可以这样理解一次调谐：用户在 `spec` 中要求三个实例 → Operator 观察 Pod 和实例状态 → 创建或调整资源 → 实例管理器执行本地操作 → Operator 更新 `status`。例如切换时，控制器更新目标主实例，相关实例管理器完成角色变化，状态和 Service 随后收敛。参见 [CNPG 集群状态说明](https://cloudnative-pg.io/documentation/current/operator_capability_levels/#current-status-of-the-cluster)。

从 **CNPG 1.30** 开始，每个 `Cluster` 还使用同名 Kubernetes `Lease` 协调主实例提升：候选实例必须持有租约才能提升，正常关闭的旧主会释放租约。Lease 和主实例隔离检查各有作用，不能只靠 Lease 判断网络分区下旧主已经停止写入。较早版本（包括本仓库实验使用的 1.24）没有这个同名主实例 Lease 机制；故障处理细节应查看实际版本的文档。参见 [1.30 升级说明](https://cloudnative-pg.io/docs/1.30/installation_upgrade/)和[故障转移说明](https://cloudnative-pg.io/docs/1.30/failover/)。

```shell
# 查看期望状态、实际状态和事件
kubectl -n postgres-lab get cluster pg-demo -o yaml
kubectl -n postgres-lab describe cluster pg-demo
kubectl -n postgres-lab cnpg status pg-demo

# CNPG 1.30 及以上：查看同名主实例 Lease
kubectl -n postgres-lab get lease pg-demo -o yaml
```

这些 Kubernetes 对象保存配置和协调信息，业务数据仍在各 PostgreSQL 实例的 PVC 中，通过 PostgreSQL 流复制同步。CNPG 不需要另装 Patroni 或 pg_auto_failover monitor，但 Kubernetes API 和控制面仍需可靠运行。

## 三、主库故障时如何 failover

假设当前主库所在 Pod 或节点故障，且至少一个副本可用：

### Patroni

Patroni 无法及时续约时，Kubernetes DCS 中的 leader 锁最终失效。副本检查自身和其他成员的状态及复制位置，合格节点竞争锁；获得锁的节点提升为主库，其他节点随后跟随。写入入口需要按部署方式更新。API 不可用会影响租约和选举，具体行为还受 DCS failsafe 等配置影响。参见 [Patroni 自动故障转移](https://patroni.readthedocs.io/en/latest/faq.html#automatic-failover)。

### pg_auto_failover

monitor 结合健康检查和 keeper 报告判断故障，推进有限状态机，让候选副本准备、选举和提升；其他节点随后跟随。候选优先级、复制位置、quorum 和网络分区状态影响选举及能否继续。写入入口的更新需要部署者另行实现。参见 [pg_auto_failover 架构](https://pg-auto-failover.readthedocs.io/en/main/architecture.html)。

### CloudNativePG

主实例持续不健康超过 `failoverDelay` 后，Operator 进入故障转移流程，协调停止旧主及副本 WAL 接收，选择合适副本提升；在 1.30 及以上版本中，实例管理器还使用 Kubernetes Lease 协调提升，`-rw` Service 随角色变化更新。旧节点不可达时，等待和隔离细节依版本与 Kubernetes 环境而异。参见 [CNPG 自动故障转移](https://cloudnative-pg.io/docs/current/failover/)。

故障恢复时间包括检测、等待旧主失去写入能力、选举、提升、路由更新和应用重连。Kubernetes 重建 Pod 不等同于数据库故障转移：重新调度需要等待存储重新挂载，原主恢复后也可能需要 `pg_rewind` 或重新克隆，才能作为副本加入。

## 四、计划维护时如何 switchover

切换前检查当前主库、目标副本健康状态和复制延迟，确认应用具备重连能力。以下名称均为示意；`kubectl exec` 如果 Pod 有多个容器，还需使用 `-c` 指定容器。

### Patroni

在集群健康时交互选择当前 leader 和目标副本；以下命令使用部署文档的 `patroni-lab`，`MSYS_NO_PATHCONV=1` 供 Git Bash 使用，PowerShell 中应省略：

```shell
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml list
MSYS_NO_PATHCONV=1 kubectl exec -i -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml switchover patroni-lab
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml list
```

`switchover` 面向健康集群；`patronictl failover` 面向异常情况，可能允许更危险的候选选择，有数据丢失风险。参见 [patronictl 文档](https://patroni.readthedocs.io/en/latest/patronictl.html)。

### pg_auto_failover

在能够连接 monitor 的 keeper Pod 中发起，由 monitor 协调：

```shell
kubectl -n postgres-lab exec pgaf-0 -- pg_autoctl show state --pgdata /data/pg
kubectl -n postgres-lab exec pgaf-0 -- pg_autoctl perform switchover --pgdata /data/pg --formation default --group 0
kubectl -n postgres-lab exec pgaf-0 -- pg_autoctl show state --pgdata /data/pg
```

在 pg_auto_failover 中，`perform switchover` 与 `perform failover` 是同义命令，不能按 Patroni 的命令名称直接类比；需要指定目标时，查阅实际版本的 `perform promotion` 用法。操作要求状态机处于合适的稳定状态。参见[手动切换说明](https://pg-auto-failover.readthedocs.io/en/main/how-to.html)。

### CloudNativePG

通过插件选择一个已就绪的副本：

```shell
kubectl -n postgres-lab cnpg status pg-demo
kubectl -n postgres-lab cnpg promote pg-demo pg-demo-2
kubectl -n postgres-lab cnpg status pg-demo
```

先从状态中确认目标实例确实是可提升的副本；Operator 协调切换和 Service 更新。不同版本对切换等待及强制操作的细节不同，不要随意使用 `--force`。参见 [CNPG 插件文档](https://cloudnative-pg.io/docs/current/kubectl-plugin/)。

## 五、数据安全与选型

异步复制时，主库已经确认、但尚未到达获选副本的事务可能丢失。同步复制可以降低风险，但仍要结合同步确认级别、候选资格和 quorum 配置评估；强制提升可能绕过保护。网络分区时还要防止旧主与新主同时接受写入，应验证各方案的隔离机制以及 Kubernetes 节点、网络和存储的实际故障行为。

在 Kubernetes 中，Patroni 适合希望直接管理 Patroni 配置、选主和路由的团队；pg_auto_failover 适合希望采用独立 monitor 状态机、并有能力维护 monitor 和主库路由的团队；CloudNativePG 则以 Operator 和 `Cluster` 资源提供更完整的 Kubernetes 声明式管理。三者的实际运维成本仍取决于选用的镜像、Operator 或 chart 以及团队对控制面的维护能力。

## 六、跨数据中心：etcd 延迟为什么影响高可用？

实践中，我们发现跨数据中心（DC）的 etcd 延迟过高，最终选择了 pg_auto_failover。理解这个选择，先把两种通信分开：

```text
控制路径：判断谁是主库，协调故障转移
数据路径：PostgreSQL 主库把 WAL 发送给副本
```

无论使用哪种方案，数据库跨 DC 复制 WAL 都会受机房之间的网络影响。下面讨论的主要是**控制路径**。

### Patroni：主库需要持续更新 leader 锁

以 Patroni 使用 Kubernetes 作为 DCS 为例，当前主库上的 Patroni 要定期更新 leader 锁，表明自己仍是主库：

```text
Patroni → Kubernetes API → Kubernetes etcd → etcd 多数派确认
```

如果 etcd 的多数派确认需要经过跨 DC 网络，网络慢、抖动或丢包就可能让锁更新变慢。若长时间无法续约，Patroni 可能为了安全降级主库；锁失效后，其他合格节点可能尝试成为主库。应用因此可能遇到写入中断，即使 PostgreSQL 进程原本没有故障。是否真的降级或切换，取决于延迟持续多久、超时和 failsafe 配置等；**延迟高不等于必然切换**。参见 [Patroni FAQ](https://patroni.readthedocs.io/en/latest/faq.html)。

是否每次都需要跨 DC 等待多数派，取决于 etcd 的成员分布、leader 位置和故障情况。例如三个 etcd 成员中，两个在 DC A、一个在 DC B：当 leader 和可用多数派都在 A 时，一次写入可能在 A 内完成多数派确认；如果 leader 在 B，或 A 内一个成员故障，确认就可能需要跨 DC。除了网络，etcd 磁盘慢也会影响确认。见 [etcd 跨 DC 说明](https://etcd.io/docs/v3.6/faq/)。

### pg_auto_failover：keeper 与 monitor 直接通信

pg_auto_failover 的数据库选主由 monitor 和每个数据库节点的 keeper 协调：

```text
数据库节点上的 keeper  ↔  monitor
```

keeper 向 monitor 报告状态，monitor 根据状态机决定下一步。**它不需要每次协调都经过跨 DC 的 etcd Raft 多数派确认。**例如，如果主库的 keeper 和 monitor 在同一个 DC，正常状态报告可以走本地网络；远端副本仍需要跨 DC 与 monitor 通信并接收 WAL，但主库的状态报告不必为了 etcd 多数派再跨一次 DC。

这能解释为什么在我们的拓扑中，pg_auto_failover 受跨 DC etcd 延迟的影响较小。它不是天然不怕跨 DC 延迟：如果 monitor 在远端，或者 keeper 到 monitor 的网络不稳定，状态报告和健康判断仍可能超时，故障转移也可能变慢或无法进行。monitor 自身的可用性、分区时旧主如何停止写入、候选副本的数据位置和客户端如何找到新主库，都需要单独设计和演练。见 [pg_auto_failover 架构说明](https://pg-auto-failover.readthedocs.io/en/main/architecture.html)。

这个例子比较的是**特定部署拓扑**，并不代表所有 Patroni 部署一定比 pg_auto_failover 慢：Patroni 可以使用独立 DCS，而 etcd 多数派也可能在本地；反过来，远端或繁忙的 monitor 也可能成为 pg_auto_failover 的瓶颈。monitor 使用独立状态机协调，不应把它理解成与跨 DC etcd 多数派相同的容错模型。

### CNPG 和 Kubernetes 本身呢？

CNPG 的 Operator 和实例管理器通过 Kubernetes API 协调集群状态；从 1.30 起还使用 Lease 协调主实例提升。因此，Kubernetes API 或 etcd 变慢可能拖慢状态更新、提升和 Service 更新。较长时间的不可用还可能触发隔离保护，具体行为取决于版本和配置。见 [CNPG 1.30 故障转移](https://cloudnative-pg.io/docs/1.30/failover/)。

pg_auto_failover 虽然不依赖 etcd 完成数据库选主，但运行在 Kubernetes 上时，Pod 调度、重建和 Kubernetes Service 更新仍依赖控制面。如果需要通过 Kubernetes API 更新写入口，etcd 或 API 故障也可能拖慢应用连接到新主库。

### 怎么判断瓶颈？

先分别测量 etcd 成员之间的网络和磁盘延迟、Patroni 到 Kubernetes API 的请求延迟，以及 keeper 到 monitor 的网络延迟和超时；再观察 etcd 选举、主库续约、monitor 状态和故障转移事件。不要只看平均值，也要关注延迟峰值、抖动和丢包。

提高超时时间可以容忍更长的网络抖动，但通常也会延长真实故障的发现和恢复时间。应通过断网、节点故障和跨 DC 延迟注入演练来验证取舍，而不是只调整参数。Patroni 配置还需要满足 `loop_wait + 2 × retry_timeout ≤ ttl`，见 [Patroni 参数说明](https://patroni.readthedocs.io/en/latest/dynamic_configuration.html)。

最后，etcd 延迟通常不会直接加入每笔 PostgreSQL `COMMIT`。如果开启跨 DC **同步复制**，事务仍可能等待远端副本确认；换成 pg_auto_failover 也不能消除这段等待。异步复制不需要等待远端确认，但故障时可能丢失尚未到达副本的事务。

上线前应在隔离环境演练 Pod 故障、节点断电、网络分区、控制组件不可用、计划切换和旧主重新加入，记录恢复时间和数据丢失情况；验证应用连接池重连与事务重试，并独立演练备份和时间点恢复。副本会复制误删除，不能代替备份。

## 七、WAL 复制和 Raft 共识有什么区别？

关键区别不在于“副本是否确认”，而在于：**PostgreSQL 的 WAL 和物理复制本身不负责通过多数派选举主库，也不会单独保证故障后只能有一个可写主库；Raft 将日志复制、提交规则和 leader 选举规则组合成共识协议。** PostgreSQL 支持副本确认和同步复制，只是这些机制本身不等同于 Raft。

### PostgreSQL：主库产生 WAL，副本接收和重放

假设 A 是 PostgreSQL 主库，B、C 是物理副本：

```text
应用 → A（primary）→ WAL → B（standby）
                         ↘ C（standby）
```

A 处理事务并产生 WAL；B、C 接收 WAL、写入存储并进行 replay，从而追赶主库。WAL 是用于恢复和复制的底层记录，上图中的业务操作只是帮助理解，并不表示 WAL 是一串业务命令。

副本**会向主库报告**接收、写入、刷盘和重放位置。异步复制下，事务提交一般不等待副本确认；同步复制可以要求主库在向应用确认提交前等待指定数量的同步副本。例如 `synchronous_standby_names` 的 `ANY 1 (B, C)` 可以等待 B、C 中任意一个，`synchronous_commit` 则决定等待远端写入、刷盘还是重放。配置为 `remote_apply` 时还要等待副本重放。参见 [PostgreSQL 同步复制文档](https://www.postgresql.org/docs/current/warm-standby.html#SYNCHRONOUS-REPLICATION)。

因此，“WAL 只管写、副本只管读和 replay，没有确认”并不准确。更准确地说：**同步复制的确认描述 WAL 到达和持久化或重放的进度，它本身不构成一套完整的主库选举与日志共识协议。**

### Raft：选举、复制和提交相互约束

假设一个 Raft 集群有 A、B、C 三个成员，多数派为两个。以下省略网络重试和异常处理：

1. A 发起选举，获得包括自身在内的多数票后成为某个任期（term）的 leader。投票时也检查候选者日志是否足够新，限制缺少已提交日志的节点当选。
2. 客户端发送命令给 A，A 将日志条目追加到本地，再复制给 B、C。
3. 假设 A 和 B 都确认保存了 A **当前任期**的该条目，达到 2/3 多数派；A 可以将其标记为已提交，按顺序应用到状态机并向客户端返回结果。先前任期的条目不能简单地仅通过计数副本直接判定提交，需遵循 Raft 的提交规则。
4. 即使 A 随后故障，新 leader 的选举规则与多数派交集也保护已提交日志：新的多数派必然与之前的多数派有交集，加上日志新旧检查和日志匹配规则，新 leader 必须包含已提交条目。

Raft 因此不仅有多数派确认，还有任期、投票、日志匹配和提交规则。单独说“写完多数节点确认就是共识”不够完整。Raft 保证的是**每个任期最多选出一个 leader**，不是网络分区中物理上绝不会同时存在两个自认为是 leader 的进程：旧 leader 可能暂时不知道自己已失去资格，但没有多数派就无法提交新的日志。详见 [Raft 论文](https://raft.github.io/raft.pdf)。

### 为什么 PostgreSQL 同步确认不自动等于 Raft？

假设 A 使用同步复制，事务已被 A 和 B 持久化并向应用确认；C 因延迟尚未收到该事务。此时 A 故障，如果外部故障转移机制错误地提升落后的 C，C 的新时间线可能缺少这个已确认事务。与此同时，如果原 A 实际上只是发生网络分区、仍可接受写入，还可能出现两个可写节点和分叉时间线。

这个例子说明，同步副本的确认有价值，但还必须保证**提升的是合适的副本，并控制旧主不能继续写入**。Patroni、pg_auto_failover 和 CNPG 分别通过各自的协调、候选选择和隔离机制处理这些问题；效果依赖具体配置和故障场景。PostgreSQL 自身支持将备库提升为主库，但其原生物理复制不会自动通过 Raft 多数派选举来授予唯一写入权，也不能自行隔离旧主。正确配置同步复制、候选规则和故障转移保护，才能建立所需的数据持久性保证。

etcd 的 Raft 保护的是 etcd 自己的协调数据，例如通过 Kubernetes API 保存的集群状态，并不会让 PostgreSQL 的 WAL 自动变成 Raft 日志，也不保证数据库事务零丢失。pg_auto_failover 不依赖 Raft 来做数据库选主，而是使用 monitor 状态机及 keeper 的机制，仍需评估 monitor 可达性和网络分区。

本文依据各项目官方文档编写，具体命令和机制请对照实际安装版本。本仓库另有 [CloudNativePG 集群管理](../dba/cluster-admin/cnpg/cloudnative-pg-ha.md)的具体操作说明。
