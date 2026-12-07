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
  Completer<void>? gate;

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    final grab = call.values.single.asBoolean();
    received.add(grab);
    if (!supported) return DBusMethodErrorResponse.unknownMethod();
    // 卡住期间到达的请求都排着队，放行后按顺序生效
    await gate?.future;
    grabbed = grab;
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

    Future<void> wait(int ms) =>
        Future<void>.delayed(Duration(milliseconds: ms));

    test('正常：抢占一次，归还一次', () async {
      service.arm();
      await wait(200);
      expect(shell.grabbed, isTrue);
      service.disarm();
      await wait(100);
      expect(shell.received, [true, false]);
      expect(shell.grabbed, isFalse);
    });

    for (final held in [50, 700]) {
      test('抢占超过 500ms 才处理，录音 $held ms 后结束：仍然归还', () async {
        shell.gate = Completer();
        service.arm();
        await wait(held);
        service.disarm();
        await wait(700);
        shell.gate!.complete();
        await wait(200);
        expect(shell.received, [true, false], reason: '先抢占后归还');
        expect(shell.grabbed, isFalse, reason: 'Esc 不能一直被吞掉');

        // 归还得到回复就结束冷却；归还也超时则冷却期内不抢占，两种都不能残留
        service.arm();
        await wait(100);
        expect(shell.grabbed, held == 50);
        service.disarm();
        await wait(100);
        expect(shell.grabbed, isFalse);
      });
    }

    test('抢占报错：也归还一次，冷却期内不再尝试', () async {
      shell.supported = false;
      for (var i = 0; i < 3; i++) {
        service.arm();
        await wait(100);
        service.disarm();
        await wait(100);
      }
      expect(shell.received, [true, false]);
    });

    test('录音中收到退出信号：归还后才退出', () async {
      service.arm();
      await wait(100);
      expect(shell.grabbed, isTrue);
      await cleanUpOnSignal();
      expect(shell.received, [true, false]);
      expect(shell.grabbed, isFalse);
    });

    test('退出时抢占还没处理：归还已经发出', () async {
      shell.gate = Completer();
      service.arm();
      await wait(50);
      await service.dispose();
      shell.gate!.complete();
      await wait(100);
      expect(shell.received, [true, false]);
      expect(shell.grabbed, isFalse);
    });
  });
}
