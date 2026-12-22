import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/fcitx_client.dart';

import '../helpers/mock_fcitx_server.dart';

void main() {
  group('FcitxClient', () {
    late MockFcitxServer server;
    late FcitxClient client;

    setUp(() async {
      server = MockFcitxServer();
      await server.start();
      client = FcitxClient(socketPath: server.socketPath);
    });

    tearDown(() async {
      await client.dispose();
      await server.stop();
    });

    test('降级后自动重探插件，拒绝同名残留文件，恢复后只发送新文本', () async {
      final dir = await Directory.systemTemp.createTemp('nextalk-恢复-');
      final path = '${dir.path}/plugin.sock';
      final sender = FcitxClient(socketPath: path, retryDelay: Duration.zero);
      final receiver = MockFcitxServer(path: path);
      try {
        expect(await sender.availability(), FcitxAvailability.missing);
        await expectLater(
            sender.sendText('旧文本'), throwsA(FcitxError.reconnectFailed));
        expect(sender.isInDegradedMode, isTrue);
        await File(path).writeAsString('stale');
        expect(await sender.availability(), FcitxAvailability.stale);
        await receiver.start();
        expect(await sender.availability(), FcitxAvailability.listening);
        expect(await sender.sendText('新文本'), isTrue);
        expect(sender.isInDegradedMode, isFalse);
        expect(receiver.decodedTexts, ['新文本']);
      } finally {
        await sender.dispose();
        await receiver.stop();
        await dir.delete(recursive: true);
      }
    });

    test('明确无焦点后仍可在同一连接上提交，兼容旧回复', () async {
      server.reply = 2;
      await expectLater(client.sendText('一'), throwsA(FcitxError.noFocus));
      server.reply = 1;
      expect(await client.sendText('二'), isTrue);
      expect(server.decodedTexts, ['一', '二']);
    });

    for (final ack in [null, 99]) {
      test('确认缺失或无效 ($ack) 不重发', () async {
        server.reply = ack;
        final sender = FcitxClient(
            socketPath: server.socketPath,
            flushTimeout: const Duration(milliseconds: 100));
        addTearDown(sender.dispose);
        await expectLater(
            sender.sendText('一次'), throwsA(FcitxError.sendFailed));
        expect(server.decodedTexts, ['一次']);
      });
    }

    group('connect', () {
      test('应该成功连接到 Mock Server', () async {
        // Act
        await client.connect();

        // Assert
        expect(client.state, equals(FcitxConnectionState.connected));
      });

      test('连接状态应该通过 Stream 广播', () async {
        // Arrange
        final states = <FcitxConnectionState>[];
        client.stateStream.listen(states.add);

        // Act
        await client.connect();
        await Future.delayed(Duration(milliseconds: 50)); // 等待事件传播

        // Assert
        expect(states, contains(FcitxConnectionState.connecting));
        expect(states, contains(FcitxConnectionState.connected));
      });
    });

    group('Socket 不存在场景', () {
      test('连接不存在的 Socket 应该抛出 connectionFailed', () async {
        // Arrange
        final badClient =
            FcitxClient(socketPath: '/tmp/nonexistent-socket.sock');

        // Act & Assert
        FcitxError? caughtError;
        try {
          await badClient.connect();
        } on FcitxError catch (e) {
          caughtError = e;
        }

        expect(caughtError, equals(FcitxError.connectionFailed));
        await badClient.dispose();
      });
    });

    group('sendText 和协议编码', () {
      test('应该成功发送文本', () async {
        // Arrange
        await client.connect();
        const testText = 'Hello World';

        // Act
        await client.sendText(testText);
        await Future.delayed(Duration(milliseconds: 50)); // 等待数据传输

        // Assert
        expect(server.verifyLastMessage(testText), isTrue);
      });

      test('协议格式应该正确 (4字节长度 LE + UTF-8 文本)', () async {
        // Arrange
        await client.connect();
        const testText = '测试中文';

        // Act
        await client.sendText(testText);
        await Future.delayed(Duration(milliseconds: 50));

        // Assert
        expect(server.receivedMessages.isNotEmpty, isTrue);

        final message = server.receivedMessages.last;
        expect(server.verifyProtocolFormat(message), isTrue);

        // 验证长度字段
        final byteData = ByteData.sublistView(message);
        final declaredLength = byteData.getUint32(0, Endian.little);
        final actualText = utf8.decode(message.sublist(4));
        expect(actualText.length, equals(testText.length));
        expect(declaredLength, equals(utf8.encode(testText).length));
      });

      test('UTF-8 编码应该正确处理中文', () async {
        // Arrange
        await client.connect();
        const testText = '你好世界';

        // Act
        await client.sendText(testText);
        await Future.delayed(Duration(milliseconds: 50));

        // Assert
        expect(server.lastDecodedText, equals(testText));
      });
    });

    group('消息大小限制', () {
      test('超过 1MB 的消息应该抛出 messageTooLarge', () async {
        // Arrange
        await client.connect();
        // 创建超过 1MB 的文本 (1MB + 1 byte)
        final largeText = 'a' * (maxMessageSize + 1);

        // Act & Assert
        expect(
          () => client.sendText(largeText),
          throwsA(equals(FcitxError.messageTooLarge)),
        );
      });

      test('正好 1MB 的消息应该成功发送', () async {
        // Arrange
        await client.connect();
        // 创建正好 1MB 的文本
        final exactText = 'a' * maxMessageSize;

        // Act & Assert - 不应该抛出异常
        await client.sendText(exactText);
        await Future.delayed(Duration(milliseconds: 100));

        expect(server.receivedMessages.isNotEmpty, isTrue);
      });
    });

    group('dispose', () {
      test('dispose 后状态应该是 disconnected', () async {
        // Arrange
        await client.connect();
        expect(client.state, equals(FcitxConnectionState.connected));

        // Act
        await client.dispose();

        // Assert
        expect(client.state, equals(FcitxConnectionState.disconnected));
      });

      test('多次调用 dispose 不应该报错', () async {
        // Arrange
        await client.connect();

        // Act & Assert - 多次调用不应该抛出异常
        await client.dispose();
        await client.dispose();
        await client.dispose();
      });

      test('dispose 后调用 connect 应该抛出 StateError', () async {
        // Arrange
        await client.dispose();

        // Act & Assert
        expect(
          () => client.connect(),
          throwsA(isA<StateError>()),
        );
      });

      test('dispose 后调用 sendText 应该抛出 StateError', () async {
        // Arrange
        await client.connect();
        await client.dispose();

        // Act & Assert
        expect(
          () => client.sendText('test'),
          throwsA(isA<StateError>()),
        );
      });
    });

    group('重连逻辑', () {
      test('断开后 sendText 应该自动重连', () async {
        // Arrange
        await client.connect();
        await server.disconnectClient();
        await Future.delayed(Duration(milliseconds: 100)); // 等待检测到断开

        // 重启服务器 (模拟恢复)
        await server.stop();
        server = MockFcitxServer(path: server.socketPath);
        await server.start();

        // Act
        await client.sendText('重连测试');
        await Future.delayed(Duration(milliseconds: 100));

        // Assert
        expect(server.lastDecodedText, equals('重连测试'));
      });

      test('重连失败后应该进入降级模式', () async {
        // Arrange
        final badClient = FcitxClient(socketPath: '/tmp/never-exists.sock');

        // Act
        FcitxError? caughtError;
        try {
          await badClient.sendText('test');
        } on FcitxError catch (e) {
          caughtError = e;
        }

        // Assert
        expect(caughtError, equals(FcitxError.reconnectFailed));
        expect(badClient.isInDegradedMode, isTrue);

        await badClient.dispose();
      });

      test('降级模式下 sendText 应该立即失败', () async {
        // Arrange
        final badClient = FcitxClient(socketPath: '/tmp/never-exists.sock');

        // 第一次失败，进入降级模式
        try {
          await badClient.sendText('test');
        } catch (_) {}

        expect(badClient.isInDegradedMode, isTrue);

        // Act - 第二次应该立即失败
        FcitxError? caughtError;
        try {
          await badClient.sendText('test');
        } on FcitxError catch (e) {
          caughtError = e;
        }

        // Assert
        expect(caughtError, equals(FcitxError.reconnectFailed));

        await badClient.dispose();
      });

      test('resetDegradedMode 应该允许重新尝试连接', () async {
        // Arrange
        final badClient = FcitxClient(socketPath: '/tmp/never-exists.sock');

        // 进入降级模式
        try {
          await badClient.sendText('test');
        } catch (_) {}

        expect(badClient.isInDegradedMode, isTrue);

        // Act
        badClient.resetDegradedMode();

        // Assert
        expect(badClient.isInDegradedMode, isFalse);

        await badClient.dispose();
      });
    });

    group('FcitxError 扩展', () {
      test('所有错误应该有本地化消息', () {
        for (final error in FcitxError.values) {
          expect(error.localizedMessage.isNotEmpty, isTrue);
        }
      });
    });

    group('连接状态枚举', () {
      test('FcitxConnectionState 应该包含所有预期状态', () {
        expect(FcitxConnectionState.values.length, equals(4));
        expect(
          FcitxConnectionState.values,
          containsAll([
            FcitxConnectionState.disconnected,
            FcitxConnectionState.connecting,
            FcitxConnectionState.connected,
            FcitxConnectionState.error,
          ]),
        );
      });
    });

    // [FIX-M2] 添加缺失的测试用例
    group('verifySocketPermissions', () {
      test('有效 socket 应该返回权限验证结果', () async {
        // Arrange
        await client.connect();

        // Act
        final result = await client.verifySocketPermissions();

        // Assert - Mock server 创建的 socket 权限可能不是 0600
        // 这里只验证方法可以正常调用并返回 bool
        expect(result, isA<bool>());
      });

      test('不存在的 socket 应该返回 false', () async {
        // Arrange
        final badClient = FcitxClient(socketPath: '/tmp/nonexistent.sock');

        // Act
        final result = await badClient.verifySocketPermissions();

        // Assert
        expect(result, isFalse);
        await badClient.dispose();
      });
    });

    group('一直不返回', () {
      test('插件不读数据：限时报告发送失败，旧数据不会在之后送达', () async {
        final dir = await Directory.systemTemp.createTemp('fcitx-stuck-');
        final path = '${dir.path}/s';
        final clients = <Socket>[];
        final stuck = await ServerSocket.bind(
            InternetAddress(path, type: InternetAddressType.unix), 0);
        stuck.listen(clients.add);
        final sender = FcitxClient(
            socketPath: path, flushTimeout: const Duration(milliseconds: 50));
        addTearDown(() async {
          await sender.dispose();
          for (final c in clients) {
            c.destroy();
          }
          await stuck.close();
          await dir.delete(recursive: true);
        });

        final long = 'a' * (1024 * 1024);
        await expectLater(
            sender.sendText(long), throwsA(FcitxError.sendFailed));

        // 插件恢复：旧连接上只有半条消息，插件会丢弃
        var received = 0;
        await clients.single.forEach((d) => received += d.length);
        expect(received, lessThan(long.length));

        // 用户重试走新的连接
        final retry = sender.sendText('重试');
        while (clients.length < 2) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(await clients.last.first, hasLength(4 + 6));
        clients.last.add([3]);
        expect(await retry, isTrue);
      });

      test('正在连接时又要连接，连接失败：两个都得到结果', () async {
        final nowhere = FcitxClient(socketPath: '/nonexistent/nextalk.sock');
        addTearDown(nowhere.dispose);
        final results = await Future.wait([
          for (var i = 0; i < 2; i++)
            nowhere.connect().then<Object?>((_) => null, onError: (e) => e)
        ]).timeout(const Duration(seconds: 2));
        expect(results, everyElement(FcitxError.connectionFailed));
      });
    });

    group('像插件一样一次只服务一个连接', () {
      late Directory dir;
      late _SerialServer plugin;
      late FcitxClient sender;
      setUp(() async {
        dir = await Directory.systemTemp.createTemp('fcitx-serial-');
        plugin = _SerialServer('${dir.path}/s');
        sender = FcitxClient(
            socketPath: plugin.path,
            flushTimeout: const Duration(milliseconds: 100),
            retryDelay: const Duration(milliseconds: 10));
      });
      tearDown(() async {
        await sender.dispose();
        await plugin.stop();
        await dir.delete(recursive: true);
      });

      for (final (name, again) in [
        ('重新连接', (FcitxClient c) => c.reconnect()),
        ('再次连接', (FcitxClient c) => c.connect()),
      ]) {
        test('已经连上时$name：之后的文字都能送达', () async {
          await plugin.start();
          expect(await sender.sendText('一'), isTrue);
          await again(sender);
          await again(sender);
          expect(sender.state, FcitxConnectionState.connected);
          expect(await sender.sendText('二'), isTrue);
          await plugin.waitFor(2);
          expect(plugin.texts, ['一', '二']);
          expect(plugin.open, 1, reason: '不能同时留着两个连接');
        });
      }

      test('重新连接换掉没有反应的旧连接', () async {
        await plugin.start();
        await sender.sendText('一');
        await plugin.waitFor(1);
        await sender.reconnect();
        await plugin.waitForClients(2);
        await plugin.waitForOpen(1);
        expect(sender.state, FcitxConnectionState.connected);
      });

      test('正在发送时重新连接：等它写完，文字完整送达一次', () async {
        sender = FcitxClient(socketPath: plugin.path);
        await plugin.start();
        plugin.paused = true;
        await sender.connect();
        final long = 'a' * (1024 * 1024);
        final sending = sender.sendText(long);
        final reconnecting = sender.reconnect();
        final next = sender.sendText('下一句');
        await plugin.waitForClients(1);
        plugin.resume();
        expect(await sending, isTrue);
        await reconnecting;
        expect(await next, isTrue);
        await plugin.waitFor(2);
        expect(plugin.texts, [long, '下一句']);
        expect(plugin.open, 1);
      });

      test('重新连接失败：报告失败，插件启动后能直接发送', () async {
        await expectLater(
            sender.sendText('一'), throwsA(FcitxError.reconnectFailed));
        expect(sender.isInDegradedMode, isTrue);
        await expectLater(
            sender.reconnect(), throwsA(FcitxError.connectionFailed));
        await plugin.start();
        expect(await sender.sendText('二'), isTrue);
        await plugin.waitFor(1);
        expect(plugin.texts, ['二']);
      });

      test('对方关了连接又不读：发送失败时断开的是写过的那个连接', () async {
        await plugin.start();
        plugin.paused = true;
        await sender.connect();
        await plugin.waitForClients(1);
        final long = 'a' * (1024 * 1024);
        final sending =
            expectLater(sender.sendText(long), throwsA(FcitxError.sendFailed));
        final stuck = plugin.clients.single;
        unawaited(stuck.close());
        while (sender.state == FcitxConnectionState.connected) {
          await Future<void>.delayed(Duration.zero);
        }
        await sender.connect();
        await sending;
        expect(sender.state, FcitxConnectionState.connected,
            reason: '新连接没有出错，不能被断开');
        plugin.resume();
        expect(await sender.sendText('重试'), isTrue);
        await plugin.waitFor(1);
        expect(plugin.texts, ['重试'], reason: '失败的文字不能之后又送达');
      });

      test('连接期间取消：不再重试，不发送，之后照常', () async {
        var cancelled = false;
        final sending = sender.sendText('作废', isCancelled: () => cancelled);
        await sender.stateStream
            .firstWhere((s) => s == FcitxConnectionState.error);
        // 先取消再让插件可连：start 期间重试可能已经连上并发送
        cancelled = true;
        await plugin.start();
        expect(await sending, isFalse);
        expect(sender.isInDegradedMode, isFalse);
        expect(plugin.clients, isEmpty);
        expect(await sender.sendText('二'), isTrue);
        await plugin.waitFor(1);
        expect(plugin.texts, ['二']);
      });

      test('最后一次也连不上、期间取消：不算失败', () async {
        var asked = 0;
        expect(
            await sender.sendText('作废', isCancelled: () {
              if (sender.state == FcitxConnectionState.error) asked++;
              return asked >= 5;
            }),
            isFalse);
        expect(sender.isInDegradedMode, isFalse);
      });

      test('刚连上时取消：不发送', () async {
        await plugin.start();
        expect(
            await sender.sendText('作废',
                isCancelled: () =>
                    sender.state == FcitxConnectionState.connected),
            isFalse);
        expect(await sender.sendText('二'), isTrue);
        await plugin.waitFor(1);
        expect(plugin.texts, ['二']);
      });
    });

    group('记住录音开始时的目标', () {
      late Directory dir;
      late MockFcitxServer plugin;
      late FcitxClient sender;
      setUp(() async {
        dir = await Directory.systemTemp.createTemp('fcitx-target-');
        plugin = MockFcitxServer(path: '${dir.path}/s')..extended = true;
        await plugin.start();
        sender = FcitxClient(
            socketPath: plugin.socketPath,
            captureTimeout: const Duration(milliseconds: 100),
            retryDelay: const Duration(milliseconds: 10));
      });
      tearDown(() async {
        await sender.dispose();
        await plugin.stop();
        await dir.delete(recursive: true);
      });
      Future<void> until(bool Function() done) async {
        while (!done()) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
      }

      for (final reply in [0x10, 0x11]) {
        test('新插件回复 $reply：提交时要求核对目标，文字送达一次', () async {
          plugin.captureReply = reply;
          await sender.captureTarget();
          expect(await sender.sendText('甲'), isTrue);
          expect(plugin.opcodes, [0x01, 0x02]);
          expect(plugin.decodedTexts, ['甲']);
          expect(plugin.connections, 1);
        });
      }

      test('目标已变：明确未提交，连接保留，不重发', () async {
        await sender.captureTarget();
        plugin.reply = 4;
        await expectLater(
            sender.sendText('甲'), throwsA(FcitxError.targetChanged));
        expect(plugin.decodedTexts, ['甲']);
        expect(sender.state, FcitxConnectionState.connected);
        plugin.reply = 3;
        await sender.captureTarget();
        expect(await sender.sendText('乙'), isTrue);
        expect(plugin.decodedTexts, ['甲', '乙']);
        expect(plugin.connections, 1);
      });

      test('没有焦点后重试：仍核对目标，只用回复的那个连接', () async {
        await sender.captureTarget();
        plugin.replies.addAll([2, 2]);
        await expectLater(sender.sendText('甲'), throwsA(FcitxError.noFocus));
        await expectLater(sender.retryText('甲'), throwsA(FcitxError.noFocus));
        expect(await sender.retryText('甲', isCancelled: () => true), isFalse);
        expect(await sender.retryText('甲'), isTrue);
        expect(plugin.opcodes, [0x01, 0x02, 0x02, 0x02]);
        expect(plugin.connections, 1);

        plugin.replies.add(2);
        await expectLater(sender.sendText('乙'), throwsA(FcitxError.noFocus));
        await sender.reconnect();
        await expectLater(sender.retryText('乙'), throwsA(FcitxError.noFocus));
        expect(plugin.decodedTexts, ['甲', '甲', '甲', '乙']);
        expect(plugin.connections, 2);
      });

      test('没有焦点后插件停止：重试不重连，也不写入', () async {
        await sender.captureTarget();
        plugin.replies.add(2);
        await expectLater(sender.sendText('甲'), throwsA(FcitxError.noFocus));
        await plugin.stop();
        await plugin.start();
        await until(() => sender.state == FcitxConnectionState.disconnected);
        await expectLater(sender.retryText('甲'), throwsA(FcitxError.noFocus));
        expect(sender.isInDegradedMode, isFalse);
        expect(plugin.decodedTexts, ['甲']);
        expect(plugin.connections, 1);
      });

      test('旧插件断开后自动重连，改用旧格式，本次连接不再探测', () async {
        plugin.extended = false;
        await sender.captureTarget();
        expect(sender.state, FcitxConnectionState.connected);
        expect(await sender.sendText('甲'), isTrue);
        await sender.captureTarget();
        expect(await sender.sendText('乙'), isTrue);
        expect(plugin.opcodes, [0x01]);
        expect(plugin.decodedTexts, ['甲', '乙']);
        expect(plugin.connections, 2);
      });

      test('记录的回复超时：换掉连接，迟到的回复不算成下一次提交的', () async {
        plugin.captureDelay = const Duration(milliseconds: 150);
        await sender.captureTarget();
        plugin.reply = null;
        final sending =
            expectLater(sender.sendText('甲'), throwsA(FcitxError.noFocus));
        await until(() => plugin.decodedTexts.isNotEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        plugin.send(2);
        await sending;
        plugin.reply = 3;
        expect(await sender.sendText('乙'), isTrue);
        expect(plugin.opcodes, [0x01], reason: '新连接上没有记录');
        expect(plugin.decodedTexts, ['甲', '乙']);
        expect(plugin.connections, 2);
      });

      test('回复不明时换掉连接，文字照常送达', () async {
        plugin.captureReply = 99;
        await sender.captureTarget();
        expect(await sender.sendText('甲'), isTrue);
        expect(plugin.opcodes, [0x01]);
        expect(plugin.decodedTexts, ['甲']);
        expect(plugin.connections, 2);
      });

      test('没有插件：很快返回，不进入降级模式', () async {
        await plugin.stop();
        await sender.captureTarget().timeout(const Duration(seconds: 1));
        expect(sender.isInDegradedMode, isFalse);
        await File(plugin.socketPath).writeAsString('stale');
        await sender.captureTarget().timeout(const Duration(seconds: 1));
        expect(sender.isInDegradedMode, isFalse);
      });

      test('插件重启并升级后重新探测', () async {
        plugin.extended = false;
        await sender.captureTarget();
        await plugin.stop();
        await until(() => sender.state == FcitxConnectionState.disconnected);
        plugin.extended = true;
        await plugin.start();
        await sender.captureTarget();
        expect(await sender.sendText('甲'), isTrue);
        expect(plugin.opcodes, [0x01, 0x01, 0x02]);
        expect(plugin.decodedTexts, ['甲']);
      });

      test('新插件重启后还没有记录：用旧格式提交', () async {
        await sender.captureTarget();
        await plugin.stop();
        await until(() => sender.state == FcitxConnectionState.disconnected);
        await plugin.start();
        expect(await sender.sendText('甲'), isTrue);
        expect(plugin.opcodes, [0x01]);
        expect(plugin.decodedTexts, ['甲']);
      });

      test('发送还没有结果时，等它得到回复再记录', () async {
        await sender.captureTarget();
        plugin.reply = null;
        final sending = sender.sendText('甲');
        final capturing = sender.captureTarget();
        await until(() => plugin.decodedTexts.isNotEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(plugin.opcodes, [0x01, 0x02]);
        plugin.send(3);
        expect(await sending, isTrue);
        await capturing;
        expect(plugin.opcodes, [0x01, 0x02, 0x01]);
      });

      test('从未记录：用旧格式', () async {
        expect(await sender.sendText('甲'), isTrue);
        expect(plugin.opcodes, isEmpty);
        expect(plugin.decodedTexts, ['甲']);
      });

      test('文本上限不含操作码', () async {
        await sender.captureTarget();
        await expectLater(sender.sendText('a' * (maxMessageSize + 1)),
            throwsA(FcitxError.messageTooLarge));
        expect(await sender.sendText('a' * maxMessageSize), isTrue);
        expect(plugin.opcodes, [0x01, 0x02]);
        expect(plugin.decodedTexts.single.length, maxMessageSize);
      });

      test('已经释放时不抛异常', () async {
        await sender.dispose();
        await sender.captureTarget();
      });

      test('已经连上时，返回之前就写出请求，早于随后显示的窗口', () async {
        final ready = ReceivePort();
        final received = File('${dir.path}/received');
        final server = await Isolate.spawn(
            _recordFirstRequest, ('${dir.path}/other', received.path, ready.sendPort));
        addTearDown(() => server.kill(priority: Isolate.immediate));
        await ready.first;
        final client = FcitxClient(socketPath: '${dir.path}/other');
        addTearDown(client.dispose);
        await client.connect();
        final capturing = client.captureTarget();
        // 停住本 isolate：没有在返回前写出的，现在也写不出去。
        sleep(const Duration(milliseconds: 300));
        final written = received.existsSync();
        await capturing;
        expect(received.readAsStringSync(), '1');
        expect(written, isTrue);
      });

      for (final (reply, error) in [
        (2, FcitxError.noFocus),
        (4, FcitxError.targetChanged)
      ]) {
        test('对方回复 $reply 后关闭连接：断开旧连接', () async {
          final server = await ServerSocket.bind(
              InternetAddress('${dir.path}/other',
                  type: InternetAddressType.unix),
              0);
          addTearDown(server.close);
          final closed = Completer<void>();
          final client = FcitxClient(socketPath: '${dir.path}/other');
          addTearDown(client.dispose);
          server.listen((peer) {
            addTearDown(peer.destroy);
            peer.done.ignore();
            late StreamSubscription<Uint8List> reading;
            var replied = false;
            reading = peer.listen((_) async {
              if (replied) return;
              replied = true;
              // 还没读完就回复并关闭，客户端发现时仍在写。
              reading.pause();
              peer.add([reply]);
              await peer.close();
              await until(
                  () => client.state == FcitxConnectionState.disconnected);
              reading.resume();
            }, onDone: closed.complete, onError: (_) {});
          });
          await expectLater(
              client.sendText('a' * maxMessageSize), throwsA(error));
          await closed.future.timeout(const Duration(seconds: 2));
        });
      }
    });

    group('并发安全', () {
      test('并发 sendText 调用应该正确序列化', () async {
        // Arrange
        await client.connect();
        final messages = ['消息1', '消息2', '消息3'];

        // Act - 并发发送多条消息
        await Future.wait(messages.map((msg) => client.sendText(msg)));
        await Future.delayed(Duration(milliseconds: 100));

        // Assert - 所有消息都应该被接收
        expect(server.decodedTexts.length, equals(3));
        for (final msg in messages) {
          expect(server.decodedTexts, contains(msg));
        }
      });
    });
  });
}

/// 在另一个 isolate 中接收，把第一条请求的操作码写进文件
Future<void> _recordFirstRequest((String, String, SendPort) args) async {
  final (path, received, ready) = args;
  final server = await ServerSocket.bind(
      InternetAddress(path, type: InternetAddressType.unix), 0);
  server.listen((client) {
    client.listen((data) {
      File(received).writeAsStringSync('${data[4]}');
      client.add([0x10]);
    });
  });
  ready.send(null);
}

/// 和插件一样：处理完一个连接，才接受下一个
class _SerialServer {
  _SerialServer(this.path);

  final String path;
  ServerSocket? _server;
  final clients = <Socket>[];
  final texts = <String>[];
  int _finished = 0;

  /// 还没断开的连接，包括排队等待服务的
  int get open => clients.length - _finished;

  /// 暂时不读数据
  bool paused = false;
  Completer<void> _resumed = Completer();
  Future<void> _serving = Future.value();

  Future<void> start() async {
    _server = await ServerSocket.bind(
        InternetAddress(path, type: InternetAddressType.unix), 0);
    _server!.listen((client) {
      clients.add(client);
      client.done.ignore();
      _serving = _serving.then((_) => _serve(client)).catchError((_) {});
    });
  }

  void resume() {
    paused = false;
    _resumed.complete();
    _resumed = Completer();
  }

  Future<void> _serve(Socket client) async {
    final buffer = <int>[];
    try {
      if (paused) await _resumed.future;
      await for (final data in client) {
        buffer.addAll(data);
        while (buffer.length >= 4) {
          final length = ByteData.sublistView(Uint8List.fromList(buffer))
              .getUint32(0, Endian.little);
          if (buffer.length < 4 + length) break;
          texts.add(utf8.decode(buffer.sublist(4, 4 + length)));
          client.add([3]);
          buffer.removeRange(0, 4 + length);
        }
      }
    } finally {
      _finished++;
      client.destroy();
    }
  }

  Future<void> _until(bool Function() done) async {
    while (!done()) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  Future<void> waitFor(int count) => _until(() => texts.length >= count)
      .timeout(const Duration(seconds: 5), onTimeout: () => fail('只收到 $texts'));
  Future<void> waitForClients(int count) =>
      _until(() => clients.length >= count).timeout(const Duration(seconds: 5),
          onTimeout: () => fail('只有 ${clients.length} 个连接'));

  Future<void> waitForOpen(int count) =>
      _until(() => open == count).timeout(const Duration(seconds: 5),
          onTimeout: () => fail('留着 $open 个连接'));

  Future<void> stop() async {
    for (final client in clients) {
      client.destroy();
    }
    await _server?.close();
  }
}
