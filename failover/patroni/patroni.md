# Patroni 主库故障转移


以下命令适用于 Windows Git Bash；`MSYS_NO_PATHCONV=1` 防止容器内路径被转换。`patroni-0` 不可用时，改用其他正常的 Patroni Pod。PowerShell 中省略该前缀。
在[独立 Patroni 测试集群](../../provision/patroni/patroni.md)中观察自动 failover。先确认备份可恢复、Kubernetes API 和 DCS 可用、leader 和两个副本健康；异步复制可能丢失已提交但尚未复制的事务。

```bash
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml list
```

在隔离环境中使用基础设施提供的故障注入机制使当前 leader 不可用，同时保持 DCS 和其他成员可用；故障注入方式取决于部署，确认能够撤销后再开始。观察 DCS 租约到期、候选者提升、应用路由及读写恢复，不保证一定发生切换。不要通过手工启动旧主制造双主。

```bash
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml history
```

移除故障后，检查旧主是否通过 rewind 或重新克隆作为副本加入；持续异常时参考[故障排查](../../troubleshooting/patroni/patroni.md)。手动 `patronictl failover` 面向异常恢复，可能造成数据丢失，不是自动故障演练的必要步骤。
