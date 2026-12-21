# learn-postgresql

按任务查阅 PostgreSQL 和 CloudNativePG 的学习文档：

Patroni 对应内容：[部署](provision/patroni/patroni.md) · [管理命令](kubectl-plugin/patroni/patroni.md) · [计划切换](switchover/patroni/patroni.md) · [故障转移](failover/patroni/patroni.md) · [副本丢包](replica-packet-loss/patroni/patroni.md) · [故障排查](troubleshooting/patroni/patroni.md) · [备份恢复](backup/patroni/patroni.md) · [清理](cleanup/patroni/patroni.md) · [读写测试](test-tool/patroni/README.md) · [集群管理](dba/cluster-admin/patroni/patroni.md) · [存储扩容](dba/db-admin/patroni/storage-expansion.md)。Patroni 需要单独部署；学习用清单尚未在目标集群验证。

pg_auto_failover 对应内容：[部署](provision/pg_auto/pg-auto.md) · [管理命令](kubectl-plugin/pg_auto/pg-auto.md) · [计划切换](switchover/pg_auto/pg-auto.md) · [故障转移](failover/pg_auto/pg-auto.md) · [副本丢包](replica-packet-loss/pg_auto/pg-auto.md) · [故障排查](troubleshooting/pg_auto/pg-auto.md) · [时间线分叉](troubleshooting/pg_auto/timeline-divergence.md) · [备份恢复](backup/pg_auto/pg-auto.md) · [清理](cleanup/pg_auto/pg-auto.md) · [读写测试](test-tool/pg_auto/README.md) · [集群管理](dba/cluster-admin/pg_auto/pg-auto.md) · [存储扩容](dba/db-admin/pg_auto/storage-expansion.md)。学习用部署清单尚未端到端验证。

- [部署 CloudNativePG 集群](provision/cnpg/deploy-postgresql.md)
- [清理 CloudNativePG 实验资源](cleanup/cnpg/cleanup.md)
- [手动主实例切换（switchover）](switchover/cnpg/cloudnative-pg.md)
- [主实例故障转移（failover）](failover/cnpg/cloudnative-pg.md)
- [CloudNativePG 健康检查与故障排查](troubleshooting/cnpg/cloudnative-pg.md)
- [副本丢包实验](replica-packet-loss/cnpg/cloudnative-pg.md)
- [备份与恢复实验](backup/cnpg/cloudnative-pg.md)
- [安装 kubectl cnpg 插件](kubectl-plugin/cnpg/cloudnative-pg.md)
- [持续读写测试工具](test-tool/cnpg/README.md)
- [数据库管理](dba/db-admin/database-management.md) · [存储扩容](dba/db-admin/cnpg/storage-expansion.md)
- [PostgreSQL 集群管理](dba/cluster-admin/postgresql.md) · [CloudNativePG 集群管理](dba/cluster-admin/cnpg/cloudnative-pg-ha.md)
- [高可用方案对比](architect/postgresql-ha-comparison.md)

- [使用 perf 和 eBPF 排查 PostgreSQL 性能问题](troubleshooting/postgresql-perf-ebpf.md)
