# pg_auto_failover?????

?????? `kubectl cnpg`?????? `pg_autoctl` ?? monitor ????????

```bash
kubectl exec -n pg-auto-lab pgaf-monitor-0 -c monitor -- pg_autoctl version
kubectl exec -n pg-auto-lab pgaf-monitor-0 -c monitor -- pg_autoctl show state
kubectl exec -n pg-auto-lab pgaf-monitor-0 -c monitor -- pg_autoctl show uri
kubectl exec -n pg-auto-lab pgaf-monitor-0 -c monitor -- pg_autoctl --help
```

???????????????[????](https://pg-auto-failover.readthedocs.io/en/main/ref/pg_autoctl.html)???
