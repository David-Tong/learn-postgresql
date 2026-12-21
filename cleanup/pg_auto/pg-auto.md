# 清理 pg_auto_failover 实验资源

以下步骤针对[部署文档](../../provision/pg_auto/pg-auto.md)创建的 `pg-auto-lab` 实验集群。在仓库根目录执行命令。清理前停止应用写入，确认备份可用，并核实需要删除的数据不再使用。

## 确认集群和资源

```bash
kubectl config current-context
kubectl get statefulset,pods,svc,pvc -n pg-auto-lab
kubectl get pv
```

确认当前 Kubernetes 上下文和命名空间正确。记录 monitor 的 `data-pgaf-monitor-0` 和三个数据节点的 `data-pgaf-node-0`、`data-pgaf-node-1`、`data-pgaf-node-2` 对应的 PV，并检查回收策略和存储后端：

```bash
kubectl get pv <PV名称> -o yaml
```

将 `<PV名称>` 替换为 PVC 的 `VOLUME` 列中对应的名称，逐个检查。删除 PVC 后，PV 和后端数据的处理取决于回收策略及存储驱动；不要直接删除 NFS 共享目录。

## 删除实验工作负载

```bash
kubectl delete -n pg-auto-lab -f provision/pg_auto/pg-auto.yaml
kubectl get pods -n pg-auto-lab
```

该命令删除清单中的 StatefulSet 和 Service，并终止其 Pod。等待实验 Pod 消失，再处理存储。StatefulSet 的 PVC 默认会保留；实际是否保留应以集群中的 PVC 为准。

## 按需删除 PVC

保留 PVC 时，使用相同名称重新部署可能复用已有数据。monitor 状态和数据节点的数据需要一起考虑，不能假定只保留其中一部分即可正常恢复。

确认四个 PVC 中的数据都不再需要后，执行：

```bash
kubectl delete pvc -n pg-auto-lab data-pgaf-monitor-0 data-pgaf-node-0 data-pgaf-node-1 data-pgaf-node-2
kubectl get pvc -n pg-auto-lab
kubectl get pv
```

检查先前记录的 PV 和 NFS 后端数据的实际状态。PV 消失不一定意味着后端数据已彻底删除；具体处理方式取决于存储配置。如果 PVC 或 PV 长时间处于 `Terminating`，先检查对应资源的事件及存储驱动日志，不要直接移除 finalizer。

如果还要删除命名空间，只有在确认其中所有资源都属于实验且数据可以删除时才执行 `kubectl delete namespace pg-auto-lab`。删除命名空间也会删除其中剩余的 PVC；需要保留 PVC 时不要删除命名空间。
