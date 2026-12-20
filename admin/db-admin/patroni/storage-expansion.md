# Patroni 实例存储扩容

Patroni 不负责扩展底层文件系统或 PVC。先确认每个成员的数据目录、WAL 位置、实际存储提供商、扩容能力和可恢复备份；按平台流程逐个扩容并验证文件系统可用空间和 PostgreSQL 运行状态。Kubernetes PVC 是否可扩容由 StorageClass 和 CSI 驱动决定，不能使用 CNPG Cluster 的 `.spec.storage` 配置操作 Patroni。扩容中持续检查 DCS、leader 和副本复制，避免同时影响所有实例。
