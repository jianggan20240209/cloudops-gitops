# CPU 直通（host 模型）改造方案

- 日期：2026-12-30
- 环境：Dell T430 / PVE 9.2.3（`192.168.1.100`，`jiang-server`）
- 物理 CPU：**Intel Xeon E5-2673 v4 @ 2.30GHz**，2 socket × 20 core × 2 HT = **80 逻辑 CPU**
- 内存：251 GB
- 当前问题：10 台 K8s VM 的 `cpu:` 全部未设置，PVE 回落到默认 `kvm64`，VM 内看到的是 `Common KVM processor`

## 一、现状：为什么现在不是直通

从每个节点内 `lscpu` 看到的都是：

```
Model name:  Common KVM processor
Thread(s) per core: 1
```

`Common KVM processor` 是 QEMU `kvm64` / `qemu64` 通用 CPU 模型的标识。它只暴露最基础的 x86_64 指令集，**不包含**：

- AVX / AVX2 / AVX-512（E5-2673 v4 支持 AVX2）
- BMI1 / BMI2
- AES-NI（影响 TLS / 加密性能）
- RDRAND / RDSEED
- 正确的 NUMA 拓扑与超线程（所以 `Thread(s) per core` 显示 1）

`qm config` 里 10 台 VM **全部没有 `cpu:` 这一行**：

```
--- VM 101 (k8s-cluster-master-01) ---
  cpu: (未设置)
  cores: 8
```

未设置时 PVE 使用默认 `kvm64`。

## 二、三种改法对比

| 方式 | 配置 | 效果 | 风险 |
|---|---|---|---|
| **A. host 模型（推荐）** | `cpu: host` | VM 看到与物理机完全一致的 CPU 型号和全部指令集，超线程拓扑正确 | 低。VM 只能在同代/兼容 CPU 间迁移；本集群单机无需迁移 |
| **B. host + 直通标志** | `cpu: host,flags=+aes;+avx2` | 在 A 基础上显式开启特性，或屏蔽某些特性 | 低，配置更啰嗦 |
| **C. 物理核绑定（真正的“直通”）** | `cpu: host` + `affinity: 0-7` | 把 vCPU 固定到特定物理核，避免宿主调度抖动，延迟最稳定 | 中。分配不当会造成跨 NUMA 访存，性能反而下降 |

对学习型 K8s 集群，**选 A 就够**。除非要做 DPDK、实时音视频、高频交易这类对抖动敏感的场景，否则不需要 C。

## 三、改造步骤（方式 A）

### 0. 前置检查

```bash
# 在 PVE 主机确认 CPU 支持
lscpu | grep -E "Model name|Flags" | head -2
grep -o 'avx2\|aes\|bmi2' /proc/cpuinfo | sort -u
```

### 1. 备份现有配置（必须）

```bash
mkdir -p /root/pve-backup
for id in 101 102 103 111 112 113 114 115 116 117; do
  qm config $id > /root/pve-backup/vm-$id-$(date +%Y%m%d).conf
done
ls -l /root/pve-backup/
```

### 2. 逐台关机 → 改配置 → 开机

**注意：`cpu:` 参数在 VM 运行中无法热改，必须关机。** 这是本方案唯一的高风险环节，必须逐台做，保证 K8s 集群始终有多数节点在线。

```bash
# 以 master-01 (101) 为例
qm shutdown 101 --timeout 120
# 确认已停止
qm status 101

# 改 CPU 模型为 host
qm set 101 --cpu host

# 开机
qm start 101
```

批量脚本（**逐台串行，每台之间等 K8s 节点 Ready 再做下一台**）：

```bash
#!/bin/bash
set -e
PVE=root@192.168.1.100
for id in 101 102 103 111 112 113 114 115 116 117; do
  echo "===== VM $id ====="
  ssh $PVE "qm shutdown $id --timeout 180 && qm set $id --cpu host && qm start $id"
  echo "等待 60s 让节点恢复..."
  sleep 60
done
```

> ⚠️ 关机前先 `kubectl drain` 是不必要的——单节点重启期间其他节点会接管。但**存储节点（111/112/113）跑着 Longhorn 副本**，重启会触发重建，务必一台一台来，且确认 `kubectl -n longhorn-system get lhv` 全部 `healthy` 后再做下一台。

### 3. 验证

```bash
# VM 内验证（通过 harbor）
for ip in 192.168.1.101 192.168.1.111 192.168.1.114 192.168.1.116; do
  echo -n "$ip: "
  ssh root@$ip "lscpu | grep 'Model name' | sed 's/.*: *//'"
done
```

改造后应输出：

```
192.168.1.101: Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz
192.168.1.111: Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz
...
```

同时 `Thread(s) per core` 应变成 **2**，`CPU(s)` 数量不变（虚拟核数不变，变的是能力）。

### 4. 如果出问题，回滚

```bash
# 恢复备份配置
ssh root@192.168.1.100 "qm shutdown 101 --timeout 120"
ssh root@192.168.1.100 "cp /root/pve-backup/vm-101-YYYYMMDD.conf /etc/pve/qemu-server/101.conf"
ssh root@192.168.1.100 "qm start 101"
```

或者只把 `--cpu` 删掉：

```bash
qm set 101 --delete cpu
```

## 四、重要提醒

### 1. 为什么 VM 核数加起来是 232 核，超过物理 80 核

| VM | 核数 |
|---|---|
| master-01/02/03 | 8 × 3 = 24 |
| storage-node-01/02/03 | 32 × 3 = 96 |
| compute-node-04/05 | 26 × 2 = 52 |
| compute-node-06/07 | 30 × 2 = 60 |
| **合计** | **232** |

这是 **vCPU 超分（overcommit）2.9 倍**。PVE 当前 load average 约 9.4，说明实际压力不大，超分暂时没有造成问题。但要注意：

- 改成 `host` 模型后，VM 会看到**真实的超线程拓扑**，K8s 的 CPU manager 计算会更准确
- 如果以后开启 CPU 静态绑核（方式 C），232 个 vCPU 无法全部绑定到 80 个物理核，必须重新规划核数

### 2. 不要用 `cpu: max`

`cpu: max` 会把所有物理机支持的 CPU 特性都暴露给 VM，看似最全，但会导致**无法迁移到任何其他节点**，兼容性最差。用 `host` 即可。

### 3. 单 socket 更省要留意

现在 VM 都是单 socket（`sockets` 未设置，默认 1）。改成 `host` 后建议保持单 socket，让 K8s 看到的拓扑简单。如果 VM 核数超过 20（比如 storage-node 的 32 核），单 socket 会跨 NUMA 节点，此时可以考虑显式设置 `numa` 参数来对齐物理 NUMA，但这属于性能调优，不是必须。

## 五、执行顺序建议

1. **先修 Grafana 的 XFS**（今晚可做，风险低）
2. **再改 CPU 模型**（需要 10 次关机，建议留出 1.5~2 小时）
3. 改完后复验 `lscpu`、K8s 节点 Ready、Longhorn 卷健康、Grafana 恢复

CPU 改造本身不影响业务可用性（滚动进行），但**存储节点重启会影响 Longhorn 副本重建**，是唯一需要盯紧的地方。
