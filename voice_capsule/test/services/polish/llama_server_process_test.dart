import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/polish/llama_server_process.dart';

/// 可控的假子进程：记录 kill 调用，exitCode 由测试决定何时完成。
class FakeProcess implements Process {
  final Completer<int> _exit = Completer<int>();
  final List<ProcessSignal> kills = [];

  /// kill 时是否立即"退出"
  bool exitOnKill = true;

  /// 不为 null 时，首次 kill 后延迟这么久才"退出"（模拟慢退出）
  Duration? exitDelay;

  void crash([int code = 1]) {
    if (!_exit.isCompleted) _exit.complete(code);
  }

  @override
  int get pid => 2147483646; // 不存在的 pid

  @override
  Future<int> get exitCode => _exit.future;

  @override
  Stream<List<int>> get stdout => const Stream.empty();

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  @override
  late final IOSink stdin =
      IOSink(StreamController<List<int>>(sync: true)..stream.listen((_) {}));

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    kills.add(signal);
    final delay = exitDelay;
    if (delay != null) {
      if (kills.length == 1) Timer(delay, () => crash(-15));
    } else if (exitOnKill) {
      crash(-15);
    }
    return true;
  }
}

void main() {
  late Directory dir;
  late String sock;
  late String pidFile;
  late List<HttpServer> servers;
  late List<FakeProcess> procs;
  late List<List<String>> calls;
  late List<Map<String, String>?> envs;
  late int healthStatus;
  LlamaServerProcess? mgr;
  final realProcs = <int>[];

  Future<Process> starter(String exe, List<String> args,
      {Map<String, String>? environment}) async {
    calls.add(args);
    envs.add(environment);
    final server = await HttpServer.bind(
        InternetAddress(sock, type: InternetAddressType.unix), 0);
    servers.add(server);
    server.listen((req) {
      if (req.uri.path == '/health') {
        req.response.statusCode = healthStatus;
        req.response.write(
            healthStatus == 200 ? '{"status":"ok"}' : '{"error":"loading"}');
      } else {
        req.response.statusCode = 404;
      }
      req.response.close();
    });
    final p = FakeProcess();
    procs.add(p);
    return p;
  }

  LlamaServerProcess make({
    String? Function()? modelPath,
    Duration idleExit = const Duration(minutes: 10),
    Duration readyTimeout = const Duration(seconds: 5),
  }) {
    return mgr = LlamaServerProcess(
      binaryPath: '/opt/nx/lib/llama/llama-server',
      modelPath: modelPath ?? () => '/models/m.gguf',
      threads: 4,
      idleExit: idleExit,
      socketPath: sock,
      pidFilePath: pidFile,
      starter: starter,
      readyTimeout: readyTimeout,
    );
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('nx_llm_');
    sock = '${dir.path}/s.sock';
    pidFile = '${dir.path}/s.pid';
    servers = [];
    procs = [];
    calls = [];
    envs = [];
    healthStatus = 200;
    mgr = null;
  });

  tearDown(() async {
    await mgr?.stop();
    for (final s in servers) {
      await s.close(force: true);
    }
    for (final pid in realProcs) {
      Process.killPid(pid, ProcessSignal.sigkill);
    }
    realProcs.clear();
    await dir.delete(recursive: true);
  });

  test('concurrent ensureRunning starts once', () async {
    final m = make();
    await Future.wait([m.ensureRunning(), m.ensureRunning()]);
    expect(calls.length, 1);
    expect(m.isRunning, isTrue);
    await m.ensureRunning();
    expect(calls.length, 1);
  });

  test('args contain model threads and socket', () async {
    final m = make();
    await m.ensureRunning();
    final args = calls.single;
    expect(args[args.indexOf('-m') + 1], '/models/m.gguf');
    expect(args[args.indexOf('-t') + 1], '4');
    expect(args[args.indexOf('--host') + 1], sock);
    expect(envs.single!['LD_LIBRARY_PATH'], startsWith('/opt/nx/lib/llama'));
    expect(File(pidFile).readAsStringSync().trim(), '${procs.single.pid}');
  });

  test('health timeout throws and kills', () async {
    healthStatus = 503;
    final m = make(readyTimeout: const Duration(milliseconds: 300));
    await expectLater(m.ensureRunning(), throwsA(isA<LlamaStartException>()));
    expect(procs.single.kills, isNotEmpty);
    expect(m.isRunning, isFalse);
  });

  test('idle exit stops process', () async {
    final m = make(idleExit: const Duration(milliseconds: 200));
    await m.ensureRunning();
    expect(m.isRunning, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(m.isRunning, isFalse);
    expect(procs.single.kills, isNotEmpty);
    expect(FileSystemEntity.typeSync(sock), FileSystemEntityType.notFound);
    expect(File(pidFile).existsSync(), isFalse);
  });

  test('crash then restart', () async {
    final m = make();
    await m.ensureRunning();
    procs.single.crash();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(m.isRunning, isFalse);
    await m.ensureRunning();
    expect(calls.length, 2);
    expect(m.isRunning, isTrue);
  });

  test('stale pidfile process is killed on start', () async {
    // 1) cmdline 不含 llama-server 的进程不应被结束
    final sleeper = await Process.start('sleep', ['30']);
    realProcs.add(sleeper.pid);
    File(pidFile).writeAsStringSync('${sleeper.pid}');
    var m = make();
    await m.ensureRunning();
    await m.stop();
    var sleeperExited = false;
    unawaited(sleeper.exitCode.then((_) => sleeperExited = true));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(sleeperExited, isFalse);

    // 2) 名为 llama-server 的脚本会被结束
    final binDir = Directory('${dir.path}/bin')..createSync();
    final script = File('${binDir.path}/llama-server')
      ..writeAsStringSync('#!/bin/sh\nsleep 30\n');
    await Process.run('chmod', ['+x', script.path]);
    final fakeServer = await Process.start(script.path, []);
    realProcs.add(fakeServer.pid);
    // 记录 sh 的子进程（sleep），tearDown 时一并清理
    for (var i = 0; i < 50; i++) {
      final children =
          File('/proc/${fakeServer.pid}/task/${fakeServer.pid}/children');
      final text = children.existsSync() ? children.readAsStringSync() : '';
      if (text.trim().isNotEmpty) {
        realProcs.addAll(text.trim().split(' ').map(int.parse));
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    File(pidFile).writeAsStringSync('${fakeServer.pid}');
    m = make();
    await m.ensureRunning();
    await fakeServer.exitCode.timeout(const Duration(seconds: 3));
  });

  test('model path null throws', () async {
    final m = make(modelPath: () => null);
    await expectLater(m.ensureRunning(), throwsA(isA<LlamaStartException>()));
    expect(calls, isEmpty);
    expect(m.isRunning, isFalse);
  });

  test('stop is idempotent when not running', () async {
    final m = make();
    await m.stop();
    await m.ensureRunning();
    await m.stop();
    await m.stop();
    expect(m.isRunning, isFalse);
    expect(procs.single.kills, [ProcessSignal.sigterm]);
  });

  test('ensureRunning during in-flight stop keeps new files', () async {
    final m = make();
    await m.ensureRunning();
    procs.single.exitDelay = const Duration(milliseconds: 300);
    final stopping = m.stop();
    final starting = m.ensureRunning();
    await Future.wait([stopping, starting]);
    expect(calls.length, 2);
    expect(m.isRunning, isTrue);
    expect(FileSystemEntity.typeSync(sock), isNot(FileSystemEntityType.notFound));
    expect(File(pidFile).existsSync(), isTrue);
    expect(File(pidFile).readAsStringSync().trim(), '${procs.last.pid}');
  });

  test('stop escalates to SIGKILL when SIGTERM is ignored', () async {
    final m = make();
    await m.ensureRunning();
    procs.single.exitOnKill = false;
    final sw = Stopwatch()..start();
    final f = m.stop();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    procs.single.exitOnKill = true;
    await f;
    expect(procs.single.kills, [ProcessSignal.sigterm, ProcessSignal.sigkill]);
    expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(1900));
  });
}
