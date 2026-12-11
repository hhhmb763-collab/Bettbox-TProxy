import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:bett_box/common/system.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Root transparent-proxy mode (Bettbox-TProxy), Android only.
///
/// When enabled, starting the proxy launches a root mihomo daemon from
/// /data/adb/bettbox instead of the VpnService TUN, so it keeps running
/// after the app is swiped away from recents. The redir/tproxy ports
/// are read from the user's own config (redir-port / tproxy-port),
/// never hardcoded; DNS hijack goes to 1053.
/// One start/download stage event from the native side.
class RootProxyProgress {
  final String stage;
  final int percent;
  final int downloaded;
  final int total;
  final String message;

  const RootProxyProgress({
    required this.stage,
    this.percent = -1,
    this.downloaded = -1,
    this.total = -1,
    this.message = '',
  });

  bool get isActive => stage != 'done' && stage != 'failed';

  String label(bool zh) {
    String t(String zhText, String enText) => zh ? zhText : enText;
    final size = downloaded > 0
        ? ' ${(downloaded / 1048576).toStringAsFixed(1)}'
              '${total > 0 ? '/${(total / 1048576).toStringAsFixed(1)}' : ''} MB'
        : '';
    final pct = percent >= 0 ? ' $percent%' : '';
    return switch (stage) {
      'requestingRoot' => t(
        '正在申请 root 权限，请在弹窗中允许…',
        'Requesting root, please allow in the dialog…',
      ),
      'preparingCore' => t('正在准备核心…', 'Preparing core…'),
      'downloadingCore' => t(
        '正在下载核心 $message$pct$size',
        'Downloading core $message$pct$size',
      ),
      'startingDaemon' => t('正在启动守护进程…', 'Starting daemon…'),
      'applyingRules' => t('正在写入透明代理规则…', 'Applying proxy rules…'),
      'selfCheck' => t('正在自检连通性…', 'Checking connectivity…'),
      'done' => t('启动成功', 'Started'),
      'failed' => t('启动失败', 'Start failed'),
      _ => stage,
    };
  }
}

class RootProxy {
  RootProxy._();

  /// Current start/download stage, null when idle. Fed by native
  /// rootProxyProgress events (wired in controller init) and set
  /// optimistically by [start]/[kernelUpdate] so the UI reacts to the
  /// tap immediately.
  static final ValueNotifier<RootProxyProgress?> progress =
      ValueNotifier<RootProxyProgress?>(null);

  static void onProgressEvent(dynamic arguments) {
    final map = arguments as Map? ?? const {};
    progress.value = RootProxyProgress(
      stage: map['stage']?.toString() ?? '',
      percent: (map['percent'] as num?)?.toInt() ?? -1,
      downloaded: (map['downloaded'] as num?)?.toInt() ?? -1,
      total: (map['total'] as num?)?.toInt() ?? -1,
      message: map['message']?.toString() ?? '',
    );
  }

  static void clearProgress() => progress.value = null;

  /// Last recognized config ports (0 = not set in config), refreshed
  /// whenever the daemon config is built or ports are detected. Used
  /// for synchronous UI display (settings subtitle, port dialog).
  static int detectedRedirPort = 0;
  static int detectedTproxyPort = 0;

  /// Parse top-level redir-port / tproxy-port from a config YAML.
  /// Missing or 0 means that takeover mode is not configured.
  static ({int redir, int tproxy}) parsePorts(String yaml) {
    int top(String key) {
      final match = RegExp(
        '^${RegExp.escape(key)}:\\s*(\\d+)',
        multiLine: true,
      ).firstMatch(yaml);
      return int.tryParse(match?.group(1) ?? '') ?? 0;
    }

    final ports = (redir: top('redir-port'), tproxy: top('tproxy-port'));
    detectedRedirPort = ports.redir;
    detectedTproxyPort = ports.tproxy;
    return ports;
  }

  /// Parse the external-controller port from a config YAML
  /// (`external-controller: '127.0.0.1:9091'`). 0 when absent/invalid;
  /// the host part is ignored, the daemon always binds loopback.
  static int parseControllerPort(String yaml) {
    final match = RegExp(
      r"""^external-controller:\s*['"]?[^:'"\s]*:(\d+)""",
      multiLine: true,
    ).firstMatch(yaml);
    final port = int.tryParse(match?.group(1) ?? '') ?? 0;
    detectedControllerPort =
        (port > 0 && port <= 65535) ? port : 0;
    return detectedControllerPort;
  }

  /// Preferred controller port for a config: the user's own
  /// external-controller port when written, else 9090. Occupancy
  /// fallback to a free port happens in the daemon script at start.
  static int preferredControllerPort(String yaml) {
    final fromConfig = parseControllerPort(yaml);
    return fromConfig > 0 ? fromConfig : defaultControllerPort;
  }

  /// Record actual daemon ports reported by the native side.
  static Future<void> _recordActualPorts(Map<String, dynamic> res) async {
    final prefs = await _prefs;
    final controller = (res['controllerPort'] as num?)?.toInt() ?? 0;
    if (controller > 0 && controller <= 65535) {
      controllerPort = controller;
      await prefs.setInt(_controllerPortKey, controller);
    }
    final mixed = (res['mixedPort'] as num?)?.toInt() ?? 0;
    if (mixed > 0 && mixed <= 65535) {
      actualMixedPort = mixed;
      await prefs.setInt(_mixedPortKey, mixed);
    }
  }

  /// Load persisted actual ports (call during app init / before the
  /// first controller request after a restart or boot autostart).
  static Future<void> loadActualPorts() async {
    final prefs = await _prefs;
    final controller = prefs.getInt(_controllerPortKey) ?? 0;
    if (controller > 0 && controller <= 65535) {
      controllerPort = controller;
    }
    final mixed = prefs.getInt(_mixedPortKey) ?? 0;
    if (mixed > 0 && mixed <= 65535) actualMixedPort = mixed;
  }

  /// Human description of the takeover mode for the recognized ports.
  static String portsLabel(bool zh, {int? redir, int? tproxy}) {
    final r = redir ?? detectedRedirPort;
    final t = tproxy ?? detectedTproxyPort;
    String tr(String zhText, String enText) => zh ? zhText : enText;
    if (r > 0 && t > 0) {
      return tr(
        'TCP→$r REDIRECT，UDP→$t TPROXY，DNS 劫持到 $dnsPort',
        'TCP→$r REDIRECT, UDP→$t TPROXY, DNS hijack to $dnsPort',
      );
    }
    if (r > 0) {
      return tr(
        '仅 redir-port $r：TCP+DNS 接管，UDP 直连（配置未写 tproxy-port）',
        'redir-port $r only: TCP+DNS proxied, UDP direct (no tproxy-port in config)',
      );
    }
    if (t > 0) {
      return tr(
        '仅 tproxy-port $t：TCP+UDP 都走 TPROXY，DNS 劫持到 $dnsPort',
        'tproxy-port $t only: TCP+UDP via TPROXY, DNS hijack to $dnsPort',
      );
    }
    return tr(
      '配置未写 redir-port/tproxy-port，透明代理无法启动',
      'No redir-port/tproxy-port in config; transparent proxy cannot start',
    );
  }

  static const dnsPort = 1053;
  static const defaultControllerPort = 9090;

  /// Actual daemon external-controller port. Starts as the port from
  /// the user's config (external-controller: ...:9091) or 9090; the
  /// daemon script moves it to a free port when occupied and reports
  /// the actual value back, which is persisted here so every App-side
  /// controller call targets the port the daemon really listens on.
  static int controllerPort = defaultControllerPort;

  /// Controller port recognized in the current profile config
  /// (0 = not written there).
  static int detectedControllerPort = 0;

  /// Actual daemon mixed-port after occupancy fallback (0 = unknown,
  /// callers fall back to the configured mixed-port).
  static int actualMixedPort = 0;
  static const routingMark = 666;

  static const _enabledKey = 'root_proxy_enabled';
  static const _autostartKey = 'root_proxy_autostart';
  static const _kernelAutoUpdateKey = 'kernel_auto_update';
  static const _kernelLastCheckKey = 'kernel_last_auto_check';
  static const _secretKey = 'root_proxy_secret';
  static const _controllerPortKey = 'root_proxy_controller_port';
  static const _mixedPortKey = 'root_proxy_mixed_port';

  static const _channel = MethodChannel('service');

  static bool get supported => system.isAndroid;

  static Future<SharedPreferences> get _prefs =>
      SharedPreferences.getInstance();

  /// Synchronous cache of [enabled] for UI gating (hide VPN-only
  /// settings in transparent mode). Refreshed on every async read/write;
  /// false until first read, which happens during app init state sync.
  static bool enabledCached = false;

  static Future<bool> get enabled async {
    final value =
        supported && ((await _prefs).getBool(_enabledKey) ?? false);
    enabledCached = value;
    return value;
  }

  static Future<void> setEnabled(bool value) async {
    enabledCached = value;
    await (await _prefs).setBool(_enabledKey, value);
  }

  static Future<bool> get autostart async =>
      (await _prefs).getBool(_autostartKey) ?? false;

  static Future<void> setAutostartPref(bool value) async =>
      (await _prefs).setBool(_autostartKey, value);

  static Future<bool> get kernelAutoUpdate async =>
      (await _prefs).getBool(_kernelAutoUpdateKey) ?? false;

  static Future<void> setKernelAutoUpdate(bool value) async =>
      (await _prefs).setBool(_kernelAutoUpdateKey, value);

  /// External-controller secret for the daemon (loopback only). Generated
  /// once and persisted; never leaves the device.
  static Future<String> get secret async {
    final prefs = await _prefs;
    var value = prefs.getString(_secretKey);
    if (value == null || value.isEmpty) {
      final random = Random.secure();
      value = List.generate(
        24,
        (_) => 'abcdefghijklmnopqrstuvwxyz0123456789'[random.nextInt(36)],
      ).join();
      await prefs.setString(_secretKey, value);
    }
    return value;
  }

  static Future<Map<String, dynamic>> _invoke(
    String method,
    Map<String, dynamic> args,
  ) async {
    final res = await _channel.invokeMapMethod<String, dynamic>(method, args);
    return res ?? {};
  }

  static Future<({bool ok, String message, String code})> start({
    required String configYaml,
    required int mixedPort,
    required List<String> bypassPackages,
    required List<String> onlyPackages,
    bool onlyMode = false,
    required bool enableIpv6,
    required String homeDir,
  }) async {
    progress.value = const RootProxyProgress(stage: 'requestingRoot');
    final ports = parsePorts(configYaml);
    final res = await _invoke('rootProxyStart', {
      'config': configYaml,
      'mixedPort': mixedPort,
      'controllerPort': preferredControllerPort(configYaml),
      'redirPort': ports.redir,
      'tproxyPort': ports.tproxy,
      'bypassPackages': bypassPackages,
      'onlyPackages': onlyPackages,
      'onlyMode': onlyMode,
      'enableIpv6': enableIpv6,
      'homeDir': homeDir,
    });
    await _recordActualPorts(res);
    return (
      ok: res['ok'] == true,
      message: res['message']?.toString() ?? '',
      code: res['code']?.toString() ?? '',
    );
  }

  static Future<({bool ok, String message})> reload({
    required String configYaml,
    required int mixedPort,
    required List<String> bypassPackages,
    required List<String> onlyPackages,
    bool onlyMode = false,
    required bool enableIpv6,
    required String homeDir,
  }) async {
    final ports = parsePorts(configYaml);
    final res = await _invoke('rootProxyReload', {
      'config': configYaml,
      'mixedPort': mixedPort,
      'controllerPort': preferredControllerPort(configYaml),
      'redirPort': ports.redir,
      'tproxyPort': ports.tproxy,
      'bypassPackages': bypassPackages,
      'onlyPackages': onlyPackages,
      'onlyMode': onlyMode,
      'enableIpv6': enableIpv6,
      'homeDir': homeDir,
      'secret': await secret,
    });
    await _recordActualPorts(res);
    return (ok: res['ok'] == true, message: res['message']?.toString() ?? '');
  }

  static Future<({bool ok, String message})> stop() async {
    final res = await _invoke('rootProxyStop', {});
    return (ok: res['ok'] == true, message: res['message']?.toString() ?? '');
  }

  /// "RUNNING <pid>" | "DAEMON_ONLY <pid>" | "STOPPED"
  static Future<String> status() async {
    if (!supported) return 'STOPPED';
    try {
      final res = await _invoke('rootProxyStatus', {});
      await _recordActualPorts(res);
      return res['status']?.toString() ?? 'STOPPED';
    } catch (_) {
      return 'STOPPED';
    }
  }

  static Future<bool> get isRunning async =>
      (await status()).startsWith('RUNNING');

  static Future<String> checkKernelSupport() async {
    final res = await _invoke('rootProxyCheck', {});
    return res['report']?.toString() ?? '';
  }

  static Future<({bool ok, String message})> setAutostart(
    bool enabled, {
    String? configYaml,
    required int mixedPort,
    required List<String> bypassPackages,
    required List<String> onlyPackages,
    bool onlyMode = false,
    required bool enableIpv6,
    required String homeDir,
  }) async {
    final ports = configYaml == null
        ? (redir: detectedRedirPort, tproxy: detectedTproxyPort)
        : parsePorts(configYaml);
    final res = await _invoke('rootProxySetAutostart', {
      'enabled': enabled,
      'config': configYaml,
      'mixedPort': mixedPort,
      'controllerPort': configYaml == null
          ? controllerPort
          : preferredControllerPort(configYaml),
      'redirPort': ports.redir,
      'tproxyPort': ports.tproxy,
      'bypassPackages': bypassPackages,
      'onlyPackages': onlyPackages,
      'onlyMode': onlyMode,
      'enableIpv6': enableIpv6,
      'homeDir': homeDir,
    });
    final ok = res['ok'] == true;
    if (ok) await setAutostartPref(enabled);
    return (ok: ok, message: res['message']?.toString() ?? '');
  }

  static Future<bool> getAutostart() async {
    try {
      final res = await _invoke('rootProxyGetAutostart', {});
      return res['enabled'] == true;
    } catch (_) {
      return autostart;
    }
  }

  static Future<({bool ok, String message})> cleanupAll() async {
    final res = await _invoke('rootProxyCleanup', {});
    final ok = res['ok'] == true;
    if (ok) {
      await setAutostartPref(false);
      await setEnabled(false);
    }
    return (ok: ok, message: res['message']?.toString() ?? '');
  }

  static Future<String> startupLog({int lines = 200}) async {
    if (!supported) return '';
    try {
      final res = await _invoke('rootProxyStartupLog', {'lines': lines});
      return res['log']?.toString() ?? '';
    } catch (_) {
      return '';
    }
  }

  static Future<bool> clearStartupLog() async {
    try {
      final res = await _invoke('rootProxyClearStartupLog', {});
      return res['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  /// source: 'mihomo' (daemon output) or 'startup' (event log).
  static Future<String> readLog(String source, {int lines = 500}) async {
    if (!supported) return '';
    try {
      final res = await _invoke('rootProxyReadLog', {
        'source': source,
        'lines': lines,
      });
      return res['log']?.toString() ?? '';
    } catch (_) {
      return '';
    }
  }

  static Future<bool> clearLog(String source) async {
    try {
      final res = await _invoke('rootProxyClearLog', {'source': source});
      return res['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  // ------------------------------------------------------ kernel update --
  // The APK does not bundle a mihomo core. It is installed only by an
  // explicit user choice: [kernelUpdate] (download latest arm64) or
  // [kernelImport] (local binary/.gz). Nothing downloads silently.
  /// (installed, version, source) — source: 'download' | 'import' | ''.
  static Future<({bool installed, String version, String source})>
  kernelStatus() async {
    try {
      final res = await _invoke('kernelStatus', {});
      return (
        installed: res['installed'] == true,
        version: res['version']?.toString() ?? '',
        source: res['source']?.toString() ?? '',
      );
    } catch (_) {
      return (installed: false, version: '', source: '');
    }
  }

  /// Import a local mihomo arm64 binary (raw ELF or .gz) picked by the
  /// user. Native side validates ELF arm64, -v and config -t, backs up
  /// the old core and restarts a running daemon (rollback on failure).
  static Future<({bool ok, String message, String version, String code})>
  kernelImport(String path) async {
    progress.value = const RootProxyProgress(stage: 'preparingCore');
    try {
      final res = await _invoke('kernelImport', {'path': path});
      return (
        ok: res['ok'] == true,
        message: res['message']?.toString() ?? '',
        version: res['version']?.toString() ?? '',
        code: res['code']?.toString() ?? '',
      );
    } finally {
      if (progress.value?.isActive ?? false) clearProgress();
    }
  }

  /// Delete the core; native side stops the daemon, clears rules and
  /// removes boot autostart first.
  static Future<({bool ok, String message})> kernelDelete() async {
    final res = await _invoke('kernelDelete', {});
    final ok = res['ok'] == true;
    if (ok) await setAutostartPref(false);
    return (ok: ok, message: res['message']?.toString() ?? '');
  }

  static Future<String> kernelCurrentVersion() async {
    final res = await _invoke('kernelCurrentVersion', {});
    return res['version']?.toString() ?? '';
  }

  static Future<
    ({bool ok, String current, String latest, bool hasUpdate, String message})
  >
  kernelCheckUpdate(int mixedPort) async {
    await loadActualPorts();
    final res = await _invoke('kernelCheckUpdate', {
      'mixedPort': actualMixedPort > 0 ? actualMixedPort : mixedPort,
    });
    return (
      ok: res['ok'] == true,
      current: res['current']?.toString() ?? '',
      latest: res['latest']?.toString() ?? '',
      hasUpdate: res['hasUpdate'] == true,
      message: res['message']?.toString() ?? '',
    );
  }

  static Future<
    ({bool ok, String message, String version, String code})
  >
  kernelUpdate(int mixedPort) async {
    progress.value = const RootProxyProgress(stage: 'requestingRoot');
    try {
      await loadActualPorts();
      final res = await _invoke('kernelUpdate', {
        'mixedPort': actualMixedPort > 0 ? actualMixedPort : mixedPort,
      });
      return (
        ok: res['ok'] == true,
        message: res['message']?.toString() ?? '',
        version: res['version']?.toString() ?? '',
        code: res['code']?.toString() ?? '',
      );
    } finally {
      // Keep a failed stage visible until the alert is dismissed by the
      // caller; clear only the in-flight stages here.
      if (progress.value?.isActive ?? false) clearProgress();
    }
  }

  /// Auto-update: at most once per day, only when the toggle is on and
  /// a core is already installed — the first download always needs an
  /// explicit user confirmation, never happens silently here.
  /// Returns a user-facing message when an update was installed/failed,
  /// or null when nothing was done.
  static Future<String?> maybeAutoUpdateKernel(int mixedPort) async {
    if (!supported || !await kernelAutoUpdate) return null;
    if (!(await kernelStatus()).installed) return null;
    final prefs = await _prefs;
    final last = prefs.getInt(_kernelLastCheckKey) ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - last < const Duration(hours: 24).inMilliseconds) return null;
    await prefs.setInt(_kernelLastCheckKey, now);
    final check = await kernelCheckUpdate(mixedPort);
    if (!check.ok || !check.hasUpdate) return null;
    final res = await kernelUpdate(mixedPort);
    final zh = Platform.localeName.toLowerCase().startsWith('zh');
    if (!res.ok) {
      // Keep the failed stage until the caller shows the alert.
    } else {
      clearProgress();
    }
    return res.ok
        ? (zh
              ? 'Mihomo 内核已自动更新：${res.message}'
              : 'Mihomo core auto-updated: ${res.message}')
        : (zh
              ? 'Mihomo 内核自动更新失败：${res.message}'
              : 'Mihomo core auto-update failed: ${res.message}');
  }

  // ------------------------------------------- daemon controller API ----
  static Future<HttpClientResponse?> _controller(
    String method,
    String path, {
    Object? body,
    bool retried = false,
  }) async {
    await loadActualPorts();
    try {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 3)
        ..findProxy = (_) => 'DIRECT';
      final request = await client.openUrl(
        method,
        Uri.parse('http://127.0.0.1:$controllerPort$path'),
      );
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer ${await secret}',
      );
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.write(json.encode(body));
      }
      final response = await request.close();
      client.close();
      return response;
    } catch (_) {
      // The daemon may have moved ports at boot/tile start while the
      // persisted port is stale: refresh from the script once, retry.
      if (!retried) {
        final before = controllerPort;
        await status();
        if (controllerPort != before) {
          return _controller(method, path, body: body, retried: true);
        }
      }
      return null;
    }
  }

  /// Daemon liveness via external-controller (in addition to pid/rules).
  static Future<bool> controllerAlive() async {
    final res = await _controller('GET', '/version');
    if (res == null) return false;
    await res.drain<void>();
    return res.statusCode == 200;
  }

  /// Switch a proxy group in the running daemon (node selection also
  /// persists via profile.store-selected in the daemon home).
  static Future<bool> changeProxy(String group, String name) async {
    final res = await _controller(
      'PUT',
      '/proxies/${Uri.encodeComponent(group)}',
      body: {'name': name},
    );
    if (res == null) return false;
    await res.drain<void>();
    return res.statusCode >= 200 && res.statusCode < 300;
  }

  /// One traffic sample from the daemon: (up, down) bytes/sec plus
  /// cumulative totals since daemon start.
  static Future<({int up, int down, int upTotal, int downTotal})?>
  trafficSample() async {
    final res = await _controller('GET', '/traffic');
    if (res == null || res.statusCode != 200) return null;
    final line = await res
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 3), onTimeout: () => '');
    if (line.isEmpty) return null;
    final map = json.decode(line) as Map<String, dynamic>;
    return (
      up: (map['up'] as num?)?.toInt() ?? 0,
      down: (map['down'] as num?)?.toInt() ?? 0,
      upTotal: (map['upTotal'] as num?)?.toInt() ?? 0,
      downTotal: (map['downTotal'] as num?)?.toInt() ?? 0,
    );
  }

  /// Active connection count from the daemon controller.
  static Future<int?> connectionsCount() async {
    final res = await _controller('GET', '/connections');
    if (res == null || res.statusCode != 200) return null;
    final body = await res.transform(utf8.decoder).join();
    final map = json.decode(body) as Map<String, dynamic>;
    final list = map['connections'] as List?;
    return list?.length ?? 0;
  }

  /// Daemon memory usage in bytes from the controller.
  static Future<int?> memoryUsage() async {
    final res = await _controller('GET', '/memory');
    if (res == null || res.statusCode != 200) return null;
    final line = await res
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 3), onTimeout: () => '');
    if (line.isEmpty) return null;
    final map = json.decode(line) as Map<String, dynamic>;
    return (map['inuse'] as num?)?.toInt();
  }

  /// Close all daemon connections (node-switch disconnect option).
  static Future<bool> closeAllConnections() async {
    final res = await _controller('DELETE', '/connections');
    if (res == null) return false;
    await res.drain<void>();
    return res.statusCode >= 200 && res.statusCode < 300;
  }
}
