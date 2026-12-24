import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/single_instance.dart';

/// 残留套接字加同时启动：两个进程都判断它是残留的，后一个会删掉前一个刚建好的
/// 套接字，变成两个主实例。用另一个进程占住锁，模拟它正在启动。
void main() {
  late Directory dir;
  late String path;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nextalk_si_race_');
    path = SingleInstance.socketPathOverride = '${dir.path}/nextalk.sock';
  });

  tearDown(() async {
    await SingleInstance.instance.dispose();
    SingleInstance.socketPathOverride = null;
    dir.deleteSync(recursive: true);
  });

  /// 进程退出后留下的套接字文件
  Future<void> leaveStaleSocket() async {
    final result = await Process.run('/usr/bin/python3', [
      '-c',
      'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])',
      path
    ]);
    expect(result.exitCode, 0);
    expect(FileSystemEntity.typeSync(path), isNot(FileSystemEntityType.notFound));
  }

  Future<Process> other(String script) async {
    final process =
        await Process.start('/usr/bin/python3', ['-c', script, path]);
    addTearDown(process.kill);
    final ready = Completer<void>();
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((_) => ready.complete());
    await ready.future.timeout(const Duration(seconds: 10));
    return process;
  }

  const lock = '''
import fcntl, os, socket, sys, time
path = sys.argv[1]
lock = open(path + ".lock", "w")
fcntl.lockf(lock, fcntl.LOCK_EX)
print("locked", flush=True)
''';

  test('另一个进程正在清理残留并启动：等它完成，不抢它的套接字', () async {
    await leaveStaleSocket();
    await other('''$lock
time.sleep(0.5)
os.unlink(path)
s = socket.socket(socket.AF_UNIX)
s.bind(path)
s.listen(5)
fcntl.lockf(lock, fcntl.LOCK_UN)
time.sleep(20)
''');
    expect(await SingleInstance.instance.tryBecomeMainInstance(), isFalse);
    expect(SingleInstance.instance.isRunning, isFalse);
    // 不是主实例，退出时也不能删掉别人的套接字
    await SingleInstance.instance.dispose();
    final socket = await Socket.connect(
        InternetAddress(path, type: InternetAddressType.unix), 0);
    socket.destroy();
  });

  test('只有残留的套接字：照常成为主实例，锁马上放开', () async {
    await leaveStaleSocket();
    expect(await SingleInstance.instance.tryBecomeMainInstance(), isTrue);
    final process = await other(lock);
    expect(await process.exitCode, 0);
  });

  test('锁一直不放开：不会永远启动不了', () async {
    await leaveStaleSocket();
    await other('$lock\ntime.sleep(20)');
    SingleInstance.lockTimeout = const Duration(milliseconds: 200);
    addTearDown(() => SingleInstance.lockTimeout = const Duration(seconds: 3));
    expect(await SingleInstance.instance.tryBecomeMainInstance(), isTrue);
  });
}
