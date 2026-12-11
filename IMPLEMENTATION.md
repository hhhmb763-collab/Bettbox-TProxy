# Bettbox TProxy 实现说明

基于 appshubcc/Bettbox v1.20.4（commit 5ddc7f0）修改，仅 Android。版本从 0.0.1 开始，包名 `io.github.hhhmb763collab.bettboxtproxy`，显示名 Bettbox TProxy，与官方版共存、数据不互通。

## 架构

```
App (Flutter/Kotlin, 普通 uid)
  ├─ 生成守护配置（runtime config + 强制项改写）
  ├─ su 安装文件到 /data/adb/bettbox/（脚本、config.yaml、proxy.conf、geodata、providers；核心二进制不随 APK 内置，由用户下载/导入到 mihomo）
  └─ 控制：external-controller 127.0.0.1:9090 + secret；节点切换 PUT /proxies/{group}
Root 守护进程 (mihomo arm64, setsid 脱离 App 进程组)
  ├─ TCP  : nat OUTPUT REDIRECT        → 配置 redir-port（识别，不写死）
  ├─ UDP  : mangle OUTPUT MARK 1/1 → ip rule table 100 → lo → mangle PREROUTING TPROXY → 配置 tproxy-port
  ├─ DNS  : nat OUTPUT REDIRECT 53     → dns listen 1053；TCP 853 REJECT（私人 DNS 回退）
  ├─ 豁免 : routing-mark 666（守护出站，非 uid 0）、App uid、访问控制名单 uid、私有网段、IMS/VoWiFi(500/4500)、mDNS(5353)
  ├─ INPUT 防护链：非 lo 接口访问识别到的 redir/tproxy 端口、1053、mixed-port 一律 DROP（守护双栈绑定但不对局域网开放）
  ├─ 看门狗：每 10s 检查守护进程+规则，崩溃自动拉起；轮询默认路由+全局地址签名，网络变化（切 Wi-Fi/流量）时自动重写规则并写 startup.log；日志 >5MB 轮转
  └─ IPv6：ip6tables 同构规则（nat REDIRECT + MARK/TPROXY）；失败时告警降级（v6 可能直连泄漏）
开机自启：/data/adb/service.d/bettbox.sh → bettbox-proxy.sh boot（等 boot_completed 与默认路由，查 autostart 标志，防重复）
```

## 主要文件

| 文件 | 作用 |
|---|---|
| `android/app/src/main/assets/rootproxy/bettbox-proxy.sh` | 守护控制脚本：start/stop/restart/status/boot/check/watchdog，iptables 专用链 BETTBOX_*，启停清理 |
| `android/app/src/main/assets/rootproxy/bettbox-service.sh` | service.d 自启脚本模板 |
| `lib/views/root_proxy_core.dart` | 核心缺失弹窗（下载/导入/取消）、下载重试、本地文件导入（file_picker） |
| `android/.../rootproxy/RootProxyManager.kt` | su 执行、文件安装、启停/状态、自启安装、内核检查/更新（下载→校验→备份→替换→重启→回滚）、完全清理 |
| `android/.../plugins/ServicePlugin.kt` | MethodChannel 新增 rootProxy*/kernel* 方法 |
| `android/.../GlobalState.kt` | 磁贴/状态同步改走守护进程；冷启动磁贴用已装配置启停 |
| `android/.../receivers/BootReceiver.kt` | 透明模式跳过 VPN 冷启动路径，防与 service.d 双开 |
| `lib/plugins/root_proxy.dart` | Dart 侧偏好、通道封装、守护 controller API、内核自动更新（每天至多一次） |
| `lib/state.dart` | 启停分支、守护配置生成与强制改写、配置变更同步热重载、状态同步 |
| `lib/views/other_setting.dart` | 设置专区：透明代理/自启/内核管理（状态/来源/导入/删除）/自动更新/环境检测/完全清理（中英文）；透明模式隐藏 VPN 专属项 |
| `lib/controller.dart` | 节点切换同步到守护进程 |
| `lib/manager/smart_auto_stop_manager.dart` | 透明模式禁用 SmartAutoStop |
| `lib/common/constant.dart` / `lib/views/about.dart` | 更新源与关于页指向本仓库，保留上游致谢 |
| `.github/workflows/build.yaml` | Actions 只构建 release arm64 APK，tag 发布 Release |

## 守护配置强制项（导出时改写）

`redir-port`/`tproxy-port` 保留用户配置原值（App 端口设置 >0 时以设置为准，否则透传 profile 顶层值，修复 patch 层默认 0 清零；从不写死/编端口）、`tun.enable: false`、`dns.listen: 0.0.0.0:1053`、`external-controller: 127.0.0.1:9090` + 随机 secret、`routing-mark: 666`、`allow-lan: true` + `bind-address: '*'`（为 IPv6 REDIRECT 双栈监听，靠 INPUT 防护链不对局域网开放）、`external-ui: ''`、`profile.store-selected: true`、无 sniffer 时注入默认 sniffer、与固定端口冲突的 `listeners` 块移除、App home 路径改写为 `/data/adb/bettbox/home` 并同步 geodata/providers/cache.db。mixed-port 保留开启（内核更新下载走它）。

订阅更新/切换配置/改设置后（syncColdStart 路径）自动同步新配置并 PUT /configs 热重载，失败则重启守护进程。节点选择经 controller 同步且 store-selected 持久化到守护 home 的 cache.db。

## 端口识别（不写死）

`detectRootProxyPorts()`：App 端口设置（patch 层）>0 时以设置为准，否则读当前 profile YAML 顶层 `redir-port`/`tproxy-port` 透传；守护配置导出保留原值，最终端口经 proxy.conf（REDIR_PORT/TPROXY_PORT，0=未配置）传给脚本，脚本据此派生模式：双端口=TCP REDIRECT+UDP TPROXY；仅 redir=TCP+DNS、UDP 直连（启动提醒+startup.log WARN）；仅 tproxy=TCP+UDP 都 MARK+TPROXY（DNS 仍 nat 劫持 1053 且不被 mark）；两个都缺失/为 0=启动弹窗给示例提醒、不启动、不写规则，脚本 start/boot/watchdog/rules 同样守卫并写 startup.log。冲突校验按识别到的实际端口：redir==tproxy、与 mixed/DNS(1053)/controller(9090) 冲突、超出 1-65535 均弹窗报错不启动。设置页副标题、端口对话框、启动成功提示、失败文案均显示实际识别端口。

## 透明代理日志页

设置专区入口「透明代理日志」：运行日志（logs/mihomo.log）/启动日志（logs/startup.log）双 tab，等级筛选（全部/Debug/Info/Warning/Error，解析 level= 与 [INF]/[WRN]/[ERR]，解析不到归 Info 不丢弃，颜色标注），关键词搜索，跟随模式自动刷新，加载更多分页（尾部行数递增，不整文件读入），长按复制单条、复制筛选/全部、导出文件、清空。首页组件点击跳转此页。

## 首页「启动日志」组件

DashboardWidget.startupLog（仅 Android，首页编辑可添加/移除/调大小）：显示 `/data/adb/bettbox/logs/startup.log` 尾部，10s 轻量刷新，点击展开完整日志可复制/清空。脚本与 App 启停、开机自启、看门狗重启、内核更新均写入带时间戳事件；日志 256KB 轮转。

## 启动提醒（不静默失败/等待）

点击启动全程分阶段提示：申请 root → 准备/下载核心 → 启动守护进程 → 写入规则 → 成功/失败。原生侧经 `rootProxyProgress` 事件推送阶段与下载进度（百分比+MB，无 Content-Length 时不定进度），首页启动按钮显示阶段文案与进度环，申请 root/下载核心另有全局提醒。Root 授权单独探测并分类：拒绝（rootDenied）/超时（rootTimeout）/无 su（noSu），失败弹窗说明原因并给 KernelSU/Magisk 授权指引，带「重试」「查看日志」；其他失败（下载、端口占用、配置错误、规则写入、守护秒退、核心缺失）同样弹窗给原因摘要+重试+日志入口，成功有轻提示。APK 不内置核心：核心缺失时首次进入设置或点击启动弹窗让用户选「下载核心/导入本地文件/取消」，禁止静默自动下载，取消明确提示未启动；下载显示进度、失败可重试。磁贴冷启动失败发高优先级系统通知（原因+指引，点击打开 App）。所有事件同步写 startup.log。文案中英文。

## 内核安装/更新（APK 不含核心）

APK 不打包 Mihomo 核心（移除 `mihomo-arm64.gz` 约 21MB 资产 + 版本文件，APK 实际大小以构建产物为准）。核心装在 `/data/adb/bettbox/mihomo`，版本记 `mihomo-version.txt`，来源记 `mihomo-source.txt`（download/import）。`installFiles` 只同步脚本/配置，带配置调用且核心缺失返回 kernelMissing，绝不静默下载。

- 下载：`updateKernel` 同时是首次安装路径，下载 `mihomo-android-arm64-v8-v{version}.gz`（GitHub API latest tag），优先走本机 mixed-port 代理、失败直连；解压后跑 `-v` 并对当前配置跑 `-t`，通过才备份旧版（mihomo.bak）并替换；守护运行中则重启并确认 RUNNING，失败回滚。自动更新仅在已有核心时生效（App 启动时每天至多一次），首次下载必须手动确认。
- 导入：设置「导入本地二进制」经 file_picker 选文件（原始 ELF 或 .gz），原生校验 ELF64 arm64（e_machine=183）、可执行、`-v` 取版本、当前配置 `-t`（无配置跳过并注明）；通过后备份旧核心、安装、记录版本与来源=本地导入；失败明确报错且不破坏现有核心；守护运行中导入后自动重启生效（重启失败回滚）。
- 状态/删除：设置页显示未安装/已安装版本/来源；删除核心先停守护清规则、移除 service.d 自启，再删二进制与版本/来源记录（配置日志保留）。
- 自启缺核心：service.d 脚本与 `bettbox-proxy.sh boot/start/watchdog` 均先查核心，缺失把原因写 startup.log 且不写 iptables 规则，防断网；磁贴冷启动缺核心发系统通知。

## 签名

专用 keystore 通过 GitHub Actions Secrets 注入（`KEYSTORE` base64 / `KEY_ALIAS` / `STORE_PASSWORD` / `KEY_PASSWORD`），不进仓库。本地备份：`~/workspace/bettbox-tproxy-signing/bettbox-tproxy.jks` 与同目录密码文件（不在本仓库内）。后续版本同签名可覆盖升级。

## 已知限制 / 降级

- 流量统计/连接列表/日志页仍是内嵌内核数据源，透明模式下无数据（守护 controller 客户端已备 `trafficSample()`，UI 未接）。
- 热点共享（FORWARD/tethering）流量本版不接管，后续计划。
- IPv6 依赖内核 ip6tables nat/TPROXY；不支持时告警降级，v6 可能直连。
- 内核无 TPROXY target 时降级为仅 TCP+DNS（UDP 直连）；无 xt_owner 时分应用名单忽略。启动前 probe 并明确告警，不静默断网。
- 分身/工作资料 uid 与主用户不同，访问控制名单按主用户 uid 解析。
- PROCESS 规则靠守护进程读 /proc（root 可读），未真机验证。
- App 内 DoH 会绕过 DNS 劫持导致域名规则失效（已默认开 sniffer 缓解）；私人 DNS 853 被 REJECT，严格模式下需手动关闭。
- WebDAV 备份不包含透明代理开关（本地 SharedPreferences），跨设备恢复不会误装 service.d 脚本；自启状态以本机开关为准。
- 卸载 App 不删除 `/data/adb/bettbox` 与 service.d 脚本，用设置「完全清理」或手动删。
- 开机未解锁阶段可用性未验证（守护文件在 /data/adb，不依赖凭据加密存储，理论可用）。

## 验证情况

- 脚本 dry-run（mock iptables/ip + 假守护进程）：start/status/stop/check 均通过，规则调用序列核对（owner 豁免、DNS/TCP REDIRECT、UDP MARK→TPROXY、v6 同构）。
- 守护配置用官方 Mihomo v1.19.34（linux-amd64 同版本）`-t` 校验通过；实跑确认 redir/DNS/mixed 双栈监听、controller 127.0.0.1:9090 + secret 可用；非 root 时 TPROXY 监听报 operation not permitted，印证必须 root 守护进程。
- 核心不内置：导入时校验 ELF64 arm64；下载资产为 MetaCubeX 官方 android-arm64-v8 构建。
- 未做：本地 Flutter 构建（本机内存不足，云端 Actions 构建为准）；真机 root/iptables 行为。
- CI：`.github/workflows/build.yaml` 在 tag `v*` 时构建 release arm64 APK 并发布 Release（签名 Secrets 注入）；pub/Gradle/Android NDK+CMake/Go/Rust 均有 actions/cache（key 含对应依赖文件 hash），签名步骤在缓存之后且不进缓存；打包时校验 APK 不含核心资产。

## 真机测试步骤（Ace 5）

1. 安装 APK（与官方版共存），导入配置（顶层写好 redir-port / tproxy-port，示例 12345/12346），关闭系统「私人 DNS」。
2. 设置 → Root 环境检测：确认 `tproxy=ok`、`xt_owner=ok`、`ip6_nat=ok`；KernelSU 给本 App 授权 root。
3. 开「Root 透明代理」，回首页启动；浏览器查 IP 应走节点，UDP 应用（游戏/QUIC）应通，DNS 无泄漏。
4. 划掉后台、强行停止 App：代理应继续；重开 App 首页应显示运行中；磁贴点停后网络恢复直连。
5. 开「开机自启动」，重启手机（不打开 App）：等 1~2 分钟查 IP 应已走代理；`ls /data/adb/service.d/bettbox.sh` 存在。
6. 核心：首次进设置/点启动应弹窗选下载或导入，取消应提示未启动且不断网；下载后设置页显示版本+来源=下载；再导入一个本地 .gz 验证来源变本地导入、守护自动重启；删除核心后规则/自启清除、网络直连。内核更新点「检查更新」；开自动更新后重启 App 验证不重复检查，未装核心时自动更新不静默下载。
7. 切换节点、更新订阅：守护进程应热重载生效，重启 App 后节点选择保留。
8. 访问控制：设某 App 绕行，确认其直连、其余走代理。
9. 「完全清理」后确认规则与 `/data/adb/bettbox`、service.d 脚本均删除，网络正常。
