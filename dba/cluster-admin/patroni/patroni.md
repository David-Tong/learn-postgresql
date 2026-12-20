# Patroni 集群管理

本文使用[部署文档](../../../provision/patroni/patroni.md)中的 `patroni-lab` 集群，在 Windows Git Bash 中通过 Pod 内的 `patronictl` 查看集群。`patroni-0` 是执行命令的 Pod，不一定是主库；不可用时可替换为其他正常运行的 Patroni Pod。

`MSYS_NO_PATHCONV=1` 防止 Git Bash 将容器内配置文件路径转换为 Windows 路径，只对当前命令生效。PowerShell 中应省略此前缀。

## 查看集群成员

```bash
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml list
```

查看各成员的角色、状态、时间线和副本延迟。正常情况下应有一个 Leader 和两个处于 `streaming` 状态的 Replica；实际延迟以输出为准。

## 查看动态配置

```bash
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml show-config
```

输出是保存在 DCS 中的动态配置，不等同于容器内配置文件或所有 PostgreSQL 当前生效值。修改前应确认参数作用范围；部分参数需要重启才能生效。

## 查看切换历史

```bash
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml history
```

查看集群记录的时间线切换历史；没有记录时表格可以为空。计划切换参考[切换文档](../../../switchover/patroni/patroni.md)。
