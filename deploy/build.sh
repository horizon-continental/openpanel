#!/usr/bin/env bash
# deploy/build.sh
# HCT OpenPanel 镜像构建与推送（源码构建）：api（api/worker 共用）与 dashboard。
#
# 调用方：发布人员/开发者在开发机直接执行；不在 ACK Pod 运行时调用。
#
# Usage:
#   bash deploy/build.sh [tag]
#   bash deploy/build.sh --help
#
# 参数：
#   tag        可选镜像 tag；默认 <git-short-sha>-<YYYYMMDD-HHMMSS>。
#              （不读取 DEPLOY_TAG 环境变量，避免长驻 shell 冻结旧 tag。）
#
# 环境/前置条件：
#   - 从任意目录调用均可；脚本自行定位仓库根目录。
#   - 需要 docker（OrbStack/Podman 均可）；目标平台固定 linux/amd64。
#   - 需要能访问 artifactory.hc.com/docker/base（基础镜像）与
#     artifactory.hc.com/docker/luna6（推送业务镜像，需已有 docker login）。
#   - 基础镜像缺失时脚本自动从 artifactory.hc.com/docker/base 拉取并以
#     上游 Dockerfile 期望的名字本地 tag（oven/bun、node 等）。
#
# 副作用/退出语义：
#   - 构建并推送 openpanel-api / openpanel-dashboard 两个镜像到 Artifactory。
#   - 用 yq 更新 deploy/k8s 下 api/worker/dashboard 的 image tag。
#   - 任一步骤失败非零退出；不自动 commit / push。

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
K8S_DIR="$SCRIPT_DIR/k8s"

REGISTRY="artifactory.hc.com"
BASE_REGISTRY="${REGISTRY}/docker/base"
REGISTRY_PATH="${REGISTRY}/docker/luna6"
PLATFORM="linux/amd64"

# Dockerfile 里写死的 base 镜像（需要本地同名 tag 才能离线命中）
BUN_BASE="oven/bun:1.4.4-slim"
NODE_BASE="node:24.22.1-slim"

log_info() { printf '\033[0;34m[INFO]\033[0m %s\n' "$*"; }
log_ok()   { printf '\033[0;32m[ OK ]\033[0m %s\n' "$*"; }
log_warn() { printf '\033[0;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()      { printf '\033[0;31m[ERR ]\033[0m %s\n' "$*" >&2; exit 1; }

TAG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      echo "Usage: $(basename "$0") [tag]"
      exit 0
      ;;
    --*)
      die "unknown option: $1"
      ;;
    *)
      [[ -n "$TAG" ]] && die "multiple tags given"
      TAG="$1"
      shift
      ;;
  esac
done

command -v docker >/dev/null 2>&1 || die "docker not found"
command -v yq >/dev/null 2>&1 || die "yq (mikefarah v4) not found"
command -v git >/dev/null 2>&1 || die "git not found"

GIT_SHA="$(git -C "$REPO_ROOT" rev-parse --short HEAD)"
TS="$(date +%Y%m%d-%H%M%S)"
TAG="${TAG:-${GIT_SHA}-${TS}}"

API_IMAGE="${REGISTRY_PATH}/openpanel-api:${TAG}"
DASH_IMAGE="${REGISTRY_PATH}/openpanel-dashboard:${TAG}"

log_info "OpenPanel HCT build"
log_info "repo: $REPO_ROOT"
log_info "tag:  $TAG"

# 1) 准备本地 base 镜像名称（Dockerfile FROM 写死）
ensure_local_base() {
  local local_ref="$1" remote_ref="$2"
  if docker image inspect "$local_ref" >/dev/null 2>&1; then
    log_ok "base image present: $local_ref"
    return 0
  fi
  log_info "pulling base image: $remote_ref"
  docker pull --platform "$PLATFORM" "$remote_ref"
  docker tag "$remote_ref" "$local_ref"
}

# 官方镜像在 docker/base 保留 library/ 路径；oven/bun 保持 oven/bun 路径
ensure_local_base "$BUN_BASE" "${BASE_REGISTRY}/oven/bun:1.4.4-slim"
ensure_local_base "$NODE_BASE" "${BASE_REGISTRY}/library/node:24.22.1-slim"

# 1.5) 准备 GeoIP / ASN 离线缓存（raw.githubusercontent.com 直连很慢）
# 缓存文件名刻意避开 .dockerignore 的 **/GeoLite2-*.mmdb glob，随 build context 进入镜像。
GEOIP_MIRROR="${GEOIP_MIRROR:-https://gh-proxy.com/}"
GEO_CACHE_DIR="$SCRIPT_DIR/cache"

prepare_geo_cache() {
  mkdir -p "$GEO_CACHE_DIR"
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN

  local city="$GEO_CACHE_DIR/city.mmdb"
  local asn="$GEO_CACHE_DIR/asn.mmdb"
  local asn_txt="$GEO_CACHE_DIR/ASN.txt"

  if [[ ! -s "$city" || ! -s "$asn" || ! -s "$asn_txt" ]]; then
    log_info "preparing GeoIP/ASN cache via $GEOIP_MIRROR"
  fi

  if [[ ! -s "$city" ]]; then
    curl -fSL --retry 5 --retry-delay 3 --max-time 600 \
      -o "$tmp/city.tar.gz" \
      "${GEOIP_MIRROR}https://raw.githubusercontent.com/GitSquared/node-geolite2-redist/master/redist/GeoLite2-City.tar.gz"
    mkdir -p "$tmp/city"
    tar -xzf "$tmp/city.tar.gz" -C "$tmp/city"
    local found
    found="$(find "$tmp/city" -type f -name 'GeoLite2-City.mmdb' | head -1)"
    [[ -n "$found" ]] || die "GeoLite2-City.mmdb not found in archive"
    cp "$found" "$city"
  fi

  if [[ ! -s "$asn" ]]; then
    curl -fSL --retry 5 --retry-delay 3 --max-time 300 \
      -o "$tmp/asn.tar.gz" \
      "${GEOIP_MIRROR}https://raw.githubusercontent.com/GitSquared/node-geolite2-redist/master/redist/GeoLite2-ASN.tar.gz"
    mkdir -p "$tmp/asn"
    tar -xzf "$tmp/asn.tar.gz" -C "$tmp/asn"
    local found
    found="$(find "$tmp/asn" -type f -name 'GeoLite2-ASN.mmdb' | head -1)"
    [[ -n "$found" ]] || die "GeoLite2-ASN.mmdb not found in archive"
    cp "$found" "$asn"
  fi

  if [[ ! -s "$asn_txt" ]]; then
    curl -fSL --retry 5 --retry-delay 3 --max-time 180 \
      -o "$asn_txt" \
      "${GEOIP_MIRROR}https://raw.githubusercontent.com/X4BNet/lists_vpn/main/input/datacenter/ASN.txt"
  fi

  log_ok "geo cache ready ($(du -h "$city" | cut -f1), $(du -h "$asn" | cut -f1), $(du -h "$asn_txt" | cut -f1))"
}

prepare_geo_cache

# 2) 构建（固定 linux/amd64，关闭 BuildKit attestation 以适配老 containerd）
build_image() {
  local name="$1" dockerfile="$2" image="$3"
  log_info "building $name ($image)"
  docker build \
    --platform "$PLATFORM" \
    --pull=false \
    --provenance=false \
    --sbom=false \
    --build-arg "DATABASE_URL=postgresql://postgres:postgres@localhost:5432/postgres" \
    -f "$dockerfile" \
    -t "$image" \
    "$REPO_ROOT"
  log_ok "built $image ($(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$image"))"
}

build_image "openpanel-api" "$REPO_ROOT/apps/api/Dockerfile" "$API_IMAGE"
build_image "openpanel-dashboard" "$REPO_ROOT/apps/start/Dockerfile" "$DASH_IMAGE"

# 3) 推送
log_info "pushing images to $REGISTRY_PATH"
docker push "$API_IMAGE"
docker push "$DASH_IMAGE"
log_ok "pushed $API_IMAGE"
log_ok "pushed $DASH_IMAGE"

# 4) 更新部署清单中的 image tag
log_info "updating image tags in deploy/k8s"
yq -i "(select(.kind == \"Deployment\") | .spec.template.spec.containers[0].image) = \"${API_IMAGE}\"" "$K8S_DIR/20-api.yaml"
yq -i "(select(.kind == \"Deployment\") | .spec.template.spec.containers[0].image) = \"${API_IMAGE}\"" "$K8S_DIR/21-worker.yaml"
yq -i "(select(.kind == \"Deployment\") | .spec.template.spec.containers[0].image) = \"${DASH_IMAGE}\"" "$K8S_DIR/22-dashboard.yaml"
log_ok "manifests updated"

cat <<EOF

Done.
  API image:       $API_IMAGE
  Dashboard image: $DASH_IMAGE
Next:
  bash deploy/deploy.sh
EOF
