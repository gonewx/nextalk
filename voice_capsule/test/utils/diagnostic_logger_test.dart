import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/utils/diagnostic_logger.dart';

void main() {
  test('测试环境下日志写到临时目录，不写用户的真实路径', () {
    final home = Platform.environment['HOME']!;
    final xdg = Platform.environment['XDG_DATA_HOME'];
    final realDir = (xdg != null && xdg.isNotEmpty) ? xdg : '$home/.local/share';
    final realLog = File('$realDir/nextalk/logs/diagnostic.log');
    final sizeBefore = realLog.existsSync() ? realLog.lengthSync() : -1;

    expect(DiagnosticLogger.logPath, isNot(realLog.path));
    expect(DiagnosticLogger.logPath, startsWith(Directory.systemTemp.path));

    final marker = 'isolation-${DateTime.now().microsecondsSinceEpoch}';
    DiagnosticLogger.instance.info('LoggerTest', marker);

    expect(File(DiagnosticLogger.logPath).readAsStringSync(),
        contains(marker));
    expect(realLog.existsSync() ? realLog.lengthSync() : -1, sizeBefore);
  });
}
