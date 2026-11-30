# chanpin818 双层校验 token 设计

日期：2026-11-30
涉及仓库：`e:\dnmp`（nginx 配置）、`E:\svn\chanpin818`（PHP 代码，SVN）

## 背景与目的

站点正遭受分布式采集（境内住宅代理池 + 无头浏览器，header 完全自洽，规则上线 20 分钟内变招）。
现有 `block.class.php` + R1-R9 规则存在一个大洞：`whitelist_cookie => true` 使**任意** Cookie
即可跳过全部封禁规则（真实带 Cookie 用户仅 1.4%）。

用户要求：在 `chanpin818.cc.conf` header 里加校验 token（按访问路径 + 日期的 md5），
PHP 代码校验，没有该值返回 404。经确认，用户目标是**拦截经由 nginx 进来的爬虫**——
纯 nginx 内部 token 做不到这一点（所有经过 nginx 的请求都会带上它），因此采用双层设计。

## 目标

1. A 层：请求必须经过自家 nginx 的 chanpin818 vhost 才能进入 PHP，否则 404。
2. B 层：经过 nginx 的请求必须持有"浏览器执行 JS 才能获得"的签名 cookie，否则 404 + JS 挑战页。
3. 把 `whitelist_cookie` / `whitelist_ajax` 升级为只认签名 cookie，堵住现有绕过洞。
4. 全部策略可通过 `block_rule.conf.php` 开关一键回退。

## 非目标 / 反目标

- 不追求对抗国家级攻击者；JS 挑战是"抬高成本"，不是密码学保证（盐藏在 JS 里，可被逆向）。
- 不拦截搜索引擎蜘蛛（SEO 优先，沿用现有 spider UA/IP 白名单直接放行）。
- 不改 `index.php` 的调用结构（`block::check()` 已在正确位置被调用）。
- 不引入外部 JS/CSS 资源（挑战页必须零依赖内联）。

## 方案取舍（已定）

| 方案 | 结论 |
|---|---|
| 仅 nginx 内部 token | 否决：拦不住经 nginx 进来的爬虫（用户已确认目标是后者） |
| JS 挑战放在 OpenResty Lua 层 | 否决：规则迭代全在 PHP 配置层（一天多轮），Lua 改动需 reload nginx，迭代慢 |
| **JS 挑战放 PHP（block.class.php）+ nginx 内部 token 双层** | **采用** |
| token 绑定粒度 | **路径+日期**（用户拍板）：爬虫每个新路径都要多跑一次挑战；代价是真人每进新路径有一次瞬间自动重载。多 token cookie 列表（见下）把真人的重载频率压到最低 |

## A 层：nginx → PHP 内部 token

### nginx 侧（chanpin818.cc.conf 的 `location ~ [^/]\.php(/|$)` 内）

```nginx
set_by_lua_block $x_verify_token {
    local uri  = ngx.var.request_uri or "/"
    local path = uri:match("^[^?]*")
    if path == nil or path == "" then path = "/" end
    local date = os.date("!%Y%m%d", ngx.time() + 28800)   -- 北京日期，不依赖容器时区
    return ngx.md5(path .. date .. "<GATEWAY_SALT>")
}
fastcgi_param X_VERIFY_TOKEN $x_verify_token;
```

要点：
- 参数名**不带 `HTTP_` 前缀**：客户端伪造的 header 到达 PHP 一律是 `HTTP_*`，
  `X_VERIFY_TOKEN` 只能由 nginx 配置注入，无法被客户端伪造或覆盖。
- 路径取原始 `$request_uri` 去掉查询串（rewrite 成 `/index.php?_s_=...` 后 `$request_uri` 不变），
  与 PHP 侧 `$_SERVER['REQUEST_URI']`（fastcgi_params 原样传递）的 path 部分字节一致。
- 日期用 UTC+8 固定偏移（`os.date("!...")` 纯算术），规避 alpine 镜像缺 tzdata 的风险。
- 已确认 conf.d 中只有 chanpin818.cc.conf 这一个 vhost 指向该代码目录，不会误伤其他站。

### PHP 侧（block.class.php 新增 `verify_gateway()`，在 `check()` 最先执行）

- `PHP_SAPI === 'cli'` 跳过（保护 cli.php / cron）。
- `gateway_token_enable = false` 跳过。
- 取 `$_SERVER['X_VERIFY_TOKEN']`，与 `md5(rawPath . 北京日期 . gateway_salt)` 比对，
  容忍今天/昨天两个日期（跨零点）。`hash_equals` 比较。
- 失败 → `http_response_code(404)` + 极简 HTML + exit，**不写任何日志、不进框架**。
- 该校验**独立于 `enable` 总开关**（总开关是行为规则的 kill switch，A 层是结构性边界）。

## B 层：JS 挑战签名 cookie

### cookie 格式

- 名称 `__vt`（可配），`path=/`，`max-age=86400`。
- 值：**最多 8 个 token 逗号拼接，最新在前**。单个 token = `md5(rawPath + 北京日期 + vt_salt)`（32 位小写 hex）。
- 多 token 列表解决路径绑定的核心痛点：多标签页/来回导航时，旧路径 token 仍在 cookie 里，
  不会每切一个页面就重新挑战。8 个 × 33 字符 ≈ 264 字节，远小于 cookie 上限。
- JS 种 cookie 时：读旧值 → 去掉与新 token 重复项 → 新 token 置前 → 截断到 8 个 → 写回。

### 校验逻辑（block.class.php 新增 `signed_token_ok()`）

1. 确定目标路径：
   - GET 页面导航：当前请求的 raw path（`parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH)`）。
   - XHR（有 `X-Requested-With`）或 POST：取 `Referer` 的 raw path（XHR/表单从页面发起，
     referer = 种下 cookie 的那个页面）。无 Referer → 校验失败。
2. 拆 cookie 中的 token 列表，任一 token 等于 `md5(目标路径 + 今天|昨天 + vt_salt)` 即通过。
3. 全程 `hash_equals`，日期用 `gmdate('Ymd', time() + 28800 ± 86400)`。

### 与现有白名单/规则的集成（whitelisted() 与 check() 改造）

- `whitelist_cookie` 分支：`vt_enable` 开启时改为只认 `signed_token_ok()`（返回 `'signed_cookie'`）；
  关闭时维持原行为（任意 Cookie 放行）——即回退开关。
- `whitelist_ajax` 分支：`vt_enable` 开启时要求 `signed_token_ok()`（内部已按 referer 路径校验）；
  关闭时维持原行为。
- spider_ip / spider_ua 白名单：**不动**，蜘蛛不执行 JS，必须直接放行保 SEO。
- `check()` 中，`matched_rule()` 之后新增终局处理（仅 `vt_enable` 时）：
  - 未命中任何白名单、也未命中任何 R 规则的 GET 请求 → 输出挑战页（404 状态 + JS）。
  - 未命中白名单的 XHR/POST → 纯 404 exit（挑战页对 XHR 无意义，POST 重载会丢 body）。
  - 命中 R 规则 → 维持现有 403 行为不变（垃圾流量走便宜的 403，不浪费挑战页）。

### 挑战页（block.class.php 新增 `challenge()`）

- HTTP 状态 **404**（用户明确要求；真浏览器照常执行 JS，扫描器/采集器只看到 404）。
- 响应头：`Content-Type: text/html; charset=utf-8`、`Cache-Control: no-store`（防缓存 404）。
- 零外部资源，内联：
  - 一段紧凑 md5 JS 实现（公有域实现，按字节处理 charCode & 0xFF）；
  - 服务端渲染的 base64 payload = `rawPath + 北京日期`（base64 规避引号/特殊字符注入；
    日期由服务端定，**不使用客户端日期**，规避访客时区差异；JS 里按"末尾 8 位是日期"拆分）；
  - 混淆后的盐（拆 3 段、分别变形存储，运行时拼接——抬高逆向成本，非密码学机密）；
  - 逻辑：`tok = md5(atob(payload) + salt)` → 按上文规则合并进 `__vt` cookie → `location.replace(location.href)`。
- 使用 `location.replace` 而非 `reload`，避免后退键死循环。
- 被挑战的请求**不写 visit_ip / visit_header 日志**（与现有"被拦截不落日志"策略一致）；
  `log_block = true` 时以规则名 `VT_challenge` 记入 blocked 日志，便于观察挑战量。

### 跨零点 / 时区一致性

- 所有日期计算统一为"UTC 秒 + 28800 后取 Ymd"，三端（Lua/PHP/挑战页服务端渲染）一致，
  与容器 TZ、PHP date.timezone、访客本地时区全部解耦。
- 校验端一律容忍 {今天, 昨天} 两个日期，覆盖：nginx→PHP 跨零点、挑战页→重载跨零点、
  cookie 里昨天种下的 token 今天早晨仍可用（列表里的旧 token 自然过期淘汰）。

## 配置项（block_rule.conf.php 新增，含说明注释）

```php
'gateway_token_enable' => true,   // A 层开关
'gateway_salt'         => '<32位随机串>',  // 仅存在于 nginx conf 与本文件，服务端机密
'vt_enable'            => true,   // B 层开关（false 时 cookie/ajax 白名单回退旧行为）
'vt_salt'              => '<32位随机串>',  // 会混淆后出现在挑战页 JS 中，视为半公开
'vt_cookie'            => '__vt',
'vt_max_tokens'        => 8,
```

两个盐必须不同。生成方式：`md5(uniqid(mt_rand(), true))` 取 32 位。

## 修改文件清单

1. `e:\dnmp\services\openresty\conf.d\chanpin818.cc.conf` —— A 层 lua + fastcgi_param（约 8 行）。
2. `E:\svn\chanpin818\base\lib\block.class.php` —— `verify_gateway()` / `signed_token_ok()` /
   `challenge()` / `not_found()` / 内联 md5 JS 模板 / `whitelisted()` 与 `check()` 改造。
   保持 PHP 5.x 兼容（无 `??`、无短数组）、不依赖框架、判定过程零输出（沿用类头约束）。
3. `E:\svn\chanpin818\block_rule.conf.php` —— 新配置项 + 按现有风格写明判据/实测依据/逃逸面注释。
4. `E:\svn\chanpin818\public\index.php` —— **仅移动调用位置**：现调用点（第 55-60 行）在
   `my.conf` 加载和 `init_router()` 之后，若这两步提前 exit，token 关卡不会执行；且本地实测
   框架后续依赖缺失时站点 500。将 `block::clean_logs(); block::check();`（连同注释）移到两个
   require 之后、`my.conf` 加载之前（check() 只依赖 APP_ROOT 与 $_SERVER，实测可安全前移，
   这也更符合 block 类头部"极早期调用"的设计约束）。逻辑本身不动。

## 已知逃逸面 / 限制（诚实记录）

- 无头浏览器（Puppeteer/Playwright）会自动执行挑战页并透明拿到 cookie。
  B 层对它们的价值：每个新路径请求量翻倍、失去 HTTP 级重放、cookie 白名单洞被堵上后
  仍要面对 R5/R6/R8/R9。彻底对抗需行为类规则（后续迭代）。
- `vt_salt` 可被逆向（混淆只是抬高成本）。盐泄露 = 换盐重启挑战（所有访客重新闪刷一次，无其他损失）。
- 跨站 Referer 伪造 + 有效 cookie 可通过 XHR/POST 校验——与现状（whitelist_ajax 无条件放行）
  相比已严格收紧，残余风险记录在案。
- 多标签页超过 8 个不同路径同时活跃时，最旧 token 被淘汰，对应标签页下次导航会重新挑战一次。
- 禁用 JS 的真人会看到 404（现状下这类访客占比可忽略）。
- `visit_header_*.log` 会记录 Cookie 头（含 `__vt` token），日志若泄露 = 当日当路径可重放。
  **实施时实测修正**：openresty 容器实际挂载了 `/e/ → /www`（compose 片段此前看漏），
  日志文件真实存在 → `if (!-e)` 为假 → 不经 rewrite 直接被 nginx 静态命中（实测 200 可下载），
  PHP 层 `deny_log_access` 拦不到。已在 `chanpin818.cc.conf` 增加三个日志拒绝 location
  （与站点根 `nginx_log_deny.conf` 同内容，正则加引号避免 nginx 把 `{8}` 解析为块起始），
  实测三类日志 URL 均 403。PHP 层 `deny_log_access` 保留作双保险（覆盖文件不存在的日期）。
- 本地 dnmp 环境框架依赖不全，过关卡后的请求预期返回 500（系统错误页）而非 200，
  端到端断言以"非 404 = 已过关卡"为准。
- A 层依赖生产 nginx 与本仓库配置一致部署；若生产端未同步 conf 改动而 PHP 已上线，
  全站 404 —— 部署顺序：**先 nginx（conf + reload），验证 `X_VERIFY_TOKEN` 到达 PHP，再上线 PHP 代码**。
  （PHP 侧 `gateway_token_enable` 可先置 false 上线，nginx 验证通过后再开。）

## 测试要点

1. `curl -H 'Host: www.chanpin818.cc' http://127.0.0.1/gs-czsmzfsm.html`（无 cookie）
   → 404 + 挑战页 HTML；从响应中解出 payload，本地算 md5 → 带 `Cookie: __vt=<tok>` 重放 → 200 正文。
2. 带伪造 `Cookie: x=1` → 仍 404 挑战（验证旧洞已堵）。
3. `-A Baiduspider` → 直接 200（蜘蛛白名单）。
4. XHR：带签名 cookie + `X-Requested-With` + Referer=页面路径 → 200；去掉 cookie → 404 纯文本。
5. A 层负向：临时注释 `fastcgi_param` 行 reload → 全站 404；恢复 → 正常。
6. 真实浏览器：首访一次闪刷后正常浏览；多标签来回切换不重复挑战。
7. 跨零点：手工把系统时间/偏移模拟昨日 token → 仍通过（±86400 分支）。
