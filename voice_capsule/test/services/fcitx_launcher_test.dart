import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/fcitx_launcher.dart';

void main() {
  late DateTime clock;
  late List<String> calls;

  FcitxLauncher make(FutureOr<int> Function(String action) script) =>
      FcitxLauncher(
        script: (action) async {
          calls.add(action);
          return script(action);
        },
        now: () => clock,
      );

  setUp(() {
    clock = DateTime(2026);
    calls = [];
  });

  test('退出码 0 为已就绪，1 和 3 为未恢复', () async {
    for (final (code, ready) in [(0, true), (1, false), (3, false)]) {
      expect(await make((_) => code).recover(), ready, reason: '$code');
      expect(await make((_) => code).launch(), ready, reason: '$code');
    }
    expect(calls, everyElement('--ensure'));
  });

  test('是否可恢复只询问，不启动，也不受限频约束', () async {
    for (final (code, answer) in [(0, true), (1, false), (3, false)]) {
      final launcher = make((_) => code);
      expect(await launcher.recoverable(), answer, reason: '$code');
      expect(await launcher.recoverable(), answer, reason: '$code');
    }
    expect(calls, hasLength(6));
    expect(calls, everyElement('--check'));
  });

  test('自动兜底一分钟内只调用一次，用户点击不受限', () async {
    final launcher = make((_) => 1);
    expect(await launcher.recover(), isFalse);
    clock = clock.add(const Duration(seconds: 59));
    expect(await launcher.recover(), isFalse);
    expect(calls, hasLength(1));
    expect(await launcher.launch(), isFalse);
    expect(calls, hasLength(2));
    clock = clock.add(const Duration(minutes: 1));
    expect(await launcher.recover(), isFalse);
    expect(calls, hasLength(3));
  });

  test('并发调用只启动一次', () async {
    final done = Completer<int>();
    final launcher = make((_) => done.future);
    final results = Future.wait([launcher.recover(), launcher.launch()]);
    done.complete(0);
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

  group('执行脚本', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('nextalk_script_'));
    tearDown(() => dir.deleteSync(recursive: true));

    String write(String body) {
      final file = File('${dir.path}/script.sh')..writeAsStringSync(body);
      return file.path;
    }

    test('传入动作并返回退出码', () async {
      final path = write('[[ "\$1" == --check ]] && exit 7; exit 8');
      expect(await FcitxLauncher.runScript(path, '--check'), 7);
      expect(await FcitxLauncher.runScript(path, '--ensure'), 8);
    });

    test('便携包没有脚本，返回不需要处理', () async {
      expect(await FcitxLauncher.runScript('${dir.path}/none', '--ensure'), 3);
    });

    test('脚本超时后被结束并返回失败', () async {
      final path = write('echo \$\$ >"${dir.path}/pid"\n'
          'while :; do sleep 0.1; done');
      expect(
          await FcitxLauncher.runScript(path, '--ensure',
              timeout: const Duration(seconds: 2)),
          1);
      final pid = File('${dir.path}/pid').readAsStringSync().trim();
      for (var i = 0; i < 100 && Directory('/proc/$pid').existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(Directory('/proc/$pid').existsSync(), isFalse);
    });
  });
}
