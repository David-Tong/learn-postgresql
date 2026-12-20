# Patroni 集群管理

前提和命令环境见[部署说明](../../../provision/patroni/patroni.md)。

```bash
patronictl -c /etc/patroni/patroni.yml list pg-lab
```

```bash
patronictl -c /etc/patroni/patroni.yml show-config pg-lab
```

通过 `patronictl` 检查成员和动态配置，变更前区分 DCS 动态配置与成员本地配置；某些 PostgreSQL 参数需重启才能生效。维护时逐个处理副本，确认复制恢复后再处理其他成员；主库切换参考[计划切换](../../../switchover/patroni/patroni.md)。备份、DCS、负载均衡和存储需各自管理。
