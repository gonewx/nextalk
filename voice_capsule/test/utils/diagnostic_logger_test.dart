import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/text_injection_service.dart';
import 'package:voice_capsule/utils/diagnostic_logger.dart';
import 'package:voice_capsule/utils/input_trace.dart';

void main() {
  test('测试环境下日志写到临时目录，不写用户的真实路径', () {
    final home = Platform.environment['HOME']!;
    final xdg = Platform.environment['XDG_DATA_HOME'];
    final realDir =
        (xdg != null && xdg.isNotEmpty) ? xdg : '$home/.local/share';
    final realLog = File('$realDir/nextalk/logs/diagnostic.log');

    expect(DiagnosticLogger.logPath, isNot(realLog.path));
    expect(DiagnosticLogger.logPath, startsWith(Directory.systemTemp.path));

    final marker = 'isolation-${DateTime.now().microsecondsSinceEpoch}';
    DiagnosticLogger.instance.info('LoggerTest', marker);

    expect(File(DiagnosticLogger.logPath).readAsStringSync(), contains(marker));
  });

  final logger = DiagnosticLogger.instance;
  final file = File(DiagnosticLogger.logPath);

  test('默认级别不输出调试信息，单行日志清除敏感字段与堆栈', () {
    expect(DiagnosticLogger.enabled('DEBUG', minimum: 'INFO'), isFalse);
    expect(DiagnosticLogger.enabled('WARN', minimum: 'WARN'), isTrue);
    expect(DiagnosticLogger.enabled('INFO', minimum: 'ERROR'), isFalse);
    logger.warn('Test', '/home/alice/file\nBearer private123 token=credential');
    logger.exception(
        'Test', Exception('private123'), StackTrace.fromString('traceSecret'));
    final raw = file.readAsStringSync();
    for (final secret in ['alice', 'private123', 'credential', 'traceSecret']) {
      expect(raw, isNot(contains(secret)));
    }
  });

  test('轮转后按时间导出最近 50 条输入事件，过滤旧日志和伪造字段', () async {
    final stale = File('${file.path}_2020-01-01.bak')
      ..writeAsStringSync('stale')
      ..setLastModifiedSync(DateTime.now().subtract(const Duration(days: 8)));
    await logger.initialize();
    expect(stale.existsSync(), isFalse);
    for (var i = 0; i < 4; i++) {
      file.writeAsStringSync('x' * DiagnosticLogger.maxBytes);
      logger.warn('Test', 'rotate');
    }
    expect(File('${file.path}.3').existsSync(), isTrue);
    expect(File('${file.path}.4').existsSync(), isFalse);
    final ids = <String>[];
    for (var i = 0; i < 51; i++) {
      final trace = InputTrace()
        ..mark('finish', 'submitted', route: 'xtest', level: 'WARN');
      ids.add(trace.id);
    }
    file.renameSync('${file.path}.1');
    logger.warn('Input',
        'id=123 backend=secretapp stage=finish result=submitted elapsed_ms=0 stage_ms=0');
    logger.warn('Legacy', 'secretSample');
    final events = await logger.recentEvents();
    expect(events.map((e) => e['id']), ids.skip(1));
    final output =
        File(await DiagnosticLogger.saveReport(await logger.report()));
    expect(output.readAsStringSync(), isNot(contains('secret')));
    expect(jsonDecode(output.readAsStringSync())['events'], events);
    expect(output.statSync().mode & 63, 0);
    expect(output.parent.statSync().mode & 63, 0);
  });

  test('每种上屏结果都进入诊断报告', () async {
    await logger.initialize();
    for (final delivery in Delivery.values) {
      InputTrace().mark('finish', delivery.name, level: 'WARN');
    }
    final events = await logger.recentEvents();
    expect(events.map((e) => e['result']).toSet(),
        containsAll(Delivery.values.map((d) => d.name)));
  });

  test('错误对话框仅导出固定错误类别', () async {
    final report = await logger.exportReport(
        error: const FileSystemException('secretFailure', '/home/secretPath'));
    expect(jsonDecode(report)['errorCategory'], 'filesystem');
    expect(report, isNot(contains('secret')));
  });

  test('并发提交隔离，恢复时的剪贴板变更不会覆盖原始原因', () async {
    final a = InputTrace(steps: []), b = InputTrace();
    await Future.wait([
      for (final trace in [a, b])
        trace.run(() async {
          await Future<void>.delayed(Duration.zero);
          expect(InputTrace.current, same(trace));
          trace.mark('focus', 'missing', level: 'DEBUG');
          expect(trace.failure, isNull);
          trace.mark('read', 'timeout');
          trace.mark('restore', 'changed');
          expect(trace.failure, 'read.timeout');
        })
    ]);
    expect(a.id, isNot(b.id));
    expect(a.steps, hasLength(3));
    expect(InputTrace.current, isNull);
  });

  test('诊断报告保留焦点查询的各种原因', () async {
    for (final result in ['timeout', 'ambiguous']) {
      final trace = InputTrace()..mark('focus', result);
      final events = await logger.recentEvents();
      expect(events.last['id'], trace.id);
      expect(events.last['result'], result);
    }
  });
}
