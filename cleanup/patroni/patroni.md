# 清理 Patroni 实验资源

以下步骤针对[部署文档](../../provision/patroni/patroni.md)创建的 Kubernetes `patroni-lab` 实验集群。删除 PVC、PV 或后端数据可能不可恢复；先停止应用写入，并确认备份可用及数据不再需要。不要在其他集群或共享命名空间直接照搬删除命令。

## 1. 确认集群和资源

```bash
kubectl config current-context
kubectl get statefulset,pods,svc,pvc,configmap,secret -n patroni-lab
kubectl get pv
```

确认当前 Kubernetes 上下文正确，命名空间及其资源属于本实验。记录 `pgdata-patroni-0`、`pgdata-patroni-1`、`pgdata-patroni-2` 对应的 PV，并检查各 PV 的回收策略和存储后端：

```bash
kubectl get pv <PV名称> -o yaml
```

将 `<PV名称>` 替换为 PVC 的 `VOLUME` 列对应的名称，分别检查三个 PV。PVC 删除后，`Delete` 回收策略可能触发存储系统删除或归档后端数据，具体行为取决于存储驱动；`Retain` 通常保留 PV 和后端数据，需按存储平台流程单独处理。不要直接删除 NFS 共享目录。

## 2. 停止并删除 Patroni

在仓库根目录执行：

```bash
kubectl delete -n patroni-lab -f provision/patroni/patroni.yaml
```

这会删除清单中的 StatefulSet、Service、配置和权限等资源，并终止 Patroni Pod。等待 Pod 消失：

```bash
kubectl get pods -n patroni-lab -l app=patroni-lab
```

Secret、Patroni 运行时创建的 DCS ConfigMap 和 StatefulSet 的 PVC 不在该清单中，不会由上述命令删除。

## 3. 删除实验 PVC 和 PV

如果保留 PVC，下次在相同命名空间中使用相同 StatefulSet 名称重新部署时，StatefulSet 会复用这些 PVC 和其中已有的 PostgreSQL 数据，而不是创建全新的数据目录。如果 DCS 状态已删除但旧数据仍然保留，重新部署可能出现初始化或集群状态不一致，不能保证自动恢复正常。需要全新部署时，确认数据不再需要后删除 PVC；需要保留数据时，应同时规划 DCS 状态和恢复流程，不要直接删除命名空间。

确认三个实例的数据都不再需要后，删除 PVC：

```bash
kubectl delete pvc -n patroni-lab pgdata-patroni-0 pgdata-patroni-1 pgdata-patroni-2
```

删除 PVC 会触发对应 PV 的回收。检查 PVC 和第 1 步记录的 PV 是否消失：

```bash
kubectl get pvc -n patroni-lab
kubectl get pv
```

当前实验的三个 PV 使用 `Delete` 回收策略，`nfs-client` 使用 NFS provisioner，且配置了 `archiveOnDelete: "true"`。PV 消失不代表 NFS 目录已彻底删除；请检查 provisioner 的实际处理结果和 NFS 后端，按存储平台流程处理保留的数据。如果 PVC 或 PV 长时间处于 `Terminating`，先用 `kubectl describe pvc -n patroni-lab <PVC名称>` 或 `kubectl describe pv <PV名称>` 检查事件及保护机制，再检查 provisioner 日志，不要直接移除 finalizer。

## 4. 删除整个实验命名空间

**仅当确认命名空间内所有资源都属于实验且数据可以删除时**，执行：

```bash
kubectl delete namespace patroni-lab
```

这会删除命名空间内剩余资源，包括尚未删除的 PVC、Secret 和 DCS ConfigMap。PVC 删除对 PV 和后端数据的影响取决于回收策略及存储驱动。如果需要保留 PVC 或命名空间中的其他资源，跳过此命令及第 3 步，逐项核对归属后清理；不能通过删除命名空间保留其中的 PVC。

## 5. 验证清理结果

```bash
kubectl get namespace patroni-lab
kubectl get pv
```

命名空间不存在表示 Kubernetes 命名空间资源已清理；再根据记录的 PV 检查是否仍有保留的卷，并向存储管理员确认 NFS 后端数据的实际状态。备份及命名空间外资源不会随命名空间删除。
