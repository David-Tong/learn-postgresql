# Patroni 集群管理

本文使用[部署文档](../../../provision/patroni/patroni.md)中的 `patroni-lab` 集群，在 Windows Git Bash 中通过 Pod 内的 `patronictl` 查看集群。`patroni-0` 是执行命令的 Pod，不一定是主库；不可用时可替换为其他正常运行的 Patroni Pod。

`MSYS_NO_PATHCONV=1` 防止 Git Bash 将容器内配置文件路径转换为 Windows 路径，只对当前命令生效。PowerShell 中应省略此前缀。

## 查看集群成员

```bash
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml list
```

查看各成员的角色、状态、时间线和副本延迟。正常情况下应有一个 Leader 和两个处于 `streaming` 状态的 Replica；实际延迟以输出为准。

执行前可以先确认 Pod 已启动：

```bash
kubectl get pods -n patroni-lab -l app=patroni-lab -o wide
```

`list` 输出中的主要字段：

- `Member` 和 `Host`：成员名称和地址，用于定位实例。
- `Role`：成员角色。主库可能在切换后变化，不要假定 `patroni-0` 始终是主库。
- `State`：实例状态。主库通常为 `running`，副本建立流复制后通常为 `streaming`。
- `TL`：PostgreSQL 时间线；切换后可能发生变化。
- `Lag in MB`：副本报告的近似复制延迟，`0` 不保证实时同步；空值不代表延迟为零。

如果没有 Leader、成员缺失、状态持续异常或副本延迟持续增长，先检查 Pod 和对应实例日志：

```bash
kubectl describe pod -n patroni-lab patroni-0
kubectl logs -n patroni-lab patroni-0 -c postgres --tail=200 --timestamps
```

将 `patroni-0` 替换为异常成员。`patronictl list` 展示的是 Patroni 从 DCS 获取的集群视图，不能单独证明应用连接和数据复制都正常；DCS 不可访问时命令也可能失败。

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
