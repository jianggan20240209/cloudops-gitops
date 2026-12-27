# 用 Argo CD 自己管理 argocd-notifications-cm 会形成自举循环
# （改了 configmap → Argo 自己去 sync 自己）。所以这一份刻意**不进** Argo，
# 由 runbook 里的 kubectl apply 落地。本文件只作为版本化的事实来源。
#
# 落地命令：
#   kubectl apply -f dev/platform/argocd/cloudops-notifications-cm.yaml
#   kubectl -n argocd rollout restart deploy/argocd-notifications-controller
#
# 验证：
#   kubectl -n argocd logs deploy/argocd-notifications-controller --tail=20
#   curl -s http://cloudops-notify.cloudops-dev.svc.cluster.local/api/v1/notify/history
#
# 注意：channel "argocd" 需要在 cloudops-notify 的 NOTIFY_CHANNELS 里存在。
# 若平台侧还没有该通道，Argo 推送会收到 channel_not_found，不会静默丢失。
