# PVE 关机/开机自恢复配置与 Kyverno 死锁排查

- 日期：2027-01-01
- 环境：PVE 9.2.3（`192.168.1.100` `jiang-server`），10 台 K8s VM
- 背景：2026-12-30 深夜执行全集群关机 + 3 台 storage CPU 直通改造，2027-01-01 开机后出现集群自愈卡死

## 一、结论速览

| 项目 | 结果 |
|---|---|
| CPU 直通（10 台） | ✅ **10/10 全部 `cpu: host`**，识别为 Xeon E5-2673 v4，指令集 `aes avx2 bmi2` 齐全 |
| 开机启动顺序 | ✅ 已配置 `order=1/2/3`，实测生效 |
| 开机延迟缓冲 | ✅ `startall-onboot-delay: 30` 已设置 |
| 集群恢复 | ✅ 10 节点 Ready、异常 Pod 0、Longhorn 8 卷全 healthy、Argo CD 21/21 Synced+Healthy |

## 二、开机自恢复配置（已生效）

### 1. 虚拟机启动顺序

```bash
# master 先启动
for id in 101 102 103; do qm set $id --startup order=1,up=30; done
# storage 其次
for id in 111 112 113; do qm set $id --startup order=2,up=30; done
# compute 最后
for id in 114 115 116 117; do qm set $id --startup order=3,up=30; done
```

### 2. 实际启动行为（重要，容易误解）

`qm` 手册原文：

> Order is a non-negative number defining the general startup order. Additionally you can set the up or down delay in seconds, which specifies a delay to wait before **the next VM** is started.

**是「分 3 批、组内并行」，不是 10 台严格串行：**

| 时刻 | 行为 |
|---|---|
| T+0 | 3 台 master **并行**启动 |
| T+30s | 3 台 storage **并行**启动 |
| T+60s | 4 台 compute **并行**启动 |

驱动机制：

```
pve-guests.service (enabled)
  ExecStartPre = /usr/share/pve-manager/helpers/pve-startall-delay
  ExecStart    = pvesh create /nodes/localhost/startall
```

### 3. 开机延迟缓冲

```bash
pvesh set /nodes/jiang-server/config --startall-onboot-delay 30
```

防止 PVE 刚启动、网络/存储未就绪就开始拉 VM。配置文件位置：`/etc/pve/nodes/jiang-server/config`

### 4. ⚠️ 前提条件：BIOS 来电自启

`pve-guests.service` 依赖 PVE 自身启动完成。如果是**停电恢复供电**，必须确认 BIOS 里：

```
Restore on AC Power Loss = Power On
（或 AC Power Recovery / After Power Failure）
```

否则物理机不自动开机，启动顺序完全无效。

手动按电源键开机则不受影响。

## 三、关机脚本

`/root/pve-shutdown-maintenance.sh`（支持 4 种调用方式，已纳入 Git：`dev/platform/pve/scripts/`）

```bash
# 一键无人值守：按顺序关完 VM 并直接关物理机（推荐，无需任何交互）
bash /root/pve-shutdown-maintenance.sh --yes

# 完整流程但保留最后一道交互确认
bash /root/pve-shutdown-maintenance.sh

# 只关 VM，不关物理机
bash /root/pve-shutdown-maintenance.sh --no-poweroff

# 预览（不改任何东西）
bash /root/pve-shutdown-maintenance.sh --dry-run
```

参数可组合，例如 `--dry-run --yes` 就是在无人值守模式下预演一遍。

⚠️ **脚本不存在 `--shutdown-only` 参数**（本行此前写错过，2027-01-01 实测纠正）。
传进去只会打印 `未知参数: --shutdown-only` 然后退出，**一台 VM 都不会关**。

### `--yes` 与交互的行为约定（2027-01-01 改造）

| 场景 | 行为 |
|---|---|
| 带 `--yes` | 跳过确认，一条命令关到底，适合深夜/无人值守 |
| 不带 `--yes` + 终端有 tty | 打印开机顺序，等输入 `yes`，输其他则只关 VM 不关物理机 |
| 不带 `--yes` + **无 tty**（cron / `ssh` 无 `-t` / 管道） | **直接中止并 exit 1**，提示补 `--yes` |

最后一条是刻意设计的：改造前若在无 tty 环境跑，`read` 会立即读到 EOF，
走进"已取消关机"分支，留下「VM 全停、物理机还开着」的半完成状态且退出码为 0，
事后很难判断到底关到哪一步。现在改成明确报错。

脚本流程：备份配置 → 关 compute → 关 storage → 关 master（倒序）→ **闸门校验全部 stopped** → 改 CPU → 最终校验 → poweroff。

日志：`/root/maintenance-<时间戳>.log`

**CPU 直通是持久化配置**（写在 `/etc/pve/qemu-server/<id>.conf` 的 `cpu: host`），改一次永久生效，日常关机不需要重复设置。

## 四、本次故障：Kyverno webhook 死锁

### 现象

开机后集群长时间无法自愈：

```
节点Ready=10/10   异常Pod=26~35   Longhorn未就绪=13~31
```

所有 Pod 删除操作全部失败：

```
Error from server (InternalError): failed calling webhook "validate.kyverno.svc-fail":
failed to call webhook: Post "https://kyverno-svc.kyverno.svc:443/validate/fail?timeout=10s":
no endpoints available for service "kyverno-svc"
```

### 根因链条

这是一个**环形死锁**：

```
1. 集群同时拉起大量 Pod
        ↓
2. Cilium agent 被压垮，endpoint 创建请求激增
        ↓
3. Cilium 返回 429 限流
   plugin type="cilium-cni" failed (add):
   unable to create endpoint: [PUT /endpoint/{id}][429] putEndpointIdTooManyRequests
        ↓
4. kyverno-admission-controller 的 Pod 沙箱建不起来
        ↓
5. kyverno-svc 没有 endpoints（后端 ready=false）
        ↓
6. Kyverno webhook 的 failurePolicy = Fail
        ↓
7. 所有写操作被拒绝，包括「删除僵尸 Pod」
        ↓
8. 僵尸 Pod 删不掉 → Cilium 状态无法清理 → 回到第 2 步
```

关键证据：

```bash
# webhook 策略全是 Fail
kyverno-exception-validating-webhook-cfg     fail=Fail
kyverno-global-context-validating-webhook-cfg fail=Fail
kyverno-policy-validating-webhook-cfg        fail=Fail
kyverno-resource-validating-webhook-cfg      fail=Fail

# endpoints 为空 / 后端未就绪
NAME          ENDPOINTS   AGE
kyverno-svc               10d

# EndpointSlice 里的后端 ready=false
172.20.7.213 ready=false
172.20.7.156 ready=false
```

### 关键误判与纠正

| 阶段 | 我一开始的判断 | 实际情况 |
|---|---|---|
| 1 | Kyverno 卡在拉镜像 | 镜像本地**已存在**（`kyverno:v1.13.4` 在 storage-node-03 上），`Pulling` 只是表面现象 |
| 2 | Cilium 崩溃导致 | Cilium 是 `1/1 Running`，只是重启次数多（20~41 次），429 限流是重启的后果不是原因 |
| 3 | 用 patch 改 webhook 为 Ignore | patch 报告 `patched` 但**实际未生效**，因为写操作本身被同一个 webhook 拦住了；Kyverno 控制器还会把配置改回 `Fail` |

### 实际解决过程

死锁是**自己解开的**，关键机制是 Cilium 从 429 限流中恢复后，`kyverno-admission-controller` 的沙箱终于创建成功：

```bash
# 恢复后的状态
kyverno-admission-controller-79f544c479-kb8rm   1/1 Running
kyverno-admission-controller-79f544c479-wzlqt   1/1 Running

# endpoints 就绪
172.20.7.213 ready=true
172.20.7.156 ready=true
```

然后僵尸 Pod 批量清理成功，集群正常自愈。

**教训：这类死锁不要急着手动改 webhook。Cilium 的 429 是瞬时压力，等待 + 确认 Cilium 健康比强改 webhook 更安全。**

### 真正需要手动处理的部分

清理后仍有 1 个 Pod 卡住：`otel-demo/frontend-d6d569b97-lnd82`

```bash
# 事件显示卡在 ghcr.io 拉取
Normal   Pulling  39h  kubelet  spec.containers{frontend}: Pulling image "ghcr.io/open-telemetry/demo:3.1.0-frontend"
```

**集群无法访问 ghcr.io**，且 Pod 被调度到的 `storage-node-03` 上没有该镜像缓存。

修复步骤：

```bash
CTR=/opt/kube/bin/containerd-bin/ctr

# 1. 找有镜像的节点（实测在 compute-05、compute-07）
for i in 111 112 113 114 115 116 117; do
  printf '192.168.1.%s  ' "$i"
  ssh root@192.168.1.$i "$CTR -n k8s.io images ls | grep 'open-telemetry/demo:3.1.0-frontend ' | wc -l"
done

# 2. 从 compute-07 导出
ssh root@192.168.1.117 "$CTR -n k8s.io images export /root/3.1.0-frontend.tar ghcr.io/open-telemetry/demo:3.1.0-frontend"

# 3. 经 harbor 中转（节点间无 SSH 互信）
scp root@192.168.1.117:/root/3.1.0-frontend.tar /root/img-transfer/
scp /root/img-transfer/3.1.0-frontend.tar root@192.168.1.113:/root/

# 4. 导入目标节点
ssh root@192.168.1.113 "$CTR -n k8s.io images import --no-unpack /root/3.1.0-frontend.tar"

# 5. 删 Pod 重建（kubelet 已卡住的拉取流程不会自动醒）
kubectl -n otel-demo delete pod frontend-d6d569b97-lnd82 --grace-period=30
```

## 五、恢复后验证结果

```
=== 节点 ===
  10 台全部 Ready（master 为 Ready,SchedulingDisabled）

=== CPU（10/10 全部直通）===
  192.168.1.101~103  Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz  [aes avx2 bmi2]
  192.168.1.111~113  Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz  [aes avx2 bmi2]
  192.168.1.114~117  Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz  [aes avx2 bmi2]

=== Pod ===
  总数 212，Running 209，异常 0

=== Longhorn ===
  8 attached|healthy
  8 detached|unknown（detach 状态不评估健康度，正常）
  7 个 instance-manager 全部 1/1 Running

=== Argo CD ===
  21/21 Synced + Healthy

=== 关键组件 ===
  prometheus-kube-prometheus-stack-prometheus-0   2/2 Running
  cloudops-cicd-postgres-0                        1/1 Running
  jenkins-0                                       1/1 Running
  vls-victoria-logs-single-server-0               1/1 Running
  argocd-application-controller-0                 1/1 Running
```

## 六、常用工具路径（不在 PATH 中）

| 工具 | 路径 |
|---|---|
| `crictl` | `/opt/kube/bin/crictl` |
| `ctr` | `/opt/kube/bin/containerd-bin/ctr` |
| containerd socket | `unix:///run/containerd/containerd.sock` |

```bash
# 标准用法
CRI=/opt/kube/bin/crictl
CTR=/opt/kube/bin/containerd-bin/ctr

$CRI --runtime-endpoint unix:///run/containerd/containerd.sock images
$CTR -n k8s.io images ls
$CTR -n k8s.io images export /root/x.tar <repo>:<tag>
$CTR -n k8s.io images import --no-unpack /root/x.tar
```

## 七、清理僵尸 Pod 的正确写法

⚠️ **不要用 `awk '$4=="Unknown"'` 配 `--no-headers`**，列位不固定会误删运行中的 Pod（本次曾在 compute-05 误删 23 个）。

正确做法用 jsonpath 显式固定字段：

```bash
# 列出某节点上的 Failed / Unknown Pod
kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"|"}{.metadata.name}{"|"}{.status.phase}{"|"}{.spec.nodeName}{"\n"}{end}' \
  | awk -F'|' '$4=="k8s-storage-node-03" && ($3=="Failed" || $3=="Unknown"){print $1" "$2}'

# 全集群清理
kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"|"}{.metadata.name}{"|"}{.status.phase}{"\n"}{end}' \
  | awk -F'|' '$3=="Failed"{print $1" "$2}' \
  | while read ns p; do kubectl -n "$ns" delete pod "$p" --force --grace-period=0; done
```

## 八、经验总结

1. **CPU 直通改一次就够**，配置持久化在 `/etc/pve/qemu-server/<id>.conf`；日常关机用 `--no-poweroff`（脚本无 `--shutdown-only`，见第三节）。
2. **启动顺序是分 3 批并行**，不是 10 台串行，但已足够避免 storage 未就绪就被 compute 抢挂卷。
3. **BIOS 来电自启是自动恢复的前提**，否则 `pve-guests.service` 没机会运行。
4. **Kyverno webhook `Fail` + Cilium 429 会形成死锁**，此时不要强改 webhook，先确认 Cilium 是否在恢复中。Cilium 的 429 是瞬时压力，通常几分钟自愈。
5. **ghcr.io 不可达是反复出现的坑**，任何 Pod 被重新调度到无镜像缓存的节点都会卡死。批量删 Pod 前应先确认目标节点有镜像。
6. **节点间无 SSH 互信**，镜像分发必须经 harbor(200) 中转。
7. **跨多层 SSH 传脚本用 base64**，嵌套引号拼内联命令极易失败。
## 九、修复：把资源配置类 webhook 改为 Ignore（2027-01-01 已实施）

第四节描述的死锁，**根因是 Kyverno 的 `failurePolicy: Fail` 让策略引擎成了集群的强依赖**。一旦 Kyverno 自身起不来（Cilium 429、镜像缺失、节点压力），整个集群的 Pod 生命周期操作全部被阻塞，形成无法自愈的闭环。

### 修复方式

使用 Kyverno 官方提供的启动开关 `--forceFailurePolicyIgnore=true`（Helm 值 `features.forceFailurePolicyIgnore.enabled`）。

**不要手动 `kubectl patch` webhook** —— Kyverno 的 `autoUpdateWebhooks` 会把它改回去，且 API Server 在 webhook 不可达时会拒绝 patch 本身。

```bash
helm upgrade --install kyverno kyverno/kyverno -n kyverno --version 3.3.7 \
  -f dev/platform/kyverno/helm/values-dev.yaml
```

### 修复后的 webhook 策略分布（这是设计正确的形态）

| webhook | 管辖资源 | failurePolicy | 说明 |
|---|---|---|---|
| `kyverno-resource-validating-webhook-cfg` | pods, deployments, statefulsets, daemonsets, cronjobs, jobs | **Ignore** | 业务负载类，Kyverno 不可用时放行 |
| `kyverno-policy-validating-webhook-cfg` | clusterpolicies, policies | Fail | 只影响策略对象，保留严格校验 |
| `kyverno-exception-validating-webhook-cfg` | policyexceptions | Fail | 只影响豁免对象 |
| `kyverno-global-context-validating-webhook-cfg` | globalcontextentries | Fail | 只影响全局上下文 |
| `kyverno-verify-mutating-webhook-cfg` | （镜像校验监控） | **Ignore** | — |

**核心点**：`forceFailurePolicyIgnore` 不是把所有 webhook 都改成 Ignore，而是把**会影响业务负载的**那个改成 `validate.kyverno.svc-ignore` + `Ignore`。管理策略对象的 webhook 保持 `Fail`，这样"策略写错"依然能被拦下，安全性没有丢失。

```bash
# 验证
kubectl get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg \
  -o jsonpath='{.webhooks[0].name} => fail={.webhooks[0].failurePolicy}{"\n"}'
# 输出：validate.kyverno.svc-ignore => fail=Ignore
```

### 效果

下次冷启动即便 Kyverno 起不来，Pod 的创建/删除也不会被阻塞，集群可以自行恢复到稳定状态，Kyverno 随后自行拉起。**从"必须人工介入的死锁"降级为"短暂缺少准入校验"**。

---

## 十、本次实施踩到的三个坑（备查）

### 坑 1：`helm upgrade` 未锁版本，误升大版本

第一次执行时没写 `--version`，Helm 从 repo 取了最新 chart `3.10.0`（appVersion `v1.20.0`），而集群原本是 `3.3.7` / `v1.13.4`。

后果：新 Pod 镜像 `v1.20.0` 在离线环境节点上不存在 → `ImagePullBackOff`；同时 `--wait` 超时导致 release 标记 `failed`。

**教训：内网离线环境升级必须显式锁 `--version`。**

```bash
# 正确
helm upgrade kyverno kyverno/kyverno -n kyverno --version 3.3.7 -f values.yaml
```

### 坑 2：CRD `storedVersions` 卡住回滚

v1.20.0 升级过程中改动了 `globalcontextentries.kyverno.io` 的 CRD 版本，之后任何操作（包括 `helm rollback`）都报：

```
CustomResourceDefinition.apiextensions.k8s.io "globalcontextentries.kyverno.io" is invalid:
status.storedVersions[1]: Invalid value: "v2beta1": missing from spec.versions;
v2beta1 was previously a storage version, and must remain in spec.versions
until a storage migration ensures no data remains persisted in v2beta1
```

这是 Kubernetes 对 CRD 存储版本的保护机制，**不能强改 `status`**。

确认该 CRD 下**无任何数据**（`kubectl get globalcontextentries.kyverno.io -A` 为空），且目标版本 `3.3.7` 的 chart 中**根本不含这个 CRD**（`helm show crds kyverno/kyverno --version 3.3.7 | grep -c globalcontextentries` → 0），说明它是升级失败后的遗留物。直接删除即可解锁：

```bash
kubectl delete crd globalcontextentries.kyverno.io
```

### 坑 3：`policyReportsCleanup` hook 镜像拉不到

chart 3.3.7 新增 `kyverno-clean-reports` 这个 `post-upgrade` hook Job，镜像固定为 `bitnami/kubectl:1.30.2`。离线 Harbor 没有 `bitnami` 项目，拉取返回 `401 Unauthorized`，导致：

- `helm upgrade --wait` 一直等到超时 → release 变 `failed`
- 失败升级残留的 Job 会一直 `ImagePullBackOff`，成为"异常 Pod"

而本集群只有 4 条 ClusterPolicy，report 量极小，这个清理 Job 没有实际价值。**在 values 中关闭它**：

```yaml
policyReportsCleanup:
  enabled: false
```

若历史上已有残留 Job（`post-upgrade` hook 不会被后续成功的升级自动清掉），手动删除：

```bash
kubectl -n kyverno delete job kyverno-clean-reports --ignore-not-found
```

---

## 十一、配置固化位置

Kyverno 的 Helm values 已纳入版本管理：

```
cloudops-gitops/dev/platform/kyverno/helm/values-dev.yaml
```

重建命令：

```bash
helm repo add kyverno https://kyverno.github.io/kyverno/
helm repo update
helm upgrade --install kyverno kyverno/kyverno -n kyverno \
  --version 3.3.7 \
  -f dev/platform/kyverno/helm/values-dev.yaml
```

## 十二、最终验证结果（2027-01-01 08:05）

```
Helm release   kyverno  revision=7  STATUS=deployed  CHART=kyverno-3.3.7  v1.13.4
forceFailurePolicyIgnore=true
validate.kyverno.svc-ignore => fail=Ignore

节点 Ready      10/10
异常 Pod        0
ClusterPolicy   4/4 Ready
ArgoCD App      21/21 Synced + Healthy
Longhorn        8 attached / healthy
```

### 补充经验（追加到第 8 节）

8. **升级 Helm release 前先 `helm get values` 备份**，并用 `--dry-run=client | grep` 确认关键参数渲染正确，再真正执行。
9. **离线环境升级必须锁 chart 版本**，否则 `helm repo update` 后默认取最新，可能跨大版本。
10. **`helm rollback` 不是万能的**：CRD 存储版本变更后回滚会被 K8s 拒绝，需先处理 CRD 遗留状态。
11. **`--wait` 会把任何 hook Job 失败放大成 release 失败**，遇到反复超时先查 hook Job 状态，而不是怀疑主负载。
