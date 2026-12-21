import 'dart:async';
import 'dart:io';

import '../utils/diagnostic_logger.dart';
import 'fcitx_client.dart';

/// 会话按 Fcitx 配置、插件已安装，但本用户没有任何 fcitx5 进程时拉起它。
///
/// 安装脚本停掉 fcitx5 后若未能重启，桌面不会自动补救，应用里所有输入法
/// 都会失效。这里只补上"本该在却不在"的情况：已有 fcitx5（哪怕没加载插件）、
/// 会话用 ibus 等其他输入法时都不动。
class FcitxLauncher {
  FcitxLauncher({
    Map<String, String>? environment,
    bool Function(String path)? exists,
    Future<bool> Function()? running,
    Future<bool> Function()? start,
    Future<FcitxAvailability> Function()? availability,
    DateTime Function()? now,
    this.cooldown = const Duration(minutes: 1),
    this.readyTimeout = const Duration(seconds: 6),
  })  : _environment = environment ?? Platform.environment,
        _exists = exists ?? ((path) => File(path).existsSync()),
        _running = running ?? _anyFcitx,
        _start = start ?? _spawn,
        _availability = availability ?? _socketStatus,
        _now = now ?? DateTime.now;

  /// 测试配置会替换为不访问桌面的实例。
  static FcitxLauncher instance = FcitxLauncher();

  static const binary = '/usr/bin/fcitx5';
  static const addon = '/usr/share/fcitx5/addon/nextalk.conf';

  /// 与 restart-fcitx5.sh 透传的会话变量一致。
  static const sessionKeys = [
    'DISPLAY',
    'WAYLAND_DISPLAY',
    'XAUTHORITY',
    'XDG_SESSION_TYPE',
    'XDG_CURRENT_DESKTOP',
    'LANG',
    'LC_ALL',
    'LC_CTYPE',
    'LC_MESSAGES',
    'DBUS_SESSION_BUS_ADDRESS',
    'XDG_RUNTIME_DIR',
    'XDG_CONFIG_HOME',
    'XDG_DATA_HOME',
    'XDG_DATA_DIRS',
  ];

  final Map<String, String> _environment;
  final bool Function(String path) _exists;
  final Future<bool> Function() _running;
  final Future<bool> Function() _start;
  final Future<FcitxAvailability> Function() _availability;
  final DateTime Function() _now;
  final Duration cooldown;
  final Duration readyTimeout;
  DateTime? _last;
  Future<bool>? _pending;

  /// 会话环境要求 fcitx，且 fcitx5 和本插件都已安装。
  bool get expected =>
      (_environment['GTK_IM_MODULE'] == 'fcitx' ||
          _environment['QT_IM_MODULE'] == 'fcitx' ||
          _environment['XMODIFIERS'] == '@im=fcitx') &&
      _exists(binary) &&
      _exists(addon);

  /// 自动兜底：启动、上屏没有插件时调用。限频，避免 fcitx5 启动即崩时反复拉起。
  Future<bool> recover() {
    final last = _last;
    if (last != null && _now().difference(last) < cooldown) {
      return Future.value(false);
    }
    return _ensure(automatic: true);
  }

  /// 用户在设置中点击启动，不受限频约束。
  Future<bool> launch() => _ensure(automatic: false);

  Future<bool> _ensure({required bool automatic}) =>
      _pending ??= _run(automatic).whenComplete(() => _pending = null);

  Future<bool> _run(bool automatic) async {
    if (!expected) return false;
    // 残留套接字（fcitx5 崩溃或被强杀）同样需要恢复；有进程则一律不接管。
    final status = await _availability();
    if (status != FcitxAvailability.missing &&
        status != FcitxAvailability.stale) {
      return false;
    }
    if (await _running()) return false;
    _last = _now();
    final log = DiagnosticLogger.instance;
    log.warn('Fcitx', automatic ? '会话需要 Fcitx5 但未运行，自动启动' : '用户请求启动 Fcitx5');
    try {
      if (!await _start()) {
        log.warn('Fcitx', '无法启动 Fcitx5');
        return false;
      }
    } catch (_) {
      log.warn('Fcitx', '无法启动 Fcitx5');
      return false;
    }
    final deadline = _now().add(readyTimeout);
    while (_now().isBefore(deadline)) {
      if (await _availability() == FcitxAvailability.listening) {
        log.info('Fcitx', 'Fcitx5 插件已就绪');
        return true;
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    log.warn('Fcitx', 'Fcitx5 已启动但插件未就绪');
    return false;
  }

  static Future<FcitxAvailability> _socketStatus() async {
    final client = FcitxClient();
    try {
      return await client.availability();
    } finally {
      await client.dispose();
    }
  }

  /// 只看本用户的进程；无法判断时按"在运行"处理，宁可不启动。
  static Future<bool> _anyFcitx() async {
    try {
      final status = await File('/proc/self/status').readAsLines();
      final uid = status
          .firstWhere((line) => line.startsWith('Uid:'))
          .split(RegExp(r'\s+'))[1];
      final result = await Process.run('pgrep', ['-x', '-u', uid, 'fcitx5']);
      return result.exitCode != 1;
    } catch (_) {
      return true;
    }
  }

  /// 优先交给用户服务管理器，避免 fcitx5 落在应用自身的 cgroup 中随应用退出。
  static Future<bool> _spawn() async {
    final runtime = Platform.environment['XDG_RUNTIME_DIR'] ?? '';
    if (runtime.isNotEmpty && await File('$runtime/bus').exists()) {
      try {
        // 用户服务管理器未必有显示环境（sway 等），按本会话补齐。
        final env = Platform.environment;
        final result = await Process.run('systemd-run', [
          '--user',
          '--collect',
          '--quiet',
          '--property=Type=exec',
          for (final key in sessionKeys)
            if (env[key] != null && env[key]!.isNotEmpty)
              '--setenv=$key=${env[key]}',
          binary
        ]);
        if (result.exitCode == 0) return true;
      } catch (_) {}
    }
    await Process.start(binary, ['-d'], mode: ProcessStartMode.detached);
    return true;
  }
}
