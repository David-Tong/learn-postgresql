# 使用 CloudNativePG 部署 PostgreSQL

pg_auto_failover ????? [pg_auto_failover ??](../pg_auto/pg-auto.md)?

Patroni 对应内容见 [Patroni 文档](../patroni/patroni.md)。

实验结束后，参照[清理文档](../../cleanup/cnpg/cleanup.md)删除集群和测试资源。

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
kubectl apply -n postgres-lab -f provision/cnpg/cluster.yaml
kubectl wait -n postgres-lab --for=condition=Ready cluster/pg-cluster --timeout=10m
```

- `kubectl apply`：提交 Cluster 配置；Operator 随后创建并管理 PostgreSQL 实例。
- `kubectl wait`：等待 Cluster 的 `Ready` 条件为真，最多等待 10 分钟。等待期间通常没有输出，并不一定是命令卡住。可以按 `Ctrl+C` 停止等待，再按下文排查；中断或超时都不会自动删除资源，解决问题后可以重新执行等待命令。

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

### 理解 Service 和查看后端

CloudNativePG 默认创建三个集群内 Service。它们提供稳定的访问入口，后端 Pod 会随集群状态及主副本角色变化而调整。

| Service | 后端 | 用途 |
| --- | --- | --- |
| `pg-cluster-rw` | 当前主实例 | 读写，以及需要读取主库最新已提交数据的查询 |
| `pg-cluster-r` | 主实例及可用副本 | 只读负载，可分散查询，但部分连接仍会到达主库 |
| `pg-cluster-ro` | 可用副本 | 只读负载，将查询从主库卸载到副本 |

例如一个主实例和两个可用副本时，`rw` 指向主实例，`r` 可指向全部三个实例，`ro` 只指向两个副本。后端列表以实际健康状态为准；没有可用副本时 `ro` 没有可用后端。[CloudNativePG Service 文档](https://cloudnative-pg.io/documentation/1.24/service_management/)说明了这些默认服务。

`r` 和 `ro` 是面向只读负载的路由入口，不代替数据库权限控制。特别是 `r` 可能连接到主库，具有写权限的账号可能写入成功；应通过数据库权限限制只读账号。副本可能有复制延迟，刚写入主库的数据通过 `r` 或 `ro` 不一定立即可见；需要写后立即读取时使用 `rw`。

查看当前 Service、后端地址以及对应 Pod：

```bash
kubectl get service -n postgres-lab
kubectl get endpoints pg-cluster-rw pg-cluster-r pg-cluster-ro -n postgres-lab -o wide
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -L cnpg.io/instanceRole -o wide
```

将 endpoints 的 IP 与 Pod IP 对照，确认各 Service 当前连接到哪些实例。Service 的 `CLUSTER-IP` 是集群内部虚拟地址，不是某个 Pod 的 IP。

若另外创建了下文的 `pg-cluster-nodeport`，还可以运行 `kubectl get endpoints pg-cluster-nodeport -n postgres-lab -o wide` 检查实际后端。`5432:30344/TCP` 表示 Service 端口为 5432、节点端口为 30344；节点端口能否从外部访问取决于网络和防火墙。节点端口和后端以实际输出为准。

## 6. 连接数据库

### 安装 psql（Windows）

如果电脑尚未安装 `psql`：

1. 打开 [PostgreSQL Windows 下载页面](https://www.postgresql.org/download/windows/)，下载 EDB 安装程序。
2. 运行安装程序，在组件选择页面只勾选 **Command Line Tools**，取消勾选 **PostgreSQL Server**、**Stack Builder** 和其他不需要的组件。仅连接远程数据库时，不需要安装本地 PostgreSQL Server。
3. 安装程序默认不会修改系统 `Path`。在 Windows 环境变量中将安装目录下的 `bin` 添加到 `Path`，例如 `C:\Program Files\PostgreSQL\17\bin`；版本号和路径以实际安装位置为准。
4. 重新打开 Git Bash，验证安装：

   ```shell
   psql --version
   ```

若提示 `command not found`，检查 `bin` 路径和环境变量是否正确，并确认已重新打开终端。安装详情请参阅 [EDB Windows 安装文档](https://www.enterprisedb.com/docs/supported-open-source/postgresql/installing/windows/)。

### 连接

查看 `pg-cluster-rw` Service 的地址和端口：

```shell
kubectl get svc pg-cluster-rw -n postgres-lab -o wide
```

示例输出：

```text
NAME            TYPE        CLUSTER-IP     EXTERNAL-IP   PORT(S)    AGE     SELECTOR
pg-cluster-rw   ClusterIP   10.105.66.27   <none>        5432/TCP   7m50s   cnpg.io/cluster=pg-cluster,cnpg.io/instanceRole=primary
```

这里 `TYPE` 为 `ClusterIP`、`CLUSTER-IP` 为 `10.105.66.27`、`EXTERNAL-IP` 为 `<none>`，因此 `10.105.66.27:5432` 是集群内 Service 地址，没有提供外部地址。这里的 IP 只是示例，实际地址取决于集群。

如果客户端可以访问该 Service 地址，使用上述示例中的 IP 和端口连接，并输入创建 `app-secret` 时使用的密码：

```shell
psql -h 10.105.66.27 -p 5432 -U appuser -d appdb -W
```

请将 IP 和端口替换为自己环境中的实际值。`-U appuser` 指定用户，`-d appdb` 指定数据库，`-W` 强制提示输入密码。

集群内客户端通常可以使用 Service DNS 名称 `pg-cluster-rw.postgres-lab.svc.cluster.local` 和端口 `5432`（实际 DNS 后缀取决于集群配置）。Service 的 `CLUSTER-IP` 通常只在集群网络内可达；在集群外的电脑上，即使 `kubectl` 可以访问集群，也不能假定它或 Kubernetes 节点地址可直接用于连接数据库。

连接成功后，看到 `appdb=>` 提示符；输入 `\q` 退出。

### 从集群外通过 NodePort 连接

如果外部服务器可以访问 Kubernetes 节点，可以另外创建一个 NodePort Service，而不修改 Operator 管理的 `pg-cluster-rw`。NodePort 可能在多个节点的网络接口上开放；创建前请确认节点不会意外暴露到公网，并通过防火墙等机制只允许可信客户端访问。使用强密码，并为外部连接配置适当的 TLS。

```shell
kubectl expose service pg-cluster-rw -n postgres-lab --name=pg-cluster-nodeport --type=NodePort --port=5432 --target-port=5432
```

查看 Service：

```shell
kubectl get svc pg-cluster-nodeport -n postgres-lab -o wide
```

示例输出：

```text
NAME                  TYPE       CLUSTER-IP      EXTERNAL-IP   PORT(S)          AGE   SELECTOR
pg-cluster-nodeport   NodePort   10.97.223.187   <none>        5432:30344/TCP   42s   cnpg.io/cluster=pg-cluster,cnpg.io/instanceRole=primary
```

查看节点：

```shell
kubectl get nodes -o wide
```

示例输出：

```text
NAME     STATUS   ROLES           AGE    VERSION   INTERNAL-IP     EXTERNAL-IP   OS-IMAGE             KERNEL-VERSION       CONTAINER-RUNTIME
master   Ready    control-plane   440d   v1.34.1   192.168.1.235   <none>        Ubuntu 18.04.6 LTS   4.15.0-213-generic   containerd://1.6.21
slave    Ready    <none>          440d   v1.34.1   192.168.1.236   <none>        Ubuntu 18.04.6 LTS   4.15.0-213-generic   containerd://1.6.21
slave2   Ready    <none>          440d   v1.34.1   192.168.1.225   <none>        Ubuntu 18.04.6 LTS   4.15.0-213-generic   containerd://1.6.21
slave3   Ready    <none>          383d   v1.34.2   192.168.1.157   <none>        Ubuntu 18.04.6 LTS   4.15.0-213-generic   containerd://1.6.21
```

新 Service 复制原读写 Service 的 Pod 选择器，指向当前主实例；Kubernetes 自动分配 NodePort，不会改变原 Service。检查新 Service 的 `SELECTOR` 是否与 `pg-cluster-rw` 一致。若同名 Service 已存在，先检查它，不要直接覆盖。

NodePort 通常在每个 Kubernetes 节点的可用地址上开放同一个端口，不限于主实例所在节点；流量可以从接收连接的节点转发到主实例。实际监听的节点地址取决于集群网络配置，例如 NodePort 地址范围限制。

在 Service 输出的 `PORT(S)` 中，`5432:30344/TCP` 的第二个端口 `30344` 就是 NodePort。例如，若外部服务器可以访问上述 `master` 节点的内部 IP，可以运行：

```shell
psql -h 192.168.1.235 -p 30344 -U appuser -d appdb -W
```

IP 和端口以实际输出为准。节点 IP 不一定可从外部服务器访问；还需要网络路由、防火墙及集群网络配置允许该连接，并通过数据库认证和网络策略。主实例切换时，新 Service 根据主实例标签更新后端，已有连接可能中断并需要重新连接。

复制提供的是可用性，不能替代备份。在使用集群存储重要数据之前，请单独配置并测试备份。

## 排查问题

部署超时或实例没有就绪时，可以执行以下只读命令，检查 Operator、集群及存储状态：

```shell
kubectl get pods -n cnpg-system
kubectl describe cluster pg-cluster -n postgres-lab
kubectl get pods,pvc -n postgres-lab -o wide
kubectl get events -n postgres-lab --sort-by=.metadata.creationTimestamp
```

- `kubectl get pods -n cnpg-system`：查看 Operator Pod 状态。
- `kubectl describe cluster pg-cluster`：查看数据库集群的状态、条件及相关事件。
- `kubectl get pods,pvc`：查看 Pod 是否处于 `Pending` 或反复重启，以及 PVC 是否已绑定。
- `kubectl get events --sort-by=.metadata.creationTimestamp`：按时间查看事件，寻找调度、存储或镜像拉取错误。

若 PVC 为 `Pending`，检查本实验指定的存储类以及 PVC 的事件：

```shell
kubectl get storageclass nfs-client
kubectl describe pvc -n postgres-lab <PVC名称>
```

将 `<PVC名称>` 替换为实际名称，不要输入尖括号。根据事件检查 NFS 供应器、容量或调度条件；不要为了排查直接删除 PVC 或 PV。

若 Pod 为 `Pending`、镜像拉取失败或反复重启，先查看 Pod 的事件和容器状态，再按需查看日志：

```shell
kubectl describe pod -n postgres-lab <Pod名称>
kubectl logs -n postgres-lab <Pod名称> --all-containers=true --tail=100
```

将 `<Pod名称>` 替换为实际名称。若容器已重启，可在日志命令中添加 `--previous` 查看上一次运行的日志；若 Pod 尚未启动，日志可能不可用，应先查看事件。

若 Operator 不正常，查看其 Deployment 和日志：

```shell
kubectl describe deployment -n cnpg-system cnpg-controller-manager
kubectl logs -n cnpg-system deployment/cnpg-controller-manager --all-containers=true --tail=100
```

如果 Deployment 不存在，先检查安装命令的错误。分享排查输出前，请移除密码、凭据和敏感地址。

参考：[CloudNativePG 1.24 安装文档](https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.24/docs/src/installation_upgrade.md)、[故障排查文档](https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.24/docs/src/troubleshooting.md)。
