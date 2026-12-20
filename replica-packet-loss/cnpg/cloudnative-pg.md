# CloudNativePG 副本丢包与复制落后实验

pg_auto_failover ????? [pg_auto_failover ??](../pg_auto/pg-auto.md)?

Patroni 对应内容见 [Patroni 文档](../patroni/patroni.md)。

本实验在一个副本 Pod 的**网络接口出口**注入 95% 丢包，使用默认配置的[持续读写测试工具](../../test-tool/cnpg/README.md)，观察复制状态、LSN 差距和应用读写。默认写入量适合观察连接中断和恢复；95% 丢包不保证产生明显的 LSN 差距。

**仅用于独立测试集群。** 规则影响目标 Pod 的全部出口流量，可能使副本断连、读请求失败或触发集群状态变化。必须确认目标是副本且未使用 `hostNetwork`，并准备第 7 节的清理命令。操作需要支持 netem 的节点内核，以及创建带 `NET_ADMIN` 权限的临时调试容器的权限；集群安全策略可能阻止该操作。

## 1. 检查当前状态并选择副本

在管理终端使用 Bash，检查集群并选定一个副本：

```bash
kubectl cnpg status pg-cluster -n postgres-lab
```

查看 `Instances status` 和 `Streaming Replication status`，确认三个实例健康、复制正常，记录主库和副本的名称、IP、节点，选择一个**副本**作为目标。切换或重建后角色、IP 和节点可能变化，必须重新核对。插件安装方法见 [kubectl cnpg 插件说明](../../kubectl-plugin/cnpg/cloudnative-pg.md)。

## 2. 启动默认读写并观察基线

如果测试 Pod 尚未运行，在仓库的 `lab` 目录按默认配置启动；若已运行且确认属于本实验，直接查看日志，无需重建或设置额外负载参数。

```bash
kubectl create -f test-tool/cnpg/pod.yaml
kubectl logs -n postgres-lab pg-read-write -f --timestamps
```

确认 `WRITE OK` 和 `rw`、`ro`、`r` 三个 Service 的 `READ OK` 持续出现。按 `Ctrl+C` 退出日志查看，Pod 仍会运行。若同名 Pod 已存在但用途不明，先确认，不要覆盖。

在另一个管理终端运行以下循环，每次查询前重新获取主库，每轮查询后等待 10 秒。先记录基线，再保持运行以观察注入丢包后的变化；按 `Ctrl+C` 停止。

```bash
while true; do
  PRIMARY=$(kubectl get cluster pg-cluster -n postgres-lab -o jsonpath='{.status.currentPrimary}')
  clear
  date
  kubectl exec -n postgres-lab "$PRIMARY" -c postgres -- psql -U postgres -d postgres -x -c "SELECT application_name, client_addr, state, sync_state, sent_lsn, write_lsn, flush_lsn, replay_lsn, pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS replay_behind_bytes FROM pg_stat_replication;"
  sleep 10
done
```

用 `application_name` 和副本 Pod IP 识别目标；如果副本断连，对应行可能消失，而不是显示很大的差距。`replay_behind_bytes` 是主库 WAL 位置与副本报告的回放位置之差，并非网络 RTT 或 TCP 重传次数。

默认写入会持续产生 WAL，但写入量较小。如果差距不明显，先记录连接状态和读写结果，不必为了本次实验增加负载。

## 3. 在副本 Pod 注入丢包

注入前重新执行第 1 节的角色检查，确认目标仍是副本。将 `TARGET` 改为该副本的 Pod 名称，确认 `hostNetwork` 为 `false` 或未设置；若为 `true`，停止操作。

```bash
TARGET=pg-cluster-2
kubectl get pod "$TARGET" -n postgres-lab -o jsonpath='{.spec.hostNetwork}{"\n"}{.metadata.uid}{"\n"}{.status.podIP}{"\n"}'
```

记录 Pod UID 和 IP。在管理终端创建调试配置并启动临时容器，以 root 身份进入目标 Pod 的网络命名空间。此操作需要 `kubectl debug` 支持 `netadmin` 和 `--custom`、镜像可拉取以及 `pods/ephemeralcontainers` 权限；如果被安全策略拒绝，不要继续。

```bash
cat > /tmp/cnpg-debug-root.yaml <<'EOF'
securityContext:
  runAsUser: 0
  runAsNonRoot: false
EOF
kubectl debug -n postgres-lab -it "$TARGET" --image=nicolaka/netshoot --profile=netadmin --custom=/tmp/cnpg-debug-root.yaml -- sh
```

如果输出 `error: resource name may not be empty`，检查当前管理终端的 `TARGET`：

```bash
echo "$TARGET"
```

输出为空表示变量未设置；新终端不会自动继承其他终端设置的变量。重新用 `kubectl cnpg status pg-cluster -n postgres-lab` 确认副本，执行上方的 `TARGET=pg-cluster-2`（按实际 Pod 名称修改），再重试 `kubectl debug`。

`--profile=netadmin` 请求网络管理能力，`--custom` 指定以 root 运行。以下命令在**调试容器的 shell** 中执行；确认 `id` 显示 `uid=0`，根据路由确认副本到主库使用的接口。`eth0` 是示例，按实际结果修改。

```sh
id
grep '^CapEff:' /proc/self/status
ip -br addr
ip route
DEV=eth0
tc qdisc show dev "$DEV"
```

例如，`ip link` 显示 `eth0@if5` 时，接口名是 `eth0`，`@if5` 是对端接口索引提示。`tc` 使用实际接口名；填写 `eth0@if5` 会报 `Cannot find device`。

记录原有 qdisc。不要覆盖或删除已有自定义 qdisc；若 `add` 报告已有 root qdisc 或无法添加，停止操作，不要改用 `replace`。

例如，若输出为 `qdisc noqueue 0: root refcnt 2`，表示接口当前使用 `noqueue` 根队列规则，没有显示本实验的 `netem` 规则。`0:` 是显示的句柄，`refcnt 2` 是内核引用计数，不是丢包数。这种状态通常可以尝试添加下面的规则；如果添加失败，停止并检查原因。

确认后执行：

```bash
tc qdisc add dev "$DEV" root handle 10: netem loss 95% delay 100ms
tc -s qdisc show dev "$DEV"
```

第一条命令在接口出口添加规则：`handle 10:` 指定句柄，`loss 95%` 设置丢包率，`delay 100ms` 设置延迟。第二条命令显示规则和统计信息；确认输出包含 `netem 10:` 及设置的丢包率和延迟。`dropped` 是队列丢弃的包数，不等于 TCP 重传次数。

如果 `add` 返回 `RTNETLINK answers: Operation not permitted`，检查上面的 `id` 和 `CapEff`。`CapEff` 是十六进制能力掩码；如果有 `capsh`，可用 `capsh --decode=0x<CapEff的值>` 检查是否包含 `cap_net_admin`。`/root` 只是当前目录，不能证明进程以 root 运行。若 root 和有效 `cap_net_admin` 已具备仍报错，应检查运行时、用户命名空间及安全策略，不要改在节点网卡执行。

该规则影响目标 Pod 所选接口的**全部出口流量**，包括复制连接的 ACK 和客户端响应。主库发往副本的 WAL 数据属于 Pod 入口流量，不会被该规则直接丢弃；ACK 丢失可能导致主库重传。保持调试 shell 打开，先观察几十秒；主库写入受阻、Pod 异常或存储空间不足时立即执行第 7 节清理。

## 4. 观察 LSN、重传和应用

查看第 2 节的查询结果，并在管理终端检查测试工具和 Pod：

```bash
kubectl logs -n postgres-lab pg-read-write --timestamps --tail=100
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -L cnpg.io/instanceRole -o wide
```

测试工具记录 `rw` 写入及 `rw`、`ro`、`r` 读取、后端 IP、已确认写入是否可见和查询耗时。Service 可能选择其他实例；将 `backend` 与目标 Pod IP 对照，注意代理或 NAT 可能改变地址。`latest_age_ms` 不等于纯复制延迟。

在调试容器中检查 Pod 网卡的丢包计数：

```bash
tc -s qdisc show dev "$DEV"
```

若需查看主库发送端的重传信息，需进入主库 Pod 的网络命名空间检查对应 TCP 连接；不要在主库注入丢包规则。

记录 `dropped`、`replay_behind_bytes` 和测试工具日志。如果结果不明显，先确认 WAL 持续产生、丢包计数增长且复制流量经过所选接口。

`kubectl cnpg status` 可能同时显示主库报告的副本复制状态为 `streaming`，而 `Instances status` 中目标副本为 `ServiceUnavailable`，并出现通过 Pod 代理访问实例管理接口失败的错误。这表示插件当次无法获取该副本的实例状态；复制状态来自主库的报告，两者来源不同，状态更新也可能有延迟。顶部显示 `healthy` 和三个实例 Ready 并不证明目标副本此刻通信正常。

如果发送和回放 LSN 相同，说明该次采样中主库报告的位置没有字节差距；非零 `Write Lag` 或 `Replay Lag` 表示最近相关反馈的耗时，不等同于当前仍有相同时间的复制落后。Pod 代理错误也可能与权限有关，不能只凭一条错误确定原因。结合丢包计数、读写日志及清理后的状态判断：

```bash
kubectl describe pod -n postgres-lab "$TARGET"
```

### 实际观察：集群状态

注入丢包后，实验中在 19:56:37 采集到以下输出：

```text
Every 2.0s: kubectl cnpg status pg-cluster -n postgres-lab    master: Sun Dec 13 19:56:37 2026

Cluster Summary
Name                     postgres-lab/pg-cluster
System ID:               7715955281604931602
PostgreSQL Image:        ghcr.io/cloudnative-pg/postgresql:17.5
Primary instance:        pg-cluster-1
Primary promotion time:  2026-12-13 19:52:12 +0000 UTC (4m56s)
Status:                  Cluster in healthy state
Instances:               3
Ready instances:         2
Size:                    694M
Current Write LSN:       0/2402B2F0 (Timeline: 7 - WAL File: 000000070000000000000024)

Continuous Backup not configured

Streaming Replication status
Replication Slots Enabled
Name          Sent LSN    Write LSN   Flush LSN   Replay LSN  Write Lag        Flush Lag        Replay Lag       State      Sync State  Sync Priority  Replication Slot
----          --------    ---------   ---------   ----------  ---------        ---------        ----------       -----      ----------  -------------  ----------------
pg-cluster-3  0/2402B2F0  0/2402B2F0  0/2402B2F0  0/2402B2F0  00:00:00.002006  00:00:00.011726  00:00:00.011738  streaming  async       0              active

Instances status
Name          Current LSN  Replication role  Status              QoS         Manager Version  Node
----          -----------  ----------------  ------              ---         ---------------  ----
pg-cluster-1  0/2402B2F0   Primary           OK                  BestEffort  1.24.4           slave3
pg-cluster-3  0/2402D460   Standby (async)   OK                  BestEffort  1.24.4           slave
pg-cluster-2  -            -                 ServiceUnavailable  BestEffort  -                slave2

Error(s) extracting status
--------------------------
failed to get status by proxying to the pod, you might lack permissions to get pods/proxy: the server is currently unable to handle the request (get pods https:pg-cluster-2:8000)
```

顶部显示 `Cluster in healthy state`，但 `Ready instances` 已降为 2；`pg-cluster-2` 显示 `ServiceUnavailable`，同时从流复制列表消失，而 `pg-cluster-3` 仍为 `streaming`。这说明该次查询中主库未报告目标副本的活动复制连接，且插件无法获取其状态；不能仅凭顶部的 `healthy` 判断三个实例均正常，也不能只凭这些输出断定断连的具体原因。不同部分的 LSN 可能在不同时间采集，不能直接比较为同一瞬间的值。

`Streaming Replication status` 展示主库看到的复制连接：

| 字段 | 含义 |
| --- | --- |
| `Sent LSN` | 主库的 WAL 发送进程已发送到的位置。 |
| `Write LSN` | 主库最近收到的反馈中，副本已写入 WAL 的位置；写入不等于持久化。 |
| `Flush LSN` | 副本报告已将 WAL 刷新到持久存储的位置。 |
| `Replay LSN` | 副本报告已回放 WAL 的位置。 |
| `Write / Flush / Replay Lag` | 最近相关 WAL 到达各阶段并反馈所体现的耗时，不是当前仍落后的时间。 |
| `State` | `streaming` 表示主库当前报告该连接正在流复制。 |
| `Sync State` | `async` 表示异步复制，主库提交事务通常不等待该副本确认。 |
| `Sync Priority` | `0` 表示该副本不是当前同步复制候选。 |
| `Replication Slot` | `active` 表示该复制槽当前处于活动状态。 |

本例中 `pg-cluster-3` 的四个 LSN 都是 `0/2402B2F0`，表示主库当时收到的反馈没有显示发送、写入、刷新和回放位置之间的字节差距；非零 Lag 仍可记录最近相关反馈的耗时。

`Instances status` 展示实例信息：`pg-cluster-1` 是 `slave3` 上的主库，`pg-cluster-3` 是 `slave` 上状态为 `OK` 的异步副本；`pg-cluster-2` 位于 `slave2`，插件无法获取其状态，故角色和 LSN 显示 `-`。`QoS` 是 Kubernetes Pod 的 QoS 类别，`Manager Version` 是实例管理器版本，`Node` 是所在节点。

#### 为什么同一副本的两处 LSN 不一致？

流复制表中的四个 `0/2402B2F0` 是主库查询复制连接时看到的发送位置和副本反馈位置；实例表中的 `0/2402D460` 是另一次对副本实例的查询结果。它们不是同一时刻采集的值。两次采样之间，主库可能继续发送 WAL、副本也可能继续回放，而主库尚未收到新的反馈，因此两处输出可以不一致。

LSN 表示 WAL 中的字节位置，数值越大表示推进得越远。这两个值的 `/` 前面都是 `0`，可以直接将后半部分按十六进制相减：

```text
副本实例查询值：  0/2402D460
主库收到的报告：  0/2402B2F0
十六进制差值：      0x2170
十进制差值：        8560 字节
```

也就是说，实例查询值比主库收到的报告推进了 8,560 字节。这是**两个采样值的位置差**，不是时间差，不能据此判断哪个实例的处理速度更快。

流复制表的 `Replay LSN` 是主库最近收到的副本回放位置报告；实例表的 `Current LSN` 则来自对副本实例的查询。副本报告位置后可能继续接收和回放 WAL，而主库尚未收到下一次反馈；与此同时主库也可能继续产生 WAL。两处查询并非同一时刻的原子快照，因此副本查询值高于表中较早采到的主库值，并不表示副本比主库多了数据。观察复制落后时，应连续查看主库当前 WAL 位置与其收到的副本回放位置之差，并考虑反馈延迟。

### 实际观察：持续读写日志

同一时段测试工具输出摘录：

```text
2026-12-13T19:56:36.127797716Z READ OK service=pg-cluster-r backend=10.0.25.54 in_recovery=t run_id=02555bf7-2c20-4302-9090-11f5cb7f744a ack_seq=982 latest_seq=982 seq_lag=0 ack_check=visible rows=982 contiguous=yes monotonic=ok latest_age_ms=455 latency_ms=66
2026-12-13T19:56:36.778672845Z WRITE OK service=pg-cluster-rw run_id=02555bf7-2c20-4302-9090-11f5cb7f744a seq=983
2026-12-13T19:56:37.230195783Z READ OK service=pg-cluster-r backend=10.0.77.26 in_recovery=f run_id=02555bf7-2c20-4302-9090-11f5cb7f744a ack_seq=983 latest_seq=983 seq_lag=0 ack_check=visible rows=983 contiguous=yes monotonic=ok latest_age_ms=456 latency_ms=79
2026-12-13T19:56:37.283242923Z READ OK service=pg-cluster-rw backend=10.0.77.26 in_recovery=f run_id=02555bf7-2c20-4302-9090-11f5cb7f744a ack_seq=983 latest_seq=983 seq_lag=0 ack_check=visible rows=983 contiguous=yes monotonic=ok latest_age_ms=520 latency_ms=79
2026-12-13T19:56:37.637136969Z READ OK service=pg-cluster-ro backend=10.0.25.54 in_recovery=t run_id=02555bf7-2c20-4302-9090-11f5cb7f744a ack_seq=983 latest_seq=983 seq_lag=0 ack_check=visible rows=983 contiguous=yes monotonic=ok latest_age_ms=866 latency_ms=89
```

这段采样中写入和读取均成功，读取的 `seq_lag=0`、`ack_check=visible`。`10.0.77.26` 报告 `in_recovery=f`，`10.0.25.54` 报告 `in_recovery=t`；日志本身没有给出它们与 Pod 名称的对应关系。将 `backend` 与 Pod IP 对照，并查看 `ro` Service 的端点，才能确认读取是否实际访问目标副本。成功访问其他副本不能证明目标副本正常；`latency_ms` 和 `latest_age_ms` 也不等于纯复制延迟。

```bash
kubectl get pods -n postgres-lab -l cnpg.io/cluster=pg-cluster -o wide
kubectl get endpoints -n postgres-lab pg-cluster-ro -o wide
```

## 5. 取消丢包并验证恢复

在调试容器中确认是本实验的 `netem 10:`，然后删除并检查：

```sh
tc -s qdisc show dev "$DEV"
tc qdisc del dev "$DEV" root handle 10:
tc qdisc show dev "$DEV"
```

若当前目标 Pod 的实验接口显示 `qdisc noqueue 0: root refcnt 2`，表示未看到本实验的 `netem` 规则，无需再次删除。若 Pod 已重建，先核对 UID 和接口，不要盲目删除新 Pod 的规则。

在管理终端观察恢复：

```bash
kubectl cnpg status pg-cluster -n postgres-lab
kubectl get pod "$TARGET" -n postgres-lab -o wide
kubectl logs -n postgres-lab pg-read-write --timestamps --tail=100
```

预期三个实例 Ready，目标副本状态为 `OK`、重新出现在流复制列表中并显示 `streaming`；回放差距逐渐缩小，测试工具读写正常。恢复可能需要几分钟：Kubernetes 可能仍在等待重启，PostgreSQL 也需要启动和追赶。不能仅凭顶部的 `healthy` 判断所有实例已恢复。

本次实验中，删除规则后目标副本曾显示 `0/1 CrashLoopBackOff`，集群只有两个实例 Ready；事件包含探针超时和容器重启。丢包可能导致探针超时，但不能仅凭事件确定持续异常的原因。如果重启次数继续增加或长时间无法 Ready，检查退出原因、事件及日志：

```bash
kubectl describe pod "$TARGET" -n postgres-lab
kubectl logs -n postgres-lab "$TARGET" -c postgres --previous --tail=200 --timestamps
kubectl logs -n postgres-lab "$TARGET" -c postgres --tail=200 --timestamps
```

重点查看 `Last State`、`Exit Code`、`Events` 和日志中的错误；容器未重启时可能没有 `--previous` 日志。目标恢复前不要开始高延迟测试。
## 6. 测试高延迟

确认丢包实验已恢复，目标仍是副本且 Pod UID 未变化，再继续；若 Pod 已重建，按第 3 节重新核对目标并进入其网络命名空间。

在调试容器中确认接口和 qdisc 后，添加仅含延迟的规则（示例为出口延迟 1 秒）：

```sh
tc qdisc show dev "$DEV"
tc qdisc add dev "$DEV" root handle 10: netem delay 1000ms
tc -s qdisc show dev "$DEV"
```

确认输出包含 `netem 10:` 和 `delay 1s`，且没有配置 `loss`。该延迟作用于目标 Pod 的所有出口流量，包括复制 ACK 和读请求响应；主库发往副本的 WAL 入口流量不会直接延迟 1 秒，实际往返时间和复制表现以测量为准。高延迟也可能导致队列溢出或连接超时；若添加失败，停止并检查，不要使用 `replace`。

在管理终端重复第 4 节的集群状态和日志检查，并观察第 2 节的 LSN 查询。记录副本是否 Ready、复制连接及回放差距、各 Service 的后端和读写耗时；与丢包时的结果对照，不预设一定出现明显落后。出现异常或观察结束后执行第 7 节清理。

### 实际观察：1 秒出口延迟

以下为一次集群状态输出的摘录：

```text
Streaming Replication status
Name          Sent LSN    Write LSN   Flush LSN   Replay LSN  Write Lag        Flush Lag        Replay Lag       State      Sync State  Replication Slot
pg-cluster-3  0/2900D730  0/2900D730  0/2900D730  0/2900D730  00:00:00.008206  00:00:00.016449  00:00:00.016455  streaming  async       active
pg-cluster-2  0/2900D730  0/2900D5F8  0/2900D5F8  0/2900D5F8  00:00:01.00272   00:00:01.009954  00:00:01.009961  streaming  async       active

Instances status
Name          Current LSN  Replication role  Status
pg-cluster-1  0/2900D730   Primary           OK
pg-cluster-3  0/2900D868   Standby (async)   OK
pg-cluster-2  0/2900D730   Standby (async)   OK
```

`pg-cluster-2` 和主库的 `Current LSN` 都显示 `0/2900D730`，说明这两次实例查询恰好得到相同位置，并不表示副本出口没有延迟。各实例的状态分别采样，并非同一时刻的快照；主库后续也可能继续产生 WAL。

流复制表中，主库发送给 `pg-cluster-2` 的 `Sent LSN` 是 `0/2900D730`，而主库最近收到的写入、刷新和回放反馈是 `0/2900D5F8`，相差 `0x138`，即 312 字节。`pg-cluster-3` 的 `Write LSN` 为 `0/2900D730`，比 `pg-cluster-2` 报告的值大；这是该次采样中主库看到的反馈位置差，不能直接断定副本实际写入速度相差多少。`pg-cluster-2` 的 `Write/Flush/Replay Lag` 约为 1 秒，与设置的出口延迟相符，但不能仅凭这一组值证明因果。

规则延迟的是副本 Pod 的出口流量，例如复制连接的 ACK 和状态反馈；主库发送 WAL 到副本属于入口，不会直接被这条规则延迟 1 秒。因此副本本地仍可能追上主库，而主库收到的反馈较旧。`Lag` 反映最近相关 WAL 的处理和反馈耗时，并非副本当前一定落后 1 秒；低写入量也可能使字节差距很小。应结合规则统计、持续采样和读写日志判断。

## 7. 清理并验证恢复

在调试容器 shell 中，先执行 `tc -s qdisc show dev "$DEV"`，确认规则是本实验添加的 `netem 10:`，然后删除并检查：

```bash
tc qdisc del dev "$DEV" root handle 10:
tc qdisc show dev "$DEV"
```

第一条命令删除句柄为 `10:` 的根规则，第二条确认删除后的状态。

不要删除其他规则。输入 `exit` 后，调试 shell 作为容器的主进程结束，临时容器进入终止状态，不再运行，也不会自动重启；但其配置和状态记录仍保留在 Pod 中，不能单独删除。可以在管理终端查看：

```bash
kubectl describe pod -n postgres-lab "$TARGET"
```

查看输出中的 `Ephemeral Containers` 和对应状态。退出 shell 不会清理 `tc` 规则，因为规则属于 Pod 的网络命名空间。若 shell 中断，先核对 Pod UID；若仍是原 Pod，可重新运行第 3 节的 `kubectl debug` 创建新的调试容器，重新设置 `DEV` 并检查规则。若 Pod 已重建，旧网络命名空间及规则已随其销毁，旧临时容器记录也随 Pod 消失；不要在新 Pod 上盲目删除规则。

回到管理终端，重复 `kubectl cnpg status` 和 `pg_stat_replication` 查询，等待副本重新 `streaming`、回放差距缩小、三个实例 Ready；检查测试工具读写是否恢复。若持续异常，检查 Pod 事件、实例和 Operator 日志。

确认读写恢复且该测试 Pod 属于本实验后，停止测试程序：

```bash
kubectl delete pod pg-read-write -n postgres-lab
```

删除 Pod 会停止持续读写，但实验表和数据仍保留；如需清理，按[测试工具说明](../../test-tool/cnpg/README.md)确认用途后操作。

参考：[Linux netem 手册](https://man7.org/linux/man-pages/man8/tc-netem.8.html)、[CloudNativePG 1.24 复制文档](https://cloudnative-pg.io/documentation/1.24/replication/)。
