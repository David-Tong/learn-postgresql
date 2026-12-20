# Patroni 计划内主库切换

以下命令适用于 Windows Git Bash；`MSYS_NO_PATHCONV=1` 防止容器内路径被转换。`patroni-0` 不可用时，改用其他正常的 Patroni Pod。PowerShell 中省略该前缀。

只在独立测试集群执行。先按[部署说明](../../provision/patroni/patroni.md)准备集群、客户端入口和可恢复备份，确认 leader 和至少一个副本正常、复制延迟可接受。记录应用写入结果和主库路由。

```bash
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml list
```

例如，`list` 确认当前主库为 `patroni-0`、目标副本 `patroni-1` 健康且复制延迟可接受时，指定这两个成员：

```bash
MSYS_NO_PATHCONV=1 kubectl exec -i -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml switchover patroni-lab --leader patroni-0 --candidate patroni-1
```

`--leader` 指定当前主库，`--candidate` 指定要提升的副本；运行前必须按 `list` 的最新结果替换这两个值。`kubectl exec` 后的 `patroni-0` 仅指定运行命令的 Pod，可以是其他正常成员，并不决定切换目标。`-i` 将标准输入传给容器，按提示输入切换时间并确认后才执行；切换可能中断连接。

再次查看状态和切换历史：

```bash
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml list
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml history
```

确认新 leader、旧主作为副本恢复、路由指向新主及应用读写。不要在正常计划切换时使用手动 failover 替代 switchover。
