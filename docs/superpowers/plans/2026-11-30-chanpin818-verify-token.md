# chanpin818 双层校验 token 实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 为 chanpin818.cc 建立双层 token 关卡：A 层 nginx 内部签名参数（防绕过 nginx），B 层 JS 挑战签名 cookie（拦经 nginx 进来的非真实用户），未通过一律 404。

**Architecture:** nginx（OpenResty Lua）在 fastcgi 转发时注入 `X_VERIFY_TOKEN = md5(rawPath+北京日期+gateway_salt)`；PHP 侧全部逻辑集成进现有 `block.class.php`（配置驱动，`block_rule.conf.php` 控制开关与盐）：先校验 A 层参数，再把 `whitelist_cookie/whitelist_ajax` 升级为只认签名 cookie `__vt`，终局对未知 GET 请求输出 404 状态 + 内联 JS 挑战页（浏览器算 `md5(rawPath+日期+vt_salt)` 种 cookie 后自动重载）。

**Tech Stack:** OpenResty（set_by_lua_block / ngx.md5）、PHP 5.x 兼容语法（运行于 7.4 容器）、原生 JS（内联 md5）、node（仅测试）、curl（e2e）。

**Spec:** `e:\dnmp\docs\superpowers\specs\2026-11-30-chanpin818-verify-token-design.md`

## Global Constraints

- **PHP 5.x 兼容**：不用 `??`、短数组 `[]`、标量类型 hint；`hash_equals`（≥5.6）可用；数组一律 `array()`。
- **block 类约束**（类头注释既有承诺）：不依赖框架、判定过程零输出、策略全部来自 `block_rule.conf.php`。
- **token 公式**：`md5(rawPath + Ymd + salt)` 小写 hex。`rawPath` = `$_SERVER['REQUEST_URI']` 中 `?` 之前的**原始（不解码）路径**，空则 `/`。
- **北京日期**：PHP `gmdate('Ymd', time() + 28800)`；Lua `os.date("!%Y%m%d", ngx.time() + 28800)`；挑战页日期由服务端渲染进 payload，**绝不取客户端日期**。校验一律容忍 `$off ∈ {0, -86400}`。
- **cookie**：名 `__vt`（可配），值 = token 以 `.` 连接（RFC6265 cookie-octet 不含逗号），最新在前，JS 侧上限 8 个，PHP 校验最多遍历 16 个；`path=/; max-age=86400`。
- **挑战页**：HTTP 404、`Cache-Control: no-store`、零外部资源、`location.replace(location.href)`。
- **盐混淆契约**（browser_sim 测试依赖，必须逐字实现）：payload 以 `var p='<base64(rawPath+Ymd)>';` 输出；盐 3 等分（32 位盐 → 11/11/10），每段 `strrev` 后 base64，以 `var s=['<b64>','<b64>','<b64>'];` 输出；JS 还原：每段 `atob` → 反转 → 拼接。JS 全局 md5 函数名固定为 `vt_md5`（按字节 `charCodeAt(i) & 0xFF` 处理）。
- **不动**：R1-R9 规则逻辑、`forbidden()`、spider 白名单分支、`clean_logs()`。
- **lint 纪律**：每次修改 `block.class.php` / `index.php` / `block_rule.conf.php` 后立即 `docker exec php php -l /www/svn/chanpin818/<file>`，必须 No syntax errors（工作副本即挂载即生效，语法错误 = 线上 500）。
- **提交纪律**：`E:\svn\chanpin818` 是 SVN 工作副本，**一律不 commit**（留给用户审查后自行提交）；`e:\dnmp` 是 git（分支 my），只在 Task 5 末尾提交一次，commit message 不加任何 Co-Authored-By/署名行（用户全局规则）。
- **本地基线**：站点框架依赖不全，过关卡后的请求返回 500（系统错误页）属正常；e2e 断言一律以"非 404 = 过关卡"为准。容器路径 `/www/svn/chanpin818` = 宿主 `E:\svn\chanpin818`。

## Review Focus

1. **跨零点/时钟偏差**：昨天的 token 必须仍被接受，否则每天 0 点误杀全部在线用户 → Task 1 `gateway_valid_yesterday`、Task 2 `stok_valid_yesterday`。
2. **特殊字符路径**（中文、引号、百分号编码）：挑战页不得被路径内容破坏（JS 注入/断裂），payload 必须字节级往返一致 → Task 3 `challenge_payload_special_chars` + node 向量含高字节/中文 + Task 5 browser_sim 用中文路径跑一遍。
3. **站内 AJAX / POST 表单**：路径绑定不得打断站内交互；XHR/POST 按 Referer 路径校验，无 Referer 时纯 404（绝不回挑战页，POST 重载丢 body）→ Task 2 referer 系列 case、Task 4 `int_xhr_*` / `int_post_*`。
4. **回退开关**：`vt_enable=false` 时 `whitelisted()` 必须与现网行为逐位等价（任意 Cookie 放行、任意 XHR 放行）；`gateway_token_enable=false` 时 A 层完全透明 → Task 4 `int_vt_off_regression_*`、Task 1 `gateway_disabled`。
5. **多标签页/回退导航**：cookie 多 token 列表任一匹配即放行，避免真人反复闪刷 → Task 2 `stok_multi_token_*`、`stok_over_cap`。
6. **CLI/cron 误伤**：`PHP_SAPI==='cli'` 且未定义 `VT_TESTING` 时 A/B 层全部跳过（cli.php 不受影响）→ Task 1 `gateway_cli_skip`。

---

### Task 1: 测试基建 + A 层（verify_gateway）

**Files:**
- Modify: `E:\svn\chanpin818\block_rule.conf.php`（末尾 `log_keep_days` 之前追加配置段）
- Modify: `E:\svn\chanpin818\base\lib\block.class.php`（新增方法 + `check()` 头部一行）
- Create: `E:\svn\chanpin818\tests\vt\run.php`、`tests\vt\case.php`、`tests\vt\harness.php`、`tests\vt\cases\*.php`、`tests\vt\tmp\`（空目录，放临时产物）

**Interfaces:**
- Produces（后续任务依赖，签名逐字固定）:
  - `block::verify_gateway()` — public static，void；失败时 `self::not_found()` 终止。
  - `block::not_found()` — private static，void；`http_response_code(404)` + `Content-Type: text/html; charset=utf-8` + 输出含字面量 `404 Not Found` 的极简 HTML + `exit`。
  - `block::raw_path()` — private static，返回 string：`$_SERVER['REQUEST_URI']` 按 `?` 截断的路径部分（原始字节，不 urldecode），缺失/为空时 `'/'`。
  - `block::bj_date($offset = 0)` — private static，返回 string：`gmdate('Ymd', time() + 28800 + $offset)`。
  - 测试基建：`tests/vt/harness.php` 提供
    - `vt_conf(array $overrides = array())` — 在 `sys_get_temp_dir()` 下建唯一目录写入 `block_rule.conf.php`（默认值见 Step 1），返回该目录路径（用作 APP_ROOT）；
    - `vt_server(array $kv)` — 批量写 `$_SERVER`；
    - `vt_tok($path, $salt, $offset = 0)` — `md5($path . gmdate('Ymd', time() + 28800 + $offset) . $salt)`；
    - `vt_cookie(array $tokens)` — `implode('.', $tokens)`。
  - 常量：`GATEWAY_SALT = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'`（32 个 a，仅测试用）；`VT_SALT = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'`（32 个 b，仅测试用）。

- [ ] **Step 1: 配置键落地（先以关闭状态进现网文件）**

在 `block_rule.conf.php` 的 `log_keep_days` 条目之前追加（值先全 false，注释按该文件既有风格写明判据与回退方式，正文实现时补全）：

```php
'gateway_token_enable' => false,  // A 层：nginx 内部 token 校验（Task 5 验证后改 true）
'gateway_salt'         => '',      // A 层盐：仅存在于 nginx conf 与本文件（Task 5 生成填入）
'vt_enable'            => false,  // B 层：JS 挑战签名 cookie（Task 5 验证后改 true）
'vt_salt'              => '',      // B 层盐：混淆后出现在挑战页 JS，视为半公开（Task 5 生成填入）
'vt_cookie'            => '__vt',
'vt_max_tokens'        => 8,
```

测试默认配置（写入 `harness.php` 的 `vt_conf` 默认值，与现网文件无关）：上述 6 键全开（两个 enable=true、盐用上面 32a/32b 常量），外加 `enable=true, trust_proxy=false, whitelist_cookie=true, whitelist_ajax=true, whitelist_spider_ua=true, spider_ip_prefix=array(), deny_log_access=true, log_block=false, r1_proxy_auth=true, r2_ip_prefix=array(), r3_thin_header=false, r4_empty_ua=true, r5_zstd_mismatch=false, r6_no_brotli=false, r8_platform_mismatch=false, r9_block_foreign=false, log_keep_days=3`。

Run: `docker exec php php -l /www/svn/chanpin818/block_rule.conf.php` → No syntax errors。

- [ ] **Step 2: 测试基建三件套**

- `case.php`：`argv[1]` = case 名 → `require __DIR__.'/harness.php'` → `require __DIR__.'/cases/'.$argv[1].'.php'`（case 文件名白名单校验：`preg_match('/^[a-z0-9_]+$/', $argv[1])`，防路径注入）。
- 每个 case 文件职责：`define('VT_TESTING', 1)`（`gateway_cli_skip` 除外）→ `define('APP_ROOT', vt_conf(...))` → `require dirname(dirname(__DIR__)).'/base/lib/block.class.php'` → `vt_server(...)` 布置请求 → `ob_start()` + `register_shutdown_function`（取 `ob_get_clean()`，按 case 断言输出含/不含指定标记，打印 `PASS <name>` 或 `FAIL <name>: <原因>` 并 `exit(fail?1:0)`）→ 调用被测方法 → 未 exit 则打印 `DONE`（shutdown 里见 DONE 且无异常输出 = 未终止 = 通过类断言）。
- `run.php`：`$cases = glob(__DIR__.'/cases/*.php')` 取 basename；逐个 `proc_open('php '.escapeshellarg(__DIR__.'/case.php').' '.escapeshellarg($name))`（容器内 php 在 PATH），透传子进程 stdout，统计 exit code；末尾打印 `TOTAL n PASS x FAIL y`；有 FAIL 则 `exit(1)`。

Run（此时 cases 目录为空或只有 sanity case）: `docker exec php php /www/svn/chanpin818/tests/vt/run.php` → `TOTAL ... FAIL 0`。先写一个 `sanity.php` case（vt_conf 可写、block 类可加载、`block::bj_date()` 返回 8 位数字）验证基建本身。

- [ ] **Step 3: 写 A 层失败测试（7 个 case 文件）**

`cases/` 下新建，每个 case 的布置与断言：

| case | $_SERVER 布置 | 调用 | 断言 |
|---|---|---|---|
| `gateway_valid_today.php` | `REQUEST_URI=/gs-czsmzfsm.html`，`X_VERIFY_TOKEN=vt_tok('/gs-czsmzfsm.html', GATEWAY_SALT)` | `block::verify_gateway()` | DONE（未终止） |
| `gateway_valid_yesterday.php` | 同上但 token 用 `vt_tok(..., -86400)` | 同上 | DONE |
| `gateway_missing.php` | 只有 REQUEST_URI，无 X_VERIFY_TOKEN | 同上 | shutdown 输出含 `404 Not Found` |
| `gateway_wrong.php` | `X_VERIFY_TOKEN=deadbeef...`（32 位假 hex） | 同上 | 输出含 `404 Not Found` |
| `gateway_disabled.php` | `vt_conf(array('gateway_token_enable'=>false))`，无 token | 同上 | DONE |
| `gateway_cli_skip.php` | **不 define VT_TESTING**，无 token | 同上 | DONE |
| `gateway_query_strip.php` | `REQUEST_URI=/gs-czsmzfsm.html?a=1&b=%2F`，token 按 `/gs-czsmzfsm.html` 算 | 同上 | DONE |

Run: `docker exec php php /www/svn/chanpin818/tests/vt/run.php`
Expected: 除 sanity 外 7 个全 FAIL（方法不存在 → fatal，run.php 记 FAIL）。

- [ ] **Step 4: 实现 A 层**

`block.class.php` 新增（位置：`forbidden()` 之后、`clean_logs()` 之前）：

```php
public static function verify_gateway()   // 签名见 Interfaces；流程：
// 1. PHP_SAPI === 'cli' 且 !defined('VT_TESTING') → return
// 2. conf['gateway_token_enable'] 为空 → return
// 3. $given = isset($_SERVER['X_VERIFY_TOKEN']) ? strtolower(trim(...)) : ''
// 4. $path = self::raw_path()
// 5. foreach (array(0, -86400) as $off)：hash_equals(md5($path.self::bj_date($off).$conf['gateway_salt']), $given) 命中 → return
//    （先 preg_match('/^[a-f0-9]{32}$/', $given) 过滤，避免对垃圾值做 md5）
// 6. self::not_found()
private static function not_found()       // 见 Interfaces
private static function raw_path()        // 见 Interfaces；strtok($uri,'?') 或 explode 均可，注意 '0' 假值陷阱用 !== false 判断
private static function bj_date($offset = 0)
```

`check()` 第一行插入 `self::verify_gateway();`（在 `$conf = self::conf();` 之前——A 层独立于 `enable` 总开关，见 spec）。

Run: `docker exec php php -l ...block.class.php` → No syntax errors；
Run: `docker exec php php /www/svn/chanpin818/tests/vt/run.php` → 全部 PASS。

- [ ] **Step 5: 现网回归确认**

Run: `curl -s -o /dev/null -w "%{http_code}\n" -H "Host: www.chanpin818.cc" http://127.0.0.1/gs-czsmzfsm.html`
Expected: `500`（与基线一致——gateway_token_enable=false，A 层透明，请求照旧走到框架）。

---

### Task 2: B 层校验核心（signed_token_ok）

**Files:**
- Modify: `E:\svn\chanpin818\base\lib\block.class.php`
- Create: `E:\svn\chanpin818\tests\vt\cases\stok_*.php`（11 个）

**Interfaces:**
- Consumes: Task 1 的 `raw_path()` / `bj_date()` / `header()`（既有）/ harness 全部助手。
- Produces:
  - `block::signed_token_ok()` — private static，返回 bool。逻辑契约：
    1. `conf['vt_enable']` 为空 → `false`；
    2. 目标路径：请求是 XHR（`header('X-Requested-With') !== null`）或 `REQUEST_METHOD === 'POST'` → 取 `header('Referer')` 的 path 部分（`parse_url(..., PHP_URL_PATH)`，原始字节；Referer 缺失或无 path → `false`）；否则 → `raw_path()`；
    3. 从 `$_SERVER['HTTP_COOKIE']` 手工解析 `conf['vt_cookie']` 名的值（不依赖 `$_COOKIE`；按 `; ` 拆分，`rawurldecode` 值），按 `.` 拆 token，**最多前 16 个**参与校验；
    4. 任一 token（须先过 `/^[a-f0-9]{32}$/` 形检）与 `md5(目标路径 . bj_date($off) . conf['vt_salt'])`（`$off ∈ {0,-86400}`）`hash_equals` 相等 → `true`；全不中 → `false`。
  - 后续 Task 3/4 依赖该方法名与"XHR/POST 用 referer 路径"这一契约。

- [ ] **Step 1: 写失败测试（11 个 case）**

所有 case 调 `block::signed_token_ok()`（反射不可用于 private？——PHP 可用 `ReflectionMethod` 置 accessible；**决定：测试里用 ReflectionMethod 调私有方法**，harness 加助手 `vt_call($class, $method, $args=array())`）。断言 DONE 行后附 `RESULT:1`（true）或 `RESULT:0`（false）——case 文件在调用返回后 `echo 'RESULT:'.var_export($ret,true===... )`，shutdown 断言 RESULT 值。

| case | 布置 | 期望 |
|---|---|---|
| `stok_valid_today` | GET `/a.html`，Cookie `__vt=vt_tok('/a.html',VT_SALT)` | true |
| `stok_valid_yesterday` | 同上，token offset -86400 | true |
| `stok_multi_token_second` | Cookie `__vt=<tokX>.<tok('/a.html')>.<tokY>`（3 个 token，第 2 个匹配） | true |
| `stok_over_cap` | 17 个 token，仅第 17 个匹配 | false |
| `stok_garbage_cookie` | Cookie `x=1; PHPSESSID=abc`（无 `__vt`） | false |
| `stok_bad_hex` | Cookie `__vt=ZZZZ...`（32 位非 hex） | false |
| `stok_wrong_path` | Cookie 是 `/b.html` 的 token，请求 `/a.html` | false |
| `stok_xhr_referer` | `REQUEST_URI=/product-getClick-3`，`REQUEST_METHOD=GET`，`HTTP_X_REQUESTED_WITH=XMLHttpRequest`，`HTTP_REFERER=http://www.chanpin818.cc/a.html?x=1`，Cookie 为 `/a.html` token | true |
| `stok_xhr_no_referer` | 同上但无 Referer | false |
| `stok_post_referer` | `REQUEST_METHOD=POST`，`REQUEST_URI=/inquiry-save`，Referer `.../a.html`，Cookie 为 `/a.html` token | true |
| `stok_disabled` | `vt_conf(array('vt_enable'=>false))`，合法 token | false |

Run: `docker exec php php /www/svn/chanpin818/tests/vt/run.php` → 新增 11 个全 FAIL。

- [ ] **Step 2: 实现 `signed_token_ok()`**

按 Interfaces 契约实现；cookie 解析写成 private 助手 `block::cookie_value($name)`（返回 string|null，Task 3 不再需要但保持可读）。注意 PHP5 兼容与 `strtok`/`parse_url` 假值陷阱。

Run: `docker exec php php -l ...` → OK；`docker exec php php /www/svn/chanpin818/tests/vt/run.php` → 全部 PASS。

---

### Task 3: 挑战页 + JS md5（challenge）

**Files:**
- Modify: `E:\svn\chanpin818\base\lib\block.class.php`（`const VT_MD5_JS`、`challenge()`、`vt_salt_js()`）
- Create: `E:\svn\chanpin818\tests\vt\cases\challenge_*.php`（2 个）、`tests\vt\dump_md5js.php`、`tests\vt\md5_vectors.php`、`tests\vt\md5_driver.js`、`tests\vt\browser_sim.js`

**Interfaces:**
- Consumes: Task 1/2 的 `raw_path()`、`bj_date()`、conf 键。
- Produces:
  - `block::VT_MD5_JS` — class const（PHP5 隐式 public），内容为定义全局函数 `function vt_md5(s){...}` 的 JS 源码字符串，按字节处理（`charCodeAt(i)&0xFF`），返回 32 位小写 hex。实现自选（如 Joseph Myers BSD 版移植），正确性由 node 向量测试钉死。
  - `block::challenge()` — private static，void，`exit` 终止。输出契约（browser_sim/case 依赖，逐字固定）：
    - `http_response_code(404)`；`Content-Type: text/html; charset=utf-8`；`Cache-Control: no-store`；
    - HTML 内联单个 `<script>`，依次含：`VT_MD5_JS` 源码；`var p='<base64_encode(raw_path().bj_date(0))>';`；`var s=['<b64段1>','<b64段2>','<b64段3>'];`（`vt_salt_js()` 生成：盐 3 等分 11/11/10，每段 `base64_encode(strrev($chunk))`）；还原表达式 `s.map(function(x){return atob(x).split('').reverse().join('');}).join('')`；合并旧 cookie 逻辑（读 `document.cookie` 中 `__vt`，按 `.` 拆，新 token 去重后置前，截断到 `conf['vt_max_tokens']` 个，`join('.')` 写回，属性 `;path=/;max-age=86400`）；`location.replace(location.href);`。
  - `tests/vt/dump_md5js.php` — 宿主 php 运行：`<?php define('VT_TESTING',1); define('APP_ROOT', __DIR__); require dirname(__DIR__).'/base/lib/block.class.php'; echo block::VT_MD5_JS;`（APP_ROOT 指到 tests/vt，conf() 读不到文件返回空数组即可——只取 const，不触发 conf）。
  - `tests/vt/browser_sim.js` — node ≥18：`node browser_sim.js <dumped_js路径> <host头> <路径>`；用 `http.request`（**不能用 fetch**，fetch 禁止改 Host 头）向 `127.0.0.1:80` 发 GET；断言①状态 404 且 body 含 `location.replace`；②按 Global Constraints 的混淆契约正则提取 `p` 与 `s` 三段（正则固定：`/var p='([^']*)'/`、`/var s=\['([^']*)','([^']*)','([^']*)'\]/`）；③`eval` dumped js 得 `vt_md5`，算 `tok = vt_md5(Buffer.from(p,'base64').toString('binary') + salt还原串)`；④带 `Cookie: __vt=<tok>` 重发同路径 → 状态 ≠ 404 → 打印 `SIM PASS`，否则 `SIM FAIL <详情>` exit 1。

- [ ] **Step 1: PHP 侧失败测试（2 个 case）**

| case | 布置 | 断言（shutdown 输出） |
|---|---|---|
| `challenge_body_markers` | `vt_call` 调 `challenge()`，REQUEST_URI `/gs-czsmzfsm.html` | 含 `var p='`、`var s=[`、`vt_md5`、`location.replace`、`__vt`；且 `base64_decode(提取的p) === '/gs-czsmzfsm.html'.gmdate('Ymd',time()+28800)`；且 body 中**不含**明文 VT_SALT（32b 串） |
| `challenge_payload_special_chars` | REQUEST_URI `/%E4%B8%AD%22a'.html`（中文+引号+单引号的百分号编码形态） | 提取的 p 可 base64 解码且 === raw_path().bj_date；`<script>` 内不含裸单引号断裂（payload/盐段只含 base64 字符集：`preg_match` 校验提取段） |

Run: `docker exec php php /www/svn/chanpin818/tests/vt/run.php` → 新 2 个 FAIL。

- [ ] **Step 2: 实现 `VT_MD5_JS` / `vt_salt_js()` / `challenge()`**

按 Interfaces 契约。JS 模板用单引号 PHP 字符串拼接（heredoc 亦可，但注意 `$` 转义）。`challenge()` 调用点本任务不接（Task 4 接线），仅方法可用。

Run: lint OK；`docker exec php php /www/svn/chanpin818/tests/vt/run.php` → 全部 PASS。

- [ ] **Step 3: JS md5 正确性（node 向量测试）**

- `md5_vectors.php`（宿主 php）：输出 JSON 数组，每项 `{b64: base64_encode($s), md5: md5($s)}`，向量集：`''`、`'abc'`、55/56/63/64/119/120 个 `'a'`（padding 边界）、`random_bytes(33)` 高字节串 ×3、`'/gs-czsmzfsm.html'.gmdate('Ymd',time()+28800).VT_SALT字面值`、`'中文路径20261130'`（UTF-8 原始字节）。
- `md5_driver.js`：argv = [dumped_js, vectors.json]；`eval(fs.readFileSync(...))` 得 `vt_md5`；逐项 `vt_md5(Buffer.from(b64,'base64').toString('binary')) === md5`；打印每个失败向量；全过打印 `MD5 PASS (n vectors)`。

Run（宿主 git-bash）:
```bash
mkdir -p E:/svn/chanpin818/tests/vt/tmp
php E:/svn/chanpin818/tests/vt/dump_md5js.php > E:/svn/chanpin818/tests/vt/tmp/vtmd5.js
php E:/svn/chanpin818/tests/vt/md5_vectors.php > E:/svn/chanpin818/tests/vt/tmp/vectors.json
node E:/svn/chanpin818/tests/vt/md5_driver.js E:/svn/chanpin818/tests/vt/tmp/vtmd5.js E:/svn/chanpin818/tests/vt/tmp/vectors.json
```
Expected: `MD5 PASS (n vectors)`，exit 0。（先跑一次确认 FAIL——VT_MD5_JS 未实现时 dump 为空/报错，即是 Step 1 的"红"。）

---

### Task 4: 白名单/check() 集成 + index.php 前移

**Files:**
- Modify: `E:\svn\chanpin818\base\lib\block.class.php`（`whitelisted()` 两个分支、`check()` 终局）
- Modify: `E:\svn\chanpin818\public\index.php`（仅移动 6 行调用块）
- Create: `E:\svn\chanpin818\tests\vt\cases\int_*.php`（12 个）

**Interfaces:**
- Consumes: `signed_token_ok()`（Task 2）、`challenge()` / `not_found()`（Task 1/3）。
- Produces（行为契约，Task 5 e2e 依赖）:
  - `whitelisted()` cookie 分支：`whitelist_cookie` 开启时——`vt_enable` 开 → `signed_token_ok()` 为真才返回 `'signed_cookie'`；`vt_enable` 关 → 维持原样（任意 Cookie 返回 `'cookie'`）。
  - `whitelisted()` ajax 分支：`whitelist_ajax` 开启且有 `X-Requested-With` 时——`vt_enable` 开 → `signed_token_ok()` 为真才返回 `'ajax_signed'`；关 → 原样返回 `'ajax'`。
  - spider_ip / spider_ua 分支**不动**。
  - `check()` 终局：`matched_rule()` 之后，若未命中白名单且未命中规则且 `vt_enable` 开 → XHR（有 X-Requested-With）或 POST → `self::not_found()`；其余 → `self::challenge()`。命中规则 → 原 403 流程不变。`enable=false` 时整个 B 层不跑（A 层已在其前执行）。
  - `index.php`：`block::clean_logs(); block::check();` 连同两行中文注释，从现位置（`ISMOBILE`/`HOST_URL` 定义之后）整体上移到 `require block.class.php` 行之后、`define('APP_SYSTEM_SAAS'...)` 之前；原位置删除。

- [ ] **Step 1: 写集成失败测试（12 个 case，全走 `block::check()`，REMOTE_ADDR 一律 `172.18.0.9` 私网避开 R9 类干扰；UA 一律现代 Chrome 完整 UA 避开 R4）**

| case | 布置 | 断言 |
|---|---|---|
| `int_no_cookie_get` | GET `/a.html`，无任何 Cookie/头 | 输出含 `location.replace`（挑战页） |
| `int_fake_cookie_get` | 同上 + `Cookie: x=1` | 含 `location.replace`（旧洞已堵） |
| `int_signed_cookie_get` | 同上 + `__vt` 有效 token（当前路径） | DONE 无终止 |
| `int_spider_ua_get` | UA `Mozilla/5.0 (compatible; Baiduspider/2.0; ...)`，无 Cookie | DONE 无终止 |
| `int_xhr_signed` | XHR 头 + Referer `/a.html` + `__vt`=tok('/a.html')，REQUEST_URI `/product-getClick-3` | DONE |
| `int_xhr_unsigned` | XHR 头，无 Cookie | 输出含 `404 Not Found` 且**不含** `location.replace` |
| `int_post_signed` | POST + Referer `/a.html` + 有效 `__vt` | DONE |
| `int_post_unsigned` | POST，无 Cookie | 含 `404 Not Found` 不含 `location.replace` |
| `int_r4_beats_challenge` | GET，UA 置空，无 Cookie | 输出含 `403 Forbidden`（R 规则优先于挑战） |
| `int_vt_off_regression_cookie` | `vt_enable=false`，GET + `Cookie: x=1` | DONE（旧任意 Cookie 白名单行为） |
| `int_vt_off_regression_ajax` | `vt_enable=false`，XHR 头无 Cookie | DONE（旧 ajax 白名单行为） |
| `int_enable_off` | `enable=false`（gateway 仍开且 token 有效），无 Cookie GET | DONE（B 层随总开关关闭） |

Run: `docker exec php php /www/svn/chanpin818/tests/vt/run.php` → 新 12 个中除回归类外 FAIL。

- [ ] **Step 2: 实现集成**

按 Interfaces 契约改 `whitelisted()` / `check()`；`index.php` 移动调用块。
`check()` 改动保持最小 diff：现有 `matched_rule()`/`log_block`/`forbidden()` 段落原样保留，仅在其前后加白名单短路与终局分支。

Run: lint 两个文件 OK；`docker exec php php /www/svn/chanpin818/tests/vt/run.php` → 全部 PASS。

- [ ] **Step 3: 现网回归确认（开关仍全关）**

Run: `curl -s -o /dev/null -w "%{http_code}\n" -H "Host: www.chanpin818.cc" http://127.0.0.1/gs-czsmzfsm.html` → `500`（与基线一致，重构未改变现网行为）。

---

### Task 5: nginx A 层 + 开关翻转 + 端到端验证 + 提交

**Files:**
- Modify: `e:\dnmp\services\openresty\conf.d\chanpin818.cc.conf`（`location ~ [^/]\.php(/|$)` 内加 2 段）
- Modify: `E:\svn\chanpin818\block_rule.conf.php`（生成并填入两把真实盐、两个 enable 翻 true、按该文件风格补全注释块）

**Interfaces:**
- Consumes: 前 4 个任务全部产物。
- Produces: 上线态配置。nginx 段（逐字，盐占位 `<GATEWAY_SALT>` 用生成值替换）：

```nginx
    # A层校验token：md5(原始路径+北京日期+盐)，经 fastcgi 参数传给PHP（block::verify_gateway校验）
    # 参数名不带 HTTP_ 前缀：客户端伪造的 header 到达 PHP 一律是 HTTP_*，无法覆盖本参数
    set_by_lua_block $x_verify_token {
        local uri  = ngx.var.request_uri or "/"
        local path = uri:match("^[^?]*")
        if path == nil or path == "" then path = "/" end
        local date = os.date("!%Y%m%d", ngx.time() + 28800)
        return ngx.md5(path .. date .. "<GATEWAY_SALT>")
    }
```
以及同 location 内 `fastcgi_pass` 之后：`fastcgi_param X_VERIFY_TOKEN $x_verify_token;`

- [ ] **Step 1: 生成两把盐**

Run: `docker exec php php -r "echo md5(uniqid(mt_rand(),true)), PHP_EOL, md5(uniqid(mt_rand(),true)), PHP_EOL;"`
记录两行 32 位 hex：第 1 行 = `gateway_salt`（同时替换 nginx 段 `<GATEWAY_SALT>`），第 2 行 = `vt_salt`。

- [ ] **Step 2: 改 nginx conf 并热加载（先 nginx 后 PHP 开关，顺序不可反）**

按 Interfaces 的段落修改 `chanpin818.cc.conf`（此时 `gateway_token_enable` 仍为 false，注入参数对 PHP 透明，零风险）。
Run: `docker exec openresty openresty -t` → `syntax is ok` / `test is successful`；
Run: `docker exec openresty openresty -s reload`；
Run: `curl -s -o /dev/null -w "%{http_code}\n" -H "Host: www.chanpin818.cc" http://127.0.0.1/gs-czsmzfsm.html` → `500`（基线不变）。

- [ ] **Step 3: 开 A 层，正负向验证**

`block_rule.conf.php`：`gateway_salt` 填入、`gateway_token_enable => true`。lint OK。
Run: `curl ... /gs-czsmzfsm.html` → `500`（nginx 注入的 token 被 PHP 接受）。
负向：临时注释 conf 里 `fastcgi_param X_VERIFY_TOKEN` 行 → `docker exec openresty openresty -t && docker exec openresty openresty -s reload` → curl → **`404`**（A 层生效）→ 取消注释 → -t → reload → curl → `500` 恢复。

- [ ] **Step 4: 开 B 层，e2e 矩阵**

`vt_salt` 填入、`vt_enable => true`。lint OK。以下全部用 `curl -s -o <body文件> -w "%{http_code}" -H "Host: www.chanpin818.cc" http://127.0.0.1<路径>` 形态：

1. 无 cookie GET `/gs-czsmzfsm.html` → `404`，body 含 `location.replace`、`var p='`。
2. 伪造 cookie（`-H "Cookie: x=1"`）→ 仍 `404` + 挑战页。
3. 宿主 php 算有效 token：`php -r "echo md5('/gs-czsmzfsm.html'.gmdate('Ymd',time()+28800).'<vt_salt>');"`，带 `-H "Cookie: __vt=<tok>"` → **非 404**（500 = 过关卡）。
4. `-A "Mozilla/5.0 (compatible; Baiduspider/2.0; +http://www.baidu.com/search/spider.html)"` 无 cookie → 非 404（蜘蛛白名单）。
5. XHR：有效 cookie（`/a.html` 的 token 无——用第 3 步 token 对应路径作 Referer）+ `-H "X-Requested-With: XMLHttpRequest" -H "Referer: http://www.chanpin818.cc/gs-czsmzfsm.html"` 请求 `/product-getClick-3` → 非 404。
6. 中文路径全链路（browser_sim，覆盖 Review Focus #2）：
   Run: `php E:/svn/chanpin818/tests/vt/dump_md5js.php > E:/svn/chanpin818/tests/vt/tmp/vtmd5.js && node E:/svn/chanpin818/tests/vt/browser_sim.js E:/svn/chanpin818/tests/vt/tmp/vtmd5.js www.chanpin818.cc /gs-czsmzfsm.html` → `SIM PASS`；
   再跑一次路径换成 `/%E4%B8%AD%E6%96%87.html` → `SIM PASS`（该路径经 nginx rewrite 后 REQUEST_URI 保持原始编码）。
7. 日志 URL 仍 403：`/visit_ip_20261130.log` → `403`（deny_log_access 先于挑战）。

- [ ] **Step 5: 真浏览器冒烟（用户执行，交付清单）**

浏览器访问 `http://www.chanpin818.cc/gs-czsmzfsm.html`（本机 hosts 或生产）：首次一次瞬间闪刷后正常出页；F12 见 `__vt` cookie（32hex 或多段 `.` 连接）；站内点链接进新路径各闪刷一次后正常；开两个标签页来回切换**不再**闪刷（多 token 列表生效）。

- [ ] **Step 6: 全量测试收尾 + git 提交（仅 dnmp 仓库）**

Run: `docker exec php php /www/svn/chanpin818/tests/vt/run.php` → `FAIL 0`；
Run: node 向量与 browser_sim 各再跑一遍 → PASS。
```bash
cd /e/dnmp
git add docs/superpowers/specs/2026-11-30-chanpin818-verify-token-design.md docs/superpowers/plans/2026-11-30-chanpin818-verify-token.md services/openresty/conf.d/chanpin818.cc.conf
git commit -m "feat(chanpin818): nginx注入A层校验token X_VERIFY_TOKEN"
```
（SVN 侧不提交。commit message 无署名行——用户全局规则。）

- [ ] **Step 7: 输出生产部署清单（写在交付消息里，不落文件）**

1. 生产 nginx：同步 `chanpin818.cc.conf` 改动（含真实 gateway_salt）→ `nginx -t` → reload；
2. 验证生产 `X_VERIFY_TOKEN` 到达 PHP（临时 phpinfo 或看 A 层负向日志）；
3. SVN 提交 PHP 侧改动（block.class.php / block_rule.conf.php〔gateway 开、vt 先关〕 / index.php / tests）并同步到生产 → 观察无误后翻 `vt_enable=true`；
4. 回退预案：`vt_enable=false`（B 层秒回旧行为）→ `gateway_token_enable=false`（A 层透明）→ 极端情况 `enable=false`（全部行为规则关，A 层仍在）。
5. 观察项：blocked 日志（`log_block=true` 时含 `VT_challenge`/`VT_reject` 计数）、真实用户反馈"页面闪一下"属预期、无头采集方预计 20 分钟~数小时内变招（历史节奏），下一轮迭代方向为行为类规则。

---

## Self-Review 记录

- **Spec 覆盖**：A 层（Task 1+5）、B 层校验（Task 2）、挑战页与 JS md5（Task 3）、白名单集成与 index.php 前移（Task 4）、盐生成/开关翻转/e2e/部署顺序（Task 5）、回退开关（各任务 flag case）、蜘蛛/AJAX/POST/跨零点/CLI/多标签（Review Focus 1-6 全部落到具体 case）。spec"已知逃逸面"为文档性内容，无实现任务，正常。
- **类型一致**：`verify_gateway/not_found/raw_path/bj_date/signed_token_ok/challenge/vt_call/vt_conf/vt_server/vt_tok/vt_cookie/VT_MD5_JS/vt_md5/vt_salt_js/cookie_value` 全文一致；cookie 分隔符 `.` 全文一致；挑战页标记 `var p='` / `var s=[` / `location.replace` 在 Task 3 契约、Task 4 断言、Task 5 browser_sim 三处一致。
- **步骤粒度**：每步一个可检查结果；测试先行（Task 1 Step 3 先红后绿，Task 2/3/4 同）；实现细节留给签名+断言，未誊抄方法体（challenge JS 仅钉契约标记与混淆算法，md5 实现自选、向量钉死）。
- **比例**：计划约为 spec 的 1.5 倍，主体是测试矩阵（该文件族的既有风格即"判据+实测"），可接受。
