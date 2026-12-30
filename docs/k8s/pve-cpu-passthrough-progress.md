# PVE CPU 直通改造进度

- 日期：2026-12-30 21:40 ~ 23:05
- 环境：PVE 9.2.3（`192.168.1.100`），物理 CPU `Intel Xeon E5-2673 v4`，80 逻辑核
- 目标：把 10 台 K8s VM 的 CPU 从默认 `kvm64` 改为 `host` 模型

## 改造前后对比

| 项目 | 改造前 | 改造后 |
|---|---|---|
| `Model name` | `Common KVM processor` | `Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz` |
| 指令集 | 仅基础 x86_64 | `aes` `avx2` `bmi2` `fma` `rdrand` `rdseed` 等全部继承 |
| vCPU 数量 | 8 / 26 / 30 / 32 | 不变 |

## 总体进度：7/10 完成

| VM | 节点 | 核数 | CPU 型号 | 状态 | 完成时间 |
|---|---|---|---|---|---|
| 101 | k8s-cluster-master-01 | 8 | Xeon E5-2673 v4 | Ready,SchedulingDisabled | 21:55 |
| 102 | k8s-cluster-master-02 | 8 | Xeon E5-2673 v4 | Ready,SchedulingDisabled | 21:59 |
| 103 | k8s-cluster-master-03 | 8 | Xeon E5-2673 v4 | Ready,SchedulingDisabled | 22:02 |
| 114 | k8s-compute-node-04 | 26 | Xeon E5-2673 v4 | Ready | 22:09 |
| 115 | k8s-compute-node-05 | 26 | Xeon E5-2673 v4 | Ready | 22:14 |
| 116 | k8s-compute-node-06 | 30 | Xeon E5-2673 v4 | Ready | 22:44 |
| 117 | k8s-compute-node-07 | 30 | Xeon E5-2673 v4 | Ready | 22:48 |
| 111 | k8s-storage-node-01 | 32 | Common KVM processor | **待改造** | — |
| 112 | k8s-storage-node-02 | 32 | Common KVM processor | **待改造** | — |
| 113 | k8s-storage-node-03 | 32 | Common KVM processor | **待改造** | — |

## 标准操作流程（每台）

```bash
# 1. 检查该节点负载
kubectl get pods -A -o wide --field-selector spec.nodeName=<node>

# 2. PVE 关机 → 改 CPU → 开机（一条命令）
qm shutdown <vmid> --timeout 180 && qm set <vmid> --cpu host && qm start <vmid>

# 3. 验证 CPU
ssh root@192.168.1.<ip> "lscpu | grep '^Model name'; grep -o 'avx2\|aes\|bmi2' /proc/cpuinfo | sort -u"

# 4. 等节点 Ready
kubectl get node <node> -w

# 5. 清理 Unknown Pod（见下方注意事项）
# 6. 等全部 Pod 恢复
kubectl get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded
```

## 关键发现与踩坑

### 1. 这个集群是全 systemd 管理的控制平面

不是 kubeadm 静态 Pod，而是 kubeasz 风格：

```
etcd.service                  loaded active running
kube-apiserver.service        loaded active running
kube-controller-manager.service
kube-scheduler.service
kube-proxy.service
kube-lb.service               (l4 nginx proxy for kube-apiservers)
```

- etcd 用 systemd 管理，数据在 `/var/lib/etcd`（453M，实际 db 92MB）
- 证书在 `/etc/kubernetes/ssl/`（**不是** kubeadm 的 `/etc/kubernetes/pki/etcd/`）
- `kube-lb` 只在 `127.0.0.1:6443` 做本地代理，**没有对外 VIP**

### 2. etcd 快照必须走正确端点

```bash
# 失败：TLS 握手 EOF
etcdctl --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/ssl/ca.pem \
  --cert=/etc/kubernetes/ssl/etcd.pem \
  --key=/etc/kubernetes/ssl/etcd-key.pem \
  snapshot save /root/etcd-backup/pre.db
# => transport: authentication handshake failed: EOF（卡死 3 分钟）

# 成功：用 http 本地端点（服务端 listen-client-urls 含 http://127.0.0.1:2379）
etcdctl --endpoints=http://127.0.0.1:2379 --command-timeout=90s \
  snapshot save /root/etcd-backup/pre.db
# => 92MB / 1 秒完成
```

带证书访问 **其他成员**（`https://192.168.1.10x:2379`）要加 `--dial-timeout=5s --command-timeout=10s`，否则默认超时太短会误报 unhealthy。

### 3. 没有 VIP，改哪台就得避开哪台

harbor 的 kubeconfig 原本指向 `192.168.1.101`。改 master-01 前先切到 `192.168.1.102`：

```bash
kubectl config set-cluster pve-devops-k8s --server=https://192.168.1.102:6443
```

否则关 master-01 时 kubectl 直接失联，看不到进度。**改每台之前要确认当前 server 不是即将关机的那台。**

### 4. master / compute 不承载 Longhorn 数据

所有 40 个副本都在 3 台 storage 节点上（12/15/13），master 和 compute 重启不影响存储副本。

但 compute 节点上跑着**使用 Longhorn RWO 卷的 StatefulSet**，重启时会发生「卷 detach → 其他节点 attach」，需 1~2 分钟自愈：

| 组件 | 类型 | 卷大小 | 原始节点 |
|---|---|---|---|
| `argocd-application-controller-0` | STS | — | compute-05 |
| `prometheus-kube-prometheus-stack-prometheus-0` | STS | 60Gi | compute-06 |
| `cloudops-cicd-postgres-0` | STS | 5Gi | compute-07 |

实测 `cloudops-cicd-postgres-0` 在 compute-07 重启后 **76 秒**自动迁移到 compute-05 并 `1/1 Running`，数据完好。

### 5. ⚠️ 清理 Unknown Pod 的坑（重要）

节点重启后，被 kubelet 遗弃的旧 Pod 会卡在 `Unknown` / `Terminating`。必须清理，否则 ReplicaSet 认为还有副本在跑，不会创建新的。

**错误做法（会误删运行中的 Pod）：**

```bash
# ❌ --no-headers 的列位不固定，$4 可能不是 STATUS！
kubectl get pods -A --no-headers | awk '$4=="Unknown"{print $1" "$2}'
```

实测这次用错误写法在 compute-05 上**误删了 23 个正在运行的 Pod**（含 `argocd-application-controller-0`、`istiod`、`cattle-cluster-agent` 等）。

**正确做法（jsonpath 精确取字段）：**

```bash
# ✅ 显式指定字段顺序，不受列宽影响
kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"|"}{.metadata.name}{"|"}{.status.phase}{"|"}{.spec.nodeName}{"\n"}{end}' \
  | awk -F'|' '$4=="k8s-compute-node-07" && $3=="Unknown"{print $1" "$2}'
```

然后逐条 `kubectl -n <ns> delete pod <name> --force --grace-period=0`。

### 6. ⚠️ 误删 Pod 后可能拉不到镜像（ghcr.io 不通）

误删的 Pod 会被重新调度到**任意节点**，而 `imagePullPolicy: IfNotPresent` + 集群**无法访问 ghcr.io** = 永久卡在 `ContainerCreating`。

现象：

```
Events:
  Normal  Pulling  20m  kubelet  spec.containers{frontend}: Pulling image "ghcr.io/open-telemetry/demo:3.1.0-frontend"
（之后无任何进展）
```

排查与修复：

```bash
# 1. 找哪个节点有该镜像（注意 crictl/ctr 不在 PATH）
CRI=/opt/kube/bin/crictl
CTR=/opt/kube/bin/containerd-bin/ctr
ssh root@192.168.1.11x "$CRI --runtime-endpoint unix:///run/containerd/containerd.sock images | grep <image>"

# 2. 从有镜像的节点导出
ssh root@192.168.1.115 "$CTR -n k8s.io images export /root/img.tar <repo>:<tag>"

# 3. 节点间无 SSH 互信，必须经 harbor(200) 中转
scp root@192.168.1.115:/root/img.tar /root/img-transfer/   # 拉到 harbor
scp /root/img-transfer/img.tar root@192.168.1.117:/root/   # 分发

# 4. 目标节点导入（--no-unpack 更快，4 秒完成）
ssh root@192.168.1.117 "$CTR -n k8s.io images import --no-unpack /root/img.tar"

# 5. 关键：kubelet 已卡住的拉取流程不会自动醒，必须删 Pod 重建
kubectl -n <ns> delete pod <pod> --grace-period=30
```

注意 `crictl` / `ctr` **都不在默认 PATH**：

| 工具 | 路径 |
|---|---|
| `crictl` | `/opt/kube/bin/crictl` |
| `ctr` | `/opt/kube/bin/containerd-bin/ctr` |
| containerd socket | `unix:///run/containerd/containerd.sock` |

### 7. `Thread(s) per core` 仍然是 1

改成 `cpu: host` 后，VM 内 `Thread(s) per core` 依然显示 1。这是 PVE 的正常行为——vCPU 默认映射为独立 core，不暴露物理 HT 配对关系。要暴露需要额外配 `-cpu host,topoext` 或 NUMA 拓扑，属于进阶调优，本次不做。

## 回滚方式

```bash
qm set <vmid> --delete cpu
```

配置备份在 PVE 主机 `/root/pve-backup/vm-<id>-20261230.conf`。
etcd 快照在 `192.168.1.102:/root/etcd-backup/pre-cpu-change.db`（88MB）。

## 验证结果（7 台改造后）

```
=== CPU 型号 ===
  192.168.1.101    Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz
  192.168.1.102    Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz
  192.168.1.103    Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz
  192.168.1.114    Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz  (26 核)
  192.168.1.115    Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz  (26 核)
  192.168.1.116    Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz  (30 核)
  192.168.1.117    Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz  (30 核)
  192.168.1.111    Common KVM processor  (待改造)
  192.168.1.112    Common KVM processor  (待改造)
  192.168.1.113    Common KVM processor  (待改造)

=== 指令集 ===
  7 台均为: aes avx2 bmi2

=== 节点 ===
  10 台全部 Ready

=== 异常 Pod ===
  0 个

=== Longhorn 卷 ===
  attached/healthy   8 个
  detached/unknown   8 个（detach 状态不评估健康度，属正常）
  副本 running 24 / stopped 16  对应 8 个 attached 卷 × 3 副本
  无 degraded 卷，无副本重建
```

## 后续计划：3 台 storage（高危）

storage 节点承载全部 Longhorn 副本，**必须逐台改 + 每台之间确认卷健康**。

```bash
# 改每台前
kubectl -n longhorn-system get volumes.longhorn.io \
  -o jsonpath='{range .items[*]}{.status.robustness}{"\n"}{end}' | sort | uniq -c
# 期望：全部 healthy（detached 的可以是 unknown）

# 关一台前先确认副本还能凑够 quorum（单卷 3 副本，关 1 台仍可用）
# 改完开机后等 Longhorn 副本 rebuild 完成（robustness 回到 healthy）再动下一台
# 每台间隔 ≥ 180s，不要连续快速操作

qm shutdown 111 --timeout 240 && qm set 111 --cpu host && qm start 111
# 等待 Node Ready + 所有卷 healthy（可能要几分钟重建）
qm shutdown 112 --timeout 240 && qm set 112 --cpu host && qm start 112
# 同样验证
qm shutdown 113 --timeout 240 && qm set 113 --cpu host && qm start 113
```

风险点：
- 若某卷恰好只有 2 个健康副本（degraded），关机可能触发只读
- Longhorn 副本 rebuild 期间 IO 压力大，避免同时改两台
- 建议在**业务低峰期**做，且先手动触发一次 Longhorn 快照备份