# Patroni 管理命令


以下命令适用于 Windows Git Bash；`MSYS_NO_PATHCONV=1` 防止容器内路径被转换。`patroni-0` 不可用时，改用其他正常的 Patroni Pod。PowerShell 中省略该前缀。
Patroni 使用 `patronictl` 管理集群，不能用 `kubectl cnpg` 操作 Patroni。先按[部署说明](../../provision/patroni/patroni.md)部署集群；以下命令通过 Pod 运行，无需在本机安装 patronictl。

```bash
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml list
```

```bash
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml history
```

```bash
MSYS_NO_PATHCONV=1 kubectl exec -n patroni-lab patroni-0 -c postgres -- patronictl -c /etc/patroni/patroni.yml show-config
```

分别查看成员、切换历史和动态配置；具体用法见 [patronictl 文档](https://patroni.readthedocs.io/en/rel_3_3/patronictl.html)。
