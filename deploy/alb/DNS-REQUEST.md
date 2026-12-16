# IT 域名解析申请：openpanel.neuehct.tech

可直接复制给 IT / 域名管理员：

---

申请新增域名解析：

- 域名：`openpanel.neuehct.tech`
- 记录类型：`CNAME`
- 目标：`alb-stjss4bkq1xa1qmndn.cn-beijing.alb.aliyuncsslb.com`
- 用途：HCT 自建 OpenPanel 产品分析平台（内部访问，浏览器访问仪表盘 + 前端埋点上报）
- TLS：沿用该内网 ALB 上已有的 `*.neuehct.tech` 泛域名证书，无需新证书
- 链路：浏览器 → `openpanel.neuehct.tech` → 内网 ALB（alb-intranet，80/443 跳转 HTTPS）→ APISIX gateway → ApisixRoute `openpanel` → `openpanel/op-proxy:80`
- 已完成配置：ALB Ingress `apisix-system/openpanel-neuehct-tech` + APISIX ApisixRoute `openpanel/openpanel`
- 解析生效前预验方式（借 ALB IP）：
  ```bash
  curl --resolve openpanel.neuehct.tech:443:10.82.53.50 https://openpanel.neuehct.tech/api/healthz/live
  # 期望 {"live":true}
  ```

和已有 `signoz.neuehct.tech` / `cloud-test.neuehct.tech` 一样：都指向同一个内网 ALB（CNAME 到 `alb-stjss4bkq1xa1qmndn.cn-beijing.alb.aliyuncsslb.com`），TLS 走 `*.neuehct.tech` 泛域名证书，路由在 APISIX 里配置。

---
