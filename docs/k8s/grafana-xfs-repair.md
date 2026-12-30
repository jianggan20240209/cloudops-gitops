# 修复记录：Grafana 卷 XFS 损坏（Structure needs cleaning）

- 日期：2026-12-30
- 环境：lab K8s 集群，`monitoring` 命名空间
- 受影响对象：`kube-prometheus-stack-grafana`（PVC `pvc-ad939f42-1578-437b-b476-24e1036c8487`，20Gi，Longhorn RWO）
- 现象：Pod 卡在 `Init:0/1`，反复 `FailedMount`

## 一、故障现象

```
Warning  FailedMount  MountVolume.MountDevice failed for volume
"pvc-ad939f42-1578-437b-b476-24e1036c8487" : rpc error: code = Internal
desc = mount failed: exit status 32
Mounting command: mount
Mounting arguments: -t xfs -o nouuid,defaults /dev/longhorn/pvc-ad939f42-... /data/kubelet/...
Output: mount system call failed: Structure needs cleaning.
```

关键判断：**Longhorn 卷本身健康**（3 副本全部 running，`robustness=healthy`），损坏在卷内的 XFS 文件系统，不是存储层问题。

## 二、根因

`xfs_repair -n` 检查输出：

```
Phase 7 - verify link counts...
Maximum metadata LSN (24:45544) is ahead of log (21:54567).
Would format log to cycle 27.
```

同时尝试正常挂载时内核报：

```
XFS (sdd): Corruption detected. Unmount and run xfs_repair
XFS (sdd): failed to locate log tail
XFS (sdd): log mount/recovery failed: error -117
```

结论：**XFS 日志尾部（log tail）损坏，无法重放**，文件系统被打上 `needsrepair` 标志，任何挂载都被拒绝。典型成因是节点崩溃 / 非正常掉电 / 强制 detach 导致日志写了一半。

## 三、关键难点：detach 状态下设备节点消失

卷被 K8s 卸载后会进入 `detached`，此时 `/dev/longhorn/<pvc>` **不存在**，无法直接 `xfs_repair`：

```
/dev/longhorn/pvc-ad939f42-...: No such file or directory
fatal error -- couldn't initialize XFS library
```

### 解决：用 Longhorn REST API 手动 attach

Longhorn 卷的 `frontend = blockdev`，可以绕过 K8s 直接 attach 到指定节点：

```bash
LH=http://longhorn-backend.longhorn-system:9500
PVC=pvc-ad939f42-1578-437b-b476-24e1036c8487

# 在集群内起一个临时 curl Pod 调 API
kubectl -n longhorn-system run lh-attach --rm -i --restart=Never \
  --image=curlimages/curl:latest -- \
  curl -s -X POST "$LH/v1/volumes/$PVC?action=attach" \
  -H "Content-Type: application/json" \
  -d '{"hostId":"k8s-storage-node-01","attachedBy":"manual-xfs-repair"}'
```

attach 成功后 `/dev/longhorn/<pvc>` 出现在目标节点，且**未被挂载**，正是修复所需状态。

## 四、修复步骤（实际执行）

### 0. 前置：备份数据

先用 `norecovery,ro` 只读挂载（这一步能成功，证明**数据结构完好、数据没丢**）：

```bash
mount -t xfs -o nouuid,norecovery,ro /dev/longhorn/$PVC /mnt/xfs-repair-tmp
# exit=0，挂载成功
```

然后把数据备份到宿主机本地：

```bash
mkdir -p /root/grafana-data-backup-20261230
cp -a /mnt/xfs-repair-tmp/grafana.db* /root/grafana-data-backup-20261230/
cp -a /mnt/xfs-repair-tmp/plugins  /root/grafana-data-backup-20261230/
md5sum /mnt/xfs-repair-tmp/grafana.db /root/grafana-data-backup-20261230/grafana.db
# 两个 md5 一致
```

数据清单（修复前）：

```
grafana.db          3.8M   Dec 28 22:37
grafana.db.corrupt  4.2M   Dec 22 23:27   <- 之前已有人备份过一次损坏的 db
plugins/            278M
总占用 287M / 20G
```

### 1. 卸载后执行 `xfs_repair -L`

```bash
umount /mnt/xfs-repair-tmp
xfs_repair -L /dev/longhorn/$PVC
```

`-L` 的含义是**清空（destroy）日志**。这是官方在“无法挂载”时给出的次优方案，会丢弃未落盘的元数据变更。

实际输出关键行：

```
destroyed because the -L option was used.
clearing needsrepair flag and regenerating metadata    <- 关键：清除 needsrepair 标志
Phase 5 - rebuild AG headers and trees...
Phase 7 - verify and correct link counts...
Maximum metadata LSN (24:45544) is ahead of log (1:8).
Format log to cycle 27.
done
```

### 2. 验证

```bash
# 只读校验
xfs_repair -n /dev/longhorn/$PVC     # 无报错

# 可写挂载
mount -t xfs -o nouuid /dev/longhorn/$PVC /mnt/xfs-repair-tmp   # exit=0

# 数据比对
md5sum /mnt/xfs-repair-tmp/grafana.db /root/grafana-data-backup-20261230/grafana.db   # 一致
ls -la /mnt/xfs-repair-tmp/          # grafana.db / plugins 都在

# 写测试
touch /mnt/xfs-repair-tmp/.write-test && rm -f /mnt/xfs-repair-tmp/.write-test
```

### 3. 交还 K8s

```bash
umount /mnt/xfs-repair-tmp
curl -s -X POST "$LH/v1/volumes/$PVC?action=detach"
kubectl -n longhorn-system get lhv $PVC -o jsonpath='{.status.state}'   # detached

kubectl -n monitoring scale deploy kube-prometheus-stack-grafana --replicas=1
```

## 五、修复结果

```
NAME                                              READY   STATUS    RESTARTS
kube-prometheus-stack-grafana-f5cf966c-cl8qf      3/3     Running   0
```

服务健康检查：

```json
{"database":"ok","version":"13.0.2","commit":"3fcdbc5a"}
```

三个容器 `grafana` / `grafana-sc-dashboard` / `grafana-sc-datasources` 全部 `ready=true`，`restarts=0`。集群内**已无任何非 Running 的 Pod**。

## 六、回滚方案

若修复失败需要回滚，有两个回滚点：

1. **数据备份**：`/root/grafana-data-backup-20261230/`（在 `k8s-storage-node-01` 上，含 md5 校验）
2. **Longhorn 快照**：`daily-sn-55486db5-6c59-4797-964a-4225c964d1ca`（12-30 12:45，修复前 13 分钟自动生成，`readyToUse=true`）

回滚方式：删除现有 PVC → 从快照恢复卷 → 重建 PVC。

## 七、经验教训

### 1. Longhorn 卷健康 ≠ 文件系统健康

`kubectl get lhv` 显示 `healthy` 只代表**副本层数据一致**，拦不住卷内文件系统损坏。判断要看 Pod 的 `FailedMount` 事件和 kubelet 报错。

### 2. detach 后设备节点消失是正常行为

`/dev/longhorn/<pvc>` 只在 attached 状态存在。要离线修文件系统，必须先用 Longhorn API 手动 attach，不能指望卷 detach 后还能操作设备。

### 3. 先只读挂载探路再动刀

`mount -o norecovery,ro` 能成功 ⇒ 元数据树完整，只有日志损坏 ⇒ 修复安全、数据可保。
如果只读都挂不上，就得考虑从快照恢复了。

### 4. `-L` 会丢未落盘改动

`xfs_repair -L` 清空日志，理论上会丢失最后一次未 sync 的写入。本次 Grafana 是配置型应用，`grafana.db` md5 前后一致，无影响。但对数据库类应用（MySQL/PG）要更谨慎，优先考虑从快照恢复而不是 `-L`。

### 5. 该故障的告警覆盖

本次故障正是 `volume-mount-rules.yaml` 中 `CloudOpsPodStuckContainerCreating` / `CloudOpsVolumeStatsMissing` 想覆盖的场景，说明告警规则设计方向正确，但**当时没有触发**，需要排查 Alertmanager 是否收到规则、是否有抑制规则挡住了。

## 八、待跟进

- [ ] 排查为什么 `volume-mount-rules.yaml` 里针对 `FailedMount` 的告警没有触发
- [ ] 清理 `/root/grafana-data-backup-20261230/`（确认稳定运行 1 周后）
- [ ] 评估是否给 Grafana 加定期 `db` 导出备份（现在只有 Longhorn 快照，救不了文件系统级损坏）
- [ ] 排查 8 个 `detached/unknown` 的孤儿 Longhorn 卷来源
