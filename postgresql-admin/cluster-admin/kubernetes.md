# Kubernetes 层面的 PostgreSQL 集群管理

本文介绍 Kubernetes 层面的 Cluster、Pod、Service、存储和 Operator 管理。示例使用 [CloudNativePG 实验](../../postgresql-provision/cloudnative-pg/README.md)中的 `postgres-lab` 命名空间和 `pg-cluster` 集群，由 Operator 管理一个主实例和两个副本。运行 `kubectl` 的用户需要相应的 Kubernetes 权限。PostgreSQL 复制状态和 WAL 查询见 [PostgreSQL 层面的集群管理](postgresql.md)。

## 1. 检查集群状态

```shell
kubectl get cluster pg-cluster -n postgres-lab
kubectl describe cluster pg-cluster -n postgres-lab
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -o wide
kubectl get pvc -n postgres-lab -o wide
kubectl get events -n postgres-lab --sort-by=.metadata.creationTimestamp
```

检查期望实例数与就绪实例数、Pod 状态和 PVC 是否为 `Bound`。`describe` 和事件可帮助定位调度、存储、镜像或数据库启动问题。不要直接删除 PVC 排查，因为可能导致数据丢失。

如已安装 CloudNativePG kubectl 插件，还可以查看主实例、各副本和复制概况：

```shell
kubectl cnpg status pg-cluster -n postgres-lab
```

重点查看 `Cluster Summary` 中的 `Primary instance`、`Status` 和 `Ready instances`；`Instances status` 显示各实例的角色、状态和节点；`Streaming Replication status` 显示副本的 LSN、`State` 和 `Replay Lag`。这些信息可能在不同时间采集，数值不一定完全同步。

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

## 2. 查看主实例和服务

```shell
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -L cnpg.io/instanceRole -o wide
kubectl get svc -n postgres-lab -o wide
kubectl get endpoints pg-cluster-rw -n postgres-lab
```

Pod 标签中的 `primary` 表示当前主实例，`replica` 表示副本。`pg-cluster-rw` 是读写服务，其 endpoints 应包含当前就绪主实例。主实例切换后，服务后端会变化，已有连接可能中断，客户端需要重新连接。若创建了 NodePort，也应检查其选择器与 `pg-cluster-rw` 一致。

## 3. 主实例切换

主实例发生故障时，Operator 可能自动执行故障切换；切换期间服务可能短暂不可用，客户端需要重连。先用第 1、2 节的命令观察集群状态、当前主实例和服务后端，不要手动删除主实例 Pod 来模拟故障。

计划维护时，可以在健康的测试集群中使用已安装的 `kubectl cnpg` 插件执行计划内切换。先确认备份可恢复、候选副本就绪且复制状态正常，并安排维护窗口：

```shell
kubectl cnpg promote pg-cluster <副本Pod名称> -n postgres-lab
```

将 `<副本Pod名称>` 替换为第 2 节中实际处于 `replica` 角色的 Pod 名称，不要输入尖括号。切换会中断现有连接，执行后再次检查主实例、服务后端和复制状态，确认客户端能重新连接。不要在未评估影响时对重要集群执行。

## 4. 排查 Operator 和实例

```shell
kubectl get pods -n cnpg-system
kubectl logs -n cnpg-system deployment/cnpg-controller-manager --all-containers=true --tail=100
kubectl describe pod -n postgres-lab <Pod名称>
kubectl logs -n postgres-lab <Pod名称> --all-containers=true --tail=100
```

将 `<Pod名称>` 替换为实际名称，不要输入尖括号。若容器已重启，可在日志命令中添加 `--previous` 查看上一次运行的日志；未启动的容器可能没有日志。若 PVC 为 `Pending`，用 `kubectl describe pvc -n postgres-lab <PVC名称>` 查看事件。分享日志前移除凭据和敏感信息。

## 5. 调整实例数

实例数由 Cluster 的 `spec.instances` 控制，Operator 根据配置协调实例。调整前先确认集群健康、备份可恢复，并检查节点资源和存储容量；本实验每个实例请求一个 1Gi PVC。扩容和缩容都可能影响负载和可用性，缩容前尤其要确认副本及数据保留策略。

```shell
kubectl edit cluster pg-cluster -n postgres-lab
```

在编辑器中调整 `spec.instances` 并保存后，用第 1 节的命令观察协调进度，并[检查复制状态](postgresql.md#查看-wal-复制延迟)。例如从 `3` 增至 `4` 会增加一个实例及其存储需求。实验的 [cluster.yaml](../../postgresql-provision/cloudnative-pg/cluster.yaml) 仍记录原来的实例数；如果希望该变更长期保留，应同步更新清单，否则以后重新应用清单可能恢复原值。不要通过手动删除 Pod 或 PVC 代替规划好的缩容。

### 关注存储和 WAL

PVC 为 `Bound` 只说明卷已绑定，不代表后端有足够空间。本实验使用 NFS：在存储服务器检查导出目录所在文件系统的剩余空间、inode 和配额，并关注主实例及副本的使用情况。WAL 会占用空间；复制或归档异常可能使 WAL 积压，磁盘满会影响数据库运行。排查时先确认原因和恢复方案，不要手动删除 WAL 文件或 PVC。

有关部署和进一步排查，参阅[实验说明](../../postgresql-provision/cloudnative-pg/README.md)、[自动故障切换](https://cloudnative-pg.io/documentation/1.24/failover/)及 [CloudNativePG 1.24 故障排查文档](https://cloudnative-pg.io/documentation/1.24/troubleshooting/)。
