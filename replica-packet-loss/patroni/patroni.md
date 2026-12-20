# Patroni 副本网络故障实验


以下命令适用于 Windows Git Bash；`MSYS_NO_PATHCONV=1` 防止容器内路径被转换。`patroni-0` 不可用时，改用其他正常的 Patroni Pod。PowerShell 中省略该前缀。
在独立[测试集群](../../provision/patroni/patroni.md)确认备份、主库和两个副本健康。按实际网络拓扑，使用可撤销的故障注入方式隔离一个已确认的副本；限定目标和影响方向，避免影响 Kubernetes API、DCS 或主库。不要假设 Pod 网络接口和 CNPG 相同。

记录集群状态：

```bash
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml list
```

同时记录主库 `pg_stat_replication` 和应用读写；恢复网络后观察副本追赶、WAL 保留及复制槽占用。故障持续或时间线分歧见[排查文档](../../troubleshooting/patroni/patroni.md)。只有确认规则归属后才删除本实验的网络规则。
