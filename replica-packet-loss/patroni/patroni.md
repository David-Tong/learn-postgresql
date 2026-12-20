# Patroni 副本网络故障实验

在独立[测试集群](../../provision/patroni/patroni.md)确认备份、主库和两个副本健康。按实际网络拓扑，使用可撤销的故障注入方式隔离一个已确认的副本；限定目标和影响方向，避免影响 DCS 多数派或主库。不要假设 Pod 网络接口和 CNPG 相同。

记录 `patronictl -c /etc/patroni/patroni.yml list pg-lab`、主库 `pg_stat_replication` 和应用读写；恢复网络后观察副本追赶、WAL 保留及复制槽占用。故障持续或时间线分歧见[排查文档](../../troubleshooting/patroni/patroni.md)。只有确认规则归属后才删除本实验的网络规则。
