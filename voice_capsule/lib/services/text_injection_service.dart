import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../utils/input_trace.dart';
import 'fcitx_client.dart';
import 'fcitx_launcher.dart';
import 'gnome_inject_client.dart';
import 'paste_portal.dart';
import 'settings_service.dart';
import 'wayland_clipboard.dart';

/// 注入后端（三级注入链决策结果）
enum InjectBackend {
  fcitx, // fcitx5 socket 直接上屏
  gnome, // GNOME Shell 扩展 D-Bus 上屏 (Fedora/ibus 等无 fcitx5 环境)
  clipboard, // 剪贴板 fallback
}

/// 三级注入链决策：fcitx5 socket → GNOME 扩展 → 剪贴板
///
/// 纯逻辑函数，供单测覆盖 spec I/O 矩阵。探测按需短路：
/// - fcitx5 可用时不探测 GNOME（Debian 路径零回归）
/// - 空文本不探测 GNOME（不调用注入后端，走剪贴板路径直接收尾）
///
/// 注：剪贴板模式的组合语义（"任一直接注入后端可用即非剪贴板模式"）
/// 在此层体现；FcitxClient.isClipboardMode 保持只反映 fcitx5 自身状态。
Future<InjectBackend> decideInjectBackend({
  required String text,
  required Future<bool> Function() fcitxAvailable,
  required Future<bool> Function() gnomeAvailable,
}) async {
  if (await fcitxAvailable()) return InjectBackend.fcitx;
  if (text.isEmpty) return InjectBackend.clipboard;
  if (await gnomeAvailable()) return InjectBackend.gnome;
  return InjectBackend.clipboard;
}

enum Delivery {
  submitted,
  manual,

  /// 明确未提交：录音开始后输入位置变了
  moved,
  cancelled,
  uncertain,
  protectedClipboard
}

/// 粘贴时借用剪贴板，用完换回原来的内容
///
/// 有剪贴板管理器时，看到有人读取不等于目标窗口已经读完；Chromium 还会在粘贴途中
/// 剪贴板变化时放弃粘贴。所以按键发出之后，过 [hold] 再在后台恢复。
class ClipboardLoan {
  ClipboardLoan(this._clipboard,
      {this.hold = const Duration(seconds: 2),
      this.minHold = const Duration(seconds: 1)});
  final Future<bool> Function(String action, [String? text]) _clipboard;
  final Duration hold;

  /// 下一次在等时，最少也要留这么久给目标窗口读取
  final Duration minHold;

  Future<void>? _returning;
  Completer<void>? _hurry;
  final _held = Stopwatch();

  /// 上一次还没恢复时先等它，否则会把上次的文字当成用户的内容保存下来
  Future<bool> begin(String text) async {
    while (_returning != null) {
      final hurry = _hurry!;
      final early = Timer(minHold - _held.elapsed, () {
        if (!hurry.isCompleted) hurry.complete();
      });
      await _returning;
      early.cancel();
    }
    return _clipboard('Begin', text);
  }

  /// 马上恢复；返回 false 表示用户已经复制了别的内容，没有动它
  Future<bool> end() => _clipboard('End');

  void endLater() {
    final hurry = _hurry = Completer<void>();
    _held
      ..reset()
      ..start();
    final timer = Timer(hold, () {
      if (!hurry.isCompleted) hurry.complete();
    });
    _returning = hurry.future.then((_) async {
      timer.cancel();
      try {
        await end();
      } catch (_) {/* 窗口通道不可用，不能影响下一次 */}
      _returning = null;
    });
  }

  /// 正在退出：不再等，马上恢复
  Future<void> finish() async {
    final hurry = _hurry;
    if (hurry != null && !hurry.isCompleted) hurry.complete();
    await _returning;
  }
}

class DesktopInput {
  static String get helper =>
      '${File(Platform.resolvedExecutable).parent.path}/lib/nextalk-input';
  static bool get installed => File(helper).existsSync();
  bool get portalReady => wayland && PastePortal.instance.authorized;
  static bool get wayland =>
      Platform.environment['XDG_SESSION_TYPE'] == 'wayland' ||
      (Platform.environment['WAYLAND_DISPLAY'] ?? '').isNotEmpty;
  static bool get virtualKeyboard =>
      wayland &&
      RegExp('sway|hyprland|river|wayfire', caseSensitive: false)
          .hasMatch(Platform.environment['XDG_CURRENT_DESKTOP'] ?? '') &&
      File('/usr/bin/wtype').existsSync();

  static bool get swayPaste =>
      wayland &&
      installed &&
      WaylandClipboard.supported(portal: false, virtualKeyboard: true);

  static Future<String?> probe(String action) async =>
      (await query(action)).value;

  /// [problem] 说明没有结果的原因，仅在 value 为空时有意义。
  static Future<({String? value, String problem})> query(String action,
      {String? executable}) async {
    final path = executable ?? helper;
    var problem = 'missing';
    if (!File(path).existsSync()) return (value: null, problem: problem);
    try {
      final process = await Process.start(path, [action]);
      unawaited(process.stderr.drain<void>());
      final output = process.stdout.transform(utf8.decoder).join();
      final code = await process.exitCode
          .timeout(const Duration(milliseconds: 750), onTimeout: () {
        process.kill();
        problem = 'timeout';
        return 2;
      });
      final value = await output;
      if (code == 0) return (value: value, problem: problem);
      if (code == 4) problem = 'ambiguous';
    } catch (_) {
      // 未安装、显示服务不可达、辅助功能不可用。
    }
    return (value: null, problem: problem);
  }

  /// 最近一次 [focus] 没有结果的原因，查不到不等于窗口已切换。
  String focusProblem = 'missing';

  Future<String?> focus() async {
    final result = await query(wayland ? 'accessible' : 'focus');
    focusProblem = result.problem;
    return result.value;
  }

  static bool terminal(String target) {
    final name = target.split(':').skip(1).join(':').toLowerCase();
    return RegExp(
            r'(^|[. _-])(terminal|gnome-terminal|kgx|console|konsole|kitty|alacritty|wezterm|ghostty|tilix|terminator|xfce4-terminal|lxterminal|mate-terminal|foot|ptyxis|deepin-terminal|qterminal|guake|yakuake|tilda|tabby|st)([. _-]|$)')
        .hasMatch(name);
  }

  static bool manualOnly(String target, String text) =>
      RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]').hasMatch(text) ||
      RegExp(r'xterm|urxvt|rxvt|nextalk|voice_capsule', caseSensitive: false)
          .hasMatch(target) ||
      (terminal(target) && RegExp(r'[\r\n]').hasMatch(text));

  static bool canTypeDirectly(String target, String text) =>
      !manualOnly(target, text) &&
      !terminal(target) &&
      text.isNotEmpty &&
      text.runes.length <= 64 &&
      !RegExp(r'[\r\n\t]').hasMatch(text);

  static const _channel = MethodChannel('nextalk/window');
  final _waylandClipboard = WaylandClipboard();
  bool _usingWaylandClipboard = false;
  late final _loan = ClipboardLoan(clipboard);

  /// 退出之前恢复还借着的剪贴板
  Future<void> finish() => _loan.finish();

  Future<bool> clipboard(String action, [String? text]) async {
    if (action == 'Begin') {
      _usingWaylandClipboard = wayland &&
          WaylandClipboard.supported(
              portal: PastePortal.instance.authorized,
              virtualKeyboard: swayPaste);
    }
    if (_usingWaylandClipboard) {
      return switch (action) {
        'Begin' => _waylandClipboard.begin(helper, text!),
        'Ready' => _waylandClipboard.ready(),
        'Read' => _waylandClipboard.read(),
        'End' => _waylandClipboard.end(),
        _ => throw ArgumentError(action)
      };
    }
    return await _channel
            .invokeMethod<bool>('pasteClipboard$action', text)
            .timeout(const Duration(seconds: 2)) ??
        false;
  }

  Future<Delivery> send(String target, String text, InjectionMode mode,
      bool Function() cancelled) async {
    final trace = InputTrace.current;
    final isTerminal = terminal(target);
    if (manualOnly(target, text)) {
      trace?.mark('route', 'blocked');
      return Delivery.manual;
    }
    // wlroots 下后台客户端可能无法取得剪贴板所有权。只对普通窗口
    // 的短单行文本使用虚拟键盘直输，不把正文放到进程参数里。
    final direct = mode == InjectionMode.auto &&
        virtualKeyboard &&
        !PastePortal.instance.authorized &&
        canTypeDirectly(target, text);
    if (direct || mode == InjectionMode.unicode) {
      trace?.mark('route', 'ok', route: direct ? 'wtype' : 'unicode');
      if (!direct && (wayland || !canTypeDirectly(target, text))) {
        trace?.mark('route', 'blocked');
        return Delivery.manual;
      }
      trace?.mark("send", "start");
      final process = direct
          ? await Process.start('/usr/bin/wtype', ['-'])
          : await Process.start(helper, ['unicode', target]);
      if (cancelled()) {
        await process.stdin.close();
        return Delivery.cancelled;
      }
      process.stdin.add(utf8.encode(text));
      await process.stdin.close();
      final timer = Timer.periodic(const Duration(milliseconds: 20), (_) {
        if (cancelled()) process.kill();
      });
      try {
        final delivery = switch (await process.exitCode) {
          0 => Delivery.submitted,
          2 when !direct => Delivery.manual,
          _ => Delivery.uncertain
        };
        if (delivery != Delivery.submitted) trace?.mark('send', delivery.name);
        return delivery;
      } finally {
        timer.cancel();
      }
    }

    final portal = PastePortal.instance;
    trace?.mark('route', 'ok',
        route: !wayland
            ? 'xtest'
            : portal.authorized
                ? 'portal'
                : swayPaste
                    ? 'wayland-keyboard'
                    : virtualKeyboard
                        ? 'wtype'
                        : 'none');
    if (wayland && !portal.authorized && !virtualKeyboard && !swayPaste) {
      trace?.mark("authorize", "unavailable");
      return Delivery.manual;
    }
    if (!wayland && await probe('probe') == null) {
      trace?.mark('route', 'unavailable');
      return Delivery.manual;
    }
    if (cancelled()) return Delivery.cancelled;
    trace?.mark('clipboard', 'start');
    if (!await _loan.begin(text)) {
      trace?.mark('clipboard', 'blocked');
      return Delivery.protectedClipboard;
    }
    trace?.mark('clipboard', 'ok');
    var sent = false;
    try {
      final current = await focus();
      if (current != target) {
        trace?.mark('focus', current == null ? focusProblem : 'changed');
        return Delivery.protectedClipboard;
      }
      if (!await clipboard('Ready')) {
        trace?.mark('clipboard', 'changed');
        return Delivery.protectedClipboard;
      }
      if (cancelled()) return Delivery.cancelled;
      trace?.mark('send', 'start');
      sent = true;
      if (wayland && portal.authorized) {
        await portal.paste(isTerminal);
      } else {
        final viaHelper = !wayland || swayPaste;
        final result = !viaHelper
            ? await Process.run('/usr/bin/wtype', [
                '-M',
                'ctrl',
                if (isTerminal) ...['-M', 'shift'],
                '-k',
                'v',
                if (isTerminal) ...['-m', 'shift'],
                '-m',
                'ctrl'
              ])
            : await Process.run(helper, [
                if (wayland)
                  isTerminal ? 'wayland-terminal' : 'wayland-paste'
                else
                  isTerminal ? 'terminal' : 'paste',
                target
              ]);
        // 输入工具没有发出按键，例如 X11 上用户还按着 Super
        if (viaHelper && result.exitCode == 2) {
          sent = false;
          trace?.mark('send', 'rejected');
          return Delivery.manual;
        }
        if (result.exitCode != 0) {
          trace?.mark('send', 'uncertain');
          return Delivery.uncertain;
        }
      }
      trace?.mark('send', 'ok');
      trace?.mark('read', 'start');
      // 观察真实读取请求。剪贴板管理器也可能读取，不能当作应用回执。
      for (var i = 0; i < 30; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        if (await clipboard('Read')) {
          trace?.mark('read', 'ok');
          return Delivery.submitted;
        }
      }
      trace?.mark('read', 'timeout');
      return Delivery.uncertain;
    } catch (_) {
      trace?.mark(trace.stage, 'failed', level: 'ERROR');
      rethrow;
    } finally {
      if (sent) {
        _loan.endLater();
      } else {
        trace?.mark('restore', 'start');
        final restored = await _loan.end();
        trace?.mark('restore', restored ? 'ok' : 'changed');
      }
    }
  }
}

/// 仅在确定没有发出文本时尝试下一个后端。
class TextInjectionService {
  TextInjectionService({DesktopInput? desktop})
      : desktop = desktop ?? DesktopInput();
  final DesktopInput desktop;

  /// 语音窗口隐藏后，焦点最迟应在这段时间内回到原窗口
  static const settleDelay = Duration(milliseconds: 100);

  /// 插件或新版扩展明确回复“没有焦点”后，隔多久再试
  static const retryInterval = Duration(milliseconds: 20);

  // 设置页只保留最近一次提交的通道及状态，不保存输入内容或窗口标识。
  static ({String backend, Delivery outcome, String? reason})? lastSubmission;
  Future<String?> _target = Future.value(null);
  Future<void> _remembered = Future.value();

  /// 录音开始时的 GNOME 窗口标识，为空时不核对
  Future<String> _shellTarget = Future.value('');

  /// 之前的提交都已经经过插件核对，或者不会用到插件
  Future<void> _checked = Future.value();
  int _pendingChecks = 0;

  Future<void> get targetCaptured async {
    await _remembered;
    await _shellTarget;
    await _target;
  }

  /// 记住当前的输入位置，由 [inject] 等待结果，调用方不必等
  void captureTarget({FcitxClient? fcitx, GnomeInjectClient? gnome}) {
    if (fcitx != null) {
      // 插件只有一份记录，前一段还没核对时不能覆盖。
      _remembered = _pendingChecks == 0
          ? fcitx.captureTarget()
          : _checked.then((_) => fcitx.captureTarget());
    }
    _shellTarget = gnome == null ? Future.value('') : _captureShell(fcitx, gnome);
    _target = desktop.focus();
  }

  /// 插件可用时由它核对，不必问扩展
  Future<String> _captureShell(
      FcitxClient? fcitx, GnomeInjectClient gnome) async {
    if (fcitx != null && await fcitx.isAvailable()) return '';
    unawaited(gnome.captureTarget());
    // 在让出之前取走，之后的录音会换掉它。
    return gnome.target;
  }

  /// [prepare] 隐藏语音窗口。[settle] 为 true 时 (窗口会抢焦点) 先等 [settleDelay]
  /// 再提交，不重试；否则立刻提交，只在明确没有焦点时重试，粘贴通道仍会等。
  /// 还没有结果时可以传 Future，它不能报错，也必须在有限时间内结束。
  Future<Delivery> inject({
    required String text,
    required InjectionMode mode,
    required FcitxClient fcitx,
    required GnomeInjectClient gnome,
    required bool Function() cancelled,
    required Future<void> Function() prepare,
    FutureOr<bool> settle = false,
    InputTrace? trace,
  }) {
    final event = trace ?? InputTrace();
    final done = Completer<void>();
    final earlier = _checked;
    _checked = done.future.then((_) => earlier);
    _pendingChecks++;
    void checked() {
      if (done.isCompleted) return;
      _pendingChecks--;
      done.complete();
    }

    return event.run(() async {
      event.mark('focus', 'start');
      try {
        final result =
            await _inject(text, mode, fcitx, gnome, cancelled, prepare, settle,
                event, checked);
        lastSubmission =
            (backend: event.backend, outcome: result, reason: event.failure);
        event.mark('finish', result.name);
        return result;
      } catch (_) {
        lastSubmission = (
          backend: event.backend,
          outcome: Delivery.uncertain,
          reason: event.failure
        );
        event.mark(
            event.failure?.endsWith('.failed') == true ? 'finish' : event.stage,
            'failed',
            level: 'ERROR');
        rethrow;
      } finally {
        checked();
      }
    });
  }

  Future<Delivery> _inject(
      String text,
      InjectionMode mode,
      FcitxClient fcitx,
      GnomeInjectClient gnome,
      bool Function() cancelled,
      Future<void> Function() prepare,
      FutureOr<bool> settle,
      InputTrace trace,
      void Function() checked) async {
    // 等待期间可能又开始了新的录音，先取出本段的。
    final remembered = _remembered;
    final shellTarget = _shellTarget;
    final target = await _target;
    await remembered;
    final shellToken = await shellTarget;
    final fixedWait = await settle;
    trace.mark('focus', target == null ? 'missing' : 'ok', level: 'DEBUG');
    if (target != null &&
        DesktopInput.terminal(target) &&
        RegExp(r'[\n\r\t]').hasMatch(text)) {
      trace.mark('route', 'blocked');
      return Delivery.manual;
    }
    trace.mark('route', 'start');
    final native = mode == InjectionMode.auto || mode == InjectionMode.native;
    final backend = native
        ? await decideInjectBackend(
            text: text,
            fcitxAvailable: () async {
              final available = await fcitx.isAvailable();
              // 不经插件上屏，后面的步骤再慢也不影响新的记录。
              if (!available) checked();
              return available;
            },
            gnomeAvailable: gnome.isAvailable)
        : InjectBackend.clipboard;
    if (!native) checked();
    final plugin = backend == InjectBackend.fcitx;
    final extension = backend == InjectBackend.gnome;
    // 本次走其他通道；后台补起缺失的 fcitx5，下次输入恢复插件上屏。
    if (native && !plugin) unawaited(FcitxLauncher.instance.recover());
    if (cancelled()) return Delivery.cancelled;
    if (!plugin &&
        !extension &&
        (target == null || mode == InjectionMode.native)) {
      if (target == null) {
        trace.mark('focus', desktop.focusProblem);
      } else {
        trace.mark('route', 'unavailable');
      }
      return Delivery.manual;
    }
    trace.mark('route', 'ok',
        route: plugin
            ? 'fcitx5'
            : extension
                ? 'gnome'
                : 'none');
    trace.mark('prepare', 'start');
    await prepare();
    // 重试的时刻，最后一次正好等满 settleDelay；回复及时的话，固定等待时能上屏的不会漏掉。
    var passed = 0;
    final ticks = [
      for (var at = retryInterval; at <= settleDelay; at += retryInterval)
        Future<void>.delayed(at, () => passed++)
    ];
    final settling = ticks.last;
    // 等到下一个时刻；已经等满时返回 false，不能再试。
    Future<bool> nextTry() async {
      if (passed == ticks.length) return false;
      await ticks[passed];
      return true;
    }

    // 焦点恢复之前，插件可能选中另一组仍有焦点的输入框，不会回复没有焦点。
    if (fixedWait) await settling;
    trace.mark('prepare', 'ok');
    // 仅用于粘贴通道。插件和 GNOME 扩展提交时自行核对，无障碍树可能只含
    // 后台的无头浏览器，也可能超时，不能用来否决它们。
    Future<bool> moved() async {
      if (target == null) return false;
      final current = await desktop.focus();
      trace.mark(
          'focus',
          current == target
              ? 'ok'
              : current == null
                  ? desktop.focusProblem
                  : 'changed');
      return current != target;
    }

    if (cancelled()) return Delivery.cancelled;
    if (plugin) {
      trace.mark('send', 'start', route: 'fcitx5');
      try {
        var send = fcitx.sendText;
        while (true) {
          try {
            return await send(text, isCancelled: cancelled)
                ? Delivery.submitted
                : Delivery.cancelled;
          } on FcitxError catch (e) {
            if (e != FcitxError.noFocus || !await nextTry()) rethrow;
          }
          send = fcitx.retryText;
        }
      } on FcitxError catch (e) {
        if (e == FcitxError.noFocus) {
          trace.mark('focus', 'missing');
          return Delivery.manual;
        }
        if (e == FcitxError.targetChanged) {
          trace.mark('focus', 'changed');
          return Delivery.moved;
        }
        trace.mark('send',
            e == FcitxError.connectionTimeout ? 'timeout' : 'unavailable');
        if (![
          FcitxError.connectionFailed,
          FcitxError.reconnectFailed,
          FcitxError.socketNotFound
        ].contains(e)) {
          rethrow;
        }
      } catch (_) {
        trace.mark("send", "failed", level: "ERROR");
        // 未知插件异常只复制，不再通过另一个后端自动输入。
        return Delivery.manual;
      } finally {
        checked();
      }
    }
    if (extension || (plugin && await gnome.isAvailable())) {
      // 旧扩展不核对窗口，不能提前提交。
      if (plugin || !gnome.hasFocusToken) await settling;
      if (cancelled()) return Delivery.cancelled;
      trace.mark('send', 'start', route: 'gnome');
      while (true) {
        if (await gnome.commitTextTo(text, shellToken)) {
          return Delivery.submitted;
        }
        if (!gnome.noFocus || !await nextTry()) break;
        if (cancelled()) return Delivery.cancelled;
      }
      if (gnome.focusChanged) {
        trace.mark('focus', 'changed');
        return Delivery.moved;
      }
      if (gnome.noFocus && !gnome.rejectedBeforeCommit) {
        trace.mark('focus', 'missing');
        return Delivery.manual;
      }
      trace.mark('send', gnome.uncertain ? 'uncertain' : 'rejected');
      if (gnome.uncertain) return Delivery.uncertain;
      if (!gnome.rejectedBeforeCommit || !desktop.portalReady) {
        return Delivery.manual;
      }
      // 后续仍检查模式、原窗口、取消状态和剪贴板，禁止向其他窗口补发。
    }
    if (mode == InjectionMode.native || target == null) return Delivery.manual;
    await settling;
    if (cancelled()) return Delivery.cancelled;
    if (await moved()) return Delivery.manual;
    if (cancelled()) return Delivery.cancelled;
    return desktop.send(target, text, mode, cancelled);
  }
}
