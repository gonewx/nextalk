import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../utils/diagnostic_logger.dart';

/// 会话按 Fcitx 配置、插件已安装，但本用户没有任何 fcitx5 进程时拉起它。
///
/// 安装脚本停掉 fcitx5 后若未能重启，桌面不会自动补救，应用里所有输入法
/// 都会失效。该不该启动、怎么启动都由安装包中的 restart-fcitx5.sh 决定，
/// 这里只负责限频和防止并发。
class FcitxLauncher {
  FcitxLauncher({
    Future<int> Function(String action)? script,
    DateTime Function()? now,
    this.cooldown = const Duration(minutes: 1),
  })  : _script = script ?? _bundled,
        _now = now ?? DateTime.now;

  /// 测试配置会替换为不访问桌面的实例。
  static FcitxLauncher instance = FcitxLauncher();

  /// 脚本退出码。
  static const _ready = 0;
  static const _failed = 1;
  static const _notNeeded = 3;

  final Future<int> Function(String action) _script;
  final DateTime Function() _now;
  final Duration cooldown;
  DateTime? _last;
  Future<bool>? _pending;

  /// 只判断本该运行的 fcitx5 是否缺失，不启动。
  Future<bool> recoverable() async {
    try {
      return await _script('--check') == _ready;
    } catch (_) {
      return false;
    }
  }

  /// 自动兜底：启动、上屏没有插件时调用。限频，避免 fcitx5 启动即崩时反复拉起。
  Future<bool> recover() {
    final last = _last;
    if (_pending == null &&
        last != null &&
        _now().difference(last) < cooldown) {
      return Future.value(false);
    }
    return _ensure(automatic: true);
  }

  /// 用户在设置中点击启动，不受限频约束。
  Future<bool> launch() => _ensure(automatic: false);

  Future<bool> _ensure({required bool automatic}) =>
      _pending ??= _run(automatic).whenComplete(() => _pending = null);

  Future<bool> _run(bool automatic) async {
    _last = _now();
    final log = DiagnosticLogger.instance;
    if (!automatic) log.warn('Fcitx', '用户请求启动 Fcitx5');
    int code;
    try {
      code = await _script('--ensure');
    } catch (_) {
      code = _failed;
    }
    switch (code) {
      case _ready:
        log.info('Fcitx', 'Fcitx5 插件已就绪');
      case _notNeeded:
        break;
      default:
        if (automatic) log.warn('Fcitx', '会话需要 Fcitx5 但未运行，自动启动');
        log.warn('Fcitx', '无法启动 Fcitx5');
    }
    return code == _ready;
  }

  static Future<int> _bundled(String action) => runScript(
      '${File(Platform.resolvedExecutable).parent.path}/restart-fcitx5.sh',
      action);

  /// 便携包没有脚本，也不管理输入法，按不需要处理返回。
  @visibleForTesting
  static Future<int> runScript(String path, String action,
      {Duration timeout = const Duration(seconds: 15)}) async {
    if (!await File(path).exists()) return _notNeeded;
    final process = await Process.start('/bin/bash', [path, action]);
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    return process.exitCode.timeout(timeout, onTimeout: () {
      process.kill();
      return _failed;
    });
  }
}
