# 安装 kubectl cnpg 插件

pg_auto_failover ????? [pg_auto_failover ??](../pg_auto/pg-auto.md)?

Patroni 对应内容见 [Patroni 文档](../patroni/patroni.md)。

`kubectl cnpg` 是在运行 `kubectl` 的客户端上安装的 CloudNativePG 管理插件，不会安装 Operator。先配置好 `kubectl` 和集群访问权限；本仓库实验使用 Operator 1.24.4，插件选择相同或更新版本。其他环境先确认 Operator 版本及插件兼容性。

## 安装

任选一种方式：

- 已安装 [Krew](https://krew.sigs.k8s.io/docs/user-guide/setup/install/)：运行 `kubectl krew install cnpg`。升级时运行 `kubectl krew update` 和 `kubectl krew upgrade cnpg`。
- macOS 或 Linux 已安装 Homebrew：运行 `brew install kubectl-cnpg`。
- Linux、macOS 或 Windows：从 [CloudNativePG Releases](https://github.com/cloudnative-pg/cloudnative-pg/releases) 选择相同或更新版本，下载对应系统和架构的插件包，按发布页面说明安装；可执行文件 `kubectl-cnpg`（Windows 为 `kubectl-cnpg.exe`）须位于 `PATH` 中。

例如 Linux x86_64 的 Debian 系统可安装与本实验 Operator 相同的 1.24.4 版本：

```bash
curl -fL -o kubectl-cnpg.deb https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.24.4/kubectl-cnpg_1.24.4_linux_x86_64.deb
sudo dpkg -i kubectl-cnpg.deb
```

## 验证

```bash
kubectl plugin list
kubectl cnpg version
kubectl config current-context
kubectl cnpg status pg-cluster -n postgres-lab
```

前两条检查插件是否被发现及其版本；最后一条需要实验集群已部署、当前上下文正确且账号有读取权限。若提示找不到插件，检查可执行文件是否在 `PATH`，并重新打开终端；若状态查询失败，检查集群名称、命名空间和 Kubernetes 权限。

参考 [CloudNativePG 1.24 插件文档](https://cloudnative-pg.io/documentation/1.24/kubectl-plugin/)。
