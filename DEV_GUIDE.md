# KeyboxSync 开发与架构指南（DEV_GUIDE）

本文档面向在**另一台设备 / 新环境**继续维护、二开和发布 `KeyboxSync` 的开发者，完整记录了架构设计、核心实现原理、Android Shell 踩坑规范、本地调试与发版流程。

---

## 1. 项目定位与设计红线

`KeyboxSync` 是一个极简、单一职责的 Root 模块（兼容 KernelSU / BakaSU / SukiSU / APatch / Magisk）：

* **只做两件事**：
  1. 自动维护有效的 `keybox.xml`（供 `TEESimulator` / `TrickyStore` / `TEESimulator-RS` 热加载，或写入 **YAAP 原生 `Settings.Secure.keybox_data`**）；
  2. 可选（默认开启）直连 Google 官方自动维护 PIF 指纹（兼容 `PlayIntegrityFork`、`PlayIntegrityFix` / `PIF-Inject`，以及 **YAAP 原生 `CertifiedPropsOverlay` + 0 挂载动态 RRO**，具备版本比对与防倒退机制）。
* **四条硬红线（二开请继续遵守）**：
  1. **0 系统挂载**：绝不引入 `system/` 目录或任何 overlay/bind mount；
  2. **0 全局属性篡改**：绝不调用 `resetprop` 修改全局 `ro.build.*` / `ro.boot.vbmeta.digest`（由 `TEESimulator` 自己管理 `applyProperties`，由 Zygisk PIF 模块负责进程内指纹注入）；
  3. **0 第三方二进制依赖**：只使用 Root 管理器自带的 `busybox`（支持原生 TLS `wget`、`awk`、`sed`、`od`、`base64`、`tac`），不依赖 Termux、`curl`、`openssl`、`jq`；
  4. **绝不执行远程代码**：同步上游源定义时，只做严格白名单正则提取，严禁 `source`/`eval` 远程脚本。

---

## 2. 架构与数据流

```mermaid
flowchart TD
    A["service.sh (后台守护: sleep 300 + 挂钟比对)"] -->|"每 30m: --crl-only"| B["sync.sh"]
    A -->|"开机 & 每 6h: 完整巡检"| B
    C["action.sh (管理器 Action 按钮)"] -->|"--action [--force]"| B
    D["webroot/index.html (KSU WebUI)"] -->|"window.ksu.exec"| B

    B -->|"1. 本地证书 DER 解析 + Google CRL"| E["android.googleapis.com/attestation/status"]
    B -->|"2. 异常或完整巡检时拉取 Catalog"| F["rawbin.dpejoh.com/catalog & /key"]
    B -->|"每 24h 或失败时安全同步 URL/字母表"| G["GitHub: dpejoh/specter constants.sh"]
    B -->|"原子写入 keybox.xml / Settings.Secure"| H["/data/adb/teesim/keybox.xml<br/>/data/adb/tricky_store/keybox.xml<br/>或 YAAP Settings.Secure.keybox_data"]

    B -->|"完整巡检且 AUTO_SYNC_PIF=1"| I["pif_sync.sh"]
    I -->|"直连 Google 官方 API"| J["developer.android.com<br/>flash.android.com<br/>source.android.com"]
    I -->|"原子写入 / YAAP 防倒退动态 RRO"| K["custom.pif.prop / pif.json<br/>或 cmd overlay fabricate yaap_pif_dynamic"]
```

---

## 3. 仓库结构与运行时文件

### 3.1 仓库目录布局

```text
keybox-sync/
├── .github/workflows/release.yml   # 打 v* tag 或手动触发自动打包并发布 Release
├── update.json                     # KSU/BakaSU/APatch 管理器内 OTA 更新清单
├── CHANGELOG.md                    # 版本变更日志
├── README.md                       # 用户使用说明
├── DEV_GUIDE.md                    # 本文档（开发与架构手册）
├── LICENSE                         # GPL-3.0
└── module/                         # 刷机包根目录（zip 直接打包此目录内容）
    ├── META-INF/com/google/android/
    │   ├── update-binary           # 标准 Magisk/KSU 模块安装入口
    │   └── updater-script
    ├── module.prop                 # 模块元信息（sync.sh 会动态更新 description= 行）
    ├── customize.sh                # 安装脚本：设权限、初始化/无损迁移 config.env
    ├── service.sh                  # 开机启动 + 0 唤醒休眠步进守护进程
    ├── action.sh                   # 管理器 Action 按钮入口
    ├── sync.sh                     # 核心引擎：Keybox 检查、Catalog 筛选、解码、原子安装
    ├── pif_sync.sh                 # 独立官方 Google Pixel Canary 指纹拉取器
    ├── uninstall.sh                # 停守护进程、清 /data/adb/keybox_sync（不删用户 keybox.xml）
    └── webroot/
        └── index.html              # 零依赖单文件原生 WebUI（~12 KB，深浅色自适应）
```

### 3.2 设备运行时目录（`/data/adb/keybox_sync/`）

| 文件 | 权限 | 用途 |
| :--- | :--- | :--- |
| `config.env` | `600` | 用户配置文件（升级模块时保留，缺失的新键由 `customize.sh` 自动追加） |
| `upstream.env` | `600` | 从 `dpejoh/specter` 安全提取并缓存的 6 个白名单变量（24h 刷新一次） |
| `state.env` | `600` | 当前 Keybox 元数据（`LAST_SOURCE`/`LAST_VERSION`/`LAST_SERIAL`/`LAST_EXPIRES`/`LAST_SYNC`/`LAST_ENGINE`），供 WebUI 和 `--crl-only` 使用 |
| `pif_state.env` | `600` | 当前 PIF 指纹元数据（`PIF_BACKEND`/`PIF_MODEL`/`PIF_ID`/`PIF_PATCH`/`PIF_EXPIRY`/`PIF_BUILTIN_*`/`PIF_OVERLAY_*` 等），供 WebUI 展示与离线恢复 |
| `yaap_keybox.xml` | `600` | YAAP 原生模式下 `Settings.Secure.keybox_data` 的本地同步镜像 |
| `yaap_builtin_pif.env` | `600` | YAAP `CertifiedPropsOverlay.apk` 解析结果缓存（按 APK SHA-256 失效） |
| `sync.log` | `644` | 运行日志（超过 200 KB 自动截断保留最后 200 行） |
| `daemon.pid` | `644` | `service.sh` 守护进程 PID，防止重复拉起 |
| `sync.lock/` | `700` | `mkdir` 原子锁目录，防并发执行（超过 5 分钟视作死锁自动清理） |
| `keybox.xml.bak` | `600` | 首次覆盖前保留的一份原始 Keybox 备份 |

---

## 4. 核心机制详解

### 4.1 0 唤醒休眠 + 亮屏 ≤5 分钟自动补检（`service.sh`）
* Android 上普通 `sleep 300` 使用 `CLOCK_MONOTONIC`，不持 Wakelock。手机息屏进入 Deep Sleep 后时钟暂停，**整晚待机 0 次唤醒、0 额外耗电**。
* 每次 `sleep 300` 醒来后，用**真实挂钟时间（`date -u +%s`，息屏也会走）**对比 `_last_catalog` 与 `_last_crl`：
  * 超过 `CATALOG_CHECK_INTERVAL`（默认 21600s = 6h）→ 跑完整同步 `sync.sh --daemon`；
  * 否则若超过 `CRL_CHECK_INTERVAL`（默认 1800s = 30m）→ 跑轻量检查 `sync.sh --daemon --crl-only`；
  * 否则什么都不做直接继续 `sleep 300`。
* 这样既保证待机零耗电，又保证隔夜解锁亮屏后**最多 5 分钟内自动补检**。

### 4.2 分层巡检与三种轮换策略（`sync.sh`）
1. **第一层（`--crl-only`，每 30 分钟）**：
   * 只拉 Google 官方 CDN 吊销表（`https://android.googleapis.com/attestation/status?encrypted=0`）并解析本地 `keybox.xml` 叶子证书有效期；
   * **本地健康时直接退出，对 Specter 服务器 0 请求**；
   * 一旦发现本地文件缺失、临期（`< EXPIRY_MARGIN_HOURS`）或进 Google CRL，**自动无缝升级为完整 Catalog 拉新并热替换**（`TEESimulator` 和 `TrickyStore` 均通过 `inotify` 毫秒级热重载）。
2. **第二层（完整 Catalog 检查，开机 & 每 6 小时）**：
   * 过滤出 `entries[]` 中包含 `"id":"`、`"revoked":false`、非 `softbanned`、非 `AOSP` 的有效条目，按 `expires_at` 降序排序（优先剩余有效期最长的 RKP Key，若存在 `"rkp":false` 的长期硬件 Key 则赋予最高排序权重 `99991231235959`）；
   * 按 `ROTATE_MODE` 决策：
     * `newest`（默认）：即便本地健康，只要上游最优未吊销条目的 `expires_at` 严格大于本地证书到期时间，就自动追新；若本地已是最新则跳过重复下载并回填 `state.env`；
     * `always`：每次完整巡检都强制下载覆盖；
     * `healthy`：仅失效/软封/临期时替换。

### 4.3 纯 Shell X.509 DER 证书解析（`inspect_leaf_cert`）
Android 环境不保证存在 `openssl`。`sync.sh` 提取 `keybox.xml` 中第一段 `-----BEGIN CERTIFICATE-----` PEM 块 → `busybox base64 -d` 转 DER → `busybox od -An -v -tx1` 转十六进制流 → 用 `awk` 按 ASN.1 TLV 结构逐层解析：
* `Certificate (0x30)` → `TBSCertificate (0x30)` → 可选 `[0] version (0xa0)` → `serialNumber (0x02)`（去前导 `0` 转为小写十六进制）→ `signature (0x30)` → `issuer (0x30)` → `validity (0x30)`（解析 `UTCTime 0x17` / `GeneralizedTime 0x18` 为 `YYYYMMDDHHMMSS` UTC）。

### 4.4 安全同步 Specter 上游定义（`sync_upstream_defs`）
* 源文件：`https://raw.githubusercontent.com/dpejoh/specter/main/src/lib/constants.sh`；
* **严禁 `source` 远程文件**。代码仅用 `sed` 提取以下 6 个字段并逐项正则校验后才写入 `upstream.env`：
  * `CATALOG_URL`、`CATALOG_URL_FALLBACK`、`KEYBOX_URL`、`KEYBOX_URL_FALLBACK`：必须严格匹配 `^https://[A-Za-z0-9._/-]+$`；
  * `STD_ALPHABET`、`SHUFFLED_ALPHABET`：必须严格匹配 `^[A-Za-z0-9+/]{64}$`。

### 4.5 独立官方 PIF 指纹拉取器（`pif_sync.sh`）
完全不依赖 `autopif4.sh` 或第三方中转，直接从 Google 官方接口获取：
1. `https://developer.android.com/about/versions` → 最新预览版下载页 → 解析有效 Pixel 机型代号表（若页面结构变化自动回退内置最新 Pixel 列表）；
2. `https://flash.android.com/` → 提取页面内公开的 Android Flash Tool API Key；
3. `https://content-flashstation-pa.googleapis.com/v1/builds?product=<device>_beta&key=<key>`（需带 `Referer: https://flash.android.com`）→ 用 `busybox tac | grep -m1 -A15 '"canary": true'` 提取最新 Canary 构建的 `releaseCandidateName`（`ID`）、`buildId`（`INCREMENTAL`）、`factoryImageDownloadUrl`、`canary-YYYYMM`；
4. 对 Factory Image URL 发 `--spider` 读 `Last-Modified` 算出发布日期并 `+42 天` 估算过期日；
5. `https://source.android.com/docs/security/bulletin/pixel` 匹配对应 `YYYY-MM-DD` 安全补丁（失败回退 `YYYY-MM-05`）；
6. 自动识别目标后端：
   * 模块后端（`PlayIntegrityFork` 的 `custom.pif.prop` 或 `PlayIntegrityFix/Inject` 的 `pif.json` / `custom.pif.json`）：**完整读取并保留用户原有的 `spoof*` 开关**，原子写入后重启 `gms.unstable` 和 `vending`；
   * **YAAP 原生后端（`PIF_TARGET_ENGINE=auto|yaap`）**：纯 BusyBox 解压 `/system_ext/overlay/CertifiedPropsOverlay/CertifiedPropsOverlay.apk` 中的 `resources.arsc`（支持 UTF-8 & UTF-16LE，按 APK SHA-256 缓存），估算内置指纹剩余寿命；内置健康时 0 网络请求直接复用并自动禁用旧动态层；内置临期时拉取 Google Canary 并经过**严格防倒退门禁**，仅当严格更新时生成自闭合 XML 并执行 `cmd overlay fabricate --target android --name yaap_pif_dynamic --file` + `enable` + `set-priority highest` + `lookup` 落盘验证。卸载、设 `AUTO_SYNC_PIF=0` 或执行 `--pif-restore-builtin` 时自动 `cmd overlay disable` 无损回退原生。

### 4.6 YAAP 原生 Keybox 引擎（`sync.sh`）
* `TARGET_ENGINE="auto"` 下，若未检测到启用的 `TEESimulator`（`teesim` / `teesimulator`）或 `TrickyStore`（`tricky_store`），且检测到 YAAP ROM（存在 `CertifiedPropsOverlay.apk` 或 `cmd overlay list android` 含 `android.yaap.certifiedprops.overlay`），自动选择 `yaap`；
* 写入前严格校验 `KeyProviderManager` 所需 XML（`<NumberOfKeyboxes>` + `ecdsa` & `rsa` 的 `format="pem"` 私钥与证书），通过双引号包裹变量安全传入 `settings put secure keybox_data "$_xml"` 并做回读验证，同步写入本地镜像 `/data/adb/keybox_sync/yaap_keybox.xml`（启动巡检时与 `Settings.Secure` 实况比对防漂移），随后通过 `pidof` + `kill -9` 重启 `com.google.android.gms.unstable` 与 `com.android.vending`。

### 4.7 单文件原生 WebUI（`module/webroot/index.html`）
* 不引入 React/Vue/CDN，全部内联在一个 ~12 KB HTML 文件内，离线秒开、自动跟随系统深浅色模式；
* 通过 KernelSU / BakaSU / SukiSU / APatch / MMRL 统一的 WebView JS Bridge 执行命令：
  ```js
  window.ksu.exec(cmd, "{}", callbackName);
  // 回调签名: window[callbackName](errno, stdout, stderr)
  ```
* 保存 `config.env` 时在前端先做严格白名单校验，再以 Base64 编码传给 `base64 -d > config.env.tmp && mv`，杜绝 Shell 注入风险。

---

## 5. Android Shell / BusyBox 踩坑规范（二开必读！）

以下均为本机实测踩过的坑，修改脚本时请务必遵守：

1. **Android `/system/bin/sh` 是 `mksh`，`${var%%|*}` 会把 `|` 当成模式选择符！**
   * ❌ 禁用：`_a="${pair%%|*}"`
   * ✅ 统一用：`IFS='|' read -r _a _b << EOF`
2. **BusyBox `awk` 中 `exp` 是保留内建数学函数名！**
   * ❌ 禁用：`exp = ""`（会报 `Unexpected token`）
   * ✅ 改名：`expt = ""`
3. **BusyBox `grep` 会把 `-` 开头的模式（如 `-----BEGIN CERTIFICATE-----`）当成命令行参数！**
   * ❌ 禁用：`"$BB" grep -q '-----BEGIN CERTIFICATE-----'`
   * ✅ 必须加 `--`：`"$BB" grep -qF -- '-----BEGIN CERTIFICATE-----'`
4. **BusyBox `wget` 的自定义请求头参数必须用空格而不是等号！**
   * ❌ 禁用：`--header="Referer: ..."`
   * ✅ 必须用：`--header "Referer: ..."`
5. **POSIX `sh` 没有跨 Shell 统一的 `local` 关键字！**
   * 所有函数内部临时变量请加唯一前缀（例如 `_ikf_src`、`_st_src`），避免覆盖外层 `while read` 循环的同名变量（如 `_src`）。
6. **Android `killall` 受限于 15 字节 comm 截断，杀不了 `com.google.android.gms.unstable` / `com.android.vending`！**
   * ✅ 用 `pidof "$proc"` 取完整进程名 PID 后再 `kill -9`。
7. **不要在仓库工作目录里直接以 `root` 运行 `sync.sh` 去改仓库里的 `module.prop`**
   * 否则 `mv` 会把 `module/module.prop` 变成 `root:root` 且 SELinux 上下文变成 `adb_data_file`，导致 Termux 普通用户 `git` 无法读取。调试时请复制到临时目录运行。

---

## 6. 本地调试、测试与发版流程

### 6.1 在新设备/电脑拉取代码

```bash
git clone https://github.com/meanlint/keybox-sync.git
cd keybox-sync
```

### 6.2 语法检查（提交前必跑）

```bash
# 在 PC / Linux 上
for f in module/*.sh; do sh -n "$f" && echo "OK: $f"; done

# 在已 Root 的手机上（用真实 KSU BusyBox）
su -c 'for f in /path/to/keybox-sync/module/*.sh; do /data/adb/ksu/bin/busybox sh -n "$f" && echo "OK: $f"; done'
```

### 6.3 沙盒实机测试（不破坏仓库文件与现网配置）

```bash
# 1. 隔离测试 Keybox 同步逻辑
su -c '
TDIR=$(mktemp -d)
cp module/sync.sh module/pif_sync.sh module/module.prop "$TDIR/"
chmod +x "$TDIR"/*.sh
sh "$TDIR/sync.sh" --daemon --crl-only
sh "$TDIR/sync.sh" --daemon
rm -rf "$TDIR"
'

# 2. 隔离测试官方 PIF 指纹拉取（不覆盖真实 custom.pif.prop）
su -c '
TDIR=$(mktemp -d)
cp module/pif_sync.sh "$TDIR/pif_test.sh"
cp /data/adb/modules/playintegrityfix/custom.pif.prop "$TDIR/custom.pif.prop"
sed -i "s|PIF_TARGET=\"\$PIF_MOD/custom.pif.prop\"|PIF_TARGET=\"$TDIR/custom.pif.prop\"|g" "$TDIR/pif_test.sh"
sed -i "s|kill -9|echo DRY_KILL|g" "$TDIR/pif_test.sh"
sh "$TDIR/pif_test.sh" --action --force
cat "$TDIR/custom.pif.prop"
rm -rf "$TDIR"
'
```

### 6.4 发版清单（每次发新版本需同步改 5 处）

1. `module/module.prop`：`version=vX.Y.Z`、`versionCode=XYZ`
2. `module/customize.sh`：横幅版本号
3. `module/webroot/index.html`：`verBadge` 默认版本号
4. `update.json`：`version`、`versionCode`、`zipUrl`
5. `CHANGELOG.md`：补充新版变更说明

提交并推送 Tag 后，`.github/workflows/release.yml` 会自动执行语法检查、打包 `KeyboxSync-vX.Y.Z.zip` 并发布到 GitHub Releases：

```bash
git add .
git commit -m "feat(vX.Y.Z): ..."
git push origin main
git tag -a vX.Y.Z -m "KeyboxSync vX.Y.Z"
git push origin vX.Y.Z
```

---

## 7. 后续可扩展方向（Roadmap）

* **Google CRL 增量缓存（`ETag` / `If-None-Match`）**：30 分钟 `--crl-only` 巡检时若 Google 吊销表未变化直接跳过全量下载，进一步省流量；
* **多上游 Catalog 插件化**：在 `config.env` 中支持配置多个自定义 Catalog JSON URL，主源全挂时自动故障切换；
* **WebUI 中英文切换**：根据 `navigator.language` 自动切换简体中文 / English；
* **首次安装后自动触发首次同步提示 / 防开机空窗期**：当 `/data/adb/teesim/keybox.xml` 全空时，在 `customize.sh` 安装阶段顺带拉取一份初始 `keybox.xml`，彻底避免重启后 `TEESimulator` 在拉取完成前短暂报 `HARDWARE_NOT_YET_AVAILABLE (-85)`。
