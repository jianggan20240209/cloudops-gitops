# PVE CPU 直通改造进度

- 日期：2026-12-30 21:40 ~ 22:05
- 环境：PVE 9.2.3（`192.168.1.100`），物理 CPU `Intel Xeon E5-2673 v4`，80 逻辑核
- 目标：把 10 台 K8s VM 的 CPU 从默认 `kvm64` 改为 `host` 模型

## 改造前后对比

| 项目 | 改造前 | 改造后 |
|---|---|---|
| `Model name` | `Common KVM processor` | `Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz` |
| 指令集 | 仅基础 x86_64 | `aes` `avx2` `bmi2` `fma` `rdrand` `rdseed` 等全部继承 |
| vCPU 数量 | 8 / 26 / 30 / 32 | 不变 |

## 已完成（3 台 master）

| VM | 节点 | 状态 | CPU 型号 | 验证时间 |
|---|---|---|---|---|
| 101 | k8s-cluster-master-01 | Ready,SchedulingDisabled | Xeon E5-2673 v4 | 21:55 |
| 102 | k8s-cluster-master-02 | Ready,SchedulingDisabled | Xeon E5-2673 v4 | 21:59 |
| 103 | k8s-cluster-master-03 | Ready,SchedulingDisabled | Xeon E5-2673 v4 | 22:02 |

## 待改造（7 台 worker）

| VM | 节点 | 核数 | 风险等级 |
|---|---|---|---|
| 114 | k8s-compute-node-04 | 26 | 低 |
| 115 | k8s-compute-node-05 | 26 | 低 |
| 116 | k8s-compute-node-06 | 30 | 低 |
| 117 | k8s-compute-node-07 | 30 | 低 |
| 111 | k8s-storage-node-01 | 32 | **高（Longhorn 副本）** |
| 112 | k8s-storage-node-02 | 32 | **高（Longhorn 副本）** |
| 113 | k8s-storage-node-03 | 32 | **高（Longhorn 副本）** |

## 验证结果（master 改造后）

```
=== CPU 型号 ===
  192.168.1.101    Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz
  192.168.1.102    Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz
  192.168.1.103    Intel(R) Xeon(R) CPU E5-2673 v4 @ 2.30GHz

=== 指令集 ===
  三台均为: aes avx2 bmi2

=== 节点 ===
  10 台全部 Ready
=== 异常 Pod ===
  0 个
=== apiserver ===
  [+]ping ok  [+]log ok  [+]etcd ok
=== etcd 三成员 ===
  全部 healthy，响应 11~14ms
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

### 4. master 不承载 Longhorn 数据

所有 40 个副本都在 3 台 storage 节点上（12/15/13），master 重启不影响存储。这让 master 改造风险降到最低。

### 5. `Thread(s) per core` 仍然是 1

改成 `cpu: host` 后，VM 内 `Thread(s) per core` 依然显示 1。这是 PVE 的正常行为——vCPU 默认映射为独立 core，不暴露物理 HT 配对关系。要暴露需要额外配 `-cpu host,topoext` 或 NUMA 拓扑，属于进阶调优，本次不做。

## 回滚方式

```bash
qm set <vmid> --delete cpu
```

配置备份在 PVE 主机 `/root/pve-backup/vm-<id>-20261230.conf`。
etcd 快照在 `192.168.1.102:/root/etcd-backup/pre-cpu-change.db`（88MB）。

## 后续计划

1. 先改 4 台 compute（114/115/116/117），风险低，每台间隔 90s
2. 最后改 3 台 storage（111/112/113），**每台之间必须确认 Longhorn 卷全部 healthy**，间隔 180s+
3. 全部完成后统一验证 `lscpu` + 节点 Ready + Longhorn + 业务 Pod
