import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/fcitx_client.dart';
import 'package:voice_capsule/services/gnome_inject_client.dart';
import 'package:voice_capsule/services/settings_service.dart';
import 'package:voice_capsule/services/text_injection_service.dart';
import 'package:voice_capsule/utils/input_trace.dart';

import '../helpers/mock_fcitx_server.dart';

class _Desktop extends DesktopInput {
  @override
  bool portalReady = false;
  String? active = '11:Firefox';
  int sends = 0;
  @override
  String focusProblem = 'missing';
  @override
  Future<String?> focus() async {
    await focusGate?.future;
    return active;
  }

  Completer<void>? focusGate;
  void Function()? onSend;
  @override
  Future<Delivery> send(String target, String text, InjectionMode mode,
      bool Function() cancelled) async {
    sends++;
    onSend?.call();
    return Delivery.submitted;
  }
}

class _Extension implements GnomeInjectBackend {
  String reply =
      'ERR: panel(no focused ibus input context); im(X11/XWayland target not reachable via text-input)';
  bool timeout = false;

  /// 依次用于接下来几次提交的回复，用完后用 [reply]
  final replies = <String>[];
  void Function()? onCommit;
  int commits = 0;
  Completer<void>? gate;
  @override
  bool hasFocusToken = false;

  /// 当前窗口的标识，和真实扩展一样在提交时核对
  String token = '7';
  Completer<void>? tokenGate;
  int tokenCalls = 0;
  @override
  Future<String> focusToken() async {
    tokenCalls++;
    final current = token;
    await tokenGate?.future;
    return current;
  }

  final checkedWith = <String>[];
  @override
  Future<String> commitTextIfFocused(String text, String token) async {
    checkedWith.add(token);
    if (token.isNotEmpty && this.token.isEmpty) return 'ERR: no focus';
    if (token.isNotEmpty && token != this.token) return 'ERR: focus changed';
    return commitText(text);
  }

  @override
  Future<bool> probe() async => true;
  @override
  Future<String> commitText(String text) async {
    commits++;
    onCommit?.call();
    await gate?.future;
    if (timeout) throw StateError('no reply');
    return replies.isEmpty ? reply : replies.removeAt(0);
  }

  @override
  Future<void> dispose() async {}
}

/// 看上去可用，发送前才发现连不上
class _Unreachable extends FcitxClient {
  @override
  Future<bool> isAvailable() async => true;
  @override
  Future<bool> sendText(String text, {bool Function()? isCancelled}) async =>
      throw FcitxError.reconnectFailed;
}

void main() {
  group('借用剪贴板', () {
    late List<String> calls;
    late ClipboardLoan loan;
    setUp(() {
      calls = [];
      loan = ClipboardLoan((action, [text]) async {
        calls.add(action);
        return true;
      }, hold: const Duration(milliseconds: 200));
    });

    test('粘贴之后过一会儿才恢复，不让调用方等', () async {
      expect(await loan.begin('文字'), isTrue);
      loan.endLater();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(calls, ['Begin']);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(calls, ['Begin', 'End']);
    });

    test('还没恢复又要粘贴：先等恢复完成再借', () async {
      await loan.begin('一');
      loan.endLater();
      expect(await loan.begin('二'), isTrue);
      expect(calls, ['Begin', 'End', 'Begin']);
    });

    test('下一句在等时提前恢复，但仍留够目标窗口读取的时间', () async {
      loan = ClipboardLoan((action, [text]) async {
        calls.add(action);
        return true;
      },
          hold: const Duration(seconds: 5),
          minHold: const Duration(milliseconds: 200));
      await loan.begin('一');
      loan.endLater();
      final watch = Stopwatch()..start();
      final next = loan.begin('二');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(calls, ['Begin']);
      expect(await next, isTrue);
      expect(watch.elapsedMilliseconds, inInclusiveRange(190, 2000));
      expect(calls, ['Begin', 'End', 'Begin']);

      // 已经过了最短时间，不用再等
      loan.endLater();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      watch.reset();
      expect(await loan.begin('三'), isTrue);
      expect(watch.elapsedMilliseconds, lessThan(150));
    });

    test('退出时马上恢复，只恢复一次', () async {
      await loan.begin('一');
      loan.endLater();
      await loan.finish();
      expect(calls, ['Begin', 'End']);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(calls, ['Begin', 'End']);
    });

    test('恢复失败不影响下一次', () async {
      loan = ClipboardLoan((action, [text]) async {
        if (action == 'End') throw StateError('x');
        return true;
      }, hold: Duration.zero);
      await loan.begin('一');
      loan.endLater();
      expect(await loan.begin('二'), isTrue);
    });
  });

  test('仅自动模式且 GNOME 明确未提交、已有键盘授权并保持焦点时尝试自动粘贴', () async {
    final desktop = _Desktop();
    final backend = _Extension();
    final service = TextInjectionService(desktop: desktop);
    final fcitx = FcitxClient(socketPath: '/nonexistent');
    final gnome = GnomeInjectClient(backend: backend);
    addTearDown(fcitx.dispose);
    addTearDown(gnome.dispose);
    Future<Delivery> run(
        {InjectionMode mode = InjectionMode.auto, bool move = false}) async {
      desktop.active = '11:Firefox';
      service.captureTarget();
      return service.inject(
          text: '样本',
          mode: mode,
          fcitx: fcitx,
          gnome: gnome,
          cancelled: () => false,
          prepare: () async {
            if (move) desktop.active = '20:Other';
          });
    }

    expect(await run(), Delivery.manual);
    desktop.portalReady = true;
    expect(await run(mode: InjectionMode.native), Delivery.manual);
    expect(await run(move: true), Delivery.manual);
    expect(desktop.sends, 0);
    expect(await run(), Delivery.submitted);
    backend.reply = 'ERR: unknown';
    expect(await run(), Delivery.manual);
    backend.timeout = true;
    expect(await run(), Delivery.uncertain);
    expect(desktop.sends, 1);
    expect(TextInjectionService.lastSubmission?.outcome, Delivery.uncertain);
  });

  test('短文本直输排除终端、控制字符和过长内容', () {
    expect(DesktopInput.canTypeDirectly('1:Editor', '你好😀'), isTrue);
    expect(DesktopInput.canTypeDirectly('1:kitty', 'test'), isFalse);
    for (final text in ['', 'x\t', 'x\n', 'x\r', 'x\x1b', '语' * 65]) {
      expect(DesktopInput.canTypeDirectly('1:Editor', text), isFalse);
    }
  });

  test('常见终端和普通窗口分开处理', () {
    for (final name in [
      'Gnome-terminal',
      'org.kde.konsole',
      'kitty',
      'Alacritty',
      'org.wezfurlong.wezterm',
      'Ptyxis',
      'qterminal',
      'Guake',
      'org.kde.yakuake',
      'Tilda',
      'tabby'
    ]) {
      expect(DesktopInput.terminal('1:$name'), isTrue, reason: name);
      expect(DesktopInput.manualOnly('1:$name', '第一行\n第二行'), isTrue);
    }
    expect(DesktopInput.terminal('12:Firefox'), isFalse);
    expect(DesktopInput.manualOnly('12:Firefox', '第一行\n第二行'), isFalse);
    expect(DesktopInput.manualOnly('12:XTerm', 'echo'), isTrue);
  });

  test('兼容模式不走输入法，失焦和取消时不模拟按键', () async {
    final desktop = _Desktop();
    final service = TextInjectionService(desktop: desktop);
    final fcitx = FcitxClient(socketPath: '/nonexistent');
    final gnome = GnomeInjectClient();
    addTearDown(fcitx.dispose);
    addTearDown(gnome.dispose);
    bool cancel = false;
    Future<Delivery> run(void Function() prepare, [String text = '中文']) {
      service.captureTarget();
      return service.inject(
          text: text,
          mode: InjectionMode.paste,
          fcitx: fcitx,
          gnome: gnome,
          cancelled: () => cancel,
          prepare: () async => prepare());
    }

    expect(await run(() {}), Delivery.submitted);
    expect(
        await run(() {
          desktop.active = '20:kitty';
        }),
        Delivery.manual);
    expect(await run(() {}, '命令\n'), Delivery.manual);
    expect(
        await run(() {
          cancel = true;
        }),
        Delivery.cancelled);
    cancel = false;
    desktop.active = null;
    expect(await run(() {}), Delivery.manual);
    expect(desktop.sends, 1);
  });

  group('Fcitx5 可用时由插件判断输入焦点', () {
    late Directory dir;
    late MockFcitxServer server;
    late FcitxClient fcitx;
    late GnomeInjectClient gnome;
    late _Extension extension;
    late _Desktop desktop;
    late TextInjectionService service;
    setUp(() async {
      dir = Directory.systemTemp.createTempSync('nextalk_inject_');
      server = MockFcitxServer(path: '${dir.path}/fcitx.sock');
      await server.start();
      fcitx = FcitxClient(socketPath: server.socketPath);
      gnome = GnomeInjectClient(backend: extension = _Extension());
      desktop = _Desktop();
      service = TextInjectionService(desktop: desktop);
    });
    tearDown(() async {
      await fcitx.dispose();
      await gnome.dispose();
      await server.stop();
      dir.deleteSync(recursive: true);
    });
    Future<Delivery> run(String? later) {
      service.captureTarget();
      return service.inject(
          text: '样本',
          mode: InjectionMode.auto,
          fcitx: fcitx,
          gnome: gnome,
          cancelled: () => false,
          prepare: () async => desktop.active = later);
    }

    test('桌面探测失败时仍经插件上屏', () async {
      expect(await run(null), Delivery.submitted);
      expect(server.decodedTexts, ['样本']);
    });

    test('无障碍树报告另一个窗口时仍经插件上屏', () async {
      expect(await run('20:Google Chrome for Testing'), Delivery.submitted);
      expect(server.decodedTexts, ['样本']);
    });

    test('插件报告没有输入焦点时改为手动，不走其他通道', () async {
      server.reply = 2;
      expect(await run('11:Firefox'), Delivery.manual);
      expect(TextInjectionService.lastSubmission?.reason, 'focus.missing');
      expect(desktop.sends, 0);
    });

    test('插件报告输入位置已变：不上屏，也不走其他通道', () async {
      server
        ..extended = true
        ..reply = 4;
      desktop.portalReady = true;
      service.captureTarget(fcitx: fcitx, gnome: gnome);
      final result = await service.inject(
          text: '样本',
          mode: InjectionMode.auto,
          fcitx: fcitx,
          gnome: gnome,
          cancelled: () => false,
          prepare: () async {});
      expect(result, Delivery.moved);
      expect(server.opcodes, [0x01, 0x02]);
      expect(desktop.sends, 0);
      expect(extension.commits, 0);
      expect(TextInjectionService.lastSubmission?.outcome, Delivery.moved);
      expect(TextInjectionService.lastSubmission?.reason, 'focus.changed');
    });

    test('桌面探测超时但插件正常时照常上屏', () async {
      server.extended = true;
      desktop
        ..active = null
        ..focusProblem = 'timeout'
        ..focusGate = Completer();
      service.captureTarget(fcitx: fcitx, gnome: gnome);
      final result = service.inject(
          text: '样本',
          mode: InjectionMode.auto,
          fcitx: fcitx,
          gnome: gnome,
          cancelled: () => false,
          prepare: () async {});
      desktop.focusGate!.complete();
      expect(await result, Delivery.submitted);
      expect(server.opcodes, [0x01, 0x02]);
      expect(server.decodedTexts, ['样本']);
    });

    test('前一段还没提交完就开始新录音：新的输入位置不影响前一段', () async {
      server.extended = true;
      final hiding = Completer<void>();
      final reached = Completer<void>();
      Future<Delivery> inject(String text, Future<void> Function() prepare) =>
          service.inject(
              text: text,
              mode: InjectionMode.auto,
              fcitx: fcitx,
              gnome: gnome,
              cancelled: () => false,
              prepare: prepare);
      service.captureTarget(fcitx: fcitx, gnome: gnome);
      final first = inject('第一段', () {
        reached.complete();
        return hiding.future;
      });
      await reached.future;
      service.captureTarget(fcitx: fcitx, gnome: gnome);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(server.opcodes, [0x01], reason: '前一段还没核对，不能覆盖它的记录');
      hiding.complete();
      expect(await first, Delivery.submitted);
      expect(await inject('第二段', () async {}), Delivery.submitted);
      expect(server.opcodes, [0x01, 0x02, 0x01, 0x02]);
      expect(server.decodedTexts, ['第一段', '第二段']);
    });

    test('录音开始时插件可用：不向扩展取标识', () async {
      server.extended = true;
      extension.hasFocusToken = true;
      service.captureTarget(fcitx: fcitx, gnome: gnome);
      await service.targetCaptured;
      expect(server.opcodes, [0x01]);
      expect(extension.tokenCalls, 0);
    });

    test('录音开始后插件才停止：扩展不核对窗口，照常上屏', () async {
      server.extended = true;
      extension
        ..hasFocusToken = true
        ..reply = 'OK';
      service.captureTarget(fcitx: fcitx, gnome: gnome);
      await service.targetCaptured;
      await server.stop();
      expect(
          await service.inject(
              text: '样本',
              mode: InjectionMode.auto,
              fcitx: fcitx,
              gnome: gnome,
              cancelled: () => false,
              prepare: () async {}),
          Delivery.submitted);
      expect(extension.checkedWith, ['']);
      expect(extension.commits, 1);
    });

    test('插件不可用、GNOME 提交没有返回时，新的记录请求不被挡住', () async {
      await server.stop();
      extension
        ..reply = 'OK'
        ..gate = Completer();
      final first = service.inject(
          text: '第一段',
          mode: InjectionMode.auto,
          fcitx: fcitx,
          gnome: gnome,
          cancelled: () => false,
          prepare: () async {});
      while (extension.commits == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      server.extended = true;
      await server.start();
      service.captureTarget(fcitx: fcitx, gnome: gnome);
      await service.targetCaptured.timeout(const Duration(seconds: 2));
      expect(server.opcodes, [0x01]);
      extension.gate!.complete();
      expect(await first, Delivery.submitted);
    });
  });

  group('没有 Fcitx5 时由 GNOME 扩展核对窗口', () {
    late FcitxClient fcitx;
    late GnomeInjectClient gnome;
    late _Extension extension;
    late _Desktop desktop;
    late TextInjectionService service;
    setUp(() {
      fcitx = FcitxClient(socketPath: '/nonexistent');
      gnome = GnomeInjectClient(
          backend: extension = _Extension()
            ..hasFocusToken = true
            ..reply = 'OK');
      desktop = _Desktop()..portalReady = true;
      service = TextInjectionService(desktop: desktop);
    });
    tearDown(() async {
      await fcitx.dispose();
      await gnome.dispose();
    });
    void capture() => service.captureTarget(fcitx: fcitx, gnome: gnome);
    Future<Delivery> inject(
            {void Function()? prepare, bool Function()? cancelled}) =>
        service.inject(
            text: '样本',
            mode: InjectionMode.auto,
            fcitx: fcitx,
            gnome: gnome,
            cancelled: cancelled ?? () => false,
            prepare: () async => prepare?.call());

    for (final checks in [true, false]) {
      for (final later in ['20:Google Chrome for Testing', null]) {
        test('${checks ? '新' : '旧'}扩展：无障碍树报告 $later 时仍上屏', () async {
          extension.hasFocusToken = checks;
          capture();
          expect(await inject(prepare: () => desktop.active = later),
              Delivery.submitted);
          expect(extension.commits, 1);
          expect(extension.checkedWith, checks ? ['7'] : isEmpty);
          expect(desktop.sends, 0);
        });
      }
    }

    test('扩展报告窗口已变：不上屏，也不转 Portal', () async {
      capture();
      expect(await inject(prepare: () => extension.token = '8'), Delivery.moved);
      expect(extension.commits, 0);
      expect(desktop.sends, 0);
      expect(TextInjectionService.lastSubmission?.outcome, Delivery.moved);
      expect(TextInjectionService.lastSubmission?.reason, 'focus.changed');
    });

    test('扩展报告没有可用窗口：改为手动，不转 Portal', () async {
      capture();
      expect(await inject(prepare: () => extension.token = ''), Delivery.manual);
      expect(extension.checkedWith.toSet(), {'7'}, reason: '重试也用本段的标识');
      expect(extension.commits, 0);
      expect(desktop.sends, 0);
      expect(TextInjectionService.lastSubmission?.reason, 'focus.missing');
    });

    test('录音开始时没有可用窗口：不核对，提交到当前窗口', () async {
      extension.token = '';
      capture();
      expect(
          await inject(prepare: () => extension.token = '8'), Delivery.submitted);
      expect(extension.checkedWith, ['']);
    });

    test('扩展明确未提交：窗口没变才转 Portal', () async {
      extension.reply = _Extension().reply;
      capture();
      expect(await inject(prepare: () => desktop.active = '20:Other'),
          Delivery.manual);
      expect(desktop.sends, 0);
      desktop.active = '11:Firefox';
      capture();
      expect(await inject(), Delivery.submitted);
      expect(desktop.sends, 1);
    });

    test('前一段还没提交就开始新录音：各用各的标识', () async {
      capture();
      await service.targetCaptured;
      final hiding = Completer<void>();
      final reached = Completer<void>();
      final first = service.inject(
          text: '第一段',
          mode: InjectionMode.auto,
          fcitx: fcitx,
          gnome: gnome,
          cancelled: () => false,
          prepare: () {
            reached.complete();
            return hiding.future;
          });
      await reached.future;
      extension.token = '8';
      capture();
      await service.targetCaptured;
      hiding.complete();
      expect(await first, Delivery.moved);
      expect(await inject(), Delivery.submitted);
      expect(extension.checkedWith, ['7', '8']);
      expect(extension.commits, 1);
    });

    test('等标识时取消：不提交', () async {
      extension.tokenGate = Completer();
      var cancelled = false;
      capture();
      final result = inject(cancelled: () => cancelled);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      cancelled = true;
      extension.tokenGate!.complete();
      expect(await result, Delivery.cancelled);
      expect(extension.checkedWith, isEmpty);
    });
  });

  group('上屏前的等待和重试', () {
    const noContext = 'ERR: panel(no focused ibus input context); im(';
    late Directory dir;
    late MockFcitxServer server;
    late FcitxClient fcitx;
    late GnomeInjectClient gnome;
    late _Extension extension;
    late _Desktop desktop;
    late TextInjectionService service;

    /// 从窗口隐藏完成开始计时
    late Stopwatch hidden;

    /// 每次发送距离窗口隐藏完成多少毫秒
    late List<int> sentAt;
    late InputTrace trace;
    var isCancelled = false;

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('nextalk_settle_');
      hidden = Stopwatch();
      sentAt = [];
      isCancelled = false;
      void sent() => sentAt.add(hidden.elapsedMilliseconds);
      server = MockFcitxServer(path: '${dir.path}/fcitx.sock')
        ..extended = true
        ..onMessage = sent;
      await server.start();
      fcitx = FcitxClient(
          socketPath: server.socketPath,
          flushTimeout: const Duration(milliseconds: 300),
          retryDelay: Duration.zero);
      gnome = GnomeInjectClient(
          backend: extension = _Extension()
            ..hasFocusToken = true
            ..reply = 'OK'
            ..onCommit = sent);
      desktop = _Desktop()..onSend = sent;
      service = TextInjectionService(desktop: desktop);
    });
    tearDown(() async {
      await fcitx.dispose();
      await gnome.dispose();
      await server.stop();
      dir.deleteSync(recursive: true);
    });

    Future<void> capture() {
      service.captureTarget(fcitx: fcitx, gnome: gnome);
      return service.targetCaptured;
    }

    Future<Delivery> inject(
            {FutureOr<bool> settle = false,
            String text = '样本',
            InjectionMode mode = InjectionMode.auto}) =>
        service.inject(
            text: text,
            mode: mode,
            fcitx: fcitx,
            gnome: gnome,
            settle: settle,
            trace: trace = InputTrace(steps: []),
            cancelled: () => isCancelled,
            prepare: () async {
              await Future<void>.delayed(const Duration(milliseconds: 5));
              hidden
                ..reset()
                ..start();
            });

    /// 高负载时单次可能偶尔变慢，取三次中最快的
    Future<int> fastest(Future<int> Function() measure) async {
      var best = await measure();
      for (var i = 0; i < 2; i++) {
        final next = await measure();
        if (next < best) best = next;
      }
      return best;
    }

    test('插件正常：窗口隐藏后立刻发送', () async {
      expect(
          await fastest(() async {
            sentAt.clear();
            await capture();
            expect(await inject(), Delivery.submitted);
            return sentAt.single;
          }),
          lessThan(50));
      expect(server.decodedTexts, ['样本', '样本', '样本']);
    });

    test('插件先报告没有焦点，第三次才成功：只上屏一次', () async {
      server.replies.addAll([2, 2]);
      await capture();
      expect(await inject(), Delivery.submitted);
      expect(server.opcodes, [0x01, 0x02, 0x02, 0x02]);
      expect(sentAt[1], greaterThanOrEqualTo(20));
      expect(sentAt[2], greaterThanOrEqualTo(40));
      expect(trace.failure, isNull);
      expect(trace.steps!.where((s) => s['result'] == 'missing'), isEmpty,
          reason: '日志只记录最后一次结果');
    });

    test('插件一直报告没有焦点：约 100 毫秒后改为手动', () async {
      server.reply = 2;
      var latest = 0;
      expect(
          await fastest(() async {
            sentAt.clear();
            await capture();
            expect(await inject(), Delivery.manual);
            final total = hidden.elapsedMilliseconds;
            expect(total, greaterThanOrEqualTo(100));
            if (sentAt.last > latest) latest = sentAt.last;
            expect(sentAt.length, inInclusiveRange(2, 6));
            expect(TextInjectionService.lastSubmission?.reason, 'focus.missing');
            expect(trace.steps!.where((s) => s['result'] == 'missing'),
                hasLength(1));
            return total;
          }),
          lessThan(250));
      expect(latest, greaterThanOrEqualTo(100), reason: '固定等待时能上屏的，现在也要能');
      expect(extension.commits, 0);
      expect(desktop.sends, 0);
    });

    test('重试期间取消：不再发送', () async {
      server
        ..reply = 2
        ..onMessage = () {
          sentAt.add(0);
          if (sentAt.length == 2) isCancelled = true;
        };
      await capture();
      expect(await inject(), Delivery.cancelled);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(sentAt, hasLength(2));
    });

    for (final (name, reply, matcher) in [
      ('回复 4', 4, completion(Delivery.moved)),
      ('回复超时', null, throwsA(FcitxError.sendFailed)),
      ('回复不明', 0, throwsA(FcitxError.sendFailed)),
    ]) {
      test('插件$name：不重试', () async {
        await capture();
        server.reply = reply;
        await expectLater(inject(), matcher);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(sentAt, hasLength(1));
        expect(extension.commits, 0);
      });
    }

    test('插件断线：不重试', () async {
      await capture();
      server
        ..reply = null
        ..onMessage = () {
          sentAt.add(0);
          unawaited(server.disconnectClient());
        };
      await expectLater(inject(), throwsA(FcitxError.sendFailed));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(sentAt, hasLength(1));
    });

    for (final (name, down) in <(String, Duration?)>[
      ('立即重启', Duration.zero),
      ('停 300 毫秒后重启', const Duration(milliseconds: 300)),
      ('停止后不再启动', null),
    ]) {
      test('插件回复没有焦点后$name：改为手动，不重连，不走其他通道', () async {
        // 用正式的重连间隔
        final client = FcitxClient(socketPath: server.socketPath);
        addTearDown(client.dispose);
        final restarted = MockFcitxServer(path: server.socketPath)
          ..extended = true;
        addTearDown(restarted.stop);
        final restarting = Completer<void>();
        desktop.portalReady = true;
        server
          ..reply = 2
          ..onMessage = () => Timer(const Duration(milliseconds: 5), () async {
                await server.stop();
                if (down != null) {
                  await Future<void>.delayed(down);
                  await restarted.start();
                }
                restarting.complete();
              });
        service.captureTarget(fcitx: client, gnome: gnome);
        await service.targetCaptured;
        final result = await service.inject(
            text: '样本',
            mode: InjectionMode.auto,
            fcitx: client,
            gnome: gnome,
            cancelled: () => false,
            prepare: () async => hidden.start());
        final took = hidden.elapsedMilliseconds;
        await restarting.future;
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(result, Delivery.manual);
        expect(TextInjectionService.lastSubmission?.reason, 'focus.missing');
        expect(took, lessThan(250));
        expect(server.decodedTexts, ['样本']);
        expect(restarted.connections, 0);
        expect(extension.commits, 0);
        expect(desktop.sends, 0);
      });
    }

    test('插件过了 100 毫秒才报告没有焦点：不再重试', () async {
      server
        ..reply = null
        ..onMessage = () {
          sentAt.add(0);
          Timer(const Duration(milliseconds: 150), () => server.send(2));
        };
      await capture();
      expect(await inject(), Delivery.manual);
      expect(sentAt, hasLength(1));
      expect(TextInjectionService.lastSubmission?.reason, 'focus.missing');
    });

    test('重试期间开始新录音：新的记录排在重试之后', () async {
      server
        ..replies.addAll([2, 2, 2])
        ..onMessage = () {
          sentAt.add(0);
          // 第一次被拒绝之前就要求记住新的位置
          if (sentAt.length == 1) {
            service.captureTarget(fcitx: fcitx, gnome: gnome);
          }
        };
      await capture();
      expect(await inject(text: '第一段'), Delivery.submitted);
      expect(await inject(text: '第二段'), Delivery.submitted);
      expect(server.opcodes, [0x01, 0x02, 0x02, 0x02, 0x02, 0x01, 0x02]);
      expect(server.decodedTexts, [...List.filled(4, '第一段'), '第二段']);
    });

    for (final checks in [true, false]) {
      test('插件连不上，改用${checks ? '新' : '旧'}扩展：隐藏满 100 毫秒才发送', () async {
        extension.hasFocusToken = checks;
        await capture();
        // 套接字还在监听列表里，但连接会失败
        final broken = _Unreachable();
        addTearDown(broken.dispose);
        final result = await service.inject(
            text: '样本',
            mode: InjectionMode.auto,
            fcitx: broken,
            gnome: gnome,
            cancelled: () => false,
            prepare: () async => hidden.start());
        expect(result, Delivery.submitted);
        expect(sentAt.single, greaterThanOrEqualTo(100));
      });
    }

    group('没有 Fcitx5', () {
      setUp(() => server.stop());

      test('新扩展：窗口隐藏后立刻发送', () async {
        expect(
            await fastest(() async {
              sentAt.clear();
              await capture();
              expect(await inject(), Delivery.submitted);
              return sentAt.single;
            }),
            lessThan(50));
      });

      for (final reason in [
        'no focused window',
        'X11/XWayland target not reachable via text-input',
        'Main.inputMethod is null',
        'no active text input in focused window',
      ]) {
        test('新扩展先报告没有焦点（$reason）再成功：只上屏一次', () async {
          extension.replies.addAll(['$noContext$reason)', '$noContext$reason)']);
          await capture();
          expect(await inject(), Delivery.submitted);
          expect(sentAt, hasLength(3));
          expect(extension.checkedWith, ['7', '7', '7']);
          expect(trace.failure, isNull);
          expect(desktop.sends, 0);
        });
      }

      test('新扩展先报告没有可用窗口再成功：只上屏一次', () async {
        await capture();
        extension.token = '';
        final result = inject();
        while (extension.checkedWith.isEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        extension.token = '7';
        expect(await result, Delivery.submitted);
        expect(extension.commits, 1);
      });

      test('新扩展过了 100 毫秒才报告没有焦点：不再重试', () async {
        extension
          ..reply = '${noContext}no focused window)'
          ..gate = Completer();
        await capture();
        Timer(const Duration(milliseconds: 200), extension.gate!.complete);
        expect(await inject(), Delivery.manual);
        expect(sentAt, hasLength(1));
      });

      test('重试期间开始新录音：仍用本段的标识', () async {
        extension
          ..replies.add('${noContext}no focused window)')
          ..onCommit = () {
            sentAt.add(0);
            if (sentAt.length == 1) {
              extension.token = '8';
              service.captureTarget(fcitx: fcitx, gnome: gnome);
            }
          };
        await capture();
        expect(await inject(), Delivery.moved);
        expect(extension.checkedWith, ['7', '7']);
        expect(sentAt, hasLength(1));
      });

      test('重试期间取消：不再发送', () async {
        extension
          ..reply = '${noContext}no focused window)'
          ..onCommit = () {
            sentAt.add(0);
            if (sentAt.length == 2) isCancelled = true;
          };
        await capture();
        expect(await inject(), Delivery.cancelled);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(sentAt, hasLength(2));
      });

      for (final (reply, outcome) in [
        ('${noContext}TypeError: im.commit failed)', Delivery.manual),
        ('${noContext}no focused window) extra', Delivery.manual),
        (
          'ERR: panel(focus state unknown); im(no focused window)',
          Delivery.manual
        ),
        (
          'ERR: panel(TypeError: commit_text failed); im(no focused window)',
          Delivery.manual
        ),
        (
          'ERR: panel(ibus panel service unavailable); im(no focused window)',
          Delivery.manual
        ),
        ('ERR: focus changed', Delivery.moved),
      ]) {
        test('新扩展返回 $reply：不重试', () async {
          extension.reply = reply;
          await capture();
          expect(await inject(), outcome);
          await Future<void>.delayed(const Duration(milliseconds: 150));
          expect(sentAt, hasLength(1));
        });
      }

      test('扩展没有回复：不重试', () async {
        extension.timeout = true;
        await capture();
        expect(await inject(), Delivery.uncertain);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(sentAt, hasLength(1));
      });

      test('新扩展一直没有焦点，转 Portal：隐藏满 100 毫秒，不再多等', () async {
        extension.reply = '${noContext}no active text input in focused window)';
        desktop.portalReady = true;
        await capture();
        expect(await inject(), Delivery.submitted);
        expect(desktop.sends, 1);
        expect(extension.commits, inInclusiveRange(2, 6));
        expect(sentAt.last, greaterThanOrEqualTo(100));
      });

      test('旧扩展：隐藏满 100 毫秒才发送，不重试', () async {
        extension
          ..hasFocusToken = false
          ..reply = '${noContext}no focused window)';
        await capture();
        expect(await inject(), Delivery.manual);
        expect(sentAt.single, greaterThanOrEqualTo(100));
      });

      for (final settle in [false, true]) {
        test('粘贴通道（settle: $settle）：隐藏满 100 毫秒才发送，只等一次', () async {
          expect(
              await fastest(() async {
                sentAt.clear();
                await capture();
                expect(await inject(settle: settle, mode: InjectionMode.paste),
                    Delivery.submitted);
                expect(sentAt.single, greaterThanOrEqualTo(100));
                return sentAt.single;
              }),
              lessThan(180));
        });
      }

      test('settle 时扩展：等 100 毫秒，只提交一次', () async {
        extension.reply = '${noContext}no focused window)';
        await capture();
        expect(await inject(settle: true), Delivery.manual);
        expect(sentAt.single, greaterThanOrEqualTo(100));
      });
    });

    for (final (reply, outcome) in [
      (3, Delivery.submitted),
      (2, Delivery.manual)
    ]) {
      test('settle 时插件回复 $reply：等 100 毫秒，只发送一次', () async {
        server.reply = reply;
        await capture();
        expect(await inject(settle: true), outcome);
        expect(sentAt.single, greaterThanOrEqualTo(100));
      });
    }

    test('还不知道要不要等时开始新录音：新的记录排在后面', () async {
      final settle = Completer<bool>();
      await capture();
      final first = inject(settle: settle.future);
      service.captureTarget(fcitx: fcitx, gnome: gnome);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(server.opcodes, [0x01]);
      settle.complete(false);
      expect(await first, Delivery.submitted);
      await service.targetCaptured;
      expect(server.opcodes, [0x01, 0x02, 0x01]);
    });

    test('settle 等待期间取消：不发送', () async {
      await capture();
      final result = inject(settle: true);
      while (!hidden.isRunning) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      isCancelled = true;
      expect(await result, Delivery.cancelled);
      expect(sentAt, isEmpty);
    });
  });

  test('粘贴前无法确认焦点时不发送，并区分原因', () async {
    final fcitx = FcitxClient(socketPath: '/nonexistent');
    final gnome = GnomeInjectClient();
    addTearDown(fcitx.dispose);
    addTearDown(gnome.dispose);
    for (final (later, problem, reason) in [
      ('20:Other', 'missing', 'focus.changed'),
      (null, 'missing', 'focus.missing'),
      (null, 'timeout', 'focus.timeout'),
      (null, 'ambiguous', 'focus.ambiguous'),
    ]) {
      final desktop = _Desktop();
      final service = TextInjectionService(desktop: desktop)..captureTarget();
      final result = await service.inject(
          text: '样本',
          mode: InjectionMode.paste,
          fcitx: fcitx,
          gnome: gnome,
          cancelled: () => false,
          prepare: () async {
            desktop.active = later;
            desktop.focusProblem = problem;
          });
      expect(result, Delivery.manual);
      expect(desktop.sends, 0);
      expect(TextInjectionService.lastSubmission?.reason, reason);
    }
  });

  test('输入工具的退出码和超时对应不同的探测结果', () async {
    final dir = Directory.systemTemp.createTempSync('nextalk_helper_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final helper = File('${dir.path}/helper');
    Future<({String? value, String problem})> query(String body) async {
      helper.writeAsStringSync('#!/bin/sh\n$body\n');
      await Process.run('chmod', ['700', helper.path]);
      return DesktopInput.query('accessible', executable: helper.path);
    }

    expect((await query('printf 11:Firefox')).value, '11:Firefox');
    expect(await query('exit 2'), (value: null, problem: 'missing'));
    expect(await query('exit 4'), (value: null, problem: 'ambiguous'));
    expect(await query('exec sleep 5'), (value: null, problem: 'timeout'));
  });
}
