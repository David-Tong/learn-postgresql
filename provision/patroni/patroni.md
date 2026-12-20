# 在现有 Kubernetes 集群中创建 Patroni 集群

参照 [CNPG 部署](../cnpg/deploy-postgresql.md)，本方案复用当前 Kubernetes 集群和 `nfs-client` 存储类，但使用独立的 `patroni-lab` 命名空间、Patroni 组件和 PVC。三个 PostgreSQL 17 实例由 Patroni 协调，Kubernetes ConfigMap 作为 DCS；不需要安装 CNPG Operator 或额外部署 etcd。一个主库、两个副本使用各自的 1Gi PVC，`patroni-rw` 和 `patroni-ro` 分别路由到主库和副本。

此方案用于学习，尚未在你的集群验证；它使用异步复制，故障可能丢失尚未复制的事务，没有自动备份或生产级 TLS。NFS 共享后端可能是单点，PVC 的 1Gi 不一定是实际容量限制。请勿复用 CNPG 的数据卷或将已有数据目录挂给新集群。

## 1. 检查现有集群

在仓库根目录的 Bash 终端执行，确认上下文正是之前部署 CNPG 的 Kubernetes 集群：

```bash
kubectl config current-context
kubectl cluster-info
kubectl get nodes -o wide
kubectl get storageclass nfs-client
kubectl get namespace patroni-lab
```

如果命名空间已存在，先确认归属，不要覆盖已有资源。检查三个实例所需的存储容量、节点和调度权限；清单使用优先反亲和性，尽量分散到不同节点，但不保证分散。

## 2. 使用现成镜像

[patroni.yaml](patroni.yaml) 使用现成的 `ghcr.io/zalando/spilo-17:4.0-p3`，其中包含 PostgreSQL 17 和 Patroni，节点可访问 GHCR 时无需自己构建或推送镜像。镜像由 [Spilo 项目](https://github.com/zalando/spilo)维护，[镜像页面](https://github.com/zalando/spilo/pkgs/container/spilo-17)列出版本；可按环境要求固定 digest。

该清单显式运行镜像中的 Patroni 和挂载的配置，覆盖 Spilo 默认启动脚本；这是学习用途的适配方案，**尚未在本集群端到端验证**。更换镜像时要重新核对 Patroni 和 PostgreSQL 路径、UID/GID、数据目录和版本，不能只改镜像名。如果节点不能访问 GHCR，需由管理员把镜像镜像到节点可访问的仓库并修改清单；私有仓库可能需要 `imagePullSecrets`。

## 3. 创建命名空间和凭据

```bash
kubectl create namespace patroni-lab
```

交互输入两个不同的密码，不会显示输入；以下命令在当前 Bash 会话执行。Secret 是 Kubernetes 对象，访问权限需要限制；不要使用生产密码。

```bash
read -r -s -p 'Postgres password: ' PATRONI_SUPERUSER_PASSWORD; printf '\n'
read -r -s -p 'Replication password: ' PATRONI_REPLICATION_PASSWORD; printf '\n'
kubectl create secret generic patroni-auth -n patroni-lab --from-literal=superuser-password="$PATRONI_SUPERUSER_PASSWORD" --from-literal=replication-password="$PATRONI_REPLICATION_PASSWORD"
unset PATRONI_SUPERUSER_PASSWORD PATRONI_REPLICATION_PASSWORD
```

已有同名 Secret 时先检查归属，不要直接覆盖。该 Secret 包含超级用户及复制用户密码，不会自动创建 CNPG 示例中的 `appuser` 和 `appdb`。

## 4. 创建实例和服务

先检查清单，确保镜像、命名空间和存储类符合环境：

```bash
kubectl apply --dry-run=client -n patroni-lab -f provision/patroni/patroni.yaml
```

```bash
kubectl apply -n patroni-lab -f provision/patroni/patroni.yaml
```

清单创建命名空间级 ServiceAccount、Role、RoleBinding、配置、三个 Service 和 StatefulSet；StatefulSet 为每个实例创建一个独立 PVC。Patroni 使用 ConfigMap 协调选主并更新 Pod 的 `role` 标签；角色 Service 根据标签路由。对比 Endpoints 模式，这种 ConfigMap 加标签路由存在更新不是原子的窗口，切换期间连接可能短暂失败，应由客户端重试。

## 5. 检查启动与复制

```bash
kubectl rollout status -n patroni-lab statefulset/patroni --timeout=10m
```

```bash
kubectl get pods -n patroni-lab -l app=patroni-lab -L role -o wide
```

```bash
kubectl get pvc -n patroni-lab -o wide
```

```bash
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml list
```

确认三个 PVC 为 `Bound`，一个 leader、两个副本均在运行并建立流复制。若 `patroni-0` 尚未启动，先看事件；`patronictl` 的环境配置来自 Pod，其他文档中的 `/etc/patroni/patroni.yml` 指的是容器内路径。命令前的 `MSYS_NO_PATHCONV=1` 防止 Windows Git Bash 将该路径转换为 `C:/Program Files/Git/etc/...`；它只对这一条命令生效。Linux 和 macOS 的 Bash 也可以保留此前缀，PowerShell 则应省略此前缀。

查看读写入口后端：

```bash
kubectl get endpoints patroni-rw patroni-ro -n patroni-lab -o wide
```

将 endpoint IP 与 Pod IP 对照：`patroni-rw` 应指向一个主库，`patroni-ro` 应指向可用副本。切换期间后端和标签可能暂时变化；副本读取可能落后，Service 不替代数据库权限控制。

## 6. 连接并检查角色

从主库 Pod 使用本地 socket 检查；先根据上一步角色将 `patroni-0` 替换为实际主库 Pod：

```bash
kubectl exec -n patroni-lab patroni-0 -c postgres -- psql -U postgres -d postgres -c 'SELECT pg_is_in_recovery();'
```

主库返回 `f`，副本返回 `t`。本清单允许容器内本地 socket 的 `trust` 认证，仅用于实验；应用连接应另建最小权限账号及数据库，访问 `patroni-rw` 并使用密码。

## 7. 故障排查与清理

如 Pod Pending 或启动失败，先查 PVC 和事件：

```bash
kubectl describe pod -n patroni-lab patroni-0
kubectl get events -n patroni-lab --sort-by=.metadata.creationTimestamp
kubectl logs -n patroni-lab patroni-0 -c postgres --tail=200 --timestamps
```

将 Pod 名称替换为异常实例。重点检查镜像拉取、Patroni 是否有权限访问 Kubernetes API，以及 `nfs-client` 的目录所有权和 UID 101、GID 103 写权限；NFS root squash 可能导致 `fsGroup` 无法修正权限，需要按存储提供者流程处理。不要反复删除 PVC。

### Readiness probe 连接被拒绝

如果事件显示 `Readiness probe failed`，并且访问 Pod IP 的 `8008/readiness` 返回 `connect: connection refused`，说明探针连接时该地址和端口没有接受连接；这本身不能确定根因。本清单通过 `PATRONI_RESTAPI_LISTEN=0.0.0.0:8008` 配置 Patroni REST API。短暂失败可能发生在启动期间，持续失败则应检查 Patroni 的启动和容器重启情况：

```bash
kubectl get pods -n patroni-lab -o wide
kubectl describe pod -n patroni-lab patroni-0
kubectl logs -n patroni-lab patroni-0 -c postgres --tail=200 --timestamps
kubectl logs -n patroni-lab patroni-0 -c postgres --previous --tail=200 --timestamps
```

将 `patroni-0` 替换为事件对应的 Pod；只有容器存在前一次运行记录时，`--previous` 才能取得日志。检查日志中的 Patroni 可执行文件和启动配置、Kubernetes API 访问、数据目录及 NFS 权限错误。本方案覆盖 Spilo 默认启动脚本且尚未端到端验证，也需要核对镜像中的路径和运行用户。先依据日志处理根因，不要仅通过延长探针延迟掩盖持续失败。

### Kubernetes DCS 缓存超时

本次故障的日志摘录（重复行省略）：

```text
2026-12-20T21:26:23.816986771Z 2026-12-20 21:26:23,816 ERROR: ObjectCache.run ApiException()
2026-12-20T21:26:30.950196696Z 2026-12-20 21:26:30,949 ERROR: get_cluster
2026-12-20T21:26:30.950215762Z Traceback (most recent call last):
2026-12-20T21:26:30.950218417Z   File "/usr/local/lib/python3.10/dist-packages/patroni/dcs/kubernetes.py", line 980, in __load_cluster
2026-12-20T21:26:30.950220841Z     self._wait_caches(stop_time)
2026-12-20T21:26:30.950222464Z   File "/usr/local/lib/python3.10/dist-packages/patroni/dcs/kubernetes.py", line 860, in _wait_caches
2026-12-20T21:26:30.950224558Z     raise RetryFailedError('Exceeded retry deadline')
2026-12-20T21:26:30.950226181Z patroni.utils.RetryFailedError: Exceeded retry deadline
2026-12-20T21:26:30.950770244Z 2026-12-20 21:26:30,950 WARNING: Can not get cluster from dcs
```

本次故障中，原配置顶层的 `namespace: /service/` 覆盖了 Kubernetes 命名空间，使 Patroni 访问了错误的命名空间；移除该配置后使用 Pod 的 `PATRONI_KUBERNETES_NAMESPACE`。Pod 模板还需要 `cluster-name: patroni-lab` 标签，以匹配 Patroni 的成员筛选条件。清单已修正；应用后若 StatefulSet 因旧 Pod 未就绪而无法滚动更新，需要在确认集群状态及影响后重建该 Pod。修正后，本次实例已进入 PostgreSQL 初始化阶段。

如果日志反复出现 `ObjectCache.run ApiException()`，随后出现 `Exceeded retry deadline` 和 `Can not get cluster from dcs`，表示 Patroni 未能及时获取 Kubernetes DCS 的集群状态。这些日志没有给出 API 请求失败的具体原因，不能仅凭它们判断是 RBAC、网络还是认证问题。先检查服务账号及其读取和监听权限：

```bash
kubectl get pod -n patroni-lab patroni-0 -o jsonpath='{.spec.serviceAccountName}{"\n"}'
kubectl auth can-i list pods -n patroni-lab --as=system:serviceaccount:patroni-lab:patroni
kubectl auth can-i watch pods -n patroni-lab --as=system:serviceaccount:patroni-lab:patroni
kubectl auth can-i list configmaps -n patroni-lab --as=system:serviceaccount:patroni-lab:patroni
kubectl auth can-i watch configmaps -n patroni-lab --as=system:serviceaccount:patroni-lab:patroni
kubectl describe role,rolebinding -n patroni-lab patroni
```

将 Pod 和服务账号名称替换为实际值；执行 `--as` 的用户需要模拟该服务账号的权限。`yes` 只说明授权检查通过，并不能证明 Pod 能连接 API 或其令牌有效。若权限正常，检查 Pod 到 Kubernetes API Service 的网络、NetworkPolicy、服务账号令牌和 CA 挂载，以及 API 服务器日志；查找请求的 HTTP 状态或更完整的异常信息。API 返回 403 时重点检查 RBAC，连接超时或 TLS 错误则分别检查网络或证书配置。修复后观察 Patroni 日志及 Pod readiness 是否恢复。

集群管理参考 [Patroni 集群管理文档](../../dba/cluster-admin/patroni/patroni.md)，其中使用本清单的 `patroni-lab` 和容器内配置路径。实验清理参考[清理文档](../../cleanup/patroni/patroni.md)；StatefulSet PVC 和 NFS 后端数据需要单独确认保留或删除。

参考 [Patroni Kubernetes 集成](https://patroni.readthedocs.io/en/rel_3_3/kubernetes.html)和[官方 Kubernetes 示例](https://github.com/patroni/patroni/tree/master/kubernetes)。
