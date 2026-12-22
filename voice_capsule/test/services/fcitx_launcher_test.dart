import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/fcitx_launcher.dart';
import 'package:voice_capsule/utils/diagnostic_logger.dart';

void main() {
  late DateTime clock;
  late List<String> calls;

  FcitxLauncher make(FutureOr<FcitxScriptResult> Function(String action) run) =>
      FcitxLauncher(
        script: (action) async {
          calls.add(action);
          return run(action);
        },
        now: () => clock,
      );

  setUp(() {
    clock = DateTime(2026);
    calls = [];
  });

  test('退出码 0 为已就绪，1 和 3 为未恢复', () async {
    for (final (result, ready) in [
      ((0, 'started'), true),
      ((0, 'listening'), true),
      ((1, 'failed'), false),
      ((3, 'not-needed'), false),
    ]) {
      expect(await make((_) => result).recover(), ready, reason: '$result');
      expect(await make((_) => result).launch(), ready, reason: '$result');
    }
    expect(calls, everyElement('--ensure'));
  });

  test('是否可恢复只询问，不启动，也不受限频约束', () async {
    for (final (code, answer) in [(0, true), (1, false), (3, false)]) {
      final launcher = make((_) => (code, ''));
      expect(await launcher.recoverable(), answer, reason: '$code');
      expect(await launcher.recoverable(), answer, reason: '$code');
    }
    expect(calls, hasLength(6));
    expect(calls, everyElement('--check'));
  });

  test('启动过 Fcitx5 或失败后，自动兜底一分钟内不再调用脚本', () async {
    for (final run in <FutureOr<FcitxScriptResult> Function(String)>[
      (_) => (0, 'started'),
      (_) => (1, 'not-ready'),
      (_) => (1, 'failed'),
      (_) => (1, ''),
      (_) => throw const FileSystemException('x'),
    ]) {
      calls.clear();
      final launcher = make(run);
      await launcher.recover();
      clock = clock.add(const Duration(seconds: 59));
      expect(await launcher.recover(), isFalse);
      expect(calls, hasLength(1));
      await launcher.launch(); // 用户点击不受限
      expect(calls, hasLength(2));
      clock = clock.add(const Duration(minutes: 1));
      await launcher.recover();
      expect(calls, hasLength(3));
    }
  });

  test('不需要启动或本来就在运行，不计入限频', () async {
    for (final result in [(3, 'not-needed'), (3, ''), (0, 'listening')]) {
      calls.clear();
      final launcher = make((_) => result);
      await launcher.recover();
      await launcher.recover();
      expect(calls, hasLength(2), reason: '$result');
    }
  });

  test('并发调用只启动一次', () async {
    final done = Completer<FcitxScriptResult>();
    final launcher = make((_) => done.future);
    final results = Future.wait([launcher.recover(), launcher.launch()]);
    done.complete((0, 'started'));
    expect(await results, [isTrue, isTrue]);
    expect(calls, hasLength(1));
  });

  test('脚本抛异常时返回 false，之后仍可再次启动', () async {
    final launcher = make((_) => throw const FileSystemException('x'));
    expect(await launcher.recover(), isFalse);
    expect(await launcher.launch(), isFalse);
    expect(await launcher.recoverable(), isFalse);
    expect(calls, hasLength(3));
  });

  test('日志区分发起方和结果', () async {
    const auto = '会话需要 Fcitx5 但未运行，自动启动';
    const user = '用户请求启动 Fcitx5';
    const ready = 'Fcitx5 插件已就绪';
    const failed = '无法启动 Fcitx5';
    final log = File(
        '${DiagnosticLogger.dataHomeOverride}/nextalk/logs/diagnostic.log');
    Future<List<String>> lines(Future<bool> Function() action) async {
      if (log.existsSync()) log.writeAsStringSync('');
      await action();
      if (!log.existsSync()) return [];
      return [
        for (final line in log.readAsLinesSync())
          if (line.contains('[Fcitx]')) line.split('[Fcitx] ').last
      ];
    }

    for (final (result, tail) in [
      ((0, 'started'), ready),
      ((1, 'not-ready'), 'Fcitx5 已启动但插件未就绪'),
      ((1, 'failed'), failed),
      ((1, ''), failed),
    ]) {
      expect(await lines(make((_) => result).recover), [auto, tail]);
      expect(await lines(make((_) => result).launch), [user, tail]);
    }
    expect(await lines(make((_) => (0, 'listening')).recover),
        ['Fcitx5 插件已在监听，无需启动']);
    expect(await lines(make((_) => (3, 'not-needed')).recover), isEmpty);
    expect(await lines(make((_) => (3, 'not-needed')).launch),
        ['用户请求启动 Fcitx5，当前会话不需要启动']);
  });

  group('执行脚本', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('nextalk_script_'));
    tearDown(() => dir.deleteSync(recursive: true));

    String write(String body) {
      final file = File('${dir.path}/script.sh')..writeAsStringSync(body);
      return file.path;
    }

    test('传入动作并返回退出码和状态词', () async {
      final path = write('[[ "\$1" == --check ]] && exit 7; '
          'echo noise >&2; echo started; exit 8');
      expect(await FcitxLauncher.runScript(path, '--check'), (7, ''));
      expect(await FcitxLauncher.runScript(path, '--ensure'), (8, 'started'));
    });

    test('便携包没有脚本，返回不需要处理', () async {
      expect(await FcitxLauncher.runScript('${dir.path}/none', '--ensure'),
          (3, 'not-needed'));
    });

    test('脚本超时后被结束并返回失败', () async {
      final path = write('echo \$\$ >"${dir.path}/pid"\n'
          'while :; do sleep 0.1; done');
      expect(
          await FcitxLauncher.runScript(path, '--ensure',
              timeout: const Duration(seconds: 2)),
          (1, ''));
      final pid = File('${dir.path}/pid').readAsStringSync().trim();
      for (var i = 0; i < 100 && Directory('/proc/$pid').existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(Directory('/proc/$pid').existsSync(), isFalse);
    });
  });
}
