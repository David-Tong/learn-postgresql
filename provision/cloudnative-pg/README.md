# 使用 CloudNativePG 部署 PostgreSQL

本文在专门创建的 `postgres-lab` 命名空间中部署一个三实例 PostgreSQL 集群：一个主实例、两个副本，以及应用数据库 `appdb`。Operator 安装在单独的 `cnpg-system` 命名空间。

本示例用于学习，沿用 CloudNativePG 1.24.4。生产环境请先检查[官方支持版本](https://cloudnative-pg.io/docs/current/supported_releases)，使用受支持的版本，另行配置安全、备份和监控。不要在已有 Operator 的集群上未经评估直接执行安装命令。

## 准备

- 准备一个与 CloudNativePG 1.24 兼容的测试 Kubernetes 集群，并配置好 `kubectl`；安装 Operator 需要创建集群级资源的权限。
- 准备 `psql` 客户端，供最后连接数据库使用。
- 准备足够的计算资源和动态存储：每个实例申请一个 1Gi 的数据卷，共三个卷。
- 在本仓库根目录执行以下命令。每一步成功后再执行下一步；报错时先查看文末的排查方法。

检查 Kubernetes API 和存储类：

```shell
kubectl cluster-info
kubectl get storageclass
```

- `kubectl cluster-info`：检查当前上下文能否访问 Kubernetes API；连接失败时检查集群地址、网络和凭据。
- `kubectl get storageclass`：确认存在 `nfs-client`。本实验已在 [cluster.yaml](cluster.yaml) 中显式指定它，不要求它是默认存储类。

## 1. 创建实验命名空间

```shell
kubectl create namespace postgres-lab
```

这条命令创建存放实验用 PostgreSQL 集群和 Secret 的命名空间。若名称已存在，请先确认它属于本实验，或选择其他名称并相应修改后续命令中的 `postgres-lab`。

## 2. 安装 Operator

```shell
kubectl apply --server-side -f https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/release-1.24/releases/cnpg-1.24.4.yaml
kubectl rollout status deployment/cnpg-controller-manager -n cnpg-system --timeout=5m
```

- `kubectl apply --server-side -f ...`：从官方地址读取并由 Kubernetes API 服务端应用 Operator 清单。该清单包含 `cnpg-system` Namespace、Operator Deployment 及其他相关资源；成功应用后无需再单独创建 `cnpg-system`。`1.24.4` 是官方 1.24 文档所列的补丁版本。
- `kubectl rollout status deployment/cnpg-controller-manager -n cnpg-system --timeout=5m`：查看并等待 Operator Deployment 完成部署，最多等待 5 分钟。`rollout status` 表示检查发布状态，`deployment/cnpg-controller-manager` 指定 Deployment 的类型和名称，`-n cnpg-system` 指定查询它所在的命名空间。这条命令不会创建命名空间或安装 Operator；如果上一条安装失败、Deployment 不存在或等待超时，需要先排查安装问题。

看到 `successfully rolled out` 后继续；如果失败或超时，先排查 Operator。

## 3. 创建数据库凭据

下面的密码仅为示例，请先替换为自己的密码。命令行中的密码可能被保留在 shell 历史记录中，或暴露给其他本地用户；不要用于生产环境。

```shell
kubectl create secret generic postgres-secret -n postgres-lab --type=kubernetes.io/basic-auth --from-literal=username=postgres --from-literal=password=postgres123
kubectl create secret generic app-secret -n postgres-lab --type=kubernetes.io/basic-auth --from-literal=username=appuser --from-literal=password=app123
```

- 第一条 `kubectl create secret`：创建超级用户 `postgres` 的凭据 Secret。`--type` 指定基本认证类型，两个 `--from-literal` 分别设置用户名和密码。
- 第二条 `kubectl create secret`：创建应用用户的凭据 Secret。`username` 必须与集群配置中的 `owner` 一致，即 `appuser`。这两条创建命令在同名 Secret 已存在时会报错。

若同名 Secret 已存在，请先检查现有资源，不要直接删除或覆盖。

## 4. 创建 PostgreSQL 集群

```shell
kubectl apply -n postgres-lab -f provision/cloudnative-pg/cluster.yaml
kubectl wait -n postgres-lab --for=condition=Ready cluster/pg-cluster --timeout=10m
```

- `kubectl apply`：提交 Cluster 配置；Operator 随后创建并管理 PostgreSQL 实例。
- `kubectl wait`：等待 Cluster 的 `Ready` 条件为真，最多等待 10 分钟。超时不会自动删除资源；请排查问题，解决后可以重新执行等待命令。

此集群显式启用了超级用户访问。请使用强密码并限制对 Secret 和数据库的访问，尤其是在本地学习环境之外。

## 集群配置说明

配置文件为 [cluster.yaml](cluster.yaml)：

- `instances: 3`：期望三个 PostgreSQL 实例，通常为一个主实例和两个副本。
- `storage.storageClass: nfs-client`：使用指定的 NFS 存储类，无需将其设置为默认类。
- `storage.size: 1Gi`：为每个实例的数据存储申请 1Gi，三个实例共申请约 3Gi；NFS 后端不一定预留或限制这些空间。
- `enableSuperuserAccess: true` 和 `superuserSecret`：启用超级用户密码访问，并使用 `postgres-secret` 中的凭据。官方默认禁用超级用户密码访问。
- `bootstrap.initdb`：初始化新的 PostgreSQL 集群，并创建 `appdb` 数据库、所有者 `appuser`，以及使用 `app-secret` 中的应用用户密码。

如果集群和 PVC 已经存在，更改存储类不会自动迁移现有数据卷；请先检查现有 PVC 并规划迁移，不要直接删除数据。

该配置未指定同步复制；发生故障时可能丢失尚未复制的事务。副本分布在不同节点也取决于集群调度和可用资源。

## 5. 检查集群

```shell
kubectl get cluster pg-cluster -n postgres-lab
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -L role
kubectl get svc -n postgres-lab
kubectl get pvc -n postgres-lab -o wide
kubectl get pv -o wide
```

- 第一条查看 Cluster 状态；正常情况下 `INSTANCES` 和 `READY` 均为 `3`，状态为 `Cluster in healthy state`。
- 第二条查看集群的 Pod 和角色，通常应有一个 `primary` 和两个 `replica`，且 Pod 状态正常。
- 第三条查看 Service；`pg-cluster-rw` 指向当前主实例，用于读写连接。
- 最后两条查看 PVC 和 PV；三个实例的数据 PVC 应为 `Bound`，`VOLUME` 列显示绑定的 PV 名称。若 PVC 为 `Pending`，用 `kubectl describe pvc -n postgres-lab <PVC名称>` 查看事件。

## 6. 连接数据库

```shell
kubectl port-forward -n postgres-lab svc/pg-cluster-rw 5432:5432
```

这条命令将本机 5432 端口转发到读写 Service 对应的 Pod。看到 `Forwarding from ...` 后保持该终端运行，按 `Ctrl+C` 可停止。若本机 5432 已占用，可改用 `15432:5432`，并在连接命令中将 `-p 5432` 改为 `-p 15432`。转发的 Pod 中断或切换后可能需要重新运行命令。

在另一个终端中连接，并输入创建 `app-secret` 时使用的密码：

```shell
psql -h localhost -p 5432 -U appuser -d appdb -W
```

`psql` 是 PostgreSQL 命令行客户端：`-h localhost` 和 `-p 5432` 指定本机转发地址及端口，`-U appuser` 指定用户，`-d appdb` 指定数据库，`-W` 强制提示输入密码。看到 `appdb=>` 提示符即已连接；输入 `\q` 退出。

复制提供的是可用性，不能替代备份。在使用集群存储重要数据之前，请单独配置并测试备份。

## 排查问题

部署超时或实例没有就绪时，可以执行以下只读命令，检查 Operator、集群及存储状态：

```shell
kubectl get pods -n cnpg-system
kubectl logs -n cnpg-system deployment/cnpg-controller-manager --all-containers=true
kubectl describe cluster pg-cluster -n postgres-lab
kubectl get pods -n postgres-lab
kubectl get pvc -n postgres-lab
kubectl get events -n postgres-lab --sort-by=.metadata.creationTimestamp
```

- `kubectl get pods -n cnpg-system`：查看 Operator Pod 状态。
- `kubectl logs -n cnpg-system deployment/cnpg-controller-manager --all-containers=true`：查看 Operator 日志；如果 Deployment 不存在，先检查安装命令的错误。
- `kubectl describe cluster pg-cluster`：查看数据库集群状态及相关事件。
- `kubectl get pods`：查看实验命名空间的 Pod 是否处于 `Pending` 或反复重启。
- `kubectl get pvc`：查看持久卷声明是否已绑定；`Pending` 可能表示存储类、容量或调度条件不满足。
- `kubectl get events --sort-by=.metadata.creationTimestamp`：按时间查看实验命名空间的事件，寻找调度、存储或镜像拉取错误。

参考：[CloudNativePG 1.24 安装文档](https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.24/docs/src/installation_upgrade.md)、[故障排查文档](https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.24/docs/src/troubleshooting.md)。