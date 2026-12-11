import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:bett_box/common/common.dart';
import 'package:bett_box/plugins/root_proxy.dart';
import 'package:bett_box/state.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

enum _LogLevel { all, debug, info, warning, error }

_LogLevel _parseLevel(String line) {
  final lower = line.toLowerCase();
  if (lower.contains('level=error') ||
      lower.contains('level=fatal') ||
      lower.contains('[err]') ||
      lower.contains('[fatal]')) {
    return _LogLevel.error;
  }
  if (lower.contains('level=warning') ||
      lower.contains('level=warn') ||
      lower.contains('[wrn]') ||
      lower.contains('[warn]')) {
    return _LogLevel.warning;
  }
  if (lower.contains('level=debug') || lower.contains('[dbg]')) {
    return _LogLevel.debug;
  }
  // level=info and unparseable lines are kept as info, never dropped.
  return _LogLevel.info;
}

/// Full daemon log page (settings → transparent proxy logs).
/// Source tabs: Mihomo output / startup events. Level filter, keyword
/// search, follow mode, load-more paging, copy/export/clear.
class RootProxyLogsPage extends StatefulWidget {
  const RootProxyLogsPage({super.key});

  @override
  State<RootProxyLogsPage> createState() => _RootProxyLogsPageState();
}

class _RootProxyLogsPageState extends State<RootProxyLogsPage> {
  String _source = 'mihomo';
  _LogLevel _level = _LogLevel.all;
  String _keyword = '';
  bool _follow = true;
  int _lines = 500;
  List<String> _allLines = const [];
  bool _loading = false;
  Timer? _timer;
  final _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _refresh();
    _timer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (_follow) _refresh();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_loading) return;
    _loading = true;
    try {
      final text = await RootProxy.readLog(_source, lines: _lines);
      if (!mounted) return;
      setState(() {
        _allLines = text.isEmpty ? const [] : text.split('\n');
      });
      if (_follow && _scrollController.hasClients) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scrollController.hasClients) {
            _scrollController.jumpTo(
              _scrollController.position.maxScrollExtent,
            );
          }
        });
      }
    } finally {
      _loading = false;
    }
  }

  List<String> get _filtered {
    return _allLines.where((line) {
      if (_level != _LogLevel.all && _parseLevel(line) != _level) {
        return false;
      }
      if (_keyword.isNotEmpty &&
          !line.toLowerCase().contains(_keyword.toLowerCase())) {
        return false;
      }
      return true;
    }).toList();
  }

  Color _levelColor(BuildContext context, _LogLevel level) {
    return switch (level) {
      _LogLevel.error => context.colorScheme.error,
      _LogLevel.warning => Colors.orange,
      _LogLevel.debug => context.colorScheme.onSurfaceVariant,
      _ => context.colorScheme.onSurface,
    };
  }

  Future<void> _copy(String text, bool zh) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    await globalState.showMessage(
      message: TextSpan(text: zh ? '已复制' : 'Copied'),
    );
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    String t(String zhText, String enText) => zh ? zhText : enText;
    final filtered = _filtered;
    return Scaffold(
      appBar: AppBar(
        title: Text(t('透明代理日志', 'Transparent proxy logs')),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: t('刷新', 'Refresh'),
            onPressed: _refresh,
          ),
          PopupMenuButton<String>(
            onSelected: (value) async {
              switch (value) {
                case 'copyFiltered':
                  await _copy(filtered.join('\n'), zh);
                case 'copyAll':
                  await _copy(_allLines.join('\n'), zh);
                case 'export':
                  final name = _source == 'startup'
                      ? 'bettbox-startup.log'
                      : 'bettbox-mihomo.log';
                  await picker.saveFile(
                    name,
                    Uint8List.fromList(utf8.encode(_allLines.join('\n'))),
                  );
                case 'clear':
                  await RootProxy.clearLog(_source);
                  await _refresh();
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                value: 'copyFiltered',
                child: Text(t('复制当前筛选结果', 'Copy filtered')),
              ),
              PopupMenuItem(
                value: 'copyAll',
                child: Text(t('复制全部', 'Copy all')),
              ),
              PopupMenuItem(
                value: 'export',
                child: Text(t('导出日志文件', 'Export log file')),
              ),
              PopupMenuItem(
                value: 'clear',
                child: Text(t('清空日志', 'Clear log')),
              ),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: SegmentedButton<String>(
              segments: [
                ButtonSegment(
                  value: 'mihomo',
                  label: Text(t('运行日志', 'Daemon log')),
                ),
                ButtonSegment(
                  value: 'startup',
                  label: Text(t('启动日志', 'Startup log')),
                ),
              ],
              selected: {_source},
              onSelectionChanged: (value) {
                setState(() {
                  _source = value.first;
                  _lines = 500;
                });
                _refresh();
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: TextField(
              decoration: InputDecoration(
                hintText: t('关键词搜索', 'Search keyword'),
                prefixIcon: const Icon(Icons.search),
                isDense: true,
                border: const OutlineInputBorder(),
              ),
              onChanged: (value) => setState(() => _keyword = value),
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                for (final level in _LogLevel.values)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(switch (level) {
                        _LogLevel.all => t('全部', 'All'),
                        _LogLevel.debug => 'Debug',
                        _LogLevel.info => 'Info',
                        _LogLevel.warning => 'Warning',
                        _LogLevel.error => 'Error',
                      }),
                      selected: _level == level,
                      onSelected: (_) => setState(() => _level = level),
                    ),
                  ),
                const SizedBox(width: 8),
                Text(t('跟随', 'Follow')),
                Switch(
                  value: _follow,
                  onChanged: (value) => setState(() => _follow = value),
                ),
                TextButton(
                  onPressed: () {
                    setState(() => _lines += 1000);
                    _refresh();
                  },
                  child: Text(t('加载更多 ($_lines 行)', 'Load more ($_lines)')),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: filtered.isEmpty
                ? Center(
                    child: Text(
                      t(
                        '暂无日志（未启动过透明代理或未授权 root）',
                        'No log yet (proxy never started or root not granted)',
                      ),
                    ),
                  )
                : ListView.builder(
                    controller: _scrollController,
                    itemCount: filtered.length,
                    itemBuilder: (context, index) {
                      final line = filtered[index];
                      final level = _parseLevel(line);
                      return InkWell(
                        onLongPress: () => _copy(line, zh),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 2,
                          ),
                          child: Text(
                            line,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11,
                              height: 1.35,
                              color: _levelColor(context, level),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
