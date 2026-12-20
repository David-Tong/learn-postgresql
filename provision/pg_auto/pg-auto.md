# 在 Kubernetes 中部署 pg_auto_failover

与 [CNPG](../cnpg/deploy-postgresql.md) 和 [Patroni](../patroni/patroni.md) 并列，本实验在 `pg-auto-lab` 创建一个 monitor 和三个 PostgreSQL 数据节点，各有独立 1Gi PVC，使用 `nfs-client`。monitor 是独立的 PostgreSQL 实例，keeper 通过它协调主副本状态；monitor 故障会影响自动故障转移。NFS 后端也可能是共同故障点。参见 [官方教程](https://pg-auto-failover.readthedocs.io/en/main/tutorial.html)及 [架构说明](https://pg-auto-failover.readthedocs.io/en/main/architecture.html)。

**仅限隔离的学习集群**：示例使用官方演示镜像的可变 `demo` 标签、`trust` 认证、自签名证书，未配置备份、网络隔离或生产级认证。可访问数据库网络的用户可能无需密码登录；自签名 TLS 不验证对端身份。部署前确认集群网络隔离。该清单是依据官方演示适配的 Kubernetes 实验，尚未端到端验证；镜像版本、UID、NFS 权限及启动行为需要在目标环境确认。不要复用其他集群的 PVC。固定、审核并测试镜像版本后才考虑长期使用。

## 1. 检查环境

以下命令在仓库根目录的 Bash 中执行：

```bash
kubectl config current-context
kubectl get nodes -o wide
kubectl get storageclass nfs-client
kubectl get namespace pg-auto-lab
```

需要四个 PVC（合计申请 4Gi），镜像需要从 Docker Hub 拉取；NFS 实际容量和隔离由存储后端决定。命名空间已存在时先确认归属。清单使用固定命名空间 DNS；改名时必须同时修改清单中的地址。服务使用 `.svc` 短域名，依赖集群 DNS 搜索域配置。

## 2. 部署

```bash
kubectl create namespace pg-auto-lab
kubectl apply --dry-run=client -n pg-auto-lab -f provision/pg_auto/pg-auto.yaml
kubectl apply -n pg-auto-lab -f provision/pg_auto/pg-auto.yaml
kubectl rollout status -n pg-auto-lab statefulset/pgaf-monitor --timeout=10m
kubectl rollout status -n pg-auto-lab statefulset/pgaf-node --timeout=10m
```

headless Service 提供每个 Pod 的稳定 DNS，并允许未就绪时解析，供节点注册与恢复。数据节点并行启动；连接 monitor 的初始失败可能导致容器重启，应检查日志。PVC 同时保存 PostgreSQL 数据和 pg_autoctl 配置；不要单独迁移或删除其中一部分。TCP readiness 仅检查端口，并不验证角色或复制状态。

## 3. 检查集群

```bash
kubectl get pods,pvc -n pg-auto-lab -o wide
kubectl exec -n pg-auto-lab pgaf-monitor-0 -c monitor -- pg_autoctl show state
kubectl exec -n pg-auto-lab pgaf-monitor-0 -c monitor -- pg_autoctl show uri
```

确认四个 PVC 均 Bound，monitor 在线，三个数据节点最终达到一个 primary、两个 secondary。节点注册、复制初始化可能需要时间；以 monitor 状态及 PostgreSQL 复制状态确认，不能仅以 Pod Ready 判断。可对当前主库执行：

```bash
kubectl exec -n pg-auto-lab pgaf-node-0 -c postgres -- psql -d postgres -c 'SELECT pg_is_in_recovery();'
```

将 `pgaf-node-0` 替换为 `show state` 中的当前主库；主库返回 `f`。检查主库的 `pg_stat_replication` 及 `synchronous_standby_names`，不要假定所有副本都同步或故障时不会丢数据。

## 4. 客户端连接

本方案没有自动维护主库标签或提供等价于 CNPG `-rw` 的 Service；不能把普通 Service 指向全部节点并认为它只路由主库。支持 libpq 多主机连接的客户端可以在集群内使用各节点 DNS，并设置 `target_session_attrs=read-write`：

```text
postgresql://pgaf-node-0.pgaf-nodes.pg-auto-lab.svc:5432,pgaf-node-1.pgaf-nodes.pg-auto-lab.svc:5432,pgaf-node-2.pgaf-nodes.pg-auto-lab.svc:5432/postgres?target_session_attrs=read-write&sslmode=require
```

连接用户及数据库按实际初始化结果指定；故障切换会中断已有连接，客户端需要重连。该地址仅供集群内、隔离的实验环境。需要稳定单一入口的应用须另行设计并验证角色感知代理。

## 5. 排查

```bash
kubectl get events -n pg-auto-lab --sort-by=.metadata.creationTimestamp
kubectl describe pod -n pg-auto-lab pgaf-monitor-0
kubectl logs -n pg-auto-lab pgaf-monitor-0 -c monitor --tail=200 --timestamps
kubectl logs -n pg-auto-lab pgaf-node-0 -c postgres --tail=200 --timestamps
kubectl describe pvc -n pg-auto-lab data-pgaf-monitor-0
```

替换为故障节点名称；容器重启时加 `--previous`。检查镜像、DNS、monitor 连接、NFS 权限和空间。`fsGroup: 1000` 假定演示镜像用户可使用该组；NFS root squash 可能阻止权限调整，需按存储实际配置处理。不要为了排查删除 PVC。数据卷与 monitor 状态需要一起考虑恢复。
