# 查看 Kubernetes PV 和存储容量

本文介绍如何查看 PersistentVolume（PV）、PersistentVolumeClaim（PVC）以及 NFS 后端的容量。以下命令只读取信息，不会创建或删除资源。

前提是已配置 `kubectl`、可以访问 Kubernetes 集群，并且当前用户有查看 PV、PVC 和 StorageClass 的权限。示例中的 `<PV名称>`、`<PVC名称>` 和 `<命名空间>` 是占位符，执行时请替换为实际值，不要输入尖括号。

有关 PostgreSQL 集群及存储检查，请参阅 [CloudNativePG 实验说明](../provision/cloudnative-pg/README.md#5-检查集群)。

## 1. 查看 PV 列表

```shell
kubectl get pv
kubectl get pv -o wide
```

第一条列出集群中的 PV，第二条显示更多信息。PV 是集群级资源，不属于命名空间。

| 列 | 含义 |
| --- | --- |
| `NAME` | PV 名称。 |
| `CAPACITY` | PV 对 Kubernetes 声明的容量，不是实际已用量或剩余量。 |
| `ACCESS MODES` | 访问模式，例如 `RWO`（单节点读写）、`ROX`（多节点只读）、`RWX`（多节点读写）。`RWO` 不是限制只能由一个 Pod 使用。 |
| `RECLAIM POLICY` | PVC 释放后 PV 的回收策略，如 `Retain` 或 `Delete`。实际后端数据如何处理还取决于供应器配置。 |
| `STATUS` | PV 状态，如 `Available`（可绑定）、`Bound`（已绑定）、`Released`（原 PVC 已删除，等待回收）。 |
| `CLAIM` | 已绑定 PVC 的命名空间和名称。 |
| `STORAGECLASS` | 创建或匹配该卷的存储类。 |

## 2. 查看单个 PV

从列表中选择一个 PV，将命令中的 `<PV名称>` 替换为它的 `NAME`：

```shell
kubectl describe pv <PV名称>
kubectl get pv <PV名称> -o yaml
```

`describe` 适合查看容量、访问模式、回收策略、绑定的 PVC、存储来源和事件；`-o yaml` 显示完整资源定义。常用字段包括：

- `spec.capacity.storage`：PV 声明容量。
- `spec.accessModes` 和 `spec.volumeMode`：访问模式和卷模式（`Filesystem` 或 `Block`）。
- `spec.storageClassName`：存储类名称。
- `spec.persistentVolumeReclaimPolicy`：回收策略。
- `spec.claimRef`：绑定的 PVC 名称和命名空间。
- `status.phase`：当前状态。
- `spec.nfs.server` 和 `spec.nfs.path`：NFS 类型 PV 的服务器及路径；其他存储类型使用不同字段。

## 3. 查看 PVC 及其绑定的 PV

```shell
kubectl get pvc -A -o wide
kubectl get pvc -n postgres-lab -o wide
```

第一条查看所有命名空间的 PVC；第二条只查看本仓库 PostgreSQL 实验的 PVC。`VOLUME` 列是绑定的 PV 名称，`CAPACITY` 是 PVC 当前报告的容量，`STATUS` 为 `Bound` 表示已绑定；它们都不表示实际剩余空间。

查看某个 PVC 的详细信息：

```shell
kubectl describe pvc -n <命名空间> <PVC名称>
kubectl get pvc -n <命名空间> <PVC名称> -o yaml
```

其中 `spec.resources.requests.storage` 是请求容量，`status.capacity.storage` 是当前报告的容量，`spec.volumeName` 是绑定的 PV。两者不一定相同，例如扩容过程中可能暂时不同。

如果 PVC 为 `Pending`，先检查 `describe` 输出末尾的事件，再检查存储类、动态供应器、可用容量和调度条件。不要仅凭 `Pending` 删除 PVC 或 PV。

## 4. 查看 StorageClass

```shell
kubectl get storageclass
kubectl describe storageclass nfs-client
```

第一条列出存储类；第二条查看本实验使用的 `nfs-client` 的供应器、参数、回收策略、绑定模式和扩容标志。StorageClass 描述如何供应卷，不代表后端总容量或剩余容量。供应器是否真正支持扩容还需要查看其文档。

## 5. 查看 NFS 实际空间

以 `nfs-client` 为例，先在 `kubectl get pv -o wide` 的输出中找到 `STORAGECLASS` 为 `nfs-client` 的 PV，再查看其 YAML 中的 `spec.nfs.server` 和 `spec.nfs.path`。该路径通常是 NFS 导出目录下分配给该 PVC 的子目录。

如果没有可查看的 PV，可列出部署并找到 NFS 供应器：

```shell
kubectl get deployments -A
kubectl describe deployment -n <命名空间> <部署名称>
```

在输出中查找 `NFS_SERVER` 和 `NFS_PATH`，或者查看部署的 NFS 卷配置。名称及配置方式因安装方式而异；如果环境变量引用了 ConfigMap 或 Secret，需要查看相应引用的配置。

登录 NFS 服务器，在服务器上对导出目录执行，将 `<NFS导出目录>` 替换为实际路径：

```shell
df -h <NFS导出目录>
df -i <NFS导出目录>
```

`df -h` 的 `Size`、`Used` 和 `Avail` 分别表示所在文件系统的总量、已用量和剩余空间；`df -i` 查看 inode 是否耗尽。这是文件系统层面的结果，不一定反映目录或用户配额；启用配额时还需在 NFS 服务器检查相应配额。不要用 Kubernetes 节点本地磁盘的 `df` 推断 NFS 服务器容量。

对于 `nfs-subdir-external-provisioner`，多个 PVC 往往共享同一 NFS 文件系统。PVC 的请求容量通常既不保证预留，也不自动限制目录的实际使用量；请监控后端空间并确认服务器是否另外配置了配额。

## 6. 查看容器挂载处的空间

如果 Pod 已运行，且容器内有 `df`，可以查看挂载路径所在文件系统：

```shell
kubectl exec -n <命名空间> <Pod名称> -c <容器名称> -- df -h <挂载路径>
```

先用 `kubectl describe pod -n <命名空间> <Pod名称>` 确认容器名称和挂载路径。`df` 显示的可能是共享文件系统的容量，不一定是该 PVC 的配额或实际用量。若容器没有 `df` 或没有访问权限，请改在存储服务器查看。

## 注意

PV 和 PVC 的容量字段不能用于计算后端剩余空间。不要为了查看空间删除 PV、PVC 或命名空间；`Delete` 回收策略可能触发后端存储删除，具体行为取决于供应器配置。

参考：[Kubernetes 持久卷文档](https://kubernetes.io/docs/concepts/storage/persistent-volumes/)、[NFS Subdir External Provisioner 限制](https://github.com/kubernetes-sigs/nfs-subdir-external-provisioner#nfs-provisioner-limitationspitfalls)。