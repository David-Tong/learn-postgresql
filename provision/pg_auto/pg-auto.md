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

### 数据节点未就绪，5432 连接被拒绝

`Readiness probe failed: ... connect: connection refused` 表示探针当时无法连接节点的 5432 端口，不能单凭这条事件确定原因。早期出现 `unbound immediate PersistentVolumeClaims` 后，如果 Pod 已成功调度且 PVC 已 `Bound`，应继续检查当前日志，而不是将旧的调度事件视为当前故障。

```bash
kubectl get pods,pvc -n pg-auto-lab -o wide
kubectl logs -n pg-auto-lab pgaf-monitor-0 -c monitor --tail=200 --timestamps
kubectl logs -n pg-auto-lab pgaf-node-0 -c postgres --tail=200 --timestamps
```

一次实际部署中，monitor 已就绪，但三个数据节点无法连接 monitor；启动日志还曾出现 DNS 解析失败。先检查解析是否仍有问题，再从数据节点直接连接 monitor，查看 PostgreSQL 返回的具体错误：

例如，数据节点日志先出现 `Failed to resolve DNS name` 和 `Failed to connect`，约 30 秒后报告 `could not be contacted after ... attempts`；同一次部署的 monitor 日志显示 monitor 在节点首次连接尝试之后才完成初始化。这些启动时日志说明连接曾经失败，不能单独证明现在仍是 DNS 故障，也不能区分 monitor 尚未就绪、网络问题或访问规则拒绝。应在 monitor 就绪后重新测试当前连接，并查看返回的具体错误。

```bash
kubectl exec -n pg-auto-lab pgaf-node-0 -c postgres -- \
  getent hosts pgaf-monitor-0.pgaf-monitor.pg-auto-lab.svc
kubectl exec -n pg-auto-lab pgaf-node-0 -c postgres -- \
  psql 'postgres://autoctl_node@pgaf-monitor-0.pgaf-monitor.pg-auto-lab.svc:5432/pg_auto_failover?sslmode=require&connect_timeout=5' -c 'SELECT 1'
```

本次测试中，`getent` 将 monitor 域名解析到 `10.0.77.63`；`psql` 返回 `no pg_hba.conf entry for host "10.0.140.67", user "autoctl_node", database "pg_auto_failover", SSL on`。这表明 monitor 收到了连接，但没有匹配该数据节点的访问规则。其他节点需要分别验证。

检查 monitor 的访问规则以及错误中显示的客户端 IP。Git Bash 会将以 `/` 开头的容器路径转换为 Windows 路径；命令前加 `MSYS_NO_PATHCONV=1` 禁用本次转换：

```bash
MSYS_NO_PATHCONV=1 kubectl exec -n pg-auto-lab pgaf-monitor-0 -c monitor -- \
  cat /var/lib/postgres/pgaf/pg_hba.conf
```

例如，出现 `C:/Program Files/Git/var/lib/postgres/pgaf/pg_hba.conf` 表示路径在本机被 Git Bash 转换，并不表示容器内文件位于该 Windows 路径。

上述部署中，monitor 自动生成的规则只允许 monitor 自身 IP，未允许数据节点。仅在隔离的实验环境中，可根据实际客户端 IP 在 monitor 的 `pg_hba.conf` 中添加规则；例如，以下地址只是示例，必须替换成实际值：

```text
hostssl pg_auto_failover autoctl_node 10.0.140.67/32 trust
hostssl pg_auto_failover autoctl_node 10.0.25.4/32 trust
hostssl pg_auto_failover autoctl_node 10.0.77.62/32 trust
```

例如，核对并按实际 IP 修改 [pgaf-hba-rules.txt](pgaf-hba-rules.txt)，然后从仓库根目录追加到 monitor；追加前先检查文件内容，避免误放宽访问范围：

```bash
cat provision/pg_auto/pgaf-hba-rules.txt
kubectl exec -i -n pg-auto-lab pgaf-monitor-0 -c monitor -- \
  sh -c 'cat >> /var/lib/postgres/pgaf/pg_hba.conf' < provision/pg_auto/pgaf-hba-rules.txt
```

修改后重新加载配置并检查是否成功，再重新运行上面的连接测试：

```bash
kubectl exec -n pg-auto-lab pgaf-monitor-0 -c monitor -- \
  psql -d postgres -c 'SELECT pg_reload_conf();'
kubectl exec -n pg-auto-lab pgaf-monitor-0 -c monitor -- \
  psql -d postgres -c 'SELECT line_number, error FROM pg_hba_file_rules WHERE error IS NOT NULL;'
```

如果仍有节点未就绪，检查节点日志和 monitor 状态；若日志显示连接重试已停止，在配置修复后可逐个重建数据节点 Pod 并观察初始化结果。确认集群最终形成一个 primary、两个 secondary。Pod IP 可能因重建变化，手工添加的 `/32` 规则需要随之更新；清单目前没有自动维护这些规则。`trust` 允许匹配来源无需密码登录，不适用于生产环境。
