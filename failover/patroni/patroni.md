# Patroni 主库故障转移

在[独立 Patroni 测试集群](../../provision/patroni/patroni.md)中观察自动 failover。先确认备份可恢复、DCS 有法定人数、leader 和两个副本健康；异步复制可能丢失已提交但尚未复制的事务。

```bash
patronictl -c /etc/patroni/patroni.yml list pg-lab
```

在隔离环境中使用基础设施提供的故障注入机制使当前 leader 不可用，同时保持 DCS 和其他成员可用；故障注入方式取决于部署，确认能够撤销后再开始。观察 DCS 租约到期、候选者提升、应用路由及读写恢复，不保证一定发生切换。不要通过手工启动旧主制造双主。

```bash
patronictl -c /etc/patroni/patroni.yml history pg-lab
```

移除故障后，检查旧主是否通过 rewind 或重新克隆作为副本加入；持续异常时参考[故障排查](../../troubleshooting/patroni/patroni.md)。手动 `patronictl failover` 面向异常恢复，可能造成数据丢失，不是自动故障演练的必要步骤。
