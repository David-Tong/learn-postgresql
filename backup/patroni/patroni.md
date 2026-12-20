# Patroni 备份与恢复

Patroni 不自动提供备份或 WAL 归档。按实际部署选择并独立配置 pgBackRest、Barman 或其他工具，记录备份目标、凭据、保留策略和 WAL 归档状态；副本和复制槽不替代备份。

在独立环境执行基准备份和 WAL 归档，并用实际工具恢复到隔离环境，验证目标时间、数据和应用；不要把恢复数据覆盖运行中的集群。Patroni 支持通过 `bootstrap` 和 `create_replica_methods` 集成外部工具，但需要按工具配置命令与凭据，详见[副本初始化文档](https://patroni.readthedocs.io/en/rel_3_3/replica_bootstrap.html)。
