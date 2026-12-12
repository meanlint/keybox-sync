# KeyboxSync

一个**极简、单一职责、零副作用**的 KernelSU / BakaSU / SukiSU / APatch / Magisk 模块，专门负责自动同步并维护有效的 `keybox.xml`。

> **设计原则**：只做“检查并同步 Keybox”这一件事——**不改任何系统属性（`resetprop`）、不动 `vbmeta.digest`、不覆写 HMA 配置、不挂载任何系统分区（0 Mount）**，彻底避免与原生 `TEESimulator v4.0` / `TrickyStore` / `PlayIntegrityFork` 发生配置冲突。

---

## 核心特性

* **零依赖纯 Shell**：完全基于 Root 管理器自带的 `busybox`（支持原生 TLS `wget`、`awk`、`od`、`base64`），不依赖 Termux、`curl`、`openssl` 或 `jq`，任意 Android 机型通用。
* **自动同步 Specter 上游源**：定期（默认每 24h）或在拉取失败时，从 [`dpejoh/specter`](https://github.com/dpejoh/specter) 的 `src/lib/constants.sh` **白名单正则提取**最新的 `CATALOG_URL` / `KEYBOX_URL` 与解码字母表（绝不 `eval`/`source` 远程代码），上游换域名可自动跟进。
* **智能健康巡检（对上游友好）**：
  * 开机联网后检查一次，之后默认每 **6 小时**后台轻量巡检一次；
  * 同时支持在管理器里点击 **Action** 按钮立即巡检；
  * 校验当前 `keybox.xml` 的叶子证书有效期（支持新版 4 级链 RKP Key）、Catalog 状态（`revoked` / `softbanned`）以及 Google 官方在线吊销列表（`android.googleapis.com/attestation/status`）；
  * **当前 Key 健康且剩余有效期 > 24 小时直接跳过不下载**，避免无效请求和频繁轮换。
* **优先选择最长有效期**：从 Catalog 中自动过滤已吊销/软封/临期/AOSP 测试条目，优先下载剩余有效期最长的有效 Keybox，并在写入前二次核验 Google CRL 与证书有效期，原子替换写入。
* **双引擎自动适配**：自动识别当前启用的引擎：
  * `TEESimulator`（原版 v4.0）→ `/data/adb/teesim/keybox.xml`
  * `TrickyStore` / `TEESimulator-RS` → `/data/adb/tricky_store/keybox.xml`
* **管理器状态直观可见**：每次巡检自动更新 `module.prop` 描述，例如：
  `✅ TAKR #62 (exp 2026-12-21) · checked 12-12 18:54`

---

## 安装与使用

1. 前往 [Releases](https://github.com/meanlint/keybox-sync/releases) 下载最新 `KeyboxSync-vX.Y.Z.zip`。
2. 在 KernelSU / BakaSU / SukiSU / APatch / Magisk 管理器中刷入并重启（或刷入后直接点击模块 **Action** 按钮立即执行一次同步）。
3. 推荐搭配方案（零冲突）：
   * **原版 [`JingMatrix/TEESimulator`](https://github.com/JingMatrix/TEESimulator)** + **`KeyboxSync`** + **`PlayIntegrityFork`**

---

## 自定义配置

安装后配置文件位于 `/data/adb/keybox_sync/config.env`（模块升级时自动保留）：

```sh
# 目标引擎: auto | teesim | tricky_store | both
TARGET_ENGINE="auto"

# 后台巡检间隔（秒），默认 21600（6 小时），最小 300
CHECK_INTERVAL=21600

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

# 点击管理器 Action 按钮时是否强制轮换（0=健康则跳过，1=强制重新拉取）
FORCE_ON_ACTION=0
```

### 命令行手动调用

```sh
# 智能检查（健康则跳过）
su -c "sh /data/adb/modules/keybox_sync/sync.sh --action"

# 强制刷新 Keybox
su -c "sh /data/adb/modules/keybox_sync/sync.sh --action --force"

# 立即同步一次 Specter 上游源定义
su -c "sh /data/adb/modules/keybox_sync/sync.sh --action --sync-upstream"

# 查看同步日志
su -c "cat /data/adb/keybox_sync/sync.log"
```

---

## 致谢与许可

* 上游公共 Keybox 聚合目录、RKP 证书状态与解码规范参考自开源项目 [`dpejoh/specter`](https://github.com/dpejoh/specter)（GPL-3.0）。
* 本项目采用 **GNU General Public License v3.0 (GPL-3.0)** 开源，仅供个人设备学习与研究使用，请勿高频恶意请求公共上游服务。
