import 'dart:io';

import 'package:bett_box/plugins/root_proxy.dart';
import 'package:bett_box/state.dart';

class BettboxHttpOverrides extends HttpOverrides {
  static bool _isLoopback(String host) {
    if (host.isEmpty || host.toLowerCase() == 'localhost') return true;
    return InternetAddress.tryParse(host)?.isLoopback ?? false;
  }

  static String handleFindProxy(Uri url) {
    if (_isLoopback(url.host)) {
      return 'DIRECT';
    }
    var port = globalState.config.patchClashConfig.mixedPort;
    var isStart = globalState.appState.runTime != null;
    if (RootProxy.enabledCached) {
      // App uid is exempt from iptables; explicit proxy via the daemon
      // mixed-port is what makes IP checks measure the real exit.
      if (port == 0) port = 7890;
      isStart = isStart || globalState.rootProxyRunning;
    }
    if (!isStart || port == 0) return 'DIRECT';
    return 'PROXY localhost:$port';
  }

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.findProxy = handleFindProxy;
    return client;
  }
}
