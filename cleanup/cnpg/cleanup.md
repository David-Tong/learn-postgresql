# 清理 CloudNativePG 实验资源

pg_auto_failover ????? [pg_auto_failover ??](../pg_auto/pg-auto.md)?

Patroni 对应内容见 [Patroni 文档](../patroni/patroni.md)。

本文统一清理[部署文档](../../provision/cnpg/deploy-postgresql.md)创建的数据库、测试资源、命名空间及独占的 CloudNativePG Operator。删除集群会停止数据库服务；删除数据卷和备份可能永久删除数据。先确认当前上下文、资源归属和数据保留要求，并保存需要的备份。以下命令不会删除 Kubernetes 集群本身。

## 1. 检查资源

```shell
kubectl config current-context
kubectl get cluster,pods,pvc,svc -n postgres-lab -o wide
kubectl get backup,scheduledbackup -n postgres-lab
kubectl get clusters.postgresql.cnpg.io -A
kubectl get pv -o wide
```

确认 `pg-cluster`、`pg-read-write` 和其他待清理资源确实属于本实验。记录相关 PVC 绑定的 PV 和 PV 的回收策略；不要仅凭名称删除不明资源。如果实验中注入了网络故障，先按对应实验文档清除规则。

## 2. 停止测试 Pod

```shell
kubectl delete pod pg-read-write -n postgres-lab --ignore-not-found
```

其他单独创建的测试 Pod，确认名称和用途后逐个删除：

如果 Pod 属于 Deployment、Job 等控制器，直接删除 Pod 可能会被重新创建；先用 `kubectl describe pod` 检查 `Controlled By`，确认归属后按实际名称删除对应的测试控制器。不要逐个删除由 CloudNativePG 管理的数据库 Pod，Operator 会重新创建它们。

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
kubectl get pv -o wide
```

例如，确认名为 `pg-cluster-2` 的残留 PVC 确属本实验且数据可丢弃后：

```shell
kubectl delete pvc pg-cluster-2 -n postgres-lab
```

PVC 名称是示例；其他残留卷根据实际输出逐个确认并处理，不要删除其他集群的卷。

PVC 删除后，PV 和底层存储是否保留取决于回收策略及存储提供者；`Retain` 的 PV 和 NFS 上的数据可能仍需由存储管理员按环境流程清理。不要直接删除共享 PV 或 NFS 目录。备份实验使用的对象存储备份不会随这些操作自动清除，确认保留要求后按对象存储流程处理。

确认以下资源属于实验且不再使用后，可删除手动创建的 Secret 和备份记录：

```shell
kubectl delete secret postgres-secret app-secret pg-backup-s3 -n postgres-lab --ignore-not-found
kubectl get backup -n postgres-lab
```

例如，确认一次性备份记录属于本实验后：

```shell
kubectl delete backup pg-cluster-backup-once -n postgres-lab --ignore-not-found
```

删除 Backup 记录不等于删除对象存储中的备份数据。确认对象存储位置、数据归属和保留要求后，使用对应存储平台清理本实验的备份及 WAL；不要删除共享 bucket。

## 5. 删除实验命名空间

检查所有剩余资源；以下命令可能因权限不足或资源类型缺失而不能列出全部内容，还应结合环境清单确认：

```shell
kubectl get all,configmap,secret,pvc,serviceaccount,role,rolebinding -n postgres-lab
```

确认 `postgres-lab` 专属于本实验且全部剩余资源都可删除后：

```shell
kubectl delete namespace postgres-lab --wait=true
```

命名空间删除会删除其中所有资源，并可能触发 PVC 底层存储回收；如含其他用途，保留命名空间并只删除确认属于实验的资源。

## 6. 卸载独占的 Operator 和 CRD

Operator 和 CRD 是集群范围的共享资源。先确认所有命名空间均没有需要保留的 CloudNativePG 资源，且该 Operator、webhook、RBAC 和 `cnpg-system` 命名空间不被其他工作负载使用。**删除 CRD 会删除其所有自定义资源，不能只根据 `postgres-lab` 是否为空判断安全。** 先确认查询没有权限错误，再逐项检查已安装 CRD 的所有实例：

```shell
kubectl get crd -o name | grep '\.cnpg\.io\|\.postgresql\.cnpg\.io'
```

```shell
kubectl get clusters.postgresql.cnpg.io,backups.postgresql.cnpg.io,scheduledbackups.postgresql.cnpg.io,poolers.postgresql.cnpg.io -A
```

还需对第一条列出的其他 CNPG CRD 逐一执行 `kubectl get <resource> -A`；若任一资源仍被使用、查询失败，或安装方式并非下述清单，停止并按实际安装方式处理。完成上面的数据库和残留资源清理后，若确认 Operator 是按部署文档中的 **1.24.4 官方清单**独占安装，可用同一清单卸载：

```shell
kubectl delete -f https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/release-1.24/releases/cnpg-1.24.4.yaml --ignore-not-found
```

该清单包含集群级资源及 CRD；操作会影响整个 Kubernetes 集群。Helm、其他版本或其他安装方式应使用其对应的卸载方式，不要照搬此命令。卸载后检查 Operator 命名空间、CRD 和相关 PV 是否仍有残留，并按归属处理。若还安装了本机 `kubectl cnpg` 插件，它位于客户端，不会随 Operator 卸载；按安装方式单独卸载。

## 7. 最终核对

确认实验命名空间、数据库资源、独占 Operator 资源已按预期移除；检查已记录的 PV 和对象存储数据是否按保留策略处理。不要因本指南而删除共享 Kubernetes 集群、存储类、PV 或对象存储数据。
