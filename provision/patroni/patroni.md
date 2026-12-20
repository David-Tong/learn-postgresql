# 在 Kubernetes 中创建 Patroni 集群

本文使用 [Patroni 官方 Kubernetes 示例](https://github.com/patroni/patroni/tree/master/kubernetes)，在独立的 kind 集群中创建一个三实例 PostgreSQL 集群。Patroni 使用 Kubernetes Endpoints 保存协调状态，不需要另外部署 etcd；StatefulSet 包含一个主库和两个副本。

**仅用于可丢弃的本地实验。** 官方示例使用 `emptyDir`、公开的示例密码和演示配置；Pod 重建可能丢失该 Pod 的数据，整个集群故障可能造成数据丢失。它没有配置生产级持久存储、独立备份和安全策略，也不应与现有 CNPG 集群共用数据目录或命名空间。

本文使用 Bash、Docker、Git、`kind` 和 `kubectl`。Docker 构建时需要网络；执行 `kind create cluster` 会创建新集群并切换 kubectl 上下文，请勿把后续命令指向现有集群。

## 1. 创建隔离的 Kubernetes 集群

确认工具可用并记录当前上下文：

```bash
docker version
kind version
kubectl version --client
git --version
kubectl config current-context
```

创建名为 `patroni-lab` 的 kind 集群：

```bash
kind create cluster --name patroni-lab
```

确认上下文是 `kind-patroni-lab`，后续所有 kubectl 命令都显式指定它：

```bash
kubectl config current-context
kubectl --context kind-patroni-lab cluster-info
kubectl --context kind-patroni-lab get nodes
```

如果名称已存在，先确认它属于本实验；不要覆盖其他集群。这个示例默认使用 `default` 命名空间，只适合专用 kind 集群。

## 2. 下载官方示例并构建镜像

在一个新的工作目录获取官方仓库。本示例使用上游默认分支，代码、依赖和版本会随时间变化；记录提交号，后续重现实验时检出相同提交。

```bash
git clone https://github.com/patroni/patroni.git patroni-upstream
cd patroni-upstream
git rev-parse HEAD
cd kubernetes
```

先阅读 `Dockerfile` 和 `patroni_k8s.yaml`，确认其中的镜像、默认密码、临时存储、Service 和 RBAC 符合实验要求。官方示例创建集群级 RBAC，因此只在上面创建的隔离集群使用。

按官方示例构建镜像并加载到该 kind 集群：

```bash
docker build -t patroni:latest .
```

```bash
kind load docker-image patroni:latest --name patroni-lab
```

官方 StatefulSet 使用 `patroni` 镜像和 `IfNotPresent`；加载镜像后，kind 节点才能使用本地构建的镜像。此步骤不把镜像发布到远程仓库。

## 3. 创建 Patroni

确认当前目录是上游仓库的 `kubernetes` 目录，先查看将要创建的资源：

```bash
kubectl --context kind-patroni-lab apply --dry-run=client -f patroni_k8s.yaml
```

创建示例资源：

```bash
kubectl --context kind-patroni-lab apply -f patroni_k8s.yaml
```

清单包括 `patronidemo` StatefulSet、主库和副本 Service、Secret、ServiceAccount 及 RBAC。它使用官方示例的 `default` 命名空间和 `patronidemo` scope；与其他 Patroni 文档中的示例 `pg-lab` 不是同一个名称。

## 4. 验证集群

等待 StatefulSet 完成并查看角色：

```bash
kubectl --context kind-patroni-lab -n default rollout status statefulset/patronidemo --timeout=5m
```

```bash
kubectl --context kind-patroni-lab -n default get pods -l cluster-name=patronidemo -L role -o wide
```

查看 Patroni 自身的成员信息。官方镜像已提供必要环境变量，使用容器内的 `patronictl`：

```bash
kubectl --context kind-patroni-lab -n default exec patronidemo-0 -- patronictl list
```

预期看到一个 `Leader` 和两个 `Replica`；再查看 Service 后端：

```bash
kubectl --context kind-patroni-lab -n default get service,endpoints -l cluster-name=patronidemo
```

官方示例中 `patronidemo` 是主库入口，`patronidemo-repl` 选择副本。比较后端 IP 与 Pod IP，确认主库入口指向当前 leader；连接进入主库后可用 `SELECT pg_is_in_recovery();` 验证主库返回 `f`。Service 名称、标签与 CNPG 的 `-rw` / `-ro` 不同。

如果未就绪，先检查 Pod 事件和日志：

```bash
kubectl --context kind-patroni-lab -n default describe pod patronidemo-0
```

```bash
kubectl --context kind-patroni-lab -n default logs patronidemo-0 --tail=200 --timestamps
```

根据实际异常 Pod 名称替换 `patronidemo-0`，检查镜像、Kubernetes API 权限、网络和成员日志；不要反复删除数据来强制恢复。

## 5. 后续实验与清理

切换和故障实验参见[计划切换](../../switchover/patroni/patroni.md)和[故障转移](../../failover/patroni/patroni.md)。这些文档使用占位 scope 和配置路径；本例应在 Pod 内运行 `patronictl` 并使用 `patronidemo`。实验结束后确认不再需要该 kind 集群中的全部资源和数据，再删除该专用集群：

```bash
kind delete cluster --name patroni-lab
```

此命令删除整个 `patroni-lab` kind 集群及其数据；不会自动恢复此前的 kubectl 上下文，请按第 1 节记录切换回来。本仓库尚未提供针对你现有多节点 Kubernetes 集群的持久化 Patroni 清单；将此演示用于该环境之前，需要单独设计 PVC、镜像分发、命名空间、RBAC、凭据、备份及故障域。
