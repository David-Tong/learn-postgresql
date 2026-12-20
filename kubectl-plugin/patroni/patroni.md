# Patroni 管理命令

Patroni 使用 `patronictl` 管理集群，不能用 `kubectl cnpg` 操作 Patroni。先按[部署说明](../../provision/patroni/patroni.md)配置管理端对 DCS 和 REST API 的访问。

```bash
patronictl -c /etc/patroni/patroni.yml list pg-lab
```

```bash
patronictl -c /etc/patroni/patroni.yml history pg-lab
```

```bash
patronictl -c /etc/patroni/patroni.yml show-config pg-lab
```

分别查看成员、切换历史和动态配置；具体用法见 [patronictl 文档](https://patroni.readthedocs.io/en/rel_3_3/patronictl.html)。
