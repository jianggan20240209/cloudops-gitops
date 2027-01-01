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

`/root/pve-shutdown-maintenance.sh`（带 4 种模式）

```bash
# 日常关机（推荐，跳过 CPU 阶段）
bash /root/pve-shutdown-maintenance.sh --shutdown-only

# 只关 VM，不关物理机
bash /root/pve-shutdown-maintenance.sh --no-poweroff

# 预览
bash /root/pve-shutdown-maintenance.sh --dry-run

# 一次性维护（含 CPU 直通，已在 2026-12-30 用过）
bash /root/pve-shutdown-maintenance.sh
```

脚本流程：备份配置 → 关 compute → 关 storage → 关 master（倒序）→ **闸门校验全部 stopped** → 改 CPU → 最终校验 → 确认后 poweroff。

日志：`/root/maintenance-<时间戳>.log`

**CPU 直通是持久化配置**（写在 `/etc/pve/qemu-server/<id>.conf` 的 `cpu: host`），改一次永久生效，日常关机用 `--shutdown-only` 即可，不需要重复设置。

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

1. **CPU 直通改一次就够**，配置持久化在 `/etc/pve/qemu-server/<id>.conf`，日常关机用 `--shutdown-only` 模式。
2. **启动顺序是分 3 批并行**，不是 10 台串行，但已足够避免 storage 未就绪就被 compute 抢挂卷。
3. **BIOS 来电自启是自动恢复的前提**，否则 `pve-guests.service` 没机会运行。
4. **Kyverno webhook `Fail` + Cilium 429 会形成死锁**，此时不要强改 webhook，先确认 Cilium 是否在恢复中。Cilium 的 429 是瞬时压力，通常几分钟自愈。
5. **ghcr.io 不可达是反复出现的坑**，任何 Pod 被重新调度到无镜像缓存的节点都会卡死。批量删 Pod 前应先确认目标节点有镜像。
6. **节点间无 SSH 互信**，镜像分发必须经 harbor(200) 中转。
7. **跨多层 SSH 传脚本用 base64**，嵌套引号拼内联命令极易失败。