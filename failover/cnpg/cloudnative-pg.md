# CloudNativePG 主节点故障与切换实验

本实验对 CloudNativePG 当前主 Pod 的网络接口出口注入 10 秒延迟，观察主库不可用时的自动 failover、应用读写，以及原主恢复后的角色。使用 [部署文档](../../provision/cnpg/deploy-postgresql.md)中的 `postgres-lab/pg-cluster` 和默认配置的[持续读写测试工具](../../test-tool/cnpg/README.md)。计划内切换见 [switchover 实验](../../switchover/cnpg/cloudnative-pg.md)。

**仅用于独立测试集群。** 延迟影响主 Pod 的所有出口流量，包括客户端响应、探针响应和发往副本的 WAL，可能导致连接中断、实例重启或切换。异步复制下，已提交但尚未复制的事务可能丢失。确认测试数据可丢弃，备份可恢复；不要手动提升副本或删除 PVC。实验不保证一定发生 failover。

## 1. 检查集群和读写基线

在管理终端使用 Bash，确认三个实例健康、两个副本处于 `streaming`，记录当前主实例：

```bash
kubectl cnpg status pg-cluster -n postgres-lab
```

如果测试 Pod 尚未运行，在仓库的 `lab` 目录启动：

```bash
kubectl create -f test-tool/cnpg/pod.yaml
kubectl logs -n postgres-lab pg-read-write -f --timestamps
```

如果已有同名测试 Pod，确认用途后直接查看日志。等待 `WRITE OK` 和 `rw`、`ro`、`r` 的 `READ OK` 持续出现；按 `Ctrl+C` 只退出日志查看。

## 2. 打开观察窗口

在独立的管理终端分别执行，按 `Ctrl+C` 停止：

```bash
watch -n 5 'kubectl cnpg status pg-cluster -n postgres-lab'
```

```bash
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -L cnpg.io/instanceRole -w
```

```bash
kubectl get endpoints pg-cluster-rw -n postgres-lab -w
```

```bash
kubectl logs -n postgres-lab pg-read-write -f --timestamps
```

记录原主、各副本、`rw` 后端、读写日志和时间。写入失败及恢复时间只是采样结果；测试工具每次新建连接，不能代表连接池恢复情况。

## 3. 在主 Pod 注入高延迟

在另一个管理终端重新获取当前主 Pod，记录 UID、IP 和网络配置：

```bash
OLD_PRIMARY=$(kubectl get cluster pg-cluster -n postgres-lab -o jsonpath='{.status.currentPrimary}')
printf '原主 Pod: %s\n' "$OLD_PRIMARY"
kubectl get pod "$OLD_PRIMARY" -n postgres-lab -o jsonpath='{.spec.hostNetwork}{"\n"}{.metadata.uid}{"\n"}{.status.podIP}{"\n"}'
kubectl cnpg status pg-cluster -n postgres-lab
```

确认名称非空、仍为当前主库，且 `hostNetwork` 为 `false` 或未设置；若为 `true`，不要继续。记录 UID，后续按 UID 区分重建后的 Pod。确认能访问原主进行清理；该操作需要支持 netem 的节点内核、`pods/ephemeralcontainers` 权限，以及允许调试容器以 root 和 `NET_ADMIN` 运行的安全策略。

创建调试配置并进入原主 Pod 的网络命名空间：

```bash
cat > /tmp/cnpg-debug-root.yaml <<'EOF'
securityContext:
  runAsUser: 0
  runAsNonRoot: false
EOF
kubectl debug -n postgres-lab -it "$OLD_PRIMARY" --image=nicolaka/netshoot --profile=netadmin --custom=/tmp/cnpg-debug-root.yaml -- sh
```

`--profile=netadmin` 请求网络管理能力；`--custom` 指定 root。若调试容器被拒绝或无权添加规则，停止并检查权限及安全策略。退出 shell 会停止调试容器，但不会删除网络规则。

在**调试容器 shell** 中检查接口和现有规则。`eth0` 是示例，按 `ip route` 的结果修改；`ip link` 中的 `eth0@if5` 要使用接口名 `eth0`。

```sh
id
ip -br addr
ip route
DEV=eth0
tc qdisc show dev "$DEV"
```

确认接口和原有 qdisc；`noqueue` 通常可尝试添加规则。不要覆盖已有自定义 qdisc；若添加失败，停止并检查，不要改用 `replace`。

```sh
tc qdisc add dev "$DEV" root handle 10: netem delay 10s
tc -s qdisc show dev "$DEV"
```

确认显示 `netem 10:` 和 10 秒延迟。保持调试 shell 打开，记录注入时间。该规则仅在所选 Pod 网络命名空间的接口出口生效，但会影响该接口的**所有出口流量**；入口流量不直接延迟 10 秒，实际响应时间和 failover 结果以观察为准。规则无显式丢包配置，但排队、超时或连接中断仍可能造成数据包丢失。

## 4. 观察 failover 和应用

观察第 2 节窗口，并在管理终端检查集群详情和事件：

```bash
kubectl cnpg status pg-cluster -n postgres-lab
kubectl get cluster pg-cluster -n postgres-lab -o jsonpath='{.status.currentPrimary}{"\n"}{.status.targetPrimary}{"\n"}{.status.phase}{"\n"}'
kubectl get events -n postgres-lab --sort-by=.lastTimestamp
```

记录原主是否变为 NotReady、容器是否重启、Cluster phase、`rw` 后端变化，以及读写失败与恢复的时间。如果发生 failover，记录新主，并确认 `rw` 指向新主、其 `pg_is_in_recovery()` 为 `f`：

```bash
NEW_PRIMARY=$(kubectl get cluster pg-cluster -n postgres-lab -o jsonpath='{.status.currentPrimary}')
printf '当前主 Pod: %s\n' "$NEW_PRIMARY"
kubectl get endpoints pg-cluster-rw -n postgres-lab -o wide
kubectl exec -n postgres-lab "$NEW_PRIMARY" -c postgres -- psql -U postgres -d postgres -c 'SELECT pg_is_in_recovery();'
```

只有当 `NEW_PRIMARY` 与 `OLD_PRIMARY` 不同且角色和 `rw` 后端一致，才能据此确认发生了切换。若没有切换，也记录实际状态；探针阈值、故障检测、`.spec.failoverDelay`、副本及控制面状态都会影响结果。不要通过无限增加延迟强求切换。CloudNativePG 的自动 failover 流程见 [1.24 文档](https://cloudnative-pg.io/documentation/1.24/failover/)。

## 5. 移除延迟并观察原主恢复

在**原主的调试容器 shell** 中检查；确认是本实验的 `netem 10:` 后删除：

```sh
tc -s qdisc show dev "$DEV"
tc qdisc del dev "$DEV" root handle 10:
tc qdisc show dev "$DEV"
```

不要删除其他规则。若 shell 中断，先核对 `OLD_PRIMARY` 的 UID；仍是原 Pod 时可重新运行第 3 节的 `kubectl debug` 并检查接口。若 Pod 已重建，旧网络命名空间和规则已随之消失，不要盲目删除新 Pod 的规则。退出调试 shell 后容器停止，但其记录保留在 Pod 中直到 Pod 删除。

回到管理终端持续观察：

```bash
kubectl cnpg status pg-cluster -n postgres-lab
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -L cnpg.io/instanceRole -o wide
kubectl get endpoints pg-cluster-rw -n postgres-lab -o wide
kubectl logs -n postgres-lab pg-read-write --timestamps --tail=100
```

如果已经发生 failover，等待原主恢复并作为副本加入、新主继续提供写服务、两个副本重新 `streaming`；原主恢复并不代表自动切回。如果没有发生 failover，确认原主重新 Ready、读写和复制恢复。若实例持续异常，检查 `kubectl describe pod -n postgres-lab "$OLD_PRIMARY"`、容器日志和 Operator 日志；容器重启过时可加 `--previous` 查看上一轮日志。不要手动提升或清理数据来强制恢复。

## 6. 停止测试程序

确认集群和读写恢复后，删除本实验的测试 Pod：

```bash
kubectl delete pod pg-read-write -n postgres-lab
```

删除 Pod 会停止读写，实验表和数据仍保留；需要清理时参照[测试工具说明](../../test-tool/cnpg/README.md)。
