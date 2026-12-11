import 'package:bett_box/plugins/root_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('parseControllerPort', () {
    test('reads quoted loopback controller from user config', () {
      expect(
        RootProxy.parseControllerPort(
          "mixed-port: 7890\nexternal-controller: '127.0.0.1:9091'\n",
        ),
        9091,
      );
    });

    test('reads unquoted and host-less forms', () {
      expect(
        RootProxy.parseControllerPort('external-controller: 127.0.0.1:9091\n'),
        9091,
      );
      expect(
        RootProxy.parseControllerPort('external-controller: ":9092"\n'),
        9092,
      );
    });

    test('absent or invalid means not configured, preferred falls back', () {
      expect(RootProxy.parseControllerPort('mixed-port: 7890\n'), 0);
      expect(RootProxy.preferredControllerPort('mixed-port: 7890\n'), 9090);
      expect(
        RootProxy.preferredControllerPort(
          "external-controller: '127.0.0.1:9091'\n",
        ),
        9091,
      );
    });
  });
}
