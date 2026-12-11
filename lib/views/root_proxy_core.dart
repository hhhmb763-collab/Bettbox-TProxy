import 'dart:io';

import 'package:bett_box/common/common.dart';
import 'package:bett_box/plugins/root_proxy.dart';
import 'package:bett_box/state.dart';
import 'package:bett_box/widgets/dialog.dart';
import 'package:material_ui/material_ui.dart';

/// Mihomo core install prompts (Bettbox-TProxy).
///
/// The APK does not bundle a core. The first install always needs an
/// explicit user choice here — download the latest arm64 build or
/// import a local binary/.gz — and is never done silently at start
/// time or by the auto-update toggle.
bool _promptedThisSession = false;

bool get _zh {
  final context = globalState.navigatorKey.currentContext;
  return context != null &&
      Localizations.localeOf(context).languageCode == 'zh';
}

String _t(String zhText, String enText) => _zh ? zhText : enText;

Future<void> _show(String message, {String? title}) async {
  await globalState.showMessage(
    title: title,
    message: TextSpan(text: message),
  );
}

/// Download the latest core (first install or update) with progress in
/// [RootProxy.progress] and a retry dialog on failure.
/// Returns true when a core is installed afterwards.
Future<bool> downloadRootProxyCore(int mixedPort) async {
  while (true) {
    final res = await RootProxy.kernelUpdate(mixedPort);
    if (res.ok) {
      RootProxy.clearProgress();
      await _show(res.message);
      return true;
    }
    final retry = await globalState.showMessage(
      title: _t('核心下载失败', 'Core download failed'),
      message: TextSpan(
        text:
            '${res.message}\n\n'
            '${_t('请检查网络后重试；下载优先走当前代理，失败后直连。也可以改用「导入本地文件」。', 'Check the network and retry; the download prefers the current proxy and falls back to direct. You can also import a local file instead.')}',
      ),
      confirmText: _t('重试', 'Retry'),
    );
    RootProxy.clearProgress();
    if (retry != true) return false;
  }
}

/// Let the user pick a local Mihomo arm64 binary (raw ELF or .gz) and
/// import it. Native side validates ELF arm64, -v and config -t,
/// backs up the old core and restarts a running daemon.
/// Returns true when a core is installed afterwards.
Future<bool> importRootProxyCore() async {
  final platformFile = await picker.pickerFile();
  if (platformFile == null) return false;
  final bytes = await platformFile.readAsBytes();
  if (bytes.isEmpty) {
    await _show(_t('所选文件为空，未导入。', 'The picked file is empty.'));
    return false;
  }
  // Stage into app cache so the native side gets a real file path
  // regardless of the picker's content-URI handling.
  final staged = File(
    '${Directory.systemTemp.path}/bettbox-core-import-${DateTime.now().millisecondsSinceEpoch}',
  );
  await staged.writeAsBytes(bytes, flush: true);
  try {
    final res = await RootProxy.kernelImport(staged.path);
    RootProxy.clearProgress();
    await _show(
      res.message,
      title: res.ok
          ? _t('核心导入成功', 'Core imported')
          : _t('核心导入失败', 'Core import failed'),
    );
    return res.ok;
  } finally {
    if (await staged.exists()) await staged.delete();
  }
}

/// Ensure a core is installed, prompting download/import/cancel when
/// missing. With [promptOnce] (entering the settings section) the
/// prompt shows at most once per app session; the start flow always
/// prompts. Returns true when a core is installed afterwards.
Future<bool> ensureRootProxyCore({
  required int mixedPort,
  bool promptOnce = false,
}) async {
  if (!RootProxy.supported) return false;
  if ((await RootProxy.kernelStatus()).installed) return true;
  if (promptOnce && _promptedThisSession) return false;
  _promptedThisSession = true;
  final choice = await globalState.showCommonDialog<String>(
    child: Builder(
      builder: (context) {
        return CommonDialog(
          title: _t('未安装 Mihomo 核心', 'Mihomo core not installed'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(null),
              child: Text(_t('取消', 'Cancel')),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop('import'),
              child: Text(_t('导入本地文件', 'Import local file')),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop('download'),
              child: Text(_t('下载核心', 'Download core')),
            ),
          ],
          child: Container(
            width: 320,
            child: Text(
              _t(
                '本 APK 不内置 Mihomo 核心，透明代理需要先安装核心才能启动。\n\n'
                    '「下载核心」：从 MetaCubeX/mihomo 官方 Releases 下载最新版 android-arm64 核心（约 20MB）。\n'
                    '「导入本地文件」：选择本地的 Mihomo arm64 二进制或 .gz 文件导入。\n\n'
                    '取消则不启动透明代理。',
                'This APK does not bundle a Mihomo core; the transparent proxy '
                    'needs one installed before it can start.\n\n'
                    '"Download core": fetch the latest android-arm64 build from '
                    'MetaCubeX/mihomo releases (~20 MB).\n'
                    '"Import local file": pick a local Mihomo arm64 binary or .gz.\n\n'
                    'Cancel leaves the transparent proxy stopped.',
              ),
              style: const TextStyle(fontSize: 14, height: 1.5),
            ),
          ),
        );
      },
    ),
  );
  return switch (choice) {
    'download' => downloadRootProxyCore(mixedPort),
    'import' => importRootProxyCore(),
    _ => false,
  };
}
