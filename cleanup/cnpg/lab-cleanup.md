# 清理 CloudNativePG 实验集群

Patroni 对应内容见 [Patroni 文档](../patroni/patroni.md)。

本文清理[部署实验](../../provision/cnpg/deploy-postgresql.md)创建的 `postgres-lab/pg-cluster`。删除集群会停止数据库服务，清理数据卷可能永久删除 `appdb` 和其他数据库中的数据。先确认当前 context、资源归属和备份保留要求。以下命令不会删除 Kubernetes 集群或 CloudNativePG Operator。

## 1. 检查资源

```bash
kubectl config current-context
kubectl get cluster,pods,pvc,svc -n postgres-lab -o wide
kubectl get backup,scheduledbackup -n postgres-lab
kubectl get pv -o wide
```

确认 `pg-cluster` 是要删除的实验集群，记录其 PVC、绑定的 PV 和 PV 回收策略。部署清单使用 `nfs-client` 存储类；底层 NFS 数据是否保留取决于存储配置。如果做过网络故障实验，先按 [failover](../../failover/cnpg/cloudnative-pg.md) 或[副本丢包](../../replica-packet-loss/cnpg/cloudnative-pg.md)文档清理规则。

## 2. 停止实验并删除集群

确认测试 Pod 和定时备份属于本实验后执行；不存在的资源会被跳过：

```bash
kubectl delete pod pg-read-write -n postgres-lab --ignore-not-found
kubectl delete scheduledbackup pg-cluster-daily -n postgres-lab --ignore-not-found
kubectl delete cluster pg-cluster -n postgres-lab --wait=true
kubectl get cluster,pods,pvc,svc -n postgres-lab -o wide
```

删除 Cluster 会停止数据库服务并移除 Operator 管理的实例；不要逐个删除数据库 Pod，它们可能被 Operator 重建。如果使用了不同名称的定时备份，先核对后按实际名称删除。若创建了恢复演练集群 `pg-restore`，确认数据不再需要后单独删除：

```bash
kubectl delete cluster pg-restore -n postgres-lab --wait=true
```

部署文档中可选创建的 NodePort Service 需单独删除：

```bash
kubectl delete service pg-cluster-nodeport -n postgres-lab --ignore-not-found
```

## 3. 清理剩余数据和资源

等待集群和 Pod 删除后检查 PVC，不要假定数据卷一定已删除或保留。确认残留 PVC 属于实验且数据可以丢弃后，替换名称逐个删除：

```bash
kubectl get pvc -n postgres-lab -o wide
kubectl describe pvc <PVC名称> -n postgres-lab
kubectl delete pvc <PVC名称> -n postgres-lab
kubectl get pv -o wide
```

不要输入尖括号。PVC 删除后，PV 和底层存储是否保留取决于回收策略及存储提供者；`Retain` 的 PV 和 NFS 数据可能仍需按环境流程清理，不要直接删除共享 PV 或目录。

确认 Secret 和备份记录属于实验且不再被使用后，按需清理：

```bash
kubectl delete secret postgres-secret app-secret pg-backup-s3 -n postgres-lab --ignore-not-found
kubectl get backup -n postgres-lab
kubectl delete backup <备份记录名称> -n postgres-lab
```

删除 Backup 记录不会清空对象存储；备份和 WAL 需确认恢复及保留要求后，按对象存储流程单独处理。保留备份时，应安全保管恢复所需凭据。

## 4. 验证

```bash
kubectl get cluster,pods,pvc,svc -n postgres-lab -o wide
kubectl get backup,scheduledbackup -n postgres-lab
kubectl get pv -o wide
```

确认 `pg-cluster` 及不再需要的实验资源已清理，并检查底层存储和对象存储。如果整个 `postgres-lab` 命名空间仅用于本实验，且所有剩余资源均可删除，可最后执行 `kubectl delete namespace postgres-lab`。该操作会删除命名空间内所有资源；Operator 位于 `cnpg-system`，可能被其他集群使用，因此保留。另见[部署目录中的清理说明](cleanup.md)。
