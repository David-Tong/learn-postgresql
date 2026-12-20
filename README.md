# learn-postgresql

按任务查阅 PostgreSQL 和 CloudNativePG 的学习文档：

Patroni 对应内容：[部署](provision/patroni/patroni.md) · [管理命令](kubectl-plugin/patroni/patroni.md) · [计划切换](switchover/patroni/patroni.md) · [故障转移](failover/patroni/patroni.md) · [副本丢包](replica-packet-loss/patroni/patroni.md) · [故障排查](troubleshooting/patroni/patroni.md) · [备份恢复](backup/patroni/patroni.md) · [清理](cleanup/patroni/patroni.md) · [读写测试](test-tool/patroni/README.md) · [集群管理](admin/cluster-admin/patroni/patroni.md) · [存储扩容](admin/db-admin/patroni/storage-expansion.md)。Patroni 需要单独部署；本仓库尚无可直接运行的 Patroni 清单。

- [部署 CloudNativePG 集群](provision/cnpg/deploy-postgresql.md)
- [清理实验资源](cleanup/cnpg/cleanup.md) · [实验集群清理](cleanup/cnpg/lab-cleanup.md)
- [手动主实例切换（switchover）](switchover/cnpg/cloudnative-pg.md)
- [主实例故障转移（failover）](failover/cnpg/cloudnative-pg.md)
- [CloudNativePG 健康检查与故障排查](troubleshooting/cnpg/cloudnative-pg.md)
- [副本丢包实验](replica-packet-loss/cnpg/cloudnative-pg.md)
- [备份与恢复实验](backup/cnpg/cloudnative-pg.md)
- [安装 kubectl cnpg 插件](kubectl-plugin/cnpg/cloudnative-pg.md)
- [持续读写测试工具](test-tool/cnpg/README.md)
- [数据库管理](admin/db-admin/database-management.md) · [存储扩容](admin/db-admin/cnpg/storage-expansion.md)
- [PostgreSQL 集群管理](admin/cluster-admin/postgresql.md) · [CloudNativePG 集群管理](admin/cluster-admin/cnpg/cloudnative-pg-ha.md)
- [高可用方案对比](architect/postgresql-ha-comparison.md)
