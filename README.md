# Bettbox TProxy

基于 [appshubcc/Bettbox](https://github.com/appshubcc/Bettbox) 修改的 Android 专用版，新增 **Mihomo Root 透明代理**。GPL-3.0，保留原许可证。

## 与官方版的区别

- 包名 `io.github.hhhmb763collab.bettboxtproxy`，显示名 **Bettbox TProxy**，与官方 Bettbox **可共存安装**；数据不互通，需重新导入配置。
- `clash://` 深链两个 App 会同时响应，属正常现象。
- App 更新检查指向本仓库，不会提示安装官方版。

## 透明代理（需 Root）

在「设置 → Root 透明代理」开启后，启动代理不再走 VpnService TUN，而是：

- Mihomo 以 root 守护进程独立运行于 `/data/adb/bettbox/`，**划掉后台不停止**；App 只做界面与控制（external-controller 127.0.0.1:9090 + secret）。
- 端口从你的配置识别，不写死：TCP → iptables REDIRECT 到配置的 `redir-port`，UDP → MARK + 策略路由 + TPROXY 到配置的 `tproxy-port`。只写 `redir-port` 时只接管 TCP+DNS（UDP 直连，启动时提醒）；只写 `tproxy-port` 时 TCP+UDP 都走 TPROXY；两个都没写（或为 0）时弹窗提醒添加且不启动、不写规则。
- DNS → 53 劫持到 Mihomo DNS `1053`；私人 DNS（DoT 853）被拒绝以便回退，请在系统设置关闭「私人 DNS」。
- 访问控制名单转 uid-owner 规则（绕行 / 仅代理选中）；局域网、私有网段、IMS/VoWiFi、mDNS 直连。
- 看门狗自动拉起崩溃的守护进程并自检规则；网络变化（切 Wi-Fi/流量、重连导致默认路由/本地 IP 变化）时自动重写 iptables 规则并写启动日志，无需手动重启；停止时清干净全部规则。
- 热点共享（FORWARD/tethering）流量接管本版未做，列为后续计划。

首页可添加「启动日志」组件，查看守护进程启停/自启/规则/内核更新事件。

## 开机自启动

设置里打开「开机自启动 (service.d)」会安装 `/data/adb/service.d/bettbox.sh`（KernelSU/Magisk late_start），重启后自动拉起守护进程与规则，不依赖 App 解锁。关闭开关即删除脚本。

## 内核安装/更新（APK 不含核心）

**APK 不内置 Mihomo 核心**（因此包体少了约 21MB 的核心资产），首次使用透明代理前需在 App 内手动安装核心，安装到 `/data/adb/bettbox/mihomo`：

- **下载核心**：首次进入透明代理设置或点击启动且核心缺失时会弹窗选择；从 MetaCubeX/mihomo Releases 下载最新版 `mihomo-android-arm64-v8` 资产，带下载进度。禁止静默自动下载：自动更新开关仅在已有核心时才自动更新，首次下载必须手动确认。
- **导入本地文件**：设置「内核管理/更新 → 导入本地二进制」用系统文件选择器导入本地 Mihomo arm64 二进制或 `.gz`；校验 ELF arm64（e_machine=183）、`-v` 版本与当前配置 `-t`（无配置时跳过并注明），通过后备份旧核心再安装，守护运行中自动重启生效，失败不破坏现有核心。

设置页显示核心状态（未安装 / 已安装版本 / 来源：下载或本地导入），可删除核心（先停守护清规则并移除开机自启）。后续更新同下载路径：优先走本机 mixed-port 代理，校验通过才替换，旧版备份，失败自动回滚；守护进程运行中会短暂重启。开机自启时核心缺失会把原因写进 startup.log 且不写 iptables 规则，不会断网。

## 使用前须知

1. 首次启动在 KernelSU/Magisk 给本 App 授权 root，并按弹窗下载核心或导入本地 arm64 二进制（APK 不含核心）。
2. 关闭系统「私人 DNS」。
3. 配置顶层写好 `redir-port` / `tproxy-port`（示例：`redir-port: 12345`、`tproxy-port: 12346`，端口自选未被占用的即可）；导出守护配置时保留原值，App 与脚本按识别到的实际端口写规则。
4. 卸载 App 不会删除 `/data/adb/bettbox` 与 service.d 脚本；先在设置里用「完全清理」，或手动删除。

## 构建

GitHub Actions 只构建 release arm64 APK，tag `v*` 触发并发布到 Releases。版本号从 0.0.1 开始。

## 致谢

- [appshubcc/Bettbox](https://github.com/appshubcc/Bettbox)（上游）
- [MetaCubeX/mihomo](https://github.com/MetaCubeX/mihomo)（内核）
- [chen08209/FlClash](https://github.com/chen08209/FlClash)（Bettbox 的上游）
