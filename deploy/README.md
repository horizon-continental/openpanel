# OpenPanel HCT 部署（ACK ali-new）

本目录是 HCT 独立部署分支 `feature/hct` 的部署物，基于上游源码构建，不复用上游 `self-hosting` 的 Docker Compose 单机编排。

## 架构

```
浏览器 / SDK
   │  http://10.82.53.189:31888
   ▼
op-proxy (Caddy NodePort 31888)
   ├─ /api*  ──(去前缀)──▶ op-api:3000 (REST/tRPC/ingest)
   └─ /*     ───────────▶ op-dashboard:3000 (Nitro SSR)
                              │
op-api ──▶ op-db (PostgreSQL 14, PVC 20Gi)
       ──▶ op-kv (Redis 7, PVC 20Gi, noeviction)
       ──▶ op-ch (ClickHouse 25.10, PVC 50Gi)
       ──▶ op-rp (Redpanda v25.1.4, PVC 20Gi, --smp=1 --memory=2G)
op-worker (同 API 镜像 ROLE=worker) 消费 op-rp / 刷写 Redis buffer 到 op-ch
```

- namespace: `openpanel`
- 集群: ACK ali-new（`~/.kube/hct-acloud-svc-new.yaml`）
- 入口: `http://10.82.53.189:31888`（尚无 `openpanel.neuehct.tech` DNS，先用固定 NodePort；后续接 IT 网关/ALB 只需修改 `openpanel-env` 中的 `DASHBOARD_URL` / `API_URL`）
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

# 2. 部署到 ACK
bash deploy/deploy.sh
```

首次登录：访问 `http://10.82.53.189:31888`，注册第一个用户（`ALLOW_REGISTRATION=false` 时首个用户仍然允许注册，之后关闭公开注册；邀请仍开启）。

API 冒烟：

```bash
curl -fsS http://10.82.53.189:31888/api/healthz/live
curl -fsS http://10.82.53.189:31888/api/healthcheck   # 检查 redis/db/ch 连通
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
- 后续接入域名时：把 `openpanel-env` 的 `DASHBOARD_URL` / `API_URL` 改为 `https://openpanel.neuehct.tech` / `.../api`，并在 ALB/APISIX 把域名指向 `op-proxy`（或直接按 `/api` 路由到 `op-api`、其余到 `op-dashboard`）。
