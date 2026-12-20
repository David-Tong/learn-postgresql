# CloudNativePG 备份、定时备份与恢复实验

pg_auto_failover ????? [pg_auto_failover ??](../pg_auto/pg-auto.md)?

Patroni 对应内容见 [Patroni 文档](../patroni/patroni.md)。

本实验针对仓库部署的 CloudNativePG **1.24**、`postgres-lab/pg-cluster`，使用 S3 兼容对象存储保存物理基础备份和 WAL。副本和 failover 不能替代备份。这里需要已有可从 PostgreSQL Pod 访问的对象存储及 bucket；NFS PVC 不自动提供对象存储。较新 Operator 的备份接口可能不同，请查对应版本文档。

基础备份加连续 WAL 归档可以恢复到最后可用 WAL，也支持时间点恢复。备份频率不等于数据丢失上限：还要监控 WAL 归档延迟和失败。下面在独立测试环境操作；确认对象存储容量、网络、权限及恢复所需空间。保留策略会删除过期对象，使用专用 bucket/前缀并先确认没有其他数据。

## 观察当前状态

开始前检查集群和已有备份资源；如需 `kubectl cnpg`，先按 [插件安装说明](../../kubectl-plugin/cnpg/cloudnative-pg.md)安装。

```bash
kubectl config current-context
kubectl cnpg status pg-cluster -n postgres-lab
kubectl get cluster pg-cluster -n postgres-lab
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -L cnpg.io/instanceRole
kubectl get backup,scheduledbackup -n postgres-lab
kubectl describe cluster pg-cluster -n postgres-lab
```

确认三个实例健康，记录当前主实例、已有备份和定时备份，以及 Cluster 中已有的备份配置。没有 Backup 或 ScheduledBackup 时列表为空属于正常情况；如已有配置，先核对用途，避免覆盖。实验过程中可用 `kubectl get backup -n postgres-lab -w` 持续观察备份状态，按 `Ctrl+C` 结束。

## 1. 准备对象存储凭据

准备 bucket，例如 `pg-lab-backups`，以及具备该前缀读、写、列举和删除权限的账号。准备私有文件 `access-key`、`secret-key`，分别仅包含对应值，避免把凭据写入命令历史或仓库；文件权限应限制访问。实际权限要求参考 [对象存储文档](https://cloudnative-pg.io/documentation/1.24/appendixes/object_stores/)。

```bash
kubectl config current-context
kubectl get cluster pg-cluster -n postgres-lab
kubectl create secret generic pg-backup-s3 -n postgres-lab \
  --from-file=ACCESS_KEY_ID=./access-key \
  --from-file=ACCESS_SECRET_KEY=./secret-key
```

如果 Secret 已存在，先检查用途并按本环境的凭据轮换流程处理，不要盲目覆盖。安全保管或移除本地凭据文件。恢复时也需要凭据；数据库备份不包含 Kubernetes Secret，应另行安全备份。

确认实例镜像含 `barman-cli-cloud`（官方 CNPG PostgreSQL 镜像包含），对象存储 endpoint 从 Pod 网络可达；自签 CA 的 HTTPS 需要按官方文档配置 `endpointCA`。不要在生产使用明文 HTTP。

## 2. 配置 WAL 归档与备份目的地

先备份当前 Cluster 配置用于审阅，并检查是否已有 `spec.backup`；在集群之外安全保存敏感配置。编辑现有资源，**合并**以下 `backup` 到 `spec`，不要覆盖其他字段：

```bash
kubectl edit cluster pg-cluster -n postgres-lab
```

```yaml
  backup:
    retentionPolicy: "30d"
    barmanObjectStore:
      destinationPath: s3://pg-lab-backups/pg-lab/
      endpointURL: https://s3.example.com
      s3Credentials:
        accessKeyId:
          name: pg-backup-s3
          key: ACCESS_KEY_ID
        secretAccessKey:
          name: pg-backup-s3
          key: ACCESS_SECRET_KEY
      wal:
        compression: gzip
      data:
        compression: gzip
```

替换 bucket、前缀和 endpoint；AWS S3 默认 endpoint 可省略 `endpointURL`。`30d` 是恢复窗口保留策略，并非保证每个备份恰好保留 30 天；策略会自动删除不再需要的备份。配置完成后检查：

```bash
kubectl get cluster pg-cluster -n postgres-lab -o yaml
kubectl describe cluster pg-cluster -n postgres-lab
kubectl logs -n cnpg-system deployment/cnpg-controller-manager --all-containers=true --timestamps --tail=200
```

确认配置生效、实例健康、日志无对象存储认证或归档错误。不要将 Secret 内容贴到日志或工单。建议把经过审阅的配置同步到部署清单，否则将来重新应用清单可能覆盖现场配置。

## 3. 执行一次手动备份

保存以下内容为 `backup-once.yaml`，名称必须在 namespace 内唯一：

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: pg-cluster-backup-once
  namespace: postgres-lab
spec:
  method: barmanObjectStore
  cluster:
    name: pg-cluster
```

```bash
kubectl apply -f backup-once.yaml
kubectl get backup -n postgres-lab -w
kubectl describe backup pg-cluster-backup-once -n postgres-lab
```

看到 `Phase: completed` 才表示基础备份完成。失败时查看 `describe` 的错误和事件，再查看当前主库及 Operator 日志：

```bash
PRIMARY=$(kubectl get cluster pg-cluster -n postgres-lab -o jsonpath='{.status.currentPrimary}')
kubectl logs -n postgres-lab "$PRIMARY" -c postgres --timestamps --tail=300
kubectl logs -n cnpg-system deployment/cnpg-controller-manager --all-containers=true --timestamps --tail=300
kubectl get events -n postgres-lab --sort-by=.lastTimestamp
kubectl exec -n postgres-lab "$PRIMARY" -c postgres -- psql -U postgres -d postgres -c 'SELECT * FROM pg_stat_archiver;'
```

查看 `failed_count`、`last_failed_wal` 和时间，并结合日志判断是否仍有失败；计数是累计值。检查 bucket 中有基础备份和 WAL，关注归档持续推进。单个 completed 状态不能证明以后 WAL 归档持续正常，也不能替代恢复演练。

## 4. 配置定时备份

保存为 `scheduled-backup.yaml`：

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: ScheduledBackup
metadata:
  name: pg-cluster-daily
  namespace: postgres-lab
spec:
  schedule: "0 0 0 * * *"
  method: barmanObjectStore
  cluster:
    name: pg-cluster
```

```bash
kubectl apply -f scheduled-backup.yaml
kubectl get scheduledbackup -n postgres-lab
kubectl describe scheduledbackup pg-cluster-daily -n postgres-lab
kubectl get backup -n postgres-lab
```

表达式有六段，首段是秒；此例每天午夜运行，实际时区取决于 Operator 环境，应检查其时区并验证下次执行时间。前面的手工备份已提供首次备份。定期检查新建 Backup 是否 completed、WAL 归档及对象存储容量。暂停新计划可设置 `spec.suspend: true`，恢复时设为 `false`。

## 5. 恢复到新集群并验证

CloudNativePG 恢复会创建**新集群**，不会原地覆盖原集群。以下使用同 namespace 的 Secret 和独立 PVC；先确认 `pg-restore` 不存在、存储类有容量。恢复目标是最后可用的 WAL，不是实时同步。恢复集群不要向原备份目录写入新的归档。

保存为 `restore-cluster.yaml`，替换对象存储信息；PostgreSQL 主版本必须与源备份兼容，确保恢复镜像版本与源集群相同：

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: pg-restore
  namespace: postgres-lab
spec:
  instances: 1
  # 按源集群实际 imageName 指定相同的 PostgreSQL 镜像
  # imageName: ghcr.io/cloudnative-pg/postgresql:17.5
  storage:
    storageClass: nfs-client
    size: 1Gi
  bootstrap:
    recovery:
      source: source-backup
  externalClusters:
    - name: source-backup
      barmanObjectStore:
        destinationPath: s3://pg-lab-backups/pg-lab/
        endpointURL: https://s3.example.com
        serverName: pg-cluster
        s3Credentials:
          accessKeyId:
            name: pg-backup-s3
            key: ACCESS_KEY_ID
          secretAccessKey:
            name: pg-backup-s3
            key: ACCESS_SECRET_KEY
```

`serverName` 指向源集群在 bucket 中的目录；应核对实际备份的 server name。私有 CA 也需在恢复配置中引用。先检查源镜像并设置恢复清单中的 `imageName`：

```bash
kubectl get pod -n postgres-lab -l cnpg.io/cluster=pg-cluster -o jsonpath='{.items[0].spec.containers[?(@.name=="postgres")].image}{"\n"}'
kubectl apply -f restore-cluster.yaml
kubectl get cluster,pods,pvc -n postgres-lab -w
```

等待 `pg-restore` Ready，再确认数据和恢复时间符合预期：

```bash
kubectl describe cluster pg-restore -n postgres-lab
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-restore
kubectl exec -n postgres-lab pg-restore-1 -c postgres -- psql -U postgres -d appdb -c 'SELECT current_database(), pg_is_in_recovery();'
```

检查实际业务表及已知测试记录，不要只依赖连接成功。失败时查看恢复 Pod 的 `kubectl logs -n postgres-lab pg-restore-1 -c postgres --timestamps --tail=300`、事件及 Operator 日志，排查 bucket 路径、凭据、CA、镜像版本与 WAL。演练结束按本环境流程清理恢复集群和 PVC，先确认名称和数据保留要求。

如需恢复到指定时间，在 `bootstrap.recovery` 下配置 `recoveryTarget.targetTime`，使用带时区的时间，且必须有该时间之前的基础备份和连续 WAL；先核对 [1.24 恢复文档](https://cloudnative-pg.io/documentation/1.24/recovery/)并单独演练。定期记录恢复耗时、数据检查和失败原因。

参考：[备份](https://cloudnative-pg.io/documentation/1.24/backup/)、[对象存储备份](https://cloudnative-pg.io/documentation/1.24/backup_barmanobjectstore/)、[恢复](https://cloudnative-pg.io/documentation/1.24/recovery/)。
