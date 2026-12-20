# CloudNativePG 主节点故障与切换实验

pg_auto_failover ????? [pg_auto_failover ??](../pg_auto/pg-auto.md)?

Patroni 对应内容见 [Patroni 文档](../patroni/patroni.md)。

本实验对 CloudNativePG 当前主 Pod 的网络接口出口注入 10 秒延迟，观察主库不可用时的自动 failover、应用读写，以及原主恢复后的角色。使用 [部署文档](../../provision/cnpg/deploy-postgresql.md)中的 `postgres-lab/pg-cluster` 和默认配置的[持续读写测试工具](../../test-tool/cnpg/README.md)。计划内切换见 [switchover 实验](../../switchover/cnpg/cloudnative-pg.md)。

**仅用于独立测试集群。** 延迟影响主 Pod 的所有出口流量，包括客户端响应、探针响应和发往副本的 WAL，可能导致连接中断、实例重启或切换。异步复制下，已提交但尚未复制的事务可能丢失。确认测试数据可丢弃，备份可恢复；不要手动提升副本或删除 PVC。实验不保证一定发生 failover。

## 1. 检查集群和读写基线

在管理终端使用 Bash，确认三个实例健康、两个副本处于 `streaming`，记录当前主实例：

```bash
kubectl cnpg status pg-cluster -n postgres-lab
```

状态字段、健康判断和故障排查见 [CloudNativePG 集群故障排查](../../troubleshooting/cnpg/cloudnative-pg.md)。

如果测试 Pod 尚未运行，在仓库根目录启动：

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
printf 'Original primary pod: %s\n' "$OLD_PRIMARY"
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

观察第 2 节的窗口，记录探针、实例角色、`rw` 后端和读写失败及恢复时间，并检查事件：

```bash
kubectl get events -n postgres-lab --sort-by=.metadata.creationTimestamp
```

如果出现新主，核对 `rw` endpoint 与新主 Pod IP，并检查其 PostgreSQL 角色：

```bash
NEW_PRIMARY=$(kubectl get cluster pg-cluster -n postgres-lab -o jsonpath='{.status.currentPrimary}')
printf 'Current primary pod: %s\n' "$NEW_PRIMARY"
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -o wide
kubectl get endpoints pg-cluster-rw -n postgres-lab -o wide
kubectl exec -n postgres-lab "$NEW_PRIMARY" -c postgres -- psql -U postgres -d postgres -c 'SELECT pg_is_in_recovery();'
```

只有新主与 `OLD_PRIMARY` 不同、查询结果为 `f` 且 `rw` 后端一致，才能据此确认发生了切换。没有切换也应记录结果；实验不保证一定触发 failover。

### 从两个异常状态恢复集群

以下以一次故障转移后的状态为例：`pg-cluster-3` 已报告为主库，但集群仍在 `Failing over`，另外两个实例显示：

```text
pg-cluster-4  0/34000678  Standby (file based)  OK             BestEffort  1.24.4  slave2
pg-cluster-1  -           -                     InternalError  BestEffort  -       slave3
```

`pg-cluster-1` 的状态采集错误中包含 PostgreSQL 正在关闭；`pg-cluster-4` 的日志则显示它已在时间线 9 越过时间线 10 的分叉点，反复尝试旧时间线。前者要检查旧主关闭和恢复的原因；后者是已观察到的时间线分歧。`file based` 本身不代表一定需要重建，也不能证明副本正在流复制。

**处理顺序：先停止实验注入并恢复实例 1，再评估实例 4，最后验证整个集群。** 当前两个副本均未确认正常，不要马上删除任何实例或 PVC；重建前要确认主库是权威数据源、备份可恢复，并保全可能存在于旧时间线上的独有数据。实例角色可能随时变化，所有名称均需重新核对。

先确认当前主库和切换状态：

   ```bash
   kubectl cnpg status pg-cluster -n postgres-lab
   ```

   ```bash
   kubectl get cluster pg-cluster -n postgres-lab -o jsonpath='{.spec.instances}{" desired; current primary: "}{.status.currentPrimary}{"; target primary: "}{.status.targetPrimary}{"; phase: "}{.status.phase}{"\n"}'
   ```

   确认 `pg-cluster-3` 是否仍为主库、目标主库是否一致，并观察 phase、实例和复制状态。主库与目标一致不等于故障转移已经结束。

### 恢复 `pg-cluster-1`

1. **清理旧主上的实验延迟**：按照第 5 节核对 `OLD_PRIMARY` 的 Pod UID 和接口，检查并仅移除本实验的 `netem 10:` 规则。若 Pod 已重建，先确认 UID 已变化，不要删除新 Pod 的规则；退出调试容器不会自动清理原规则。清理后继续观察，避免实验故障持续干扰旧主恢复。

2. **检查 `pg-cluster-1` 为什么未恢复**：

   ```bash
   kubectl describe pod -n postgres-lab pg-cluster-1
   ```

   ```bash
   kubectl logs -n postgres-lab pg-cluster-1 -c postgres --tail=200 --timestamps
   ```

   ```bash
   kubectl logs -n postgres-lab pg-cluster-1 -c postgres --previous --tail=200 --timestamps
   ```

   最后一条仅在容器曾重启且上一轮日志仍存在时可用。结合事件及日志，修复仍存在的网络、存储或恢复错误；持续观察，直到实例 1 Ready、作为副本出现在流复制表并追上主库。若持续失败，查看 Operator 日志，按[故障排查文档](../../troubleshooting/cnpg/cloudnative-pg.md)进一步定位；不要仅凭 `InternalError` 重建它。

### 恢复 `pg-cluster-4`

有关自动恢复、`pg_rewind` 和其他选择，见[时间线分歧专题](../../troubleshooting/cnpg/timeline-divergence.md)。

1. **检查时间线分歧是否持续**：

   ```bash
   kubectl logs -n postgres-lab pg-cluster-4 -c postgres --tail=200 --timestamps
   ```

   该命令在 `2026-12-20 19:24:38–19:24:39 UTC` 的输出中包含：

   ```text
   started streaming WAL from primary at 0/34000000 on timeline 9
   replication terminated by primary server
   DETAIL: End of WAL reached on timeline 9 at 0/34000640.
   terminating walreceiver process due to administrator command
   new timeline 10 forked off current database system timeline 9 before current recovery point 0/34000678
   waiting for WAL to become available at 0/34000690
   ```

   这是原始 JSON 日志中消息字段的摘录。副本尝试读取时间线 9，但主库报告该时间线在 `0/34000640` 结束；副本已经恢复到 `0/34000678`，超过时间线 10 的分叉点。与先前日志结合，说明该时间线分歧仍在重复；不能单凭 `administrator command` 推断有人手动终止接收器，也不能确定此前是否存在已提交事务丢失。

   **什么是 timeline（时间线）？** PostgreSQL 用 WAL（预写日志）记录数据库变化，使用 LSN 表示 WAL 中的位置。时间线则标识一条 WAL 历史分支：当备库被提升为主库，或数据库从某个恢复点结束恢复并开始接受写入时，PostgreSQL 会创建新的时间线，以区分从同一段历史分出去的不同后续记录。

   可以把 WAL 想成数据库的变化记录，把 LSN 想成记录中的位置，把时间线想成历史的分支编号。时间线 9、10 分别用十六进制表示为 `00000009`、`0000000A`，出现在 WAL 文件名开头；例如本例 `0000000A0000000000000037` 属于时间线 10。编号表示身份，不表示数据量、时间长短，也不能单独证明发生了多少次故障或是否丢失数据。

   新时间线会记录其从哪条历史、哪个位置分叉；分叉前的历史可以共有，分叉后各自记录不同的后续变化。相同 LSN 在不同时间线上不一定代表相同内容，判断两个实例能否接续时，需要同时看时间线、分叉点和已重放位置。

   **本例中发生了什么？** 根据日志，可以示意为：

   ```text
   Timeline 9:  -----------+--------> pg-cluster-4 replayed to 0/34000678
                           |
                           +---------> Timeline 10: pg-cluster-3 primary
                      fork before 0/34000678
   ```

   1. `pg-cluster-1` 不健康后，Operator 选择 `pg-cluster-3`，它提升后使用时间线 10。
   2. `pg-cluster-4` 此时已经沿时间线 9 重放到 `0/34000678`，而时间线 10 在更早的位置从时间线 9 分叉。主库报告旧时间线在 `0/34000640` 结束。
   3. 于是，实例 4 的数据已经包含旧分支上分叉点之后的变化，不能直接把新分支后续 WAL 接在这个状态上。它尝试读取旧时间线，读到主库提供的末端后又等待 WAL，并反复重试。继续追加 WAL 不能撤销已经重放的旧分支变化。

   **这些日志还不能回答什么？** 故障期间各实例接收和重放 WAL 的时点不同，是实例 4 越过分叉点的一种可能原因；具体时序仍需结合切换前后三个实例的日志和时间线历史验证。LSN 是 WAL 地址，两个位置的差值不能直接当作丢失的数据量或事务数，也不能单凭日志断定是否存在已提交事务丢失。

   **为什么显示 healthy？** 后续快照中，`pg-cluster-1` 已经过 `pg_rewind` 恢复为 `streaming`；`pg-cluster-4` 仍重复上述日志。`healthy` 和 3/3 Ready 表示集群及实例满足当时的健康、就绪判断，并不保证两个副本都在流复制。因此还要检查流复制表，确认每个副本的状态。

   ```bash
   kubectl exec -n postgres-lab pg-cluster-4 -c postgres -- psql -U postgres -d postgres -c 'SELECT status, receive_start_lsn, written_lsn, flushed_lsn, latest_end_lsn FROM pg_stat_wal_receiver;'
   ```

   receiver 查询无行表示查询时没有运行中的接收器；有行也需结合日志判断是否反复断开。如果日志持续显示 `new timeline 10 forked off ... before current recovery point`，单纯等待通常不能使该副本直接跟随新时间线；日志不能单独证明是否有已提交事务丢失。

2. **必要时重建实例 4**：只有在实例 1 已稳定流复制、主库稳定且切换结束，已确认无需保留实例 4 旧时间线上的独有数据，并已确认独立备份可恢复、存储可用后，才考虑重建。先核对实例 4 的全部 PVC 和 PV 回收策略，紧接操作前再确认它不是当前或目标主库：

   ```bash
   kubectl get pod pg-cluster-4 -n postgres-lab -o jsonpath='{range .spec.volumes[*]}{.name}{"\t"}{.persistentVolumeClaim.claimName}{"\n"}{end}'
   ```

   ```bash
   kubectl get pvc -n postgres-lab -o wide
   ```

   ```bash
   kubectl get pv
   ```

   对照 PVC 的 `VOLUME` 与 PV 的 `CLAIM` 和回收策略；`Delete` 会触发底层存储回收，实际 NFS 数据处理取决于供应程序。**以下命令删除实例 4 及其关联 PVC，会丢弃其独有数据并暂时降低冗余**：

   ```bash
   kubectl cnpg destroy pg-cluster 4 -n postgres-lab
   ```

   Operator 会按期望实例数创建替代副本，新副本可能使用不同编号。若实例 1 无法恢复、备份不可用或数据归属不明确，停止此步骤并先评估恢复方案。详见[故障排查文档](../../troubleshooting/cnpg/cloudnative-pg.md)及 [CloudNativePG 1.24 插件文档](https://cloudnative-pg.io/documentation/1.24/kubectl-plugin/)。

### 验证集群恢复

重复查看集群状态、Pod 和事件，确认 phase 稳定、3 个实例 Ready、两个副本都显示 `streaming` 且重放位置追上并保持稳定。核对 `rw` endpoint 与当前主库 Pod IP，确认测试工具持续读写成功：

   ```bash
   kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -o wide
   ```

   ```bash
   kubectl get endpoints pg-cluster-rw -n postgres-lab -o wide
   ```

   ```bash
   kubectl logs -n postgres-lab pg-read-write --tail=100 --timestamps
   ```

   如果替代副本创建或追赶卡住，查看新 Pod、初始化 Job、PVC 和事件；不要反复删除实例。副本恢复不代表已验证备份或排除了此前连续故障转移的根因。

## 5. 移除延迟并观察原主恢复

在**原主的调试容器 shell** 中检查；确认是本实验的 `netem 10:` 后删除：

```sh
tc -s qdisc show dev "$DEV"
tc qdisc del dev "$DEV" root handle 10:
tc qdisc show dev "$DEV"
```

不要删除其他规则。若 shell 中断，先核对 `OLD_PRIMARY` 的 UID；仍是原 Pod 时可重新运行第 3 节的 `kubectl debug` 并检查接口。若 Pod 已重建，旧网络命名空间和规则已随之消失，不要盲目删除新 Pod 的规则。退出调试 shell 后容器停止，但其记录保留在 Pod 中直到 Pod 删除。

清理后回到第 4 节，检查旧主、副本和应用，直到集群恢复。原主恢复并不代表自动切回；如果没有发生 failover，确认原主重新 Ready 且读写和复制恢复。

## 6. 停止测试程序

确认集群和读写恢复后，删除本实验的测试 Pod：

```bash
kubectl delete pod pg-read-write -n postgres-lab
```

删除 Pod 会停止读写，实验表和数据仍保留；需要清理时参照[测试工具说明](../../test-tool/cnpg/README.md)。
