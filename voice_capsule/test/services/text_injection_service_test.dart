import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/fcitx_client.dart';
import 'package:voice_capsule/services/gnome_inject_client.dart';
import 'package:voice_capsule/services/settings_service.dart';
import 'package:voice_capsule/services/text_injection_service.dart';

class _Desktop extends DesktopInput {
  @override
  bool portalReady = false;
  String? active = '11:Firefox';
  int sends = 0;
  @override
  Future<String?> focus() async => active;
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
  @override
  Future<bool> probe() async => true;
  @override
  Future<String> commitText(String text) async {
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
}
