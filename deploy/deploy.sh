#!/usr/bin/env bash
# deploy/deploy.sh
# 将 deploy/k8s 下的 OpenPanel 清单部署到 ACK ali-new 集群并等待就绪。
#
# 调用方：发布人员手动执行。
#
# Usage:
#   bash deploy/deploy.sh [--kubeconfig PATH]
#
# 环境/前置条件：
#   - 清单中镜像 tag 已通过 deploy/build.sh 构建并更新。
#   - kubeconfig 默认 $HOME/.kube/hct-acloud-svc-new.yaml（或显式传入）。
#   - 集群内基础镜像已 mirror 到 artifactory.hc.com/docker/base。
#
# 副作用/退出语义：
#   - 创建 openpanel namespace / Secret / ConfigMap / StatefulSet / Deployment / Service。
#   - 等待 StatefulSet 与 Deployment rollout 完成并输出 Pod 状态。
#   - 任一 apply/rollout 失败非零退出；不自动 commit。

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
K8S_DIR="$SCRIPT_DIR/k8s"
NAMESPACE="openpanel"
KUBECONFIG_PATH="${KUBECONFIG:-$HOME/.kube/hct-acloud-svc-new.yaml}"

log_info() { printf '\033[0;34m[INFO]\033[0m %s\n' "$*"; }
log_ok()   { printf '\033[0;32m[ OK ]\033[0m %s\n' "$*"; }
log_warn() { printf '\033[0;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()      { printf '\033[0;31m[ERR ]\033[0m %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      echo "Usage: $(basename "$0") [--kubeconfig PATH]"
      exit 0
      ;;
    --kubeconfig)
      shift
      [[ $# -gt 0 ]] || die "--kubeconfig requires a path"
      KUBECONFIG_PATH="$1"
      shift
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

[[ -f "$KUBECONFIG_PATH" ]] || die "kubeconfig not found: $KUBECONFIG_PATH"
command -v kubectl >/dev/null 2>&1 || die "kubectl not found"

kube() {
  env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy \
      -u ALL_PROXY -u all_proxy \
      KUBECONFIG="$KUBECONFIG_PATH" kubectl "$@"
}

kube cluster-info --request-timeout=5s >/dev/null 2>&1 || die "cannot reach cluster via $KUBECONFIG_PATH"

if grep -q 'openpanel-api:initial\|openpanel-dashboard:initial' "$K8S_DIR/20-api.yaml" "$K8S_DIR/22-dashboard.yaml"; then
  die "image tag still 'initial' — run bash deploy/build.sh first"
fi

log_info "applying namespace first"
kube apply -f "$K8S_DIR/00-namespace.yaml"

log_info "applying OpenPanel manifests"
kube apply -k "$K8S_DIR"

if [[ -f "$SCRIPT_DIR/alb/openpanel-neuehct-tech-ingress.yaml" ]]; then
  log_info "applying openpanel.neuehct.tech ALB ingress (apisix-system)"
  kube apply -f "$SCRIPT_DIR/alb/openpanel-neuehct-tech-ingress.yaml"
fi

log_info "waiting for statefulsets"
for sts in op-db op-kv op-ch op-rp; do
  log_info "rollout status statefulset/$sts"
  kube rollout status "statefulset/$sts" -n "$NAMESPACE" --timeout=420s || {
    log_warn "statefulset/$sts not ready; recent events:"
    kube get pods -n "$NAMESPACE" -o wide || true
    kube get events -n "$NAMESPACE" --sort-by=.lastTimestamp | tail -30 || true
    exit 1
  }
done

log_info "waiting for deployments"
for deploy in op-api op-worker op-dashboard op-proxy; do
  log_info "rollout status deployment/$deploy"
  kube rollout status "deployment/$deploy" -n "$NAMESPACE" --timeout=420s || {
    log_warn "deployment/$deploy not ready; recent events:"
    kube get pods -n "$NAMESPACE" -o wide || true
    kube get events -n "$NAMESPACE" --sort-by=.lastTimestamp | tail -30 || true
    exit 1
  }
done

log_ok "OpenPanel deployed"
kube get pods,svc -n "$NAMESPACE" -o wide
cat <<'EOF'

Entry (ALB + APISIX):
  https://openpanel.neuehct.tech
API:
  https://openpanel.neuehct.tech/api
Health (DNS 待 IT 下发时可 --resolve 预验):
  curl --resolve openpanel.neuehct.tech:443:10.82.53.50 https://openpanel.neuehct.tech/api/healthz/live
  curl --resolve openpanel.neuehct.tech:443:10.82.53.50 https://openpanel.neuehct.tech/api/healthcheck
Note:
  - ConfigMap 更新后需手动 kubectl -n openpanel rollout restart deploy/op-api deploy/op-dashboard deploy/op-worker
  - 节点 10.82.53.189:31888 仅作集群内回退，浏览器/办公网不可达
EOF
