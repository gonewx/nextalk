import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter/foundation.dart';

import 'gnome_inject_client.dart';
import 'text_injection_service.dart';

/// Esc 取消键服务
///
/// 胶囊窗口不接受焦点 (gtk_window_set_accept_focus FALSE)，键盘事件始终
/// 发往用户正在输入的应用，Flutter 侧收不到 Esc。因此取消键由"看得到
/// 全局按键"的一方代为捕获，仅在录音期间生效，不影响 Esc 的日常用途：
///
/// - Fcitx5 插件: 录音期间本服务写入标记文件 `$XDG_RUNTIME_DIR/nextalk-recording`
///   (内容为本进程 PID)。插件在 Esc 按下时检查该文件且 PID 存活，才吞掉
///   这次 Esc 并向单实例 socket 发送 `cancel` 命令。应用崩溃残留的文件因
///   PID 已死而失效，不会永久吃掉 Esc。
/// - GNOME Shell 扩展 (无 fcitx5 的 GNOME/ibus 会话): 通过 D-Bus 调用
///   `GrabCancelKey(true)` 让扩展临时抢占 Esc 加速键，按下时发出
///   `CancelRequested` 信号，由本服务转发给 [onCancelRequested]。
///
/// 所有操作失败都静默降级：取消键只是便利功能，绝不能影响录音主流程。
class CancelKeyService {
  CancelKeyService._();
  static final CancelKeyService instance = CancelKeyService._();

  /// 测试专用的标记文件路径覆盖点 (避免碰到用户正在运行的实例)
  @visibleForTesting
  static String? markerPathOverride;

  /// 测试专用：禁用 GNOME D-Bus 路径
  @visibleForTesting
  static bool gnomeEnabled = true;

  /// 测试专用：GNOME 路径连接的总线
  @visibleForTesting
  static DBusClient Function() connectGnome = DBusClient.session;

  /// 等待扩展回复的时间，测试可以改短或改长
  @visibleForTesting
  static Duration gnomeReplyTimeout = const Duration(milliseconds: 500);

  /// 测试专用：已经发起的抢占和归还都有了结果 (包括超时)
  @visibleForTesting
  Future<void> get gnomeSettled async => _gnome?._chain;

  /// GNOME 扩展报告 Esc 被按下时的回调 (由 main.dart 注入)
  void Function()? onCancelRequested;

  bool _armed = false;
  _GnomeCancelKeyGrab? _gnome;

  /// 当前是否处于捕获状态
  bool get isArmed => _armed;

  /// 标记文件路径 (与 Fcitx5 插件 nextalk.cpp 中的路径保持一致)
  static String get markerPath {
    final override = markerPathOverride;
    if (override != null) return override;
    final runtimeDir = Platform.environment['XDG_RUNTIME_DIR'];
    if (runtimeDir != null && runtimeDir.isNotEmpty) {
      return '$runtimeDir/nextalk-recording';
    }
    return '/tmp/nextalk-recording';
  }

  Process? _grab;
  int _generation = 0;

  Future<void> _grabEscape(int generation) async {
    try {
      final child = await Process.start(DesktopInput.helper, ['escape']);
      if (generation != _generation) {
        await child.stdin.close();
        return;
      }
      _grab = child;
      final code = await child.exitCode;
      if (identical(child, _grab)) _grab = null;
      if (generation == _generation && code == 0) _onGnomeCancel();
    } catch (_) {
      // 已被桌面抢占时，继续依赖原有取消路径。
    }
  }

  /// 开始捕获 Esc (进入录音状态时调用)
  void arm() {
    if (_armed) return;
    _armed = true;
    if (!DesktopInput.wayland && DesktopInput.installed) {
      unawaited(_grabEscape(++_generation));
    }

    // 同步写入：录音一开始用户就可能按 Esc，不能让写文件落后于按键
    try {
      File(markerPath).writeAsStringSync('$pid\n', flush: true);
    } catch (e) {
      _log('写入录音标记失败: $e');
    }

    if (gnomeEnabled) {
      unawaited((_gnome ??= _GnomeCancelKeyGrab(_onGnomeCancel)).setGrab(true));
    }
  }

  /// 停止捕获 Esc (离开录音状态时调用，幂等)
  void disarm() {
    if (!_armed) return;
    _armed = false;
    _generation++;
    _grab?.kill();
    _grab = null;
    _deleteMarker();
    unawaited(_gnome?.setGrab(false));
  }

  /// 清理上次异常退出的残留 (启动时调用)：删除标记文件，
  /// 归还 GNOME 扩展还抢着的 Esc，否则它最长 10 分钟后才自己放开
  void cleanupStale() {
    _deleteMarker();
    if (gnomeEnabled) {
      unawaited(
          (_gnome ??= _GnomeCancelKeyGrab(_onGnomeCancel)).releaseStale());
    }
  }

  /// 释放资源
  Future<void> dispose() async {
    disarm();
    await _gnome?.dispose();
    _gnome = null;
    onCancelRequested = null;
  }

  void _onGnomeCancel() {
    if (_armed) onCancelRequested?.call();
  }

  void _deleteMarker() {
    try {
      final file = File(markerPath);
      if (file.existsSync()) file.deleteSync();
    } catch (e) {
      _log('删除录音标记失败: $e');
      // 本进程还活着，留着 PID 插件会一直吞掉 Esc；没有 PID 的标记无效
      try {
        File(markerPath).writeAsStringSync('');
      } catch (_) {}
    }
  }

  static void _log(String message) {
    // ignore: avoid_print
    print('[CancelKeyService] $message');
  }
}

/// GNOME Shell 扩展的 Esc 抢占通道
class _GnomeCancelKeyGrab {
  _GnomeCancelKeyGrab(this._onCancel);

  final void Function() _onCancel;

  /// 失败后的冷却期：非 GNOME 桌面或旧版扩展每次调用都会失败，
  /// 冷却期内不再尝试，避免每次录音都做一次无用的 D-Bus 往返
  static const Duration _retryCooldown = Duration(seconds: 60);

  DBusClient? _client;
  DBusRemoteObject? _object;
  StreamSubscription<DBusSignal>? _signalSub;
  DateTime? _failedAt;

  /// 已经请求抢占，还没有请求归还。不管抢占有没有回复都算：
  /// 扩展可能在超时之后才处理它
  bool _grabSent = false;

  /// 串行化 grab/ungrab，避免快速开始/取消时乱序到达扩展
  Future<void> _chain = Future<void>.value();

  Future<void> setGrab(bool grab) {
    return _chain = _chain.then((_) => _setGrab(grab)).catchError((_) {});
  }

  /// 归还以前的进程留下的抢占。不是 GNOME，或扩展还没加载时失败，不影响之后的抢占
  Future<void> releaseStale() {
    return _chain = _chain.then((_) async {
      await _ensureObject()
          .callMethod(
            GnomeInjectConstants.interfaceName,
            'GrabCancelKey',
            [const DBusBoolean(false)],
            replySignature: DBusSignature('b'),
            noAutoStart: true,
          )
          .timeout(CancelKeyService.gnomeReplyTimeout);
    }).catchError((_) {});
  }

  Future<void> _setGrab(bool grab) async {
    final failedAt = _failedAt;
    final coolingDown = failedAt != null &&
        DateTime.now().difference(failedAt) < _retryCooldown;
    // 冷却只用来省掉抢占，抢占过就一定要归还
    if (grab ? coolingDown : !_grabSent) return;

    Future<void>? reply;
    try {
      final object = _ensureObject();
      if (grab) _ensureSignal(object);
      _grabSent = grab;
      // 同一个连接上先后发出的请求按顺序到达，不用等抢占的回复
      reply = object.callMethod(
        GnomeInjectConstants.interfaceName,
        'GrabCancelKey',
        [DBusBoolean(grab)],
        replySignature: DBusSignature('b'),
      );
      await reply.timeout(CancelKeyService.gnomeReplyTimeout);
      _failedAt = null;
    } on TimeoutException {
      final failedAt = _failedAt = DateTime.now();
      // 迟到的回复说明 Shell 恢复了，不用等冷却期过完
      reply?.then((_) {
        if (identical(_failedAt, failedAt)) _failedAt = null;
      }, onError: (_) {}).ignore();
    } catch (e) {
      // 非 GNOME 桌面 / 扩展未安装或为旧版：静默降级
      _failedAt = DateTime.now();
    }
  }

  DBusRemoteObject _ensureObject() {
    return _object ??= DBusRemoteObject(
      _client ??= CancelKeyService.connectGnome(),
      name: GnomeInjectConstants.busName,
      path: DBusObjectPath(GnomeInjectConstants.objectPath),
    );
  }

  void _ensureSignal(DBusRemoteObject object) {
    _signalSub ??= DBusRemoteObjectSignalStream(
      object: object,
      interface: GnomeInjectConstants.interfaceName,
      name: 'CancelRequested',
    ).listen((_) => _onCancel(), onError: (_) {});
  }

  Future<void> dispose() async {
    // 等挂起的 ungrab 发出去再断开连接，否则扩展会一直抢着 Esc
    await _chain;
    await _signalSub?.cancel();
    _signalSub = null;
    await _client?.close();
    _client = null;
    _object = null;
  }
}
