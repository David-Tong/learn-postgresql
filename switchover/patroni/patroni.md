# Patroni 计划内主库切换

只在独立测试集群执行。先按[部署说明](../../provision/patroni/patroni.md)准备集群、客户端入口和可恢复备份，确认 leader 和至少一个副本正常、复制延迟可接受。记录应用写入结果和主库路由。

```bash
patronictl -c /etc/patroni/patroni.yml list pg-lab
```

```bash
patronictl -c /etc/patroni/patroni.yml switchover pg-lab
```

交互选择当前 leader 和目标副本，确认后执行；切换可能中断连接。再次查看 `list` 和 `history`，确认新 leader、旧主作为副本恢复、路由指向新主及应用读写。不要在正常计划切换时使用手动 failover 替代 switchover。
