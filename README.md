# Bettbox TProxy

基于 [appshubcc/Bettbox](https://github.com/appshubcc/Bettbox) 修改的 Android 专用版，新增 **Mihomo Root 透明代理**。GPL-3.0，保留原许可证。

## 与官方版的区别

- 包名 `io.github.hhhmb763collab.bettboxtproxy`，显示名 **Bettbox TProxy**，与官方 Bettbox **可共存安装**；数据不互通，需重新导入配置。
- `clash://` 深链两个 App 会同时响应，属正常现象。
- App 更新检查指向本仓库，不会提示安装官方版。

## 透明代理（需 Root）

在「设置 → Root 透明代理」开启后，启动代理不再走 VpnService TUN，而是：

- Mihomo 以 root 守护进程独立运行于 `/data/adb/bettbox/`，**划掉后台不停止**；App 只做界面与控制（external-controller 127.0.0.1:9090 + secret）。
- TCP → iptables REDIRECT 到 `redir-port: 9797`
- UDP → MARK + 策略路由 + TPROXY 到 `tproxy-port: 9898`
- DNS → 53 劫持到 Mihomo DNS `1053`；私人 DNS（DoT 853）被拒绝以便回退，请在系统设置关闭「私人 DNS」。
- 访问控制名单转 uid-owner 规则（绕行 / 仅代理选中）；局域网、私有网段、IMS/VoWiFi、mDNS 直连。
- 看门狗自动拉起崩溃的守护进程并自检规则；停止时清干净全部规则。

首页可添加「启动日志」组件，查看守护进程启停/自启/规则/内核更新事件。

## 开机自启动

设置里打开「开机自启动 (service.d)」会安装 `/data/adb/service.d/bettbox.sh`（KernelSU/Magisk late_start），重启后自动拉起守护进程与规则，不依赖 App 解锁。关闭开关即删除脚本。

## 内核更新

设置「内核更新」显示当前/最新 Mihomo 版本，可手动检查更新，也可开自动更新（App 启动时每天至多一次）。更新源 MetaCubeX/mihomo Releases 的 `mihomo-android-arm64-v8` 资产；下载优先走本机 mixed-port 代理，校验（`-v` + 当前配置 `-t`）通过才替换，旧版备份，失败自动回滚；守护进程运行中会短暂重启。

## 使用前须知

1. 首次启动在 KernelSU/Magisk 给本 App 授权 root。
2. 关闭系统「私人 DNS」。
3. 配置里保留 `redir-port: 9797`、`tproxy-port: 9898`（导出守护配置时会强制这两个端口）。
4. 卸载 App 不会删除 `/data/adb/bettbox` 与 service.d 脚本；先在设置里用「完全清理」，或手动删除。

## 构建

GitHub Actions 只构建 release arm64 APK，tag `v*` 触发并发布到 Releases。版本号从 0.0.1 开始。

## 致谢

- [appshubcc/Bettbox](https://github.com/appshubcc/Bettbox)（上游）
- [MetaCubeX/mihomo](https://github.com/MetaCubeX/mihomo)（内核）
- [chen08209/FlClash](https://github.com/chen08209/FlClash)（Bettbox 的上游）
