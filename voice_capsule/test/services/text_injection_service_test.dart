import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/fcitx_client.dart';
import 'package:voice_capsule/services/gnome_inject_client.dart';
import 'package:voice_capsule/services/settings_service.dart';
import 'package:voice_capsule/services/text_injection_service.dart';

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
  @override
  Future<Delivery> send(String target, String text, InjectionMode mode,
      bool Function() cancelled) async {
    sends++;
    return Delivery.submitted;
  }
}

class _Extension implements GnomeInjectBackend {
  String reply =
      'ERR: panel(no focused ibus input context); im(X11/XWayland target not reachable via text-input)';
  bool timeout = false;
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
    await gate?.future;
    if (timeout) throw StateError('no reply');
    return reply;
  }

  @override
  Future<void> dispose() async {}
}

void main() {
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
      'Ptyxis'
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
      expect(extension.checkedWith, ['7']);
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
