import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/main.dart' show cleanUpOnSignal;
import 'package:voice_capsule/services/cancel_key_service.dart';
import 'package:voice_capsule/services/gnome_inject_client.dart';

/// 假的 GNOME Shell，在进程内的私有总线上：按到达顺序处理，可以很慢
class _Shell extends DBusObject {
  _Shell() : super(DBusObjectPath(GnomeInjectConstants.objectPath));

  final received = <bool>[];
  bool grabbed = false;
  bool supported = true;
  int replied = 0;
  Completer<void>? gate;

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    final grab = call.values.single.asBoolean();
    received.add(grab);
    if (!supported) return DBusMethodErrorResponse.unknownMethod();
    // 卡住期间到达的请求都排着队，放行后按顺序生效
    await gate?.future;
    grabbed = grab;
    replied++;
    return DBusMethodSuccessResponse([const DBusBoolean(true)]);
  }
}

/// CancelKeyService 标记文件契约测试。
///
/// Fcitx5 插件只在标记文件存在且其中 PID 存活时才吞掉 Esc，
/// 因此"录音开始写入、结束删除、内容为本进程 PID"必须有回归护栏：
/// 漏删会让 Esc 在录音结束后仍被吞，写错 PID 则 Esc 取消完全失效。
void main() {
  late Directory tmpDir;
  late String markerPath;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('nextalk_cancel_test_');
    markerPath = '${tmpDir.path}/nextalk-recording';
    // 隔离到临时路径，绝不碰用户正在运行的实例的标记文件
    CancelKeyService.markerPathOverride = markerPath;
    CancelKeyService.gnomeEnabled = false;
  });

  tearDown(() async {
    CancelKeyService.instance.disarm();
    CancelKeyService.markerPathOverride = null;
    CancelKeyService.gnomeEnabled = true;
    await tmpDir.delete(recursive: true);
  });

  test('arm 写入本进程 PID，disarm 删除标记', () {
    final service = CancelKeyService.instance;

    service.arm();
    expect(service.isArmed, isTrue);
    expect(File(markerPath).readAsStringSync().trim(), '$pid');

    service.disarm();
    expect(service.isArmed, isFalse);
    expect(File(markerPath).existsSync(), isFalse);
  });

  test('disarm 幂等', () {
    CancelKeyService.instance.disarm();
    CancelKeyService.instance.disarm();
    expect(File(markerPath).existsSync(), isFalse);
  });

  test('cleanupStale 删除异常退出残留的标记', () {
    File(markerPath).writeAsStringSync('999999\n');
    CancelKeyService.instance.cleanupStale();
    expect(File(markerPath).existsSync(), isFalse);
  });

  test('标记删不掉时清空内容，插件不再吞 Esc', () async {
    CancelKeyService.instance.arm();
    await Process.run('chmod', ['555', tmpDir.path]);
    addTearDown(() => Process.run('chmod', ['755', tmpDir.path]));
    CancelKeyService.instance.disarm();
    final marker = File(markerPath);
    expect(marker.existsSync(), isTrue, reason: '目录只读，文件删不掉');
    expect(marker.readAsStringSync(), isEmpty);
  }, skip: Process.runSync('id', ['-u']).stdout.toString().trim() == '0'
      ? 'root 不受目录权限限制'
      : null);

  group('GNOME 扩展', () {
    final service = CancelKeyService.instance;
    late DBusServer server;
    late DBusClient shellClient;
    late _Shell shell;

    setUp(() async {
      server = DBusServer();
      final address = await server.listenAddress(DBusAddress.unix(dir: tmpDir));
      shellClient = DBusClient(address);
      shell = _Shell();
      await shellClient.registerObject(shell);
      await shellClient.requestName(GnomeInjectConstants.busName);
      CancelKeyService.connectGnome = () => DBusClient(address);
      CancelKeyService.gnomeEnabled = true;
    });

    tearDown(() async {
      if (shell.gate?.isCompleted == false) shell.gate!.complete();
      await service.dispose();
      CancelKeyService.connectGnome = DBusClient.session;
      await shellClient.close();
      await server.close();
    });

    tearDown(() =>
        CancelKeyService.gnomeReplyTimeout = const Duration(milliseconds: 500));

    const soon = Duration(milliseconds: 20);
    const never = Duration(minutes: 1);
    void replyWithin(Duration limit) =>
        CancelKeyService.gnomeReplyTimeout = limit;

    Future<void> arm() {
      service.arm();
      return service.gnomeSettled;
    }

    Future<void> disarm() {
      service.disarm();
      return service.gnomeSettled;
    }

    Future<void> until(bool Function() done) async {
      while (!done()) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    test('正常：抢占一次，归还一次', () async {
      replyWithin(never);
      await arm();
      expect(shell.grabbed, isTrue);
      await disarm();
      expect(shell.received, [true, false]);
      expect(shell.grabbed, isFalse);
    });

    test('启动时归还上次异常退出没还的 Esc，不影响接下来的录音', () async {
      shell.grabbed = true;
      replyWithin(never);
      service.cleanupStale();
      await service.gnomeSettled;
      expect(shell.received, [false]);
      expect(shell.grabbed, isFalse);
      await arm();
      expect(shell.grabbed, isTrue);
      await disarm();
    });

    test('启动时扩展还没加载：不进入冷却，第一次录音照常抢占', () async {
      replyWithin(never);
      shell.supported = false;
      service.cleanupStale();
      await service.gnomeSettled;
      shell.supported = true;
      await arm();
      expect(shell.grabbed, isTrue);
      await disarm();
    });

    test('抢占超时后才处理，归还得到回复：仍然归还，下次照常', () async {
      shell.gate = Completer();
      replyWithin(soon);
      await arm();
      replyWithin(never);
      final released = disarm();
      shell.gate!.complete();
      await released;
      expect(shell.received, [true, false], reason: '先抢占后归还');
      expect(shell.grabbed, isFalse, reason: 'Esc 不能一直被吞掉');

      await arm();
      expect(shell.grabbed, isTrue);
      await disarm();
      expect(shell.grabbed, isFalse);
    });

    test('抢占和归还都超时：卡住期间不再请求，恢复后马上能用', () async {
      shell.gate = Completer();
      replyWithin(soon);
      await arm();
      await disarm();
      await until(() => shell.received.length == 2);
      for (var i = 0; i < 3; i++) {
        await arm();
        await disarm();
      }
      expect(shell.received, [true, false], reason: '卡住时不能每次按键都请求');

      replyWithin(never);
      shell.gate!.complete();
      await until(() => shell.replied == 2);
      expect(shell.grabbed, isFalse);
      // 回复还要经过总线才到达，期间的按键不会发请求
      await until(() {
        if (!shell.grabbed) {
          service.disarm();
          service.arm();
        }
        return shell.grabbed;
      }).timeout(const Duration(seconds: 5), onTimeout: () => fail('还在冷却'));
      await disarm();
      expect(shell.received.last, isFalse);
      expect(shell.grabbed, isFalse);
    });

    test('抢占报错：也归还一次，冷却期内不再尝试', () async {
      replyWithin(never);
      shell.supported = false;
      for (var i = 0; i < 3; i++) {
        await arm();
        await disarm();
      }
      expect(shell.received, [true, false]);
    });

    test('录音中收到退出信号：归还后才退出', () async {
      replyWithin(never);
      await arm();
      expect(shell.grabbed, isTrue);
      await cleanUpOnSignal();
      expect(shell.received, [true, false]);
      expect(shell.grabbed, isFalse);
    });

    test('退出时抢占还没处理：归还已经发出', () async {
      shell.gate = Completer();
      replyWithin(soon);
      service.arm();
      await until(() => shell.received.length == 1);
      await service.dispose();
      shell.gate!.complete();
      await until(() => shell.replied == 2);
      expect(shell.received, [true, false]);
      expect(shell.grabbed, isFalse);
    });
  });
}
