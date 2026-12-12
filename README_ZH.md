# KeyboxSync

[English](README.md) | **简体中文**

一个**极简、单一职责、零副作用**的 KernelSU / BakaSU / SukiSU / APatch / Magisk 模块，专门负责自动同步并维护有效的 `keybox.xml` 与 Google 官方 PIF 指纹。

> **设计原则**：只做“检查并同步 Keybox 与官方 PIF 指纹”这一件事——**不改任何系统属性（`resetprop`）、不动 `vbmeta.digest`、不覆写 HMA 配置、不挂载任何系统分区（0 Mount）**，彻底避免与原生 `TEESimulator v4.0` / `TrickyStore` / `PlayIntegrityFork` 发生配置冲突。

---

## 核心特性

* **独立直连 Google 官方自动拉取 PIF 指纹（v1.3.0，默认开启 `AUTO_SYNC_PIF=1`）**：
  * 纯 BusyBox 直连 Google 官方服务器（`developer.android.com` + `flash.android.com` + `source.android.com`）抓取最新 Pixel Canary 指纹与安全补丁，**不依赖任何第三方中转或 `autopif4.sh`**；
  * 自动兼容 **`PlayIntegrityFork`（`custom.pif.prop`）** 与 **`PlayIntegrityFix` / `PIF-Inject` / `PIF-Next`（`pif.json` / `custom.pif.json`）**，**完整保留你原有的 `spoofProvider` / `spoofVendingFinger` 等高级选项**；
  * 默认距估算到期不足 **3 天**时自动更新并重启 GMS/Play 商店进程即时生效；也支持在 WebUI 中一键手动拉取。
* **内置极简原生 WebUI（仅 ~12 KB，0 外部依赖）**：
  * 直接在 KernelSU / BakaSU / SukiSU / APatch / MMRL 管理器里点击模块 **WebUI** 打开；
  * **一键切换三种轮换模式**（`追新 newest` / `全强制 always` / `保守 healthy`），可视化调节检查间隔、目标引擎、自定义 URL，一键触发同步并查看实时日志。
* **0 唤醒休眠 + 亮屏 ≤5 分钟自动补检**：
  * 后台守护采用 `sleep 300` 步进 + 挂钟时间对比：息屏进入 Deep Sleep 时完全暂停、**整晚 0 次唤醒、0 待机耗电**；隔夜解锁亮屏后最多 5 分钟内即自动补检 Google CRL / Catalog。
* **分层极速防吊销**：
  * **每 30 分钟**仅检查本地证书有效期 + Google 官方吊销表（`android.googleapis.com/attestation/status`），**正常时不请求 Specter 服务器**；一旦检测到吊销或临期，**立即触发热替换**（`TEESimulator` / `TrickyStore` 均通过 `inotify` 毫秒级热加载，无需重启）。
  * **开机 & 每 6 小时**完整同步一次 Specter `catalog`，检查软封（`softbanned`）并根据 `ROTATE_MODE` 决定是否追新。
* **三种轮换策略（`ROTATE_MODE`）**：
  * `newest`（**默认**）：不管本地是否过期，只要上游放出**更新 / 有效期更长**的健康 Keybox 就自动升级；本地已是最新则跳过重复下载。
  * `always`：每次开机或定时 Catalog 巡检都强制重拉最新有效 Keybox。
  * `healthy`：只要本地未吊销、未软封、未临期就不换。
* **Action 一键强刷**：在管理器里点击模块 **Action** 按钮默认强制拉取最新有效 Keybox（可通过 `FORCE_ON_ACTION=0` 改为按需检查）。
* **安全同步 Specter 上游源**：每 24h 或拉取失败时，从 [`dpejoh/specter`](https://github.com/dpejoh/specter) 的 `src/lib/constants.sh` **白名单正则提取**最新 URL 与解码字母表（绝不 `eval`/`source` 远程代码），上游换域名可自动跟进。
* **零依赖纯 Shell**：完全基于 Root 管理器自带的 `busybox`（原生 TLS `wget` + `awk` + `od` + `base64`），不依赖 Termux、`curl`、`openssl` 或 `jq`。
* **双引擎自动适配**：
  * `TEESimulator`（原版 v4.0）→ `/data/adb/teesim/keybox.xml`
  * `TrickyStore` / `TEESimulator-RS` → `/data/adb/tricky_store/keybox.xml`
* **状态直观可见**：自动更新 `module.prop` 描述，如 `✅ TAKR #62 (exp 2026-12-21) · CRL ok 12-12 19:00`。

---

## 安装与推荐组合

1. 前往 [Releases](https://github.com/meanlint/keybox-sync/releases) 下载最新 `KeyboxSync-vX.Y.Z.zip`。
2. 在 KernelSU / BakaSU / SukiSU / APatch / Magisk 管理器中刷入并重启。
3. 推荐极简零冲突组合：
   * **原版 [`JingMatrix/TEESimulator`](https://github.com/JingMatrix/TEESimulator)** + **`KeyboxSync`** + **`PlayIntegrityFork`**

---

## 自定义配置

安装后配置文件位于 `/data/adb/keybox_sync/config.env`（模块升级时自动保留）：

```sh
# 目标引擎: auto | teesim | tricky_store | both
TARGET_ENGINE="auto"

# 轮换策略: newest (默认，上游有更新就自动换) | always (每次都强拉) | healthy (仅失效/临期才换)
ROTATE_MODE="newest"

# Google CRL + 本地有效期极速巡检间隔（秒），默认 1800（30 分钟），最小 300
CRL_CHECK_INTERVAL=1800

# Specter Catalog 完整巡检间隔（秒），默认 21600（6 小时），最小 1800
CATALOG_CHECK_INTERVAL=21600

# 距离证书到期不足多少小时时提前轮换，默认 24
EXPIRY_MARGIN_HOURS=24

# 自动从 dpejoh/specter 同步上游源地址的间隔（秒），默认 86400（24 小时）
UPSTREAM_SYNC_INTERVAL=86400

# 是否启用自动同步上游源（1=开启，0=关闭）
AUTO_SYNC_UPSTREAM=1

# 可选：指定 Catalog 中的某个来源（如 "TAKR"、"Yuri"），默认 "auto"
PREFERRED_SOURCE="auto"

# 可选：自定义私有 Keybox URL（支持明文 XML 或标准 Base64）；设置后将跳过公共 Catalog
CUSTOM_KEYBOX_URL=""

# 点击管理器 Action 按钮时是否强制轮换（默认 1=强制拉新，0=按 ROTATE_MODE 检查）
FORCE_ON_ACTION=1

# 是否自动直连 Google 官方拉取最新 Pixel Canary PIF 指纹（默认 1=开启，0=关闭）
AUTO_SYNC_PIF=1

# 指纹距估算到期不足多少天时自动更新（默认 3 天）
PIF_EXPIRY_MARGIN_DAYS=3
```

### 命令行手动调用

```sh
# 命令行快速切换模式（或在管理器 WebUI 里一键点选）
su -c "sh /data/adb/modules/keybox_sync/sync.sh --set-mode newest"   # newest | always | healthy

# 极速 CRL 检查（0 Specter 请求；若被吊销自动升级为完整拉新）
su -c "sh /data/adb/modules/keybox_sync/sync.sh --daemon --crl-only"

# 按 ROTATE_MODE 执行完整巡检（默认 newest：有更长有效期的新 key 自动升级）
su -c "sh /data/adb/modules/keybox_sync/sync.sh --action"

# 强制刷新 Keybox
su -c "sh /data/adb/modules/keybox_sync/sync.sh --action --force"

# 单独检查/强制拉取官方 PIF 指纹
su -c "sh /data/adb/modules/keybox_sync/sync.sh --action --pif-only"
su -c "sh /data/adb/modules/keybox_sync/sync.sh --action --pif-force"

# 查看同步日志
su -c "cat /data/adb/keybox_sync/sync.log"
```

---

## 致谢与开发文档

* **二次开发与架构手册**：详见 [DEV_GUIDE.md](DEV_GUIDE.md)（包含架构流程图、运行时目录说明、Android `mksh`/BusyBox 踩坑规范、沙盒调试与发版清单）。
* 上游公共 Keybox 聚合目录、RKP 证书状态与解码规范参考自开源项目 [`dpejoh/specter`](https://github.com/dpejoh/specter)（GPL-3.0）。
* 本项目采用 **GNU General Public License v3.0 (GPL-3.0)** 开源，仅供个人设备学习与研究使用，请勿恶意高频请求公共上游服务。
