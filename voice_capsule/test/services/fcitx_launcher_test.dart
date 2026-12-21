import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/fcitx_client.dart';
import 'package:voice_capsule/services/fcitx_launcher.dart';

void main() {
  late DateTime clock;
  late int starts;
  late bool running;
  late List<FcitxAvailability> statuses;

  FcitxLauncher make({
    Map<String, String> env = const {'XMODIFIERS': '@im=fcitx'},
    Set<String> files = const {FcitxLauncher.binary, FcitxLauncher.addon},
    bool started = true,
  }) =>
      FcitxLauncher(
        environment: env,
        exists: files.contains,
        running: () async => running,
        start: () async {
          starts++;
          return started;
        },
        availability: () async =>
            statuses.length > 1 ? statuses.removeAt(0) : statuses.first,
        now: () => clock = clock.add(const Duration(milliseconds: 200)),
        readyTimeout: const Duration(seconds: 1),
      );

  setUp(() {
    clock = DateTime(2026);
    starts = 0;
    running = false;
    statuses = [FcitxAvailability.missing, FcitxAvailability.listening];
  });

  test('会话需要 fcitx 而 fcitx5 不在时启动并等待插件', () async {
    expect(await make().recover(), isTrue);
    expect(starts, 1);
  });

  test('ibus 会话或未安装 fcitx5、插件时不启动', () async {
    final cases = [
      make(env: const {'GTK_IM_MODULE': 'ibus', 'XMODIFIERS': '@im=ibus'}),
      make(files: const {FcitxLauncher.addon}),
      make(files: const {FcitxLauncher.binary}),
    ];
    for (final launcher in cases) {
      expect(launcher.expected, isFalse);
      expect(await launcher.recover(), isFalse);
    }
    expect(starts, 0);
  });

  test('已有 fcitx5 进程或插件在监听时不接管', () async {
    running = true;
    expect(await make().recover(), isFalse);
    running = false;
    statuses = [FcitxAvailability.listening];
    expect(await make().recover(), isFalse);
    expect(starts, 0);
  });

  test('fcitx5 崩溃留下残留套接字时也恢复', () async {
    statuses = [FcitxAvailability.stale, FcitxAvailability.listening];
    expect(await make().recover(), isTrue);
    expect(starts, 1);
  });

  test('自动兜底限频，用户点击不受限', () async {
    statuses = [FcitxAvailability.missing];
    final launcher = make();
    expect(await launcher.recover(), isFalse); // 启动了但插件未就绪
    expect(await launcher.recover(), isFalse);
    expect(starts, 1);
    expect(await launcher.launch(), isFalse);
    expect(starts, 2);
  });

  test('并发调用只启动一次', () async {
    final launcher = make();
    final results = await Future.wait([launcher.recover(), launcher.launch()]);
    expect(results, [isTrue, isTrue]);
    expect(starts, 1);
  });

  test('启动失败返回 false', () async {
    expect(await make(started: false).recover(), isFalse);
    expect(starts, 1);
  });
}
