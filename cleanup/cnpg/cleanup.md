# 清理 CloudNativePG 实验资源

Patroni 对应内容见 [Patroni 文档](../patroni/patroni.md)。

本文清理[部署文档](../../provision/cnpg/deploy-postgresql.md)创建的 `postgres-lab/pg-cluster` 和实验 Pod。删除集群会停止数据库服务；删除数据卷可能永久删除数据库数据。先确认当前上下文、资源归属和数据保留要求，并保存需要的备份。以下命令不会删除 Kubernetes 集群本身。

## 1. 检查资源

```shell
kubectl config current-context
kubectl get cluster,pods,pvc,svc -n postgres-lab -o wide
kubectl get backup,scheduledbackup -n postgres-lab
kubectl get pv -o wide
```

确认 `pg-cluster`、`pg-read-write` 和其他待清理资源确实属于本实验。记录相关 PVC 绑定的 PV 和 PV 的回收策略；不要仅凭名称删除不明资源。如果实验中注入了网络故障，先按对应实验文档清除规则。

## 2. 停止测试 Pod

```shell
kubectl delete pod pg-read-write -n postgres-lab --ignore-not-found
```

其他单独创建的测试 Pod，确认名称和用途后逐个删除：

```shell
kubectl delete pod <测试Pod名称> -n postgres-lab
```

如果 Pod 属于 Deployment、Job 等控制器，直接删除 Pod 可能会被重新创建；先检查 `kubectl describe pod <测试Pod名称> -n postgres-lab` 中的 `Controlled By`，确认归属后删除对应的测试控制器。不要逐个删除由 CloudNativePG 管理的数据库 Pod，Operator 会重新创建它们。

## 3. 删除数据库集群

如果执行过备份实验，先确认定时备份不再需要，再按实际名称删除；`pg-cluster-daily` 是实验文档中的示例名称：

```shell
kubectl delete scheduledbackup pg-cluster-daily -n postgres-lab --ignore-not-found
kubectl delete cluster pg-cluster -n postgres-lab --wait=true
kubectl get cluster,pods,pvc,svc -n postgres-lab -o wide
```

等待集群及其管理的 Pod 和 Service 删除。若创建过恢复集群 `pg-restore`，确认其数据不再需要后，也要单独执行 `kubectl delete cluster pg-restore -n postgres-lab --wait=true`。部署文档中可选创建的 NodePort Service 需要单独删除：

```shell
kubectl delete service pg-cluster-nodeport -n postgres-lab --ignore-not-found
```

## 4. 检查并清理剩余数据和资源

删除 Cluster 后重新检查 PVC，不要假定数据卷一定已删除或保留。确认属于实验且数据可以丢弃后，按实际名称逐个删除仍存在的 PVC：

```shell
kubectl get pvc -n postgres-lab -o wide
kubectl delete pvc <PVC名称> -n postgres-lab
kubectl get pv -o wide
```

PVC 删除后，PV 和底层存储是否保留取决于回收策略及存储提供者；`Retain` 的 PV 和 NFS 上的数据可能仍需由存储管理员按环境流程清理。不要直接删除共享 PV 或 NFS 目录。备份实验使用的对象存储备份不会随这些操作自动清除，确认保留要求后按对象存储流程处理。

确认以下资源属于实验且不再使用后，可删除手动创建的 Secret 和备份记录：

```shell
kubectl delete secret postgres-secret app-secret pg-backup-s3 -n postgres-lab --ignore-not-found
kubectl get backup -n postgres-lab
kubectl delete backup <备份记录名称> -n postgres-lab
```

删除 Backup 记录不等于删除对象存储中的备份数据。若整个 `postgres-lab` 命名空间仅用于本实验且其中所有剩余资源均可删除，可以最后运行 `kubectl delete namespace postgres-lab`；这会删除该命名空间内的所有资源。CloudNativePG Operator 和 `cnpg-system` 可能被其他集群使用，本文保留它们。
