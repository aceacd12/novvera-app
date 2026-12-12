# Wenku8 explore 首页免登陆抓取 — 技术说明

## 背景

`explore` 板块的「轻小说文库」首页推荐分区自 v1.5.1 起依赖网站 HTML
（`Wenku8Client.home()` → `https://www.wenku8.net/index.php`），此前需要
`ensureAccount()` 建立网站会话（自动注册/登录），且站点前端有 Cloudflare
managed challenge。本提交免除了这两层依赖。

## 站点侧的两层拦截与同一条豁免通道

实测（2026-12）确认两层墙：

1. **Cloudflare managed challenge**：浏览器 UA 访问返回 `HTTP 403` +
   `cf-mitigated: challenge`（“Just a moment”）。
2. **站点级登录墙**：绕过 CF 直连源站时，无会话访 `index.php` /
   `modules/article/*` 等动态页一律 `302 → login.php?jumpurl=...`；
   服务端真实校验会话（伪造 uid/hash cookie、仅有 PHPSESSID 均无效）。

**豁免通道**：wenku8 对爬虫 UA（如
`Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)`）
– 在 Cloudflare 边缘直接放行（200，无 challenge）；
– 在源站跳过登录检查（UA 短路先于会话校验；带残留 PHPSESSID 亦不影响）。

豁免作用域（实测）：`index.php`、`modules/article/toplist.php`、
`modules/article/tags.php` 返回完整页面；`reviewslist.php` 未豁免；
静态资源（`/book/N.htm`、`/novel/*/index.htm`、`sitemap.xml`）任意 UA 开放。

排除的路线（均已实测为死路）：注册/登录的图片校验码为服务端强制；
Dalvik UA 无豁免。

## 代码改动（3 文件）

1. `lib/foundation/novel_backend/wenku8_client.dart`
   - `home()` 移除 `ensureAccount()`（注册/登录循环不再触发），
     `index.php` 请求改用爬虫 UA。
2. `lib/foundation/novel_backend/novel_http.dart`
   - `getHtml` 新增可选参数 `skipHumanCheck`：容忍页面内合法嵌入的登录框
     （wenku8 首页含“验证码”字样，`looksLikeSliderOrHumanCheck` 的
     关键字钝检会误伤）。
3. `lib/network/cloudflare.dart`
   - `CloudflareInterceptor` 支持 `x-novvera-keep-ua` 显式豁免：cookie jar
     里的旧 `cf_clearance` 不得把爬虫 UA 重新顶回桌面 Chrome UA
     （否则重新撞 challenge）。

`ensureAccount()` 本身保留（排行/搜索/详情/正文早已走官方 App v2 API，
未受影响；刷新定时器仅在登录成功后启动）。

## 兜底

若站点将来收回爬虫 UA 豁免：直接对源站发起请求（不过 CF）。源站 IP 可由
`wenku8.com` / `api.wenku8.com` 的 A 记录动态发现（勿硬编码单点）；以
`Host: www.wenku8.net` 访问即同源响应，HTTPS 下 SNI/证书校验均正常。
`AppDio` 的 `rhttp.DnsSettings.static(overrides:)` 是现成的 pin 接口。

## 验证

- 主机侧脚本抓取：`index.php`（爬虫 UA，经 CF）→ 200，解析出 6 个推荐
  分区 / 38 个唯一 aid；抽样的 aid 经免登录静态页 `/book/N.htm` 交叉确认。
- APK 级验证：基于 1.5.1 release 产物以同样的字面量补丁思路完成二进制
  改写，在模拟器上确认 explore 页免登陆渲染首页分区（与主机侧解析结果
  一致）。

## 边界

- 豁免依赖 UA 字符串，站点可随时收回；届时按上一节兜底。
- 低频请求原则：验证为个位数级请求，无爆破、无验证码识别尝试。
- 本说明不含任何本机路径、凭据或环境细节。
