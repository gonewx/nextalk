import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/main.dart';

/// 显示界面之前出错时不能留下没有窗口、却占着 socket 的进程
void main() {
  late List<String> steps;
  Future<void> start(Future<void> Function() body,
          {Future<void> Function()? notify}) =>
      guardStartup(body,
          notify: notify ?? () async => steps.add('notify'),
          release: () async => steps.add('release'),
          quit: (code) => steps.add('exit $code'),
          limit: const Duration(milliseconds: 50));
  setUp(() => steps = []);

  test('正常启动时什么都不做', () async {
    await start(() async {});
    expect(steps, isEmpty);
  });

  test('出错时先让出 socket，再提示，最后以非零退出', () async {
    await start(() async => throw StateError('x'));
    expect(steps, ['release', 'notify', 'exit 1']);
  });

  test('通知失败或一直不返回时照样退出', () async {
    await start(() async => throw StateError('x'),
        notify: () async => throw StateError('y'));
    await start(() async => throw StateError('x'),
        notify: () => Future<void>.delayed(const Duration(seconds: 5)));
    expect(steps, ['release', 'exit 1', 'release', 'exit 1']);
  });
}
