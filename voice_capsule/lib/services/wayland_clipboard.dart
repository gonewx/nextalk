import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// KWin 和 Sway 不一定会把后台 XWayland 窗口的选区提供给原生 Wayland 客户端。
/// 用 wl-clipboard 在支持数据控制协议的桌面上临时提供文本。正文只经标准输入传递。
class WaylandClipboard {
  static const _copy = '/usr/bin/wl-copy';
  static const _paste = '/usr/bin/wl-paste';
  static const _mime = 'text/plain;charset=utf-8';
  static const _locale = {'LC_ALL': 'C.UTF-8'};
  static const _timeout = Duration(seconds: 2);
  static bool supported({required bool portal, required bool virtualKeyboard}) {
    final desktops =
        Platform.environment['XDG_CURRENT_DESKTOP']?.toLowerCase().split(':') ??
            [];
    return ((portal && desktops.contains('kde')) ||
            ((virtualKeyboard || portal) && desktops.contains('sway'))) &&
        File(_copy).existsSync() &&
        File(_paste).existsSync();
  }

  Process? _owner;
  bool _lost = false;
  bool _readRequested = false;
  String? _old;
  bool _active = false;

  static bool _empty(ProcessResult types) =>
      types.exitCode == 1 &&
      types.stderr.toString().trim() == 'Nothing is copied';

  // 空剪贴板、可恢复的纯文本、未知状态必须严格区分。
  Future<String?> _snapshot() async {
    final types = await _read(['--list-types']);
    if (_empty(types)) return null;
    final offered = const LineSplitter().convert(types.stdout as String);
    const allowed = {_mime, 'text/plain', 'UTF8_STRING', 'STRING', 'TEXT'};
    if (types.exitCode != 0 ||
        !offered.contains(_mime) ||
        !offered.every(allowed.contains)) {
      throw StateError('剪贴板无法无损恢复');
    }
    final data = await _read(['--no-newline', '--type', _mime]);
    if (data.exitCode != 0 || (data.stdout as String).contains('\x00')) {
      throw StateError('剪贴板读取失败');
    }
    return data.stdout as String;
  }

  Future<ProcessResult> _read(List<String> args) async {
    final proc = await Process.start(_paste, args, environment: _locale);
    try {
      final result = await Future.wait<dynamic>([
        proc.exitCode,
        proc.stdout.transform(utf8.decoder).join(),
        proc.stderr.transform(utf8.decoder).join()
      ]).timeout(_timeout);
      return ProcessResult(proc.pid, result[0], result[1], result[2]);
    } catch (_) {
      proc.kill();
      rethrow;
    }
  }

  Future<void> _send(Process proc, String text) async {
    unawaited(proc.stderr.drain<void>());
    proc.stdin.add(utf8.encode(text));
    await proc.stdin.close().timeout(_timeout);
  }

  Future<bool> begin(String helper, String text) async {
    if (_active) return false;
    _active = true;
    try {
      _old = await _snapshot();
      if (await _snapshot() != _old) throw StateError('剪贴板已变化');
      final proc = _owner = await Process.start(helper, ['wayland-offer']);
      _lost = _readRequested = false;
      final started = Completer<bool>();
      proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((event) {
        if (_owner != proc) return;
        if (event == 'ready' && !started.isCompleted) started.complete(true);
        if (event == 'read') _readRequested = true;
      }, onDone: () {
        if (_owner == proc) _lost = true;
        if (!started.isCompleted) started.complete(false);
      });
      await _send(proc, text);
      if (await started.future.timeout(_timeout) && !_lost) return true;
    } catch (_) {
      // 不能确认状态时不发送快捷键。
    }
    await end();
    return false;
  }

  Future<bool> ready() async {
    if (_owner == null || _lost) return false;
    _readRequested = false;
    return true;
  }

  Future<bool> read() async => _readRequested;

  Future<bool> end() async {
    final proc = _owner;
    _owner = null;
    try {
      if (proc != null) {
        if (_lost || !proc.kill()) return false;
        await proc.exitCode.timeout(_timeout);
        if (_old != null && _empty(await _read(['--list-types']))) {
          final restore = await Process.start(
              _copy, ['--foreground', '--type', _mime],
              environment: _locale);
          unawaited(restore.stdout.drain<void>());
          try {
            await _send(restore, _old!);
          } catch (_) {
            restore.kill();
            rethrow;
          }
        }
      }
      return true;
    } catch (_) {
      return false;
    } finally {
      _old = null;
      _active = false;
    }
  }
}
