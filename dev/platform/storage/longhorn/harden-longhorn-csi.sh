#!/usr/bin/env bash
# longhorn-csi-plugin 冷启动加固：用 hostAliases 绕开冷启动期的 DNS 依赖
#
# ======================= 根因（实测日志，非推测）=======================
# 集群重启后长 horn 相关 Pod 重启次数异常（csi-plugin / registrar 各 70 次），
# 但 `kubectl get pods` 全部显示 Running，看不出问题。
#
# csi-plugin 主容器的崩溃日志：
#   level=warning msg="Failed to initialize Longhorn API client
#     Get \"http://longhorn-backend:9500/v1\":
#     dial tcp: lookup longhorn-backend on 169.254.20.10:53: no such host. Retrying"
#   ... （每秒重试一次，持续 18 秒）
#   level=fatal msg="Error starting CSI manager: Failed to initialize Longhorn API client"
#
# 完整故障链：
#   节点重启
#     → NodeLocal DNSCache（169.254.20.10）尚未就绪
#     → csi-plugin 解析 longhorn-backend 失败
#     → 硬编码重试 18 秒后 fatal 退出（无参数可调，`csi` 子命令只有 4 个 flag）
#     → /csi/csi.sock 从未被创建
#     → node-driver-registrar 连不上 socket，30 秒后 exit 1（上游硬编码，--timeout 实测无效）
#     → 两级崩溃循环，直到 DNS 就绪
#
# 为什么 Pod 显示 Running：崩溃循环只发生在重启后的 3~6 分钟内，
# 之后 DNS 就绪、一切正常，但 restartCount 已经被永久累加上去了。
#
# ======================= 为什么用 hostAliases =======================
# hostAliases 由 kubelet 在启动容器前写入容器内 /etc/hosts，
# **完全不经过 DNS**，因此不受 NodeLocal DNSCache 未就绪的影响。
#
# 实测验证（把 dnsConfig 指向黑洞地址 192.0.2.1 模拟 DNS 全坏）：
#   /etc/hosts: 10.68.234.55  longhorn-backend
#   curl http://longhorn-backend:9500/v1 → http=200
#   → 证明 hosts 优先于 DNS，且 DNS 全坏也不影响
#
# ======================= 已逐一实测排除的方案 =======================
# | 方案 | 实测结果 |
# |---|---|
# | 调大 registrar 的 --timeout | **无效**，两次运行都是 30s 后 context deadline exceeded |
# | 给 registrar 加 startupProbe | 拦不住 exit，probe 只在容器跑起来后生效 |
# | initContainer 等 /csi/csi.sock 文件存在 | **死锁**：kubelet 重建 Pod 时清空 socket-dir，socket 只能由主容器创建 |
# | initContainer 非 root 检查 socket | **卡死**：/data/kubelet/plugins 父目录 0750，非 root 连 stat 都失败 |
# | 调 longhorn-manager csi 的重试参数 | 无此参数，`csi` 子命令只有 endpoint/drivername/nodeid/manager-url |
# | 改 Longhorn Setting | 无 CSI sidecar 超时/重试相关项 |
#
# ======================= 关于 ClusterIP 的维护性 =======================
# hostAliases 需要具体 IP，所以脚本在 apply 时**从集群实时读取**
# longhorn-backend 的 ClusterIP，而不是写死。重装集群后重跑一次即可。
# ClusterIP 在 Service 生命周期内固定（本集群 194 天未变）。
#
# 脚本还会校验：若 Service 类型不是 ClusterIP（例如改成 LoadBalancer/NodePort），
# 会拒绝施加并提示，避免写入错误 IP。
#
# 用法：
#   ./harden-longhorn-csi.sh status    # 只读体检
#   ./harden-longhorn-csi.sh apply     # 施加 hostAliases（幂等）
#   ./harden-longhorn-csi.sh verify    # 施加后核对
#   ./harden-longhorn-csi.sh rollback  # 撤销
set -uo pipefail

NS=longhorn-system
DS=longhorn-csi-plugin
SVC=longhorn-backend
BACKUP_DIR=/root/code/backup

# longhorn-manager 冷启动同样因 DNS 不可用而 fatal（实测日志）：
#   dial tcp: lookup longhorn-admission-webhook.longhorn-system.svc on 169.254.20.10:53: no such host
#   level=fatal msg="Error starting webhooks: admission webhook service is not accessible
#                    on cluster after 2m0s sec"
# 所以它也需要同样的 hostAliases 治疗，只是目标 Service 多一个。
DS_MANAGER=longhorn-manager
MANAGER_HOSTS="longhorn-backend longhorn-admission-webhook"

say() { printf '\n== %s ==\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# 读取指定 Service 的 ClusterIP，并做类型校验
# 用法: svc_ip <name>
svc_ip() {
  local name=$1 ip type
  ip=$(kubectl -n "$NS" get svc "$name" -o jsonpath='{.spec.clusterIP}' 2>/dev/null)
  type=$(kubectl -n "$NS" get svc "$name" -o jsonpath='{.spec.type}' 2>/dev/null)
  [[ -n "$ip" ]] || die "读不到 $NS/$name 的 clusterIP"
  if [[ "$type" != "ClusterIP" ]]; then
    die "Service $name 类型是 $type，不是 ClusterIP。hostAliases 需要固定 IP，请人工确认后再施加。"
  fi
  if [[ "$ip" == "None" ]]; then
    die "Service $name 是 headless（clusterIP=None），不适合用 hostAliases。"
  fi
  echo "$ip"
}

# 读取 longhorn-backend 的 ClusterIP（保持向后兼容的旧函数名）
get_backend_ip() { svc_ip "$SVC"; }

# 生成 hostAliases JSON 数组，供 python 脚本与校验共用
# 输出形如: [{"ip":"...","hostnames":["longhorn-backend"]}, ...]
build_hostaliases() {
  local out="" name ip
  for name in $MANAGER_HOSTS; do
    ip=$(svc_ip "$name") || return 1
    out+="{\"ip\":\"$ip\",\"hostnames\":[\"$name\"]},"
  done
  echo "[${out%,}]"
}

cmd_status() {
  say "DaemonSet 概况"
  kubectl -n "$NS" get ds "$DS" \
    -o custom-columns='NAME:.metadata.name,GEN:.metadata.generation,DESIRED:.status.desiredNumberScheduled,READY:.status.numberReady'

  say "backend 地址（hostAliases 的目标）"
  for s in $MANAGER_HOSTS; do
    printf '  %-32s %s\n' "$s" "$(kubectl -n "$NS" get svc "$s" -o jsonpath='{.spec.clusterIP}:{.spec.ports[0].port}' 2>/dev/null)"
  done

  say "当前 hostAliases：$DS（空 = 尚未加固）"
  kubectl -n "$NS" get ds "$DS" -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)
ha=d["spec"]["template"]["spec"].get("hostAliases") or []
if not ha:
    print("  （无）")
for h in ha:
    print("  "+str(h.get("ip"))+" -> "+",".join(h.get("hostnames") or []))
'

  say "当前 hostAliases：$DS_MANAGER（空 = 尚未加固）"
  kubectl -n "$NS" get ds "$DS_MANAGER" -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)
ha=d["spec"]["template"]["spec"].get("hostAliases") or []
if not ha:
    print("  （无）")
for h in ha:
    print("  "+str(h.get("ip"))+" -> "+",".join(h.get("hostnames") or []))
'

  say "每节点重启次数（加固前的核心指标）"
  kubectl -n "$NS" get pods -l app=longhorn-csi-plugin \
    -o custom-columns='NODE:.spec.nodeName,PHASE:.status.phase,RESTARTS:.status.containerStatuses[*].restartCount' \
    --no-headers 2>/dev/null | sort

  say "活跃卷健康度"
  kubectl -n "$NS" get volumes.longhorn.io -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)
att=0; bad=[]
for v in d["items"]:
    st=v.get("status",{})
    if st.get("state")=="attached":
        att+=1
        if st.get("robustness")!="healthy":
            bad.append(v["metadata"]["name"][:16]+"="+str(st.get("robustness")))
print("  attached="+str(att)+" unhealthy="+(str(bad) if bad else "none"))
'
}

cmd_apply() {
  local ip has target
  ip=$(get_backend_ip)
  say "目标 backend IP：$ip"

  # ---- 1) longhorn-csi-plugin ----
  has=$(kubectl -n "$NS" get ds "$DS" -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)
ha=d["spec"]["template"]["spec"].get("hostAliases") or []
for h in ha:
    if "longhorn-backend" in (h.get("hostnames") or []):
        print(h.get("ip")); break
')
  if [[ "$has" == "$ip" ]]; then
    echo "[$DS] hostAliases 已就位，跳过。"
  else
    mkdir -p "$BACKUP_DIR"
    local bak="$BACKUP_DIR/ds-$DS-$(date +%Y%m%d-%H%M%S).yaml"
    say "[$DS] 备份 → $bak"
    kubectl -n "$NS" get ds "$DS" -o yaml > "$bak" || die "备份失败"
    [[ -s "$bak" ]] || die "备份为空"

    say "[$DS] 施加 hostAliases（$SVC → $ip）"
    python3 - "$ip" > /tmp/patch-ha.json <<'PY'
import json,sys
ip=sys.argv[1]
patch=[{"op":"add","path":"/spec/template/spec/hostAliases",
        "value":[{"ip":ip,"hostnames":["longhorn-backend"]}]}]
print(json.dumps(patch))
PY
    kubectl -n "$NS" patch ds "$DS" --type=json -p="$(cat /tmp/patch-ha.json)" || die "[$DS] patch 失败"

    say "[$DS] 等待 rollout（最多 420s）"
    kubectl -n "$NS" rollout status ds/"$DS" --timeout=420s || \
      echo "警告：[$DS] 未在 420s 内完成，用 status 继续观察"
  fi

  # ---- 2) longhorn-manager（同样因 DNS 冷启动 fatal）----
  local want
  want=$(build_hostaliases)
  has=$(kubectl -n "$NS" get ds "$DS_MANAGER" -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)
ha=d["spec"]["template"]["spec"].get("hostAliases") or []
print(len(ha))
' 2>/dev/null)
  if [[ "$has" == "2" ]]; then
    echo "[$DS_MANAGER] hostAliases 已就位（2 条），跳过。"
  else
    mkdir -p "$BACKUP_DIR"
    local bak2="$BACKUP_DIR/ds-$DS_MANAGER-$(date +%Y%m%d-%H%M%S).yaml"
    say "[$DS_MANAGER] 备份 → $bak2"
    kubectl -n "$NS" get ds "$DS_MANAGER" -o yaml > "$bak2" || die "备份失败"
    [[ -s "$bak2" ]] || die "备份为空"

    say "[$DS_MANAGER] 施加 hostAliases（$MANAGER_HOSTS）"
    python3 - "$want" > /tmp/patch-ha2.json <<'PY'
import json,sys
ha=json.loads(sys.argv[1])
print(json.dumps([{"op":"add","path":"/spec/template/spec/hostAliases","value":ha}]))
PY
    kubectl -n "$NS" patch ds "$DS_MANAGER" --type=json -p="$(cat /tmp/patch-ha2.json)" || die "[$DS_MANAGER] patch 失败"

    say "[$DS_MANAGER] 等待 rollout（最多 420s）"
    kubectl -n "$NS" rollout status ds/"$DS_MANAGER" --timeout=420s || \
      echo "警告：[$DS_MANAGER] 未在 420s 内完成，用 status 继续观察"
  fi

  cmd_verify
}

cmd_verify() {
  local expect got
  say "hostAliases 校验：$DS"
  expect=$(get_backend_ip)
  got=$(kubectl -n "$NS" get ds "$DS" -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)
ha=d["spec"]["template"]["spec"].get("hostAliases") or []
for h in ha:
    if "longhorn-backend" in (h.get("hostnames") or []):
        print(h.get("ip")); break
')
  echo "  期望: $expect"
  echo "  实际: ${got:-（无）}"
  [[ "$got" == "$expect" ]] && echo "  PASS" || echo "  FAIL"

  say "hostAliases 校验：$DS_MANAGER"
  kubectl -n "$NS" get ds "$DS_MANAGER" -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)
ha=d["spec"]["template"]["spec"].get("hostAliases") or []
if not ha:
    print("  （无）")
for h in ha:
    print("  "+str(h.get("ip"))+" -> "+",".join(h.get("hostnames") or []))
'

  say "Pod 就绪情况（csi-plugin）"
  kubectl -n "$NS" get pods -l app=longhorn-csi-plugin \
    -o custom-columns='NODE:.spec.nodeName,PHASE:.status.phase,READY:.status.containerStatuses[*].ready,RESTARTS:.status.containerStatuses[*].restartCount' \
    --no-headers | sort

  say "DaemonSet 汇总"
  kubectl -n "$NS" get ds "$DS" "$DS_MANAGER" \
    -o custom-columns='NAME:.metadata.name,DESIRED:.status.desiredNumberScheduled,READY:.status.numberReady,AVAILABLE:.status.numberAvailable'

  say "CSI 驱动注册"
  kubectl get csidriver driver.longhorn.io >/dev/null 2>&1 \
    && echo "  PASS: csidriver driver.longhorn.io" || echo "  WARN: 未找到 csidriver"

  say "在真实 Pod 内确认 /etc/hosts 生效"
  local pod
  pod=$(kubectl -n "$NS" get pods -l app=longhorn-csi-plugin --no-headers 2>/dev/null | awk '$2=="3/3"{print $1}' | head -1)
  if [[ -n "$pod" ]]; then
    kubectl -n "$NS" exec "$pod" -c longhorn-csi-plugin -- \
      sh -c 'grep longhorn-backend /etc/hosts || echo "(未找到)"' 2>/dev/null \
      || echo "  （容器无 shell，跳过；distroless 镜像的正常情况）"
  fi

  say "活跃卷健康度"
  kubectl -n "$NS" get volumes.longhorn.io -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)
att=0; bad=[]
for v in d["items"]:
    st=v.get("status",{})
    if st.get("state")=="attached":
        att+=1
        if st.get("robustness")!="healthy":
            bad.append(v["metadata"]["name"][:16]+"="+str(st.get("robustness")))
print("  attached="+str(att)+" unhealthy="+(str(bad) if bad else "none"))
'
}

cmd_rollback() {
  for d in "$DS" "$DS_MANAGER"; do
    say "移除 $d 的 hostAliases"
    kubectl -n "$NS" patch ds "$d" --type=json \
      -p='[{"op":"remove","path":"/spec/template/spec/hostAliases"}]' 2>&1 \
      || echo "（$d 可能本来就没有 hostAliases）"
    kubectl -n "$NS" rollout status ds/"$d" --timeout=300s || true
  done
  cmd_status
}

case "${1:-status}" in
  status)   cmd_status ;;
  apply)    cmd_apply ;;
  verify)   cmd_verify ;;
  rollback) cmd_rollback ;;
  *) echo "用法: $0 {status|apply|verify|rollback}" >&2; exit 2 ;;
esac
