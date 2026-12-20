# PostgreSQL 存储动态扩容

pg_auto_failover ????? [pg_auto_failover ??](../pg_auto/storage-expansion.md)?

Patroni 对应内容见 [Patroni 文档](../patroni/storage-expansion.md)。

本文研究 [CloudNativePG 实验](../../../provision/cnpg/deploy-postgresql.md)的存储扩容，不会自动修改集群。仓库清单为 `pg-cluster` 配置三个实例，每个实例请求一个 `1Gi` 数据 PVC，使用名为 `nfs-client` 的 StorageClass；实际配置以集群查询结果为准。扩容的是实例存储，不是单独某个数据库。

## 1. 先确认存储类型和剩余空间

```shell
kubectl get cluster pg-cluster -n postgres-lab
kubectl get pvc -n postgres-lab -o wide
kubectl get storageclass nfs-client -o yaml
```

查看 StorageClass 的 `provisioner` 和 `allowVolumeExpansion`，并确认所有实例和 PVC 健康。`nfs-client` 只是名称，不能仅凭名称判断供应器或扩容能力。

PVC 的 `1Gi` 是请求量，不一定是后端实际预留空间或使用上限。如果后端是 NFS，还需要在 NFS 服务器检查导出目录所在文件系统的剩余空间、inode 和配额；`kubectl get pvc` 的容量不能代替这些检查。

## 2. 根据存储能力选择方案

- 如果实际使用 **nfs-subdir-external-provisioner**，它的官方说明明确指出不支持卷扩容，PVC 请求量通常也不限制目录使用量。应先确认 NFS 服务器空间和配额；需要更多实际空间时，规划扩容 NFS 后端文件系统，或迁移到支持扩容的存储。不要仅把 `allowVolumeExpansion` 改为 `true` 就尝试扩容 PVC。
- 如果使用其他供应器，必须同时确认 `allowVolumeExpansion: true` **以及供应器确实支持**扩容。还要查看供应器文档，确认能否在线扩容正在使用的卷。仅看到 `true` 不足以证明扩容一定成功。
- 不支持 PVC 扩容时，不要直接修改容量并等待成功；应制定迁移或恢复方案。迁移前验证备份和恢复，评估停机和数据风险。不要删除 PVC、PV 或 WAL 文件来腾空间。

## 3. 支持扩容时：调整 Cluster

仅在确认供应器支持扩容、后端容量充足、备份可恢复且集群健康后操作。以下以每个实例从 `1Gi` 扩至 `2Gi` 为例；实际目标应根据容量规划决定。

```shell
kubectl edit cluster pg-cluster -n postgres-lab
```

在编辑器中找到并修改：

```yaml
spec:
  storage:
    size: 2Gi
```

保存后，Operator 会尝试更新各实例的 PVC。不要直接编辑 PV 容量；扩容是增加容量，不是缩容。为防止后续重新应用旧配置把期望值改回去，还需同步更新部署使用的 [cluster.yaml](../../../provision/cnpg/cluster.yaml) 或其他配置来源。

## 4. 验证扩容

```shell
kubectl get cluster pg-cluster -n postgres-lab
kubectl get pvc -n postgres-lab -o wide
kubectl describe pvc -n postgres-lab <PVC名称>
kubectl get events -n postgres-lab --sort-by=.metadata.creationTimestamp
```

将 `<PVC名称>` 替换为实际名称，不要输入尖括号。检查每个 PVC 的请求量、状态容量和事件；目标是所有实例的状态容量都达到预期，且集群恢复就绪。仅配置已保存或 PVC 仍为 `Bound` 不代表扩容完成。

如果事件显示失败或等待文件系统扩容，先按供应器文档排查。有的存储支持在线扩容，有的需要计划维护并重建 Pod；不要直接删除主实例 Pod，先评估副本健康、切换和停机风险。对于 NFS，也要再次检查服务器实际剩余空间和配额。

参考：[CloudNativePG 1.24 卷扩容](https://cloudnative-pg.io/documentation/1.24/storage/#volume-expansion)、[Kubernetes PVC 扩容](https://kubernetes.io/docs/concepts/storage/persistent-volumes/#expanding-persistent-volumes-claims)、[NFS Subdir External Provisioner 限制](https://github.com/kubernetes-sigs/nfs-subdir-external-provisioner#nfs-provisioner-limitationspitfalls)。
