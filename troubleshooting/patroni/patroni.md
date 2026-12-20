# Patroni 健康检查与副本恢复


以下命令适用于 Windows Git Bash；`MSYS_NO_PATHCONV=1` 防止容器内路径被转换。`patroni-0` 不可用时，改用其他正常的 Patroni Pod。PowerShell 中省略该前缀。
本页假设存在独立 Patroni 集群；配置路径与 scope 见[部署说明](../../provision/patroni/patroni.md)。

```bash
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml list
```

确认一个 leader、期望数量的 streaming replica、DCS 和路由正常，结合 PostgreSQL 复制视图、成员日志、实际读写与备份恢复验证；`list` 快照不能证明事务零丢失。

副本未就绪时，先检查该成员 Patroni 和 PostgreSQL 日志、DCS、网络、认证、存储和 WAL。旧主可能需要 `pg_rewind`；时间线分歧不能仅通过比较 LSN 排除。如果确需重建，先保留需要的数据，确认当前 leader 是权威数据源、有可恢复备份且其他副本健康。**`reinit` 会重新初始化目标副本并丢弃其本地独有数据**：

```bash
MSYS_NO_PATHCONV=1 kubectl exec -i -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml reinit patroni-lab REPLICA_NAME --wait
```

将 `REPLICA_NAME` 替换为 `list` 中确认的异常副本，交互确认前再核对；切勿选择 leader。重建来源和方法由部署的 `create_replica_methods` 决定，完成后验证 streaming、路由及应用读写。参考 [Patroni reinit](https://patroni.readthedocs.io/en/rel_3_3/patronictl.html#patronictl-reinit)。
