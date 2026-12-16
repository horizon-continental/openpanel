# OpenPanel HCT 部署（ACK ali-new）

本目录是 HCT 独立部署分支 `feature/hct` 的部署物，基于上游源码构建，不复用上游 `self-hosting` 的 Docker Compose 单机编排。

## 架构

```
浏览器 / SDK
   │  http://10.82.53.189:31888
   ▼
浏览器 https://openpanel.neuehct.tech
   │  (内网 ALB alb-intranet → APISIX openpanel.neuehct.tech)
   ▼
op-proxy (Caddy, 同时保留 NodePort 31888 仅作运维回退)
   ├─ /api*  ──(去前缀)──▶ op-api:3000 (REST/tRPC/ingest)
   └─ /*     ───────────▶ op-dashboard:3000 (Nitro SSR)
   13 个 refactored 前端域名通过各自 nginx /openpanel/ 同源反代到这里上报埋点
                              │
op-api ──▶ op-db (PostgreSQL 14, PVC 20Gi)
       ──▶ op-kv (Redis 7, PVC 20Gi, noeviction)
       ──▶ op-ch (ClickHouse 25.10, PVC 50Gi)
       ──▶ op-rp (Redpanda v25.1.4, PVC 20Gi, --smp=1 --memory=2G)
op-worker (同 API 镜像 ROLE=worker) 消费 op-rp / 刷写 Redis buffer 到 op-ch
```

- namespace: `openpanel`
- 集群: ACK ali-new（`~/.kube/hct-acloud-svc-new.yaml`）
- 入口: `https://openpanel.neuehct.tech`（ALB Ingress `deploy/alb/openpanel-neuehct-tech-ingress.yaml` + ApisixRoute `deploy/k8s/24-apisix-route.yaml`；DNS CNAME 申请见 `deploy/alb/DNS-REQUEST.md`）
- 节点 IP `10.82.53.189:31888` 是 VPC 内网 NodePort，**办公网/浏览器不可达**，仅作集群内运维回退（`kubectl port-forward`）
- 资源 requests 合计约 1.8 核 / 4.7 GiB，limits 约 8.4 核 / 13 GiB；全部带 requests/limits，避免抢占业务节点 CPU

## 目录

| 文件 | 说明 |
|---|---|
| `build.sh` | 源码构建 api / dashboard 镜像 → 推送 `artifactory.hc.com/docker/luna6` → 更新 k8s 清单 image tag |
| `deploy.sh` | apply 清单到 ACK 并等待 StatefulSet / Deployment rollout |
| `k8s/00-05-*.yaml` | Namespace / 运行环境 ConfigMap / Secret / ClickHouse 配置 / Redpanda bootstrap / Caddy 配置 |
| `k8s/10-13-*.yaml` | op-db / op-kv / op-ch / op-rp StatefulSet + Service |
| `k8s/20-23-*.yaml` | op-api / op-worker / op-dashboard / op-proxy Deployment + Service |

## 基础镜像（已 mirror 到 Artifactory docker/base）

ACK 节点不能拉 docker.io，以下镜像已 mirror（linux/amd64）：

| 上游 | Artifactory |
|---|---|
| `oven/bun:1.4.4-slim` | `artifactory.hc.com/docker/base/oven/bun:1.4.4-slim` |
| `node:24.22.1-slim` | `artifactory.hc.com/docker/base/library/node:24.22.1-slim` |
| `postgres:14-alpine` | `artifactory.hc.com/docker/base/library/postgres:14-alpine` |
| `redis:7.2.5-alpine` | `artifactory.hc.com/docker/base/library/redis:7.2.5-alpine` |
| `clickhouse/clickhouse-server:25.10.2.65` | `artifactory.hc.com/docker/base/clickhouse/clickhouse-server:25.10.2.65` |
| `redpandadata/redpanda:v25.1.4` | `artifactory.hc.com/docker/base/redpandadata/redpanda:v25.1.4` |
| `caddy:2-alpine` | `artifactory.hc.com/docker/base/library/caddy:2-alpine` |

## 构建与部署

```bash
# 1. 构建源码镜像 + 推送 + 更新清单 tag（需要 docker login artifactory.hc.com）
bash deploy/build.sh

# 2. 部署到 ACK（含 ConfigMap / ApisixRoute；ALB Ingress 需单独 apply）
bash deploy/deploy.sh
KUBECONFIG=$HOME/.kube/hct-acloud-svc-new.yaml kubectl apply -f deploy/alb/openpanel-neuehct-tech-ingress.yaml
# 仅改 ConfigMap（如 DASHBOARD_URL/API_URL）后需手动滚动重启：
# kubectl -n openpanel rollout restart deploy/op-api deploy/op-dashboard deploy/op-worker
```

首次登录：访问 `https://openpanel.neuehct.tech`（DNS 生效前可用
`curl --resolve` 验证，或 `kubectl -n openpanel port-forward svc/op-proxy 18080:80`），
注册第一个用户（`ALLOW_REGISTRATION=false` 时首个用户仍然允许注册，之后关闭公开注册；邀请仍开启）。
本次已初始化：组织 `HCT` / 项目 `AIDI Refactored`（projectId `aidi-refactored`，
浏览器 clientId `7a049f3c-ddbc-44ed-b30f-47b75c0b6846`，CORS 为 `*`）。

API 冒烟：

```bash
curl -fsS https://openpanel.neuehct.tech/api/healthz/live
curl -fsS https://openpanel.neuehct.tech/api/healthcheck   # 检查 redis/db/ch 连通
# 域名未解析前：
curl --resolve openpanel.neuehct.tech:443:10.82.53.50 https://openpanel.neuehct.tech/api/healthz/live
```

## 源码兼容补丁（HCT fork）

构建时 `bun run codegen` 会从 `raw.githubusercontent.com` 下载 GeoLite2 数据库和 datacenter ASN 列表；本机/构建网络直连极慢（实测 28MB City 库反复超时 830s 后失败）。为避免构建不稳定：

- `packages/core/scripts/download-geo.ts`：若 `deploy/cache/{city,asn}.mmdb` 存在则直接使用离线缓存；不存在时保持上游下载逻辑。
- `packages/core/scripts/get-datacenter-asns.ts`：若 `deploy/cache/ASN.txt` 存在则读取本地文件；否则保持上游 `fetch`。
- `deploy/build.sh`：构建前自动从 `GEOIP_MIRROR`（默认 `https://gh-proxy.com/`）下载并解压缓存到 `deploy/cache/`（已加入 `.gitignore`，不入库）。
- `.gitignore`：忽略 `deploy/cache/`。

## NOTES

- `03-clickhouse-configmap.yaml` 关闭了 query_log/text_log 等诊断日志（与上游 self-hosting 配置一致），降低单节点磁盘/内存压力。
- `04-redpanda-bootstrap-configmap.yaml` 中 `default_topic_partitions: 24` 只在数据卷为空首次启动时生效；提高分区数会破坏已有 key 的顺序，需按上游文档 drain + 重建 events topic。
- `02-secret.yaml` 为 deploy 层明文（CLAUDE.md §3 约定），仅集群内访问；轮换 `POSTGRES_PASSWORD` 时需同步更新 `DATABASE_URL` / `DATABASE_URL_DIRECT`。
- 当前单副本 StatefulSet/Deployment 为 POC 形态；扩量时按上游 `docs/SCALING.md` 增加 `op-worker` / `op-api` 副本（events topic 分区默认 24，worker 上限受分区数约束）。
- 域名已切到 `https://openpanel.neuehct.tech`：ALB Ingress `apisix-system/openpanel-neuehct-tech` + APISIX `openpanel/openpanel` → `op-proxy:80`；仅缺 IT 下发 `openpanel.neuehct.tech` 的 CNAME 解析（把 `deploy/alb/DNS-REQUEST.md` 给 IT 即可）。
- 13 个 refactored 前端（cloud-test / data-test / label-test / saturnv-test / pdpl-test / saturnv-pncops-test 等）通过各自 nginx 的 `/openpanel/` 同源反代上报到本实例，浏览器侧 public clientId 为 `7a049f3c-ddbc-44ed-b30f-47b75c0b6846`（项目 `AIDI Refactored`，CORS `*`）。
- 本实例 Dashboard 管理员账号 `yudong.zhu@neuehct.auto`（密码见部署会话记录；登录后可在 Settings 查看/管理 Project 与 clientId）。
