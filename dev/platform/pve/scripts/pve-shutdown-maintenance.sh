#!/usr/bin/env bash
#
# PVE 关机维护脚本
#   1. 按 compute -> storage -> master 顺序优雅关闭 10 台 K8s 虚拟机
#   2. 全部 stopped 后，把 3 台 storage (111/112/113) 的 CPU 改为 host 模型
#   3. 校验配置后，关机物理机
#
# 用法：
#   bash /root/pve-shutdown-maintenance.sh                 # 完整流程（最后交互确认）
#   bash /root/pve-shutdown-maintenance.sh --yes           # 一键无人值守，一步关到底
#   bash /root/pve-shutdown-maintenance.sh --no-poweroff   # 只关 VM + 改 CPU，不关物理机
#   bash /root/pve-shutdown-maintenance.sh --dry-run       # 只打印要做什么，不动任何东西
#
# 回滚：qm set <vmid> --delete cpu
# 配置备份：/root/pve-backup/vm-<id>-<日期>-before-storage-cpu.conf

set -uo pipefail

# ==================== 配置 ====================
COMPUTE_VMS="114 115 116 117"
STORAGE_VMS="111 112 113"
MASTER_VMS="103 102 101"          # 关机顺序：倒序，让 etcd/apiserver 活到最后一刻
CPU_TARGET_VMS="111 112 113"      # 要改成 cpu: host 的
ALL_VMS="101 102 103 111 112 113 114 115 116 117"

TIMEOUT_COMPUTE=180
TIMEOUT_STORAGE=240
TIMEOUT_MASTER=180

BACKUP_DIR=/root/pve-backup
TS=$(date +%Y%m%d-%H%M%S)
LOG="/root/maintenance-${TS}.log"

MODE=full
ASSUME_YES=0
for arg in "$@"; do
  case "$arg" in
    --dry-run)     MODE=dryrun ;;
    --no-poweroff) MODE=nopower ;;
    # 一键无人值守：跳过最后那道 "输入 yes" 交互确认。
    # 不加此参数时仍保留交互，避免误触发整机断电。
    -y|--yes)      ASSUME_YES=1 ;;
    "")            MODE=full ;;
    *) echo "未知参数: $arg"; echo "可用参数: --yes | --no-poweroff | --dry-run"; exit 1 ;;
  esac
done

# ==================== 工具函数 ====================
log() { echo "[$(date '+%H:%M:%S')] $*" | tee -a "$LOG"; }
hr()  { log "----------------------------------------------------------------"; }

vm_name() { qm config "$1" 2>/dev/null | awk -F': ' '/^name:/{print $2}'; }
vm_state() { qm status "$1" 2>/dev/null | awk '{print $2}'; }

wait_stopped() {   # $1=id  $2=最多等多少秒
  local id=$1 limit=$2 waited=0
  while [ $waited -lt "$limit" ]; do
    [ "$(vm_state "$id")" = "stopped" ] && return 0
    sleep 5; waited=$((waited+5))
  done
  return 1
}

stop_vm() {        # $1=id  $2=graceful timeout
  local id=$1 tmo=$2 name
  name=$(vm_name "$id")

  if [ "$(vm_state "$id")" = "stopped" ]; then
    log "  VM $id ($name) 已是 stopped，跳过"
    return 0
  fi

  if [ "$MODE" = "dryrun" ]; then
    log "  [dry-run] 会执行: qm shutdown $id --timeout $tmo"
    return 0
  fi

  log "  关闭 VM $id ($name) ..."
  qm shutdown "$id" --timeout "$tmo" >/dev/null 2>&1

  if wait_stopped "$id" $((tmo + 30)); then
    log "  VM $id 已正常关闭"
    return 0
  fi

  log "  !! VM $id 未在 $((tmo+30))s 内关闭，改用强制停止"
  qm stop "$id" >/dev/null 2>&1
  if wait_stopped "$id" 60; then
    log "  VM $id 已强制停止（下次开机建议 fsck 检查）"
    return 0
  fi

  log "  !!【严重】VM $id 强制停止失败，请人工介入"
  return 1
}

# ==================== 前置检查 ====================
echo
echo "############################################################"
echo "#           PVE 关机维护脚本  (mode=$MODE)"
echo "############################################################"
echo

[ "$(id -u)" -eq 0 ] || { echo "请用 root 执行"; exit 1; }

log "日志文件: $LOG"
hr

log "=== 阶段 0：前置检查 ==="
if ! command -v qm >/dev/null 2>&1; then
  log "!! 找不到 qm 命令，确认这台是不是 PVE 主机"; exit 1
fi

missing=""
for id in $ALL_VMS; do
  qm config "$id" >/dev/null 2>&1 || missing="$missing $id"
done
if [ -n "$missing" ]; then
  log "!! 以下 VM 不存在:$missing"; exit 1
fi
log "  10 台 VM 全部存在"

log "  当前状态："
for id in $ALL_VMS; do
  printf "    VM %-4s %-24s %s\n" "$id" "$(vm_name "$id")" "$(vm_state "$id")" | tee -a "$LOG"
done

running=$(for id in $ALL_VMS; do vm_state "$id"; done | grep -c running || true)
log "  当前 running 数量: $running"

hr
log "=== 阶段 1：备份 3 台 storage 配置 ==="
if [ "$MODE" = "dryrun" ]; then
  log "  [dry-run] 会备份到 $BACKUP_DIR"
else
  mkdir -p "$BACKUP_DIR"
  for id in $CPU_TARGET_VMS; do
    cp "/etc/pve/qemu-server/${id}.conf" "${BACKUP_DIR}/vm-${id}-${TS}-before-storage-cpu.conf" 2>/dev/null \
      && log "  VM $id -> ${BACKUP_DIR}/vm-${id}-${TS}-before-storage-cpu.conf" \
      || log "  !! VM $id 配置备份失败"
  done
fi

# ==================== 阶段 2：关机 ====================
hr
log "=== 阶段 2：关闭虚拟机（compute -> storage -> master）==="

log "--- 2.1 关闭 compute 组 ($COMPUTE_VMS) ---"
for id in $COMPUTE_VMS; do stop_vm "$id" "$TIMEOUT_COMPUTE" || exit 1; done
log "  compute 组已全部停止"

log "--- 2.2 关闭 storage 组 ($STORAGE_VMS) ---"
for id in $STORAGE_VMS; do stop_vm "$id" "$TIMEOUT_STORAGE" || exit 1; done
log "  storage 组已全部停止"

log "--- 2.3 关闭 master 组 ($MASTER_VMS) ---"
for id in $MASTER_VMS; do stop_vm "$id" "$TIMEOUT_MASTER" || exit 1; done
log "  master 组已全部停止"

# ==================== 阶段 3：安全闸门 ====================
hr
log "=== 阶段 3：安全闸门 —— 确认全部 stopped ==="
if [ "$MODE" = "dryrun" ]; then
  log "  [dry-run] 跳过闸门检查"
else
  still=0
  for id in $ALL_VMS; do
    st=$(vm_state "$id")
    printf "    VM %-4s %-24s %s\n" "$id" "$(vm_name "$id")" "$st" | tee -a "$LOG"
    [ "$st" != "stopped" ] && still=$((still+1))
  done
  if [ "$still" -ne 0 ]; then
    log "!!【中止】还有 $still 台虚拟机不是 stopped 状态"
    log "!!  请先人工处理上面列出的虚拟机，再重新运行本脚本"
    exit 1
  fi
  log "  闸门通过：10 台全部 stopped"
fi

# ==================== 阶段 4：改 CPU ====================
hr
log "=== 阶段 4：把 3 台 storage 的 CPU 改为 host 模型 ==="
for id in $CPU_TARGET_VMS; do
  if [ "$MODE" = "dryrun" ]; then
    log "  [dry-run] 会执行: qm set $id --cpu host"
    continue
  fi

  before=$(qm config "$id" | awk -F': ' '/^cpu:/{print $2}')
  before=${before:-"(未设置 = 默认 kvm64)"}

  if qm set "$id" --cpu host >/dev/null 2>&1; then
    after=$(qm config "$id" | awk -F': ' '/^cpu:/{print $2}')
    log "  VM $id ($(vm_name "$id")): $before -> $after"
  else
    log "  !!【严重】VM $id 修改 CPU 失败"
    log "  !!  回滚: qm set $id --delete cpu"
    exit 1
  fi
done

# ==================== 阶段 5：最终校验 ====================
hr
log "=== 阶段 5：最终配置校验 ==="
log "  VM     节点名                     CPU           cores  内存  onboot  startup"
for id in $ALL_VMS; do
  cfg=$(qm config "$id" 2>/dev/null)
  cpu=$(echo "$cfg"    | awk -F': ' '/^cpu:/{print $2}')
  cores=$(echo "$cfg"  | awk -F': ' '/^cores:/{print $2}')
  mem=$(echo "$cfg"    | awk -F': ' '/^memory:/{print $2}')
  ob=$(echo "$cfg"     | awk -F': ' '/^onboot:/{print $2}')
  su=$(echo "$cfg"     | awk -F': ' '/^startup:/{print $2}')
  printf "  %-6s %-24s %-13s %-7s %-5s %-7s %s\n" \
    "$id" "$(vm_name "$id")" "${cpu:-kvm64默认}" "${cores:-?}" "${mem:-?}" "${ob:-0}" "${su:-无}" | tee -a "$LOG"
done

echo
n_host=$(for id in $ALL_VMS; do qm config "$id" | awk -F': ' '/^cpu:/{print $2}'; done | grep -c '^host$' || true)
log "  >>> cpu=host 的虚拟机数量: $n_host / 10"

# ==================== 阶段 6：关机物理机 ====================
hr
if [ "$MODE" = "dryrun" ]; then
  log "=== 阶段 6：[dry-run] 到此为止，未做任何修改 ==="
  exit 0
fi

if [ "$MODE" = "nopower" ]; then
  log "=== 阶段 6：已指定 --no-poweroff，不关闭物理机 ==="
  log "手动关机命令: poweroff"
  exit 0
fi

log "=== 阶段 6：关机物理机 ==="
echo
echo "即将关机物理机。下次开机顺序（已配置好）:"
echo "  order=1  master  101 102 103"
echo "  order=2  storage 111 112 113"
echo "  order=3  compute 114 115 116 117"
echo
# 交互确认：仅在未指定 --yes 时询问。
# 传入 --yes 时直接跳过，实现"一条命令按顺序关到底"。
if [ "$ASSUME_YES" -eq 1 ]; then
  log "已指定 --yes，跳过交互确认，直接关机"
elif [ ! -t 0 ]; then
  # 非交互环境（cron / ssh 无 -t / 管道）下 read 会立即拿到 EOF，
  # 那样会静默取消关机、留下"VM 已停但物理机没关"的半完成状态。
  # 这里改成直接中止并提示，避免误判为已完成。
  log "!!【中止】检测到非交互环境，但未指定 --yes"
  log "!!  虚拟机已停止、CPU 已改好，物理机未关机"
  log "!!  无人值守执行请显式加 --yes："
  log "!!    bash $0 --yes"
  log "!!  或手动关机：poweroff"
  exit 1
else
  read -r -p "确认关机？输入 yes 继续: " ans
  if [ "$ans" != "yes" ]; then
    log "已取消关机。虚拟机已停止，CPU 已改好。手动关机请执行: poweroff"
    exit 0
  fi
fi

log "执行 poweroff ..."
sync
poweroff