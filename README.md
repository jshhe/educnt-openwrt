# educnt

海南大学校园网（深澜 SRUN）OpenWrt 自动登录 / 保活 / 定时重认证套件（v2.0）。

纯 `ucode` + `curl` 实现，基于标准 OpenWrt **UCI / ubus / procd / hotplug / LuCI** 架构，不需要 Node.js、Chrome / Playwright 或 Lua。

> **支持范围**：标准 OpenWrt 24.10（`.ipk`）与 OpenWrt 25.12（`.apk`）。
> **职责边界**：`educnt` 仅负责校园网认证与门户源地址策略路由，**绝不修改** `mwan3`、`network` 或 `firewall` 的 UCI 配置。

---

## 组件

| 软件包 | 说明 |
|---|---|
| `educnt` | 核心认证 CLI、procd 保活守护进程、iface 热插拔脚本、CLI 配置向导 |
| `luci-app-educnt` | LuCI Web 管理界面（`服务 -> 校园网认证`），含配置向导、多 WAN 接口选择器、保活配置、实时状态与日志 |
| `luci-i18n-educnt-zh-cn` | LuCI 简体中文语言包 |

---

## 上游与来源

本项目是 **[taffy123d/hainanu-auto-login](https://github.com/taffy123d/hainanu-auto-login)**（ISC License）的无浏览器重写版：

- 直接调用 SRUN 门户 JSONP 接口，通常 < 1 秒完成认证；
- 登录加密算法（HMAC-MD5 / XXTEA / 自定义 Base64 / SHA-1）是对门户前端 `Portal.js`、`all.min.js` 的独立复现。

---

## 依赖

| 依赖 | 说明 |
|---|---|
| `curl` | 唯一的 HTTP 客户端（用于 `--interface` 按接口绑定发包） |
| `ucode` | OpenWrt 内置脚本运行时 |
| `ucode-mod-fs` / `ucode-mod-digest` | 文件系统、文件锁与 SHA-1 支持 |
| `ucode-mod-uci` / `ucode-mod-ubus` | 标准 UCI 配置读取与 `ubus` 网络接口解析 |

---

## 安装（OpenWrt）

### 从 Release 安装预编译包

从 GitHub Releases 下载对应版本的软件包（`PKGARCH:=all` / `noarch`，架构无关）：

- **OpenWrt 24.10（opkg）**：
  ```sh
  opkg update
  opkg install educnt_*.ipk luci-app-educnt_*.ipk luci-i18n-educnt-zh-cn_*.ipk
  ```
- **OpenWrt 25.12（apk）**：
  ```sh
  apk update
  apk add --allow-untrusted educnt-*.apk luci-app-educnt-*.apk luci-i18n-educnt-zh-cn-*.apk
  ```

### 从 OpenWrt SDK 编译

```sh
cp feeds.conf.default feeds.conf
echo "src-link educnt /path/to/educnt-openwrt" >> feeds.conf
./scripts/feeds update -a && ./scripts/feeds install -a

cat <<'EOF' >> .config
CONFIG_PACKAGE_educnt=m
CONFIG_PACKAGE_luci-app-educnt=m
CONFIG_LUCI_LANG_zh_Hans=y
CONFIG_PACKAGE_luci-i18n-educnt-zh-cn=m
EOF
make defconfig
make package/educnt/compile package/luci-app-educnt/compile V=s
```

产物位于 `bin/packages/<arch>/educnt/`。

### 从 v1.x 升级

升级到 v2.0 时，安装脚本会自动检测旧版 `/etc/educnt.conf`：若 `/etc/config/educnt` 尚未配置账号，则自动安全迁移学号、密码、门户地址、AC_ID、域名以及逻辑接口名（自动去除 `:dev` 后缀），并将 `/etc/config/educnt` 权限强制设为 `600`。

---

## 配置

### 方式一：LuCI Web 向导（推荐）

安装 `luci-app-educnt` 后，打开 LuCI **服务 -> 校园网认证（Campus Auth）**：

1. 首次使用点击 **配置向导**（未配置账号时会自动提示）；
2. 填写学号、密码与门户地址，使用 OpenWrt 原生接口选择器勾选需要认证的 WAN 逻辑接口；
3. 按需配置保活参数（定时检测间隔、重试次数、接口变化/断线自动补登、每日定时重认证时间）；
4. 点击保存并测试登录，页面即时显示每条线路的在线状态、已用流量与在线设备数。

### 方式二：CLI 向导

```sh
educnt-setup
```

自动检测防火墙 `wan` 区域下的 IPv4 接口，交互写入 `/etc/config/educnt`（权限 `600`）并重载服务。

### UCI 配置格式（`/etc/config/educnt`）

```uci
config educnt 'main'
	option enabled '0'
	option username ''
	option password ''
	option ac_id '1'
	option portal 'https://xyw.hainanu.edu.cn'
	option domain ''
	list interface 'wan'

config keepalive 'keepalive'
	option enabled '1'
	option check_interval '30'
	option retry_count '5'
	option reauth_enabled '1'
	option reauth_time '04:30'
	option hotplug_check '1'
```

接口通过 `ubus`（`network.interface.<iface>.status`）自动解析物理/L3 设备名与 IPv4 地址，不再需要手动维护 `逻辑名:设备名` 映射。

---

## CLI 命令

```text
educnt [选项] <命令> [线路]

  login  [线路]   登录（默认；不带线路则依次处理全部线路）
  logout [线路]   注销
  reauth [线路]   逐条 注销 → 登录 → 确认在线
  check  [线路]   仅掉线时补登录
  status [线路]   查看在线状态（无需账号密码；任一线路离线时退出码为 1）
  routing         重建门户源地址分流路由（hotplug 调用）

  -h, --help      显示帮助
  -v, --verbose   输出调试日志
  -j, --json      仅向标准输出打印结构化 JSON
```

日志位于 `/tmp/educnt.log`（超过 128 KiB 自动轮转至 `/tmp/educnt.log.1`，权限 `600`），同时输出到 stderr / syslog。

---

## 保活与热插拔机制

- **procd 后台守护**：`/etc/init.d/educnt` 注册了 UCI 重载触发器，在 LuCI 保存并应用后自动平滑重载：
  - 按 `check_interval`（分钟，`0` 表示关闭）定期执行 `educnt check`，失败后每分钟重试，最多 `retry_count` 次；
  - 启用 `reauth_enabled` 时，每日在 `reauth_time` 起 30 分钟窗口内执行 `educnt reauth`，仅在全部成功后才标记当日完成（窗口内失败可自动重试）。
- **iface 热插拔**（`/etc/hotplug.d/iface/90-educnt`）：
  - 监听已配置接口（及 `wan6` / `wan_6` 等 IPv6 伴随接口）的 `ifup`、`connected`、`disconnected`（`mwan3track` 原生触发）事件；
  - 始终幂等刷新门户源地址路由；
  - 启用 `hotplug_check` 时，`ifup` 通过 `flock -n` + 3 秒防抖异步补登，`disconnected` 附加单接口 60 秒冷却后定向补登，避免物理断网时刷屏登录。

```sh
/etc/init.d/educnt status | reload | restart | disable
```

---

## 多 WAN 门户路由

在多 WAN（如 `mwan3`）环境下，部分线路离线时 `mwan3` 会将本机出站包改标至在线线路，导致未认证 WAN 的登录请求源地址不匹配而被门户丢弃。

`educnt` 自动将门户 IP 加入 `mwan3_custom_ipv4` ipset，并按接口在路由表 `1..16` 中精确匹配 `dev <dev>` 建立幂等的 `ip rule from <WAN_IP> lookup <table> pref 510+i` 规则，同时自动清理失效或多余的旧规则。

---

## 安全

- 强制 `portal` 使用 `https://`，`curl` 启用 `--proto '=https'`；
- `/etc/config/educnt` 权限强制 `600`（`root:root`），服务启动与重载时自动校验；
- 日志文件 `/tmp/educnt.log` 权限 `600` 且拒绝符号链接；
- `-v` 调试日志与 `--json` 输出均不泄露 `password`、`challenge` 或 `info`；
- 认证与路由更新分别通过 `/var/lock/educnt.lock` 与 `/var/lock/educnt-routing.lock` 串行化，防止守护进程、热插拔与 CLI 并发竞争。

---

## FAQ

- **`获取 challenge 失败`**：该线路访问门户超时，检查网线/DHCP IPv4 或账号是否超设备数。
- **`auth_info_error`**：门户前端协议可能变更，可附 `educnt -v login`（已脱敏）排查。
- **`E2620 / already online`**：该 IP 已在线（如 MAC 免认证），视为成功。

---

## License

MIT。上游 [taffy123d/hainanu-auto-login](https://github.com/taffy123d/hainanu-auto-login) 为 ISC License。
