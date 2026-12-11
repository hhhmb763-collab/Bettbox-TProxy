import 'dart:async';

import 'package:bett_box/common/common.dart';
import 'package:bett_box/enum/enum.dart';
import 'package:bett_box/plugins/root_proxy.dart';
import 'package:bett_box/views/root_proxy_logs.dart';
import 'package:material_ui/material_ui.dart';

/// Dashboard widget: tail of the root daemon startup log
/// (/data/adb/bettbox/logs/startup.log). Android only, addable from the
/// dashboard editor. Tap to expand full log with copy/clear.
class StartupLog extends StatefulWidget {
  final DashboardTileSize? size;

  const StartupLog({super.key, this.size});

  @override
  State<StartupLog> createState() => _StartupLogState();
}

class _StartupLogState extends State<StartupLog> {
  String _log = '';
  bool _loaded = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _refresh();
    _timer = Timer.periodic(const Duration(seconds: 10), (_) => _refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    if (!TickerMode.getValuesNotifier(context).value.enabled && _loaded) {
      return;
    }
    final log = await RootProxy.startupLog(lines: 50);
    if (!mounted) return;
    setState(() {
      _log = log;
      _loaded = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final lines = _log.trim().isEmpty
        ? const <String>[]
        : _log.trim().split('\n');
    final tail = lines.length > 6 ? lines.sublist(lines.length - 6) : lines;
    return InkWell(
      onTap: () {
        Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => const RootProxyLogsPage()),
        );
      },
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.receipt_long_outlined,
                  size: 18,
                  color: context.colorScheme.primary,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    zh ? '启动日志' : 'Startup log',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                Icon(
                  Icons.open_in_full,
                  size: 14,
                  color: context.colorScheme.onSurfaceVariant,
                ),
              ],
            ),
            const SizedBox(height: 6),
            Expanded(
              child: tail.isEmpty
                  ? Text(
                      _loaded
                          ? (zh
                                ? '暂无日志\n启动透明代理后这里会显示守护进程事件'
                                : 'No log yet\nDaemon events appear here after starting the transparent proxy')
                          : (zh ? '加载中…' : 'Loading…'),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: context.colorScheme.onSurfaceVariant,
                      ),
                    )
                  : Text(
                      tail.join('\n'),
                      maxLines: 8,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10,
                        height: 1.35,
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
