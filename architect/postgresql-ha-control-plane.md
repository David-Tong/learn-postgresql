# pg_auto_failover、Patroni 和 CloudNativePG 的高可用架构比较

pg_auto_failover、Patroni 和 CloudNativePG（CNPG）都能管理 PostgreSQL 主副本并协调自动故障切换。它们的主要区别在于**集群状态保存在哪里、由谁协调主库切换，以及管理范围有多大**。三者通常都使用 PostgreSQL 自身的物理流复制传输 WAL，而不是另外实现数据库复制协议。

本文介绍控制平面和选型；Kubernetes 部署、切换命令及跨数据中心的详细讨论见[高可用方案对比](postgresql-ha-comparison.md)。

## 架构对比

| 维度 | pg_auto_failover | Patroni | CloudNativePG |
| --- | --- | --- | --- |
| 定位 | PostgreSQL 高可用管理工具 | PostgreSQL 高可用管理框架 | Kubernetes PostgreSQL Operator |
| 控制平面 | 独立 monitor 中的状态机 | Patroni 实例与分布式配置存储（DCS） | Kubernetes API、Operator 和实例管理器 |
| 节点管理 | 每个数据库节点运行 keeper | 每个数据库节点运行 Patroni | 每个数据库 Pod 运行实例管理器 |
| 主库协调 | monitor 根据健康和节点状态分配目标状态 | 合格节点通过 DCS 的 leader 锁协调 | Operator 和实例管理器协调；1.30 起使用集群级 Lease 协调提升 |
| 数据复制 | PostgreSQL 物理流复制和 WAL | PostgreSQL 物理流复制和 WAL | PostgreSQL 物理流复制和 WAL |
| Kubernetes 依赖 | 不要求 | 可选 | 必须 |
| 自动故障切换 | 支持 | 支持 | 支持 |
| 客户端写入口 | 需要自行设计或使用外部组件 | 需要配置角色感知 Service、代理等 | Operator 管理 `-rw` Service |

具体行为取决于版本和配置；自动切换不等于故障时一定零数据丢失。

## pg_auto_failover：monitor 和 keeper

```text
                 Monitor
                /       \
            Keeper     Keeper
               |          |
          PostgreSQL  PostgreSQL
            Primary     Standby
```

monitor 是独立的 PostgreSQL 实例，运行 `pgautofailover` 扩展，保存集群状态并驱动状态机。每个数据节点的 keeper 管理本地 PostgreSQL、向 monitor 报告状态，并执行 monitor 分配的状态转换。monitor 本身不是业务数据库的副本。[官方架构说明](https://pg-auto-failover.readthedocs.io/en/main/architecture.html)

主库故障时，monitor 结合健康检查和 keeper 报告推进状态机；符合条件的副本完成准备后被提升，其他节点再跟随。候选资格、复制位置、quorum 和网络状态都会影响能否切换。[故障处理说明](https://pg-auto-failover.readthedocs.io/en/v2.0/fault-tolerance.html)

monitor 不可用时，已有主副本的 PostgreSQL 复制可能继续，但 monitor 无法正常协调新的自动切换。需要单独设计 monitor 的持久化、恢复及旧实例隔离，也要设计客户端如何发现新主库。

## Patroni：DCS 和 leader 锁

```text
               DCS
              /   \
        Patroni   Patroni
           |         |
      PostgreSQL  PostgreSQL
```

每个节点运行 Patroni，管理本地 PostgreSQL 并通过 DCS 协调集群状态和 leader 锁。DCS 可以使用 etcd、Consul 或 Kubernetes 等后端。主库失去续约能力时，符合条件的副本可以在锁失效后参与选举；实际行为还受复制状态、超时和 DCS failsafe 等配置影响。[Patroni 故障转移说明](https://patroni.readthedocs.io/en/latest/faq.html#automatic-failover)

在 Kubernetes 中，Patroni 可以用 Kubernetes API 中的 Endpoints 或 ConfigMap 保存协调状态，不一定需要另外部署 etcd。[Patroni Kubernetes 文档](https://patroni.readthedocs.io/en/latest/kubernetes.html)

Patroni 提供 `GET /primary` 和 `GET /replica` 等 REST 健康检查端点，代理或监控系统可以据此识别角色。写入 Service 或 HAProxy 仍需要按部署方式配置。[Patroni REST API](https://patroni.readthedocs.io/en/latest/rest_api.html)

## CloudNativePG：Operator 和实例管理器

```text
            Kubernetes API
                   |
             CNPG Operator
              /         \
       Instance Manager  Instance Manager
              |                 |
         PostgreSQL         PostgreSQL
```

用户通过 `Cluster` 自定义资源声明期望状态。Operator 观察集群、协调资源和故障切换；每个 PostgreSQL Pod 内的实例管理器负责本地 PostgreSQL 的启动、停止、提升和跟随等操作。Operator 还管理 Pod、PVC、配置、Service、备份恢复及滚动更新等资源和流程。[CNPG Operator 能力说明](https://cloudnative-pg.io/docs/current/operator_capability_levels/)

CNPG 1.30 起使用与 `Cluster` 同名的 Kubernetes Lease 协调主实例提升；较早版本没有这个集群级主实例 Lease 机制。Lease 不能替代旧主隔离检查，故障处理应以实际版本为准。[CNPG 1.30 升级说明](https://cloudnative-pg.io/docs/1.30/installation_upgrade/)；[故障转移说明](https://cloudnative-pg.io/docs/1.30/failover/)

CNPG 不需要单独部署 pg_auto_failover monitor 或 Patroni 的 DCS：它利用 Kubernetes API 和控制器机制协调集群。但 Kubernetes 控制面自身仍依赖一致性存储，API、控制面和网络的可用性仍然重要。默认的 `<cluster>-rw` Service 为新的写连接提供入口。

## 发现节点和连接主库

Headless Service 通过 DNS 暴露 Pod 地址，帮助客户端或节点发现彼此；它本身不选主，也不保证返回的节点是可写主库。HA 控制平面负责判断和协调主副本角色，客户端或角色感知的 Service、代理则负责选择连接目标。

支持 libpq 多主机连接的客户端可以配置多个节点并使用 `target_session_attrs=read-write` 查找可写目标。普通 Service 若同时选择主库和副本，不会自动识别 PostgreSQL 角色。无论采用哪种入口，故障切换都可能中断已有连接，应用需要正确处理重连和事务结果。

## 运维选型

- **裸机或虚拟机**：Patroni 适合已有 DCS、代理和运维体系，或希望自行控制 HA 架构的团队。pg_auto_failover 适合希望使用独立 monitor 协调状态机，并有能力维护 monitor 和连接入口的场景。
- **Kubernetes**：CNPG 适合希望通过 Operator 声明和管理数据库生命周期的团队。已有成熟 Patroni 或 pg_auto_failover 运维体系时，也可以结合现有架构评估，不必仅因部署环境变化而立即迁移。

选型时还应验证复制模式与可接受的数据丢失量、旧主隔离、备份恢复、存储和故障域，以及控制面故障时的实际行为。同步复制、故障自动切换和备份分别解决不同问题，不能互相替代。
