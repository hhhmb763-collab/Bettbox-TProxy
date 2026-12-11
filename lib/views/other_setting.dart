import 'package:bett_box/common/common.dart';
import 'package:bett_box/common/network_matcher.dart';
import 'package:bett_box/enum/enum.dart';
import 'package:bett_box/plugins/app.dart';
import 'package:bett_box/plugins/root_proxy.dart';
import 'package:bett_box/plugins/service.dart';
import 'package:bett_box/providers/providers.dart';
import 'package:bett_box/state.dart';
import 'package:bett_box/views/root_proxy_core.dart';
import 'package:bett_box/views/root_proxy_logs.dart';
import 'package:bett_box/widgets/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class SmartAutoStopSection extends ConsumerWidget {
  const SmartAutoStopSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final smartAutoStop = ref.watch(
      vpnSettingProvider.select((state) => state.smartAutoStop),
    );
    final smartAutoStopNetworks = ref.watch(
      vpnSettingProvider.select((state) => state.smartAutoStopNetworks),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListItem.switchItem(
          title: Text(appLocalizations.smartAutoStop),
          subtitle: Text(appLocalizations.smartAutoStopDesc),
          delegate: SwitchDelegate(
            value: smartAutoStop,
            onChanged: (bool value) async {
              ref
                  .read(vpnSettingProvider.notifier)
                  .updateState((state) => state.copyWith(smartAutoStop: value));
            },
          ),
        ),
        if (smartAutoStop) ...[
          Divider(
            height: 1,
            thickness: 1,
            color: context.colorScheme.outlineVariant.withValues(
              alpha: context.colorScheme.brightness == Brightness.light
                  ? 0.6
                  : 0.45,
            ),
            indent: 16,
            endIndent: 16,
          ),
          ListItem.input(
            title: Text(appLocalizations.networkMatch),
            subtitle: Text(
              smartAutoStopNetworks.isEmpty
                  ? appLocalizations.networkMatchHint
                  : smartAutoStopNetworks,
            ),
            delegate: InputDelegate(
              title: appLocalizations.networkMatch,
              value: smartAutoStopNetworks,
              onChanged: (String? value) {
                if (value != null) {
                  ref
                      .read(vpnSettingProvider.notifier)
                      .updateState(
                        (state) => state.copyWith(smartAutoStopNetworks: value),
                      );
                }
              },
              validator: (String? value) {
                if (value == null || value.isEmpty) return null;
                return NetworkMatcher.getValidationError(
                  value,
                  invalidFormatMsg: appLocalizations.invalidIpFormat,
                  tooManyRulesMsg: appLocalizations.tooManyRules,
                );
              },
            ),
          ),
        ],
      ],
    );
  }
}

class DozeSuspendItem extends ConsumerWidget {
  const DozeSuspendItem({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final dozeSuspend = ref.watch(
      vpnSettingProvider.select((state) => state.dozeSuspend),
    );
    return ListItem.switchItem(
      title: Text(appLocalizations.dozeSuspend),
      subtitle: Text(appLocalizations.dozeSuspendDesc),
      delegate: SwitchDelegate(
        value: dozeSuspend,
        onChanged: (bool value) {
          ref
              .read(vpnSettingProvider.notifier)
              .updateState((state) => state.copyWith(dozeSuspend: value));
        },
      ),
    );
  }
}

class StoreFixItem extends ConsumerWidget {
  const StoreFixItem({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final storeFix = ref.watch(
      vpnSettingProvider.select((state) => state.storeFix),
    );
    return ListItem.switchItem(
      title: Text(appLocalizations.storeFix),
      subtitle: Text(appLocalizations.storeFixDesc),
      delegate: SwitchDelegate(
        value: storeFix,
        onChanged: (bool value) async {
          ref
              .read(vpnSettingProvider.notifier)
              .updateState((state) => state.copyWith(storeFix: value));

          final currentHosts = Map<String, String>.from(
            ref.read(patchClashConfigProvider).hosts,
          );

          if (value) {
            currentHosts['services.googleapis.cn'] = 'services.googleapis.com';
          } else {
            currentHosts.remove('services.googleapis.cn');
          }

          ref
              .read(patchClashConfigProvider.notifier)
              .updateState((state) => state.copyWith(hosts: currentHosts));
        },
      ),
    );
  }
}

class CloseConnectionsItem extends ConsumerWidget {
  const CloseConnectionsItem({super.key});

  @override
  Widget build(BuildContext context, ref) {
    final closeConnections = ref.watch(
      appSettingProvider.select((state) => state.closeConnections),
    );
    return ListItem.switchItem(
      title: Text(appLocalizations.autoCloseConnections),
      subtitle: Text(appLocalizations.autoCloseConnectionsDesc),
      delegate: SwitchDelegate(
        value: closeConnections,
        onChanged: (value) async {
          ref
              .read(appSettingProvider.notifier)
              .updateState((state) => state.copyWith(closeConnections: value));
        },
      ),
    );
  }
}

class QuickResponseItem extends ConsumerWidget {
  const QuickResponseItem({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final quickResponse = ref.watch(
      vpnSettingProvider.select((state) => state.quickResponse),
    );

    return ListItem.switchItem(
      title: Text(appLocalizations.quickResponse),
      subtitle: Text(appLocalizations.quickResponseDesc),
      delegate: SwitchDelegate(
        value: quickResponse,
        onChanged: (bool value) {
          ref
              .read(vpnSettingProvider.notifier)
              .updateState((state) => state.copyWith(quickResponse: value));
        },
      ),
    );
  }
}

class NetworkFixItem extends ConsumerWidget {
  const NetworkFixItem({super.key});

  Future<void> _applyNetworkFix(bool enable) async {
    try {
      const regPath =
          r'HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services\NlaSvc\Parameters\Internet';

      if (enable) {
        final commands = [
          'reg add "$regPath" /v ActiveDnsProbeContent /t REG_SZ /d "131.107.255.255" /f',
          'reg add "$regPath" /v ActiveDnsProbeContentV6 /t REG_SZ /d "fd3e:4f5a:5b81::1" /f',
          'reg add "$regPath" /v ActiveDnsProbeHost /t REG_SZ /d "dns.msftncsi.com" /f',
          'reg add "$regPath" /v ActiveDnsProbeHostV6 /t REG_SZ /d "dns.msftncsi.com" /f',
          'reg add "$regPath" /v ActiveWebProbeContent /t REG_SZ /d "" /f',
          'reg add "$regPath" /v ActiveWebProbeContentV6 /t REG_SZ /d "" /f',
          'reg add "$regPath" /v ActiveWebProbeHost /t REG_SZ /d "dns.alidns.com" /f',
          'reg add "$regPath" /v ActiveWebProbeHostV6 /t REG_SZ /d "dns.alidns.com" /f',
          'reg add "$regPath" /v ActiveWebProbePath /t REG_SZ /d "dns-query" /f',
          'reg add "$regPath" /v ActiveWebProbePathV6 /t REG_SZ /d "dns-query" /f',
          'reg add "$regPath" /v CaptivePortalTimer /t REG_DWORD /d 0x00000000 /f',
          'reg add "$regPath" /v CaptivePortalTimerBackOffIncrementsInSeconds /t REG_DWORD /d 0x00000001 /f',
          'reg add "$regPath" /v CaptivePortalTimerMaxInSeconds /t REG_DWORD /d 0x0000001e /f',
          'reg add "$regPath" /v EnableActiveProbing /t REG_DWORD /d 0x00000001 /f',
          'reg add "$regPath" /v PassivePollPeriod /t REG_DWORD /d 0x0000000f /f',
          'reg add "$regPath" /v StaleThreshold /t REG_DWORD /d 0x0000001e /f',
          'reg add "$regPath" /v WebTimeout /t REG_DWORD /d 0x00000023 /f',
        ];

        for (final cmd in commands) {
          windows?.runas(cmd, '', showWindow: false);
        }
      } else {
        final commands = [
          'reg add "$regPath" /v ActiveDnsProbeContent /t REG_SZ /d "131.107.255.255" /f',
          'reg add "$regPath" /v ActiveDnsProbeContentV6 /t REG_SZ /d "fd3e:4f5a:5b81::1" /f',
          'reg add "$regPath" /v ActiveDnsProbeHost /t REG_SZ /d "dns.msftncsi.com" /f',
          'reg add "$regPath" /v ActiveDnsProbeHostV6 /t REG_SZ /d "dns.msftncsi.com" /f',
          'reg add "$regPath" /v ActiveWebProbeContent /t REG_SZ /d "Microsoft NCSI" /f',
          'reg add "$regPath" /v ActiveWebProbeContentV6 /t REG_SZ /d "Microsoft NCSI" /f',
          'reg add "$regPath" /v ActiveWebProbeHost /t REG_SZ /d "www.msftncsi.com" /f',
          'reg add "$regPath" /v ActiveWebProbeHostV6 /t REG_SZ /d "ipv6.msftncsi.com" /f',
          'reg add "$regPath" /v ActiveWebProbePath /t REG_SZ /d "ncsi.txt" /f',
          'reg add "$regPath" /v ActiveWebProbePathV6 /t REG_SZ /d "ncsi.txt" /f',
          'reg add "$regPath" /v CaptivePortalTimer /t REG_DWORD /d 0x00000000 /f',
          'reg add "$regPath" /v CaptivePortalTimerBackOffIncrementsInSeconds /t REG_DWORD /d 0x00000001 /f',
          'reg add "$regPath" /v CaptivePortalTimerMaxInSeconds /t REG_DWORD /d 0x0000001e /f',
          'reg add "$regPath" /v EnableActiveProbing /t REG_DWORD /d 0x00000001 /f',
          'reg add "$regPath" /v PassivePollPeriod /t REG_DWORD /d 0x0000000f /f',
          'reg add "$regPath" /v StaleThreshold /t REG_DWORD /d 0x0000001e /f',
          'reg add "$regPath" /v WebTimeout /t REG_DWORD /d 0x00000023 /f',
        ];

        for (final cmd in commands) {
          windows?.runas(cmd, '', showWindow: false);
        }
      }
    } catch (e) {
      commonPrint.warn('Network fix failed: $e', module: 'System');
      rethrow;
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final networkFix = ref.watch(
      vpnSettingProvider.select((state) => state.networkFix),
    );
    return ListItem.switchItem(
      title: Text(appLocalizations.networkFix),
      subtitle: Text(appLocalizations.networkFixDesc),
      delegate: SwitchDelegate(
        value: networkFix,
        onChanged: (bool value) async {
          try {
            await _applyNetworkFix(value);

            ref
                .read(vpnSettingProvider.notifier)
                .updateState((state) => state.copyWith(networkFix: value));
          } catch (e) {
            if (context.mounted) {
              context.showSnackBar('Network fix failed: $e');
            }
          }
        },
      ),
    );
  }
}

class HighPriorityItem extends ConsumerWidget {
  const HighPriorityItem({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final enableHighPriority = ref.watch(
      appSettingProvider.select((state) => state.enableHighPriority),
    );

    return ListItem.switchItem(
      title: Text(appLocalizations.highPriority),
      subtitle: Text(appLocalizations.highPriorityDesc),
      delegate: SwitchDelegate(
        value: enableHighPriority,
        onChanged: (bool value) async {
          ref
              .read(appSettingProvider.notifier)
              .updateState(
                (state) => state.copyWith(enableHighPriority: value),
              );

          if (system.isWindows) {
            try {
              await globalState.appController.setProcessPriority(value);
            } catch (e) {
              commonPrint.warn(
                'Set process priority failed: $e',
                module: 'System',
              );
              if (context.mounted) {
                context.showSnackBar('Failed to set process priority: $e');
              }
            }
          }
        },
      ),
    );
  }
}

class BatteryOptimizationItem extends StatelessWidget {
  final VoidCallback onRequest;

  const BatteryOptimizationItem({super.key, required this.onRequest});

  @override
  Widget build(BuildContext context) {
    return ListItem.switchItem(
      title: Text(appLocalizations.batteryOptimization),
      subtitle: Text(appLocalizations.batteryOptimizationDesc),
      delegate: SwitchDelegate(value: false, onChanged: (_) => onRequest()),
    );
  }
}

class LoopbackProtectionItem extends ConsumerWidget {
  const LoopbackProtectionItem({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final loopbackProtection = ref.watch(
      vpnSettingProvider.select((state) => state.loopbackProtection),
    );

    return ListItem.switchItem(
      title: Text(appLocalizations.loopbackProtection),
      subtitle: Text(appLocalizations.loopbackProtectionDesc),
      delegate: SwitchDelegate(
        value: loopbackProtection,
        onChanged: (bool value) {
          ref
              .read(vpnSettingProvider.notifier)
              .updateState(
                (state) => state.copyWith(loopbackProtection: value),
              );
        },
      ),
    );
  }
}

class DisableQuicSection extends ConsumerWidget {
  const DisableQuicSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (:disableQuic, :disableQuicBypassDirect) = ref.watch(
      vpnSettingProvider.select(
        (state) => (
          disableQuic: state.disableQuic,
          disableQuicBypassDirect: state.disableQuicBypassDirect,
        ),
      ),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListItem.switchItem(
          title: Text(appLocalizations.disableQuic),
          subtitle: Text(appLocalizations.disableQuicDesc),
          delegate: SwitchDelegate(
            value: disableQuic,
            onChanged: (bool value) {
              ref
                  .read(vpnSettingProvider.notifier)
                  .updateState((state) => state.copyWith(disableQuic: value));
            },
          ),
        ),
        if (disableQuic) ...[
          Divider(
            height: 1,
            thickness: 1,
            color: context.colorScheme.outlineVariant.withValues(
              alpha: context.colorScheme.brightness == Brightness.light
                  ? 0.6
                  : 0.45,
            ),
            indent: 16,
            endIndent: 16,
          ),
          ListItem.switchItem(
            title: Text(appLocalizations.disableQuicBypassDirect),
            subtitle: Text(appLocalizations.disableQuicBypassDirectDesc),
            delegate: SwitchDelegate(
              value: disableQuicBypassDirect,
              onChanged: (bool value) {
                ref
                    .read(vpnSettingProvider.notifier)
                    .updateState(
                      (state) => state.copyWith(disableQuicBypassDirect: value),
                    );
              },
            ),
          ),
        ],
      ],
    );
  }
}

class HighPriorityNotificationItem extends ConsumerWidget {
  const HighPriorityNotificationItem({super.key});

  Future<bool> _showConfirmDialog(BuildContext context) async {
    final result = await globalState.showCommonDialog<bool>(
      child: CommonDialog(
        title: appLocalizations.notificationHighPriority,
        actions: [
          TextButton(
            onPressed: () {
              Navigator.of(context, rootNavigator: true).pop(false);
            },
            child: Text(appLocalizations.cancel),
          ),
          TextButton(
            onPressed: () {
              Navigator.of(context, rootNavigator: true).pop(true);
            },
            child: Text(appLocalizations.confirm),
          ),
        ],
        child: Text(appLocalizations.notificationHighPriorityTip),
      ),
    );
    return result == true;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final highPriority = ref.watch(
      vpnSettingProvider.select((state) => state.highPriorityNotification),
    );
    return ListItem.switchItem(
      title: Text(appLocalizations.notificationHighPriority),
      subtitle: Text(appLocalizations.notificationHighPriorityDesc),
      delegate: SwitchDelegate(
        value: highPriority,
        onChanged: (bool value) async {
          if (value) {
            final confirm = await _showConfirmDialog(context);
            if (!confirm) return;
          }
          ref
              .read(vpnSettingProvider.notifier)
              .updateState(
                (state) => state.copyWith(highPriorityNotification: value),
              );
          if (system.isAndroid) {
            await service?.setHighPriorityNotification(value);
          }
        },
      ),
    );
  }
}

class NetworkSpeedNotificationItem extends ConsumerWidget {
  const NetworkSpeedNotificationItem({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final networkSpeedNotification = ref.watch(
      vpnSettingProvider.select((state) => state.networkSpeedNotification),
    );
    return ListItem.switchItem(
      title: Text(appLocalizations.networkSpeedNotification),
      subtitle: Text(appLocalizations.networkSpeedNotificationDesc),
      delegate: SwitchDelegate(
        value: networkSpeedNotification,
        onChanged: (bool value) async {
          ref
              .read(vpnSettingProvider.notifier)
              .updateState(
                (state) => state.copyWith(networkSpeedNotification: value),
              );
          if (!value && system.isAndroid) {
            await service?.restoreNotification();
          }
        },
      ),
    );
  }
}

class TraySection extends ConsumerWidget {
  const TraySection({super.key});

  Future<void> _showTrayClickBehaviorDialog(
    BuildContext context,
    WidgetRef ref, {
    required TrayClickBehavior leftBehavior,
    required TrayClickBehavior rightBehavior,
  }) async {
    final result = await globalState
        .showCommonDialog<
          ({TrayClickBehavior leftBehavior, TrayClickBehavior rightBehavior})
        >(
          child: _TrayClickBehaviorDialog(
            leftBehavior: leftBehavior,
            rightBehavior: rightBehavior,
          ),
        );
    if (result == null) return;
    ref
        .read(vpnSettingProvider.notifier)
        .updateState(
          (state) => state.copyWith(
            trayLeftClickBehavior: result.leftBehavior,
            trayRightClickBehavior: result.rightBehavior,
          ),
        );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (trayEnhancement, leftBehavior, rightBehavior) = ref.watch(
      vpnSettingProvider.select(
        (state) => (
          state.trayEnhancement,
          state.trayLeftClickBehavior,
          state.trayRightClickBehavior,
        ),
      ),
    );
    final enableTraySpeed = ref.watch(
      vpnSettingProvider.select((state) => state.enableTraySpeed),
    );

    final showClickBehaviorSetting = system.isMacOS;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListItem.switchItem(
          title: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(appLocalizations.trayEnhancement),
              if (showClickBehaviorSetting) ...[
                TitleSettingButton(
                  tooltip: appLocalizations.trayClickBehavior,
                  onTap: () => _showTrayClickBehaviorDialog(
                    context,
                    ref,
                    leftBehavior: leftBehavior,
                    rightBehavior: rightBehavior,
                  ),
                ),
              ],
            ],
          ),
          subtitle: Text(appLocalizations.trayEnhancementDesc),
          delegate: SwitchDelegate(
            value: trayEnhancement,
            onChanged: (bool value) async {
              ref
                  .read(vpnSettingProvider.notifier)
                  .updateState(
                    (state) => state.copyWith(trayEnhancement: value),
                  );
              await globalState.appController.updateTray();
            },
          ),
        ),
        if (system.isMacOS) ...[
          Divider(
            height: 1,
            thickness: 1,
            color: context.colorScheme.outlineVariant.withValues(
              alpha: context.colorScheme.brightness == Brightness.light
                  ? 0.6
                  : 0.45,
            ),
            indent: 16,
            endIndent: 16,
          ),
          ListItem.switchItem(
            title: Text(appLocalizations.enableTraySpeed),
            subtitle: Text(appLocalizations.enableTraySpeedDesc),
            delegate: SwitchDelegate(
              value: enableTraySpeed,
              onChanged: (bool value) async {
                ref
                    .read(vpnSettingProvider.notifier)
                    .updateState(
                      (state) => state.copyWith(enableTraySpeed: value),
                    );
                await globalState.appController.updateTray();
              },
            ),
          ),
        ],
      ],
    );
  }
}

class _TrayClickBehaviorDialog extends StatefulWidget {
  final TrayClickBehavior leftBehavior;
  final TrayClickBehavior rightBehavior;

  const _TrayClickBehaviorDialog({
    required this.leftBehavior,
    required this.rightBehavior,
  });

  @override
  State<_TrayClickBehaviorDialog> createState() =>
      _TrayClickBehaviorDialogState();
}

class _TrayClickBehaviorDialogState extends State<_TrayClickBehaviorDialog> {
  late TrayClickBehavior _leftBehavior;
  late TrayClickBehavior _rightBehavior;

  @override
  void initState() {
    super.initState();
    _leftBehavior = widget.leftBehavior;
    _rightBehavior = widget.rightBehavior;
  }

  List<SegmentOption<TrayClickBehavior>> get _options => [
    SegmentOption(
      value: TrayClickBehavior.showPanel,
      icon: const AppIcon(Icons.dashboard_outlined),
      label: appLocalizations.showPanel,
    ),
    SegmentOption(
      value: TrayClickBehavior.showMenu,
      icon: const AppIcon(Icons.menu),
      label: appLocalizations.showMenu,
    ),
  ];

  @override
  Widget build(BuildContext context) {
    return CommonDialog(
      title: appLocalizations.trayClickBehavior,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(appLocalizations.cancel),
        ),
        FilledButton(
          onPressed: () {
            Navigator.of(
              context,
            ).pop((leftBehavior: _leftBehavior, rightBehavior: _rightBehavior));
          },
          child: Text(appLocalizations.confirm),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            appLocalizations.leftClickBehavior,
            style: context.textTheme.titleSmall,
          ),
          const SizedBox(height: 8),
          SegmentButtonGroup<TrayClickBehavior>(
            options: _options,
            selected: _leftBehavior,
            onSelected: (behavior) => setState(() => _leftBehavior = behavior),
          ),
          const SizedBox(height: 20),
          Text(
            appLocalizations.rightClickBehavior,
            style: context.textTheme.titleSmall,
          ),
          const SizedBox(height: 8),
          SegmentButtonGroup<TrayClickBehavior>(
            options: _options,
            selected: _rightBehavior,
            onSelected: (behavior) => setState(() => _rightBehavior = behavior),
          ),
        ],
      ),
    );
  }
}

/// Root transparent-proxy settings (Bettbox-TProxy, Android only).
/// Bilingual labels are inline because these strings are fork-specific.
class RootProxySection extends StatefulWidget {
  final VoidCallback? onModeChanged;

  const RootProxySection({super.key, this.onModeChanged});

  @override
  State<RootProxySection> createState() => _RootProxySectionState();
}

class _RootProxySectionState extends State<RootProxySection> {
  bool _enabled = false;
  bool _autostart = false;
  bool _kernelAutoUpdate = false;
  bool _busy = false;
  String _kernelVersion = '';
  bool _kernelInstalled = false;
  String _kernelSource = '';
  String _latestVersion = '';
  String _daemonStatus = '';
  int _redirPort = 0;
  int _tproxyPort = 0;

  int get _mixedPort {
    final port = globalState.config.patchClashConfig.mixedPort;
    return port > 0 ? port : 7890;
  }

  @override
  void initState() {
    super.initState();
    _load().then((_) async {
      // First entry with no core installed: offer download/import once
      // per session (the APK does not bundle a core).
      if (!mounted || _kernelInstalled) return;
      final installed = await ensureRootProxyCore(
        mixedPort: _mixedPort,
        promptOnce: true,
      );
      if (installed && mounted) await _load();
    });
  }

  Future<void> _load() async {
    final enabled = await RootProxy.enabled;
    final autostart = await RootProxy.getAutostart();
    final autoUpdate = await RootProxy.kernelAutoUpdate;
    final kernel = await RootProxy.kernelStatus();
    final status = await RootProxy.status();
    final ports = await globalState.detectRootProxyPorts();
    if (!mounted) return;
    setState(() {
      _enabled = enabled;
      _autostart = autostart;
      _kernelAutoUpdate = autoUpdate;
      _kernelInstalled = kernel.installed;
      _kernelVersion = kernel.version;
      _kernelSource = kernel.source;
      _daemonStatus = status;
      _redirPort = ports.redir;
      _tproxyPort = ports.tproxy;
    });
  }

  Future<void> _show(String message) async {
    if (!mounted) return;
    await globalState.showMessage(message: TextSpan(text: message));
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (e) {
      await _show('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
      await _load();
    }
  }

  Future<void> _setAutostart(bool value) =>
      _run(() => _setAutostartInner(value));

  Future<void> _setAutostartInner(bool value) async {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    // Autostart without transparent mode would boot the daemon while the
    // UI thinks VPN mode is active; enabling one enables the other.
    if (value && !_enabled) {
      await _setEnabled(true);
    }
    if (value) {
      final ports = await globalState.detectRootProxyPorts();
      if (ports.redir <= 0 && ports.tproxy <= 0) {
        await _show(
          zh
              ? '当前配置没有写 redir-port / tproxy-port（或都为 0），无法开启开机自启。请先在配置顶层添加（示例：redir-port: 12345、tproxy-port: 12346）。'
              : 'The config has no redir-port / tproxy-port (or both are 0); '
                    'boot autostart cannot be enabled. Add them first (example: '
                    'redir-port: 12345, tproxy-port: 12346).',
        );
        return;
      }
      final conflict = globalState.rootProxyPortConflict(
        ports,
        _mixedPort,
        zh,
      );
      if (conflict != null) {
        await _show(conflict);
        return;
      }
    }
    final lists = globalState.rootProxyAccessLists();
    String? yaml;
    if (value) {
      try {
        yaml = await globalState.buildRootProxyConfigYaml();
      } catch (_) {
        yaml = null;
      }
    }
    final res = await RootProxy.setAutostart(
      value,
      configYaml: yaml,
      mixedPort: _mixedPort,
      bypassPackages: lists.bypass,
      onlyPackages: lists.only,
      onlyMode:
          globalState.config.vpnProps.accessControl.enable &&
          globalState.config.vpnProps.accessControl.mode ==
              AccessControlMode.acceptSelected,
      enableIpv6: globalState.config.patchClashConfig.ipv6,
      homeDir: await appPath.homeDirPath,
    );
    if (!res.ok) await _show(res.message);
  }

  /// Switch proxy mode without orphaning a running daemon/VPN: stop
  /// whichever engine is running before flipping the mode flag.
  Future<void> _setEnabled(bool value) async {
    if (value == _enabled) return;
    if (globalState.isStart || globalState.rootProxyRunning) {
      await globalState.handleStop();
    }
    if (!value && _autostart) {
      // Leaving transparent mode also removes the boot script, or the
      // daemon would come back at boot under VPN mode.
      await _setAutostartInner(false);
    }
    await RootProxy.setEnabled(value);
    if (mounted) setState(() => _enabled = value);
    widget.onModeChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    String t(String zhText, String enText) => zh ? zhText : enText;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListItem.switchItem(
          title: Text(t('Root 透明代理', 'Root transparent proxy')),
          subtitle: Text(
            t(
              '${RootProxy.portsLabel(true, redir: _redirPort, tproxy: _tproxyPort)}；'
                  '端口从配置 redir-port/tproxy-port 识别，不写死。'
                  '守护进程 root 独立运行，划掉后台不停止。首次启动请在 KernelSU/Magisk 给本 App 授权 root。'
                  '请关闭系统「私人 DNS」，否则域名规则可能失效。状态：$_daemonStatus',
              '${RootProxy.portsLabel(false, redir: _redirPort, tproxy: _tproxyPort)}; '
                  'ports are recognized from the config redir-port/tproxy-port, never hardcoded. '
                  'Root daemon survives recents-swipe. Grant root to this app in KernelSU/Magisk on first start. '
                  'Turn off system Private DNS. Status: $_daemonStatus',
            ),
          ),
          delegate: SwitchDelegate(
            value: _enabled,
            onChanged: (value) => _run(() => _setEnabled(value)),
          ),
        ),
        ListItem.switchItem(
          title: Text(t('开机自启动 (service.d)', 'Boot autostart (service.d)')),
          subtitle: Text(
            t(
              '在 /data/adb/service.d/bettbox.sh 安装自启脚本，重启后自动拉起守护进程与规则',
              'Installs /data/adb/service.d/bettbox.sh to start daemon + rules at boot',
            ),
          ),
          delegate: SwitchDelegate(
            value: _autostart,
            onChanged: _busy ? (_) {} : _setAutostart,
          ),
        ),
        ListItem(
          title: Text(t('内核管理/更新', 'Kernel management / update')),
          subtitle: ValueListenableBuilder<RootProxyProgress?>(
            valueListenable: RootProxy.progress,
            builder: (_, progress, _) {
              final sourceLabel = switch (_kernelSource) {
                'download' => t('下载', 'downloaded'),
                'import' => t('本地导入', 'local import'),
                _ => t('未知来源', 'unknown source'),
              };
              final base = !_kernelInstalled
                  ? t(
                      '未安装核心（APK 不内置）。点「安装」下载最新版 arm64 核心，或用下方「导入本地二进制」。',
                      'No core installed (not bundled in the APK). Tap Install to '
                          'download the latest arm64 core, or import a local binary below.',
                    )
                  : t(
                      '已安装 Mihomo：${_kernelVersion.isEmpty ? '未知版本' : _kernelVersion}（来源：$sourceLabel）'
                          '${_latestVersion.isEmpty ? '' : '，最新：$_latestVersion'}',
                      'Installed Mihomo: ${_kernelVersion.isEmpty ? 'unknown version' : _kernelVersion} (source: $sourceLabel)'
                          '${_latestVersion.isEmpty ? '' : ', latest: $_latestVersion'}',
                    );
              if (progress == null || !progress.isActive) {
                return Text(base);
              }
              final zh = Localizations.localeOf(context).languageCode == 'zh';
              return Text('$base\n${progress.label(zh)}');
            },
          ),
          trailing: TextButton(
            onPressed: _busy
                ? null
                : () => _run(() async {
                    if (!_kernelInstalled) {
                      await ensureRootProxyCore(mixedPort: _mixedPort);
                      return;
                    }
                    final check = await RootProxy.kernelCheckUpdate(_mixedPort);
                    if (!check.ok) {
                      await _show(check.message);
                      return;
                    }
                    if (mounted) {
                      setState(() => _latestVersion = check.latest);
                    }
                    if (!check.hasUpdate) {
                      await _show(
                        t(
                          '已是最新版 ${check.current}',
                          'Already latest ${check.current}',
                        ),
                      );
                      return;
                    }
                    // Download progress shows in the subtitle below and
                    // on the home start button; failure offers retry.
                    while (true) {
                      final res = await RootProxy.kernelUpdate(_mixedPort);
                      if (res.ok) {
                        await _show(res.message);
                        break;
                      }
                      final retry = await globalState.showMessage(
                        title: t('核心下载/更新失败', 'Core download/update failed'),
                        message: TextSpan(
                          text: '${res.message}\n\n'
                              '${t('请检查网络后重试；下载优先走当前代理，失败后直连。', 'Check the network and retry; download prefers the current proxy, then direct.')}',
                        ),
                        confirmText: t('重试', 'Retry'),
                      );
                      RootProxy.clearProgress();
                      if (retry != true) break;
                    }
                  }),
            child: Text(_kernelInstalled ? t('检查更新', 'Check') : t('安装', 'Install')),
          ),
        ),
        ListItem.switchItem(
          title: Text(t('内核自动更新', 'Kernel auto-update')),
          subtitle: Text(
            t(
              '仅已安装核心时生效：App 启动时每天至多检查一次，有新版自动下载安装，失败自动回滚。首次下载必须手动确认，不会自动下载。',
              'Only when a core is already installed: check on app start, at most daily; auto-install with rollback. The first download always needs manual confirmation.',
            ),
          ),
          delegate: SwitchDelegate(
            value: _kernelAutoUpdate,
            onChanged: (value) => _run(() async {
              await RootProxy.setKernelAutoUpdate(value);
              if (mounted) setState(() => _kernelAutoUpdate = value);
            }),
          ),
        ),
        ListItem(
          title: Text(t('导入本地二进制', 'Import local binary')),
          subtitle: Text(
            t(
              '选择本地 Mihomo arm64 二进制或 .gz 导入；校验 ELF arm64、-v 版本与当前配置 -t，通过后备份旧核心并安装，守护运行中会自动重启生效',
              'Pick a local Mihomo arm64 binary or .gz; validates ELF arm64, -v and '
                  'config -t, backs up the old core, restarts a running daemon',
            ),
          ),
          onTap: _busy ? null : () => _run(() => importRootProxyCore()),
        ),
        if (_kernelInstalled)
          ListItem(
            title: Text(t('删除核心', 'Delete core')),
            subtitle: Text(
              t(
                '停止守护进程、清除规则、移除开机自启，并删除 /data/adb/bettbox/mihomo（配置与日志保留）',
                'Stop the daemon, clear rules, remove boot autostart and delete '
                    '/data/adb/bettbox/mihomo (config and logs are kept)',
              ),
            ),
            onTap: _busy
                ? null
                : () => _run(() async {
                    final confirmed = await globalState.showMessage(
                      title: t('删除核心？', 'Delete core?'),
                      message: TextSpan(
                        text: t(
                          '将停止透明代理守护进程、清除 iptables 规则、移除 service.d 开机自启，并删除已安装的 Mihomo 核心。之后需重新下载或导入才能启动。确定继续？',
                          'This stops the transparent-proxy daemon, clears iptables '
                              'rules, removes the service.d boot script and deletes the '
                              'installed Mihomo core. You will need to download or import '
                              'it again before starting. Continue?',
                        ),
                      ),
                    );
                    if (confirmed != true) return;
                    if (globalState.isStart || globalState.rootProxyRunning) {
                      await globalState.handleStop();
                    }
                    final res = await RootProxy.kernelDelete();
                    globalState.rootProxyRunning = false;
                    await _show(res.message);
                  }),
          ),
        ListItem(
          title: Text(t('Root 环境检测', 'Root environment check')),
          subtitle: Text(
            t(
              '检测 su / iptables / TPROXY / xt_owner 支持',
              'Probe su / iptables / TPROXY / xt_owner support',
            ),
          ),
          onTap: _busy
              ? null
              : () => _run(() async {
                  final report = await RootProxy.checkKernelSupport();
                  await _show(report);
                }),
        ),
        ListItem(
          title: Text(t('透明代理日志', 'Transparent proxy logs')),
          subtitle: Text(
            t(
              '查看守护进程运行日志与启动日志，可筛选/搜索/导出',
              'Daemon and startup logs with filter, search and export',
            ),
          ),
          onTap: () {
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => const RootProxyLogsPage(),
              ),
            );
          },
        ),
        ListItem(
          title: Text(t('完全清理', 'Full cleanup')),
          subtitle: Text(
            t(
              '停止守护进程、清除规则，删除 service.d 脚本与 /data/adb/bettbox 全部数据',
              'Stop daemon, clear rules, delete service.d script and /data/adb/bettbox',
            ),
          ),
          onTap: _busy
              ? null
              : () => _run(() async {
                  final confirmed = await globalState.showMessage(
                    message: TextSpan(
                      text: t(
                        '将停止守护进程、清除规则并删除 /data/adb/bettbox 与自启脚本，确定继续？',
                        'Stop the daemon, clear rules and delete /data/adb/bettbox and the boot script?',
                      ),
                    ),
                  );
                  if (confirmed != true) return;
                  if (globalState.isStart || globalState.rootProxyRunning) {
                    await globalState.handleStop();
                  }
                  final res = await RootProxy.cleanupAll();
                  globalState.rootProxyRunning = false;
                  widget.onModeChanged?.call();
                  await _show(res.message);
                }),
        ),
      ],
    );
  }
}

class OtherSettingView extends StatefulWidget {
  const OtherSettingView({super.key});

  @override
  State<OtherSettingView> createState() => _OtherSettingViewState();
}

class _OtherSettingViewState extends State<OtherSettingView>
    with WidgetsBindingObserver {
  bool _showBatteryOptimization =
      system.isAndroid && app.ignoringBatteryOptimizations == false;
  bool _isWaitingForSettings = false;
  bool _rootProxyEnabled = false;

  @override
  void initState() {
    super.initState();
    if (!system.isAndroid) return;
    WidgetsBinding.instance.addObserver(this);
    _checkBatteryOptimization();
    RootProxy.enabled.then((value) {
      if (mounted) setState(() => _rootProxyEnabled = value);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    final maxRetries = _isWaitingForSettings ? 3 : 1;
    _isWaitingForSettings = false;
    _checkBatteryOptimization(maxRetries: maxRetries);
  }

  Future<void> _checkBatteryOptimization({int maxRetries = 1}) async {
    for (int attempt = 0; attempt < maxRetries; attempt++) {
      try {
        final isIgnoring = await app.isIgnoringBatteryOptimizations();
        if (!mounted) return;
        if (_showBatteryOptimization == isIgnoring) {
          setState(() => _showBatteryOptimization = !isIgnoring);
        }
        if (isIgnoring || attempt >= maxRetries - 1) return;
        await Future.delayed(const Duration(milliseconds: 666));
      } catch (e) {
        commonPrint.warn('Check battery optimization failed: $e');
        return;
      }
    }
  }

  Future<void> _requestBatteryOptimization() async {
    _isWaitingForSettings = true;
    try {
      await app.requestIgnoreBatteryOptimizations();
    } catch (e) {
      commonPrint.warn('Request battery optimization failed: $e');
      _isWaitingForSettings = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    List<Widget> items = [
      if (system.isAndroid)
        RootProxySection(
          onModeChanged: () {
            RootProxy.enabled.then((value) {
              if (mounted) setState(() => _rootProxyEnabled = value);
            });
          },
        ),
      // VPN-only settings are hidden in root transparent mode.
      if (!_rootProxyEnabled) const SmartAutoStopSection(),
      if (system.isAndroid && !_rootProxyEnabled) const DozeSuspendItem(),
      if (system.isAndroid && !_rootProxyEnabled) const QuickResponseItem(),
      if (system.isAndroid) const StoreFixItem(),
      const LoopbackProtectionItem(),
      const DisableQuicSection(),
      if (system.isAndroid && !_rootProxyEnabled)
        const HighPriorityNotificationItem(),
      if (system.isAndroid && !_rootProxyEnabled)
        const NetworkSpeedNotificationItem(),
      if (!system.isAndroid) const TraySection(),
      if (system.isWindows) const HighPriorityItem(),
      if (system.isWindows) const NetworkFixItem(),
      if (system.isDesktop) const CloseConnectionsItem(),
      if (_showBatteryOptimization)
        BatteryOptimizationItem(onRequest: _requestBatteryOptimization),
    ];

    if (items.isEmpty) {
      return const Center(child: Text('No settings available'));
    }

    return generateListView(generateSection(items: items));
  }
}
