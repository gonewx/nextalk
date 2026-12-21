import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 服务端消息大小限制 (来自 Story 1-1)
const int maxMessageSize = 1024 * 1024; // 1MB

enum FcitxAvailability { missing, stale, listening, unknown }

enum FcitxConnectionState {
  disconnected,
  connecting,
  connected,
  error,
}

enum FcitxError {
  noFocus,
  socketNotFound,
  connectionFailed,
  connectionTimeout,
  sendFailed,
  messageTooLarge,
  reconnectFailed,
  socketPermissionInsecure,
}

/// FcitxError 人类可读消息扩展 (用于 UI 显示)
extension FcitxErrorExtension on FcitxError {
  String get localizedMessage {
    switch (this) {
      case FcitxError.noFocus:
        return '没有输入焦点';
      case FcitxError.socketNotFound:
        return '输入法插件未运行或未加载';
      case FcitxError.connectionFailed:
        return '连接被拒绝';
      case FcitxError.connectionTimeout:
        return '连接超时';
      case FcitxError.sendFailed:
        return '发送失败';
      case FcitxError.messageTooLarge:
        return '消息过大 (超过 1MB)';
      case FcitxError.reconnectFailed:
        return '重连失败，请检查输入法状态';
      case FcitxError.socketPermissionInsecure:
        return 'Socket 权限不安全';
    }
  }
}

/// FcitxClient - SCP-002 简化版
///
/// 职责：
/// - 通过 Unix Socket 发送文本到 Fcitx5 插件
/// - 连接管理和错误处理
///
/// SCP-002 变更：
/// - 移除对 InputMethodDetector 的依赖
/// - 只支持 Fcitx5（非 Fcitx5 环境由调用方处理剪贴板 fallback）
class FcitxClient {
  Socket? _socket;
  StreamSubscription? _socketSubscription;

  /// 正在写入的连接
  Socket? _writing;
  Completer<int>? _reply;
  final _stateController = StreamController<FcitxConnectionState>.broadcast();
  FcitxConnectionState _state = FcitxConnectionState.disconnected;
  bool _inDegradedMode = false;
  bool _isDisposed = false;

  /// 剪贴板模式标志：当 Fcitx5 不可用时为 true
  /// UI 层可以通过此属性判断是否需要显示剪贴板提示
  ///
  /// 注意：此标志只反映 fcitx5 自身可用性（职责单一，不感知 GNOME 后端）。
  /// 三级注入链的组合语义（"任一直接注入后端可用即非剪贴板模式"）由
  /// hotkey_controller.dart 的 decideInjectBackend 在调用方层体现。
  bool _isClipboardMode = false;

  /// 是否处于剪贴板模式（Fcitx5 不可用）
  bool get isClipboardMode => _isClipboardMode;

  // 并发控制: 防止同时执行 connect/sendText/dispose
  Completer<void>? _connectCompleter;

  // 操作锁: 防止并发 sendText 同时触发重连，重新连接时也不打断发送
  Future<void>? _sendLock;

  // 自定义 socket 路径 (用于测试)
  final String? _customSocketPath;

  static const _connectTimeout = Duration(seconds: 5);
  final Duration _flushTimeout;
  static const _maxRetries = 3;
  final Duration _retryDelay;

  /// 创建 FcitxClient 实例
  /// [socketPath] 可选的自定义 socket 路径，用于测试；两个时长也只有测试会改
  FcitxClient({
    String? socketPath,
    Duration flushTimeout = const Duration(seconds: 5),
    Duration retryDelay = const Duration(seconds: 1),
  })  : _customSocketPath = socketPath,
        _flushTimeout = flushTimeout,
        _retryDelay = retryDelay;

  Stream<FcitxConnectionState> get stateStream => _stateController.stream;
  FcitxConnectionState get state => _state;
  bool get isInDegradedMode => _inDegradedMode;

  /// 获取 Socket 路径
  /// SCP-002: 简化为只支持 Fcitx5
  String get _socketPath {
    final customPath = _customSocketPath;
    if (customPath != null) return customPath;

    final runtimeDir = Platform.environment['XDG_RUNTIME_DIR'];
    if (runtimeDir != null && runtimeDir.isNotEmpty) {
      return '$runtimeDir/nextalk-fcitx5.sock';
    }
    return '/tmp/nextalk-fcitx5.sock';
  }

  /// 只查监听状态。插件串行处理客户端，额外建立探测连接会占用队列。
  Future<FcitxAvailability> availability() async {
    if (_isDisposed) return FcitxAvailability.missing;
    final path = _socketPath;
    final stat = await FileStat.stat(path);
    if (stat.type == FileSystemEntityType.notFound) {
      return FcitxAvailability.missing;
    }
    if ((stat.mode & 0xf000) != 0xc000) return FcitxAvailability.stale;
    if (_socket != null) return FcitxAvailability.listening;
    try {
      final entries =
          await File('/proc/net/unix').readAsLines(encoding: latin1);
      final suffix = ' ${latin1.decode(utf8.encode(path))}';
      for (final line in entries) {
        if (!line.endsWith(suffix)) continue;
        final fields = line.split(RegExp(r'\s+'));
        if (fields.length >= 8 &&
            fields[3] == '00010000' &&
            fields[4] == '0001' &&
            fields[5] == '01') {
          return FcitxAvailability.listening;
        }
      }
      return FcitxAvailability.stale;
    } on FileSystemException {
      // 受限环境无法读取 procfs，交给实际连接判断。
      return FcitxAvailability.unknown;
    }
  }

  Future<bool> isAvailable() async {
    final status = await availability();
    return status == FcitxAvailability.listening ||
        status == FcitxAvailability.unknown;
  }

  /// 检查并更新剪贴板模式状态
  /// 在应用启动时调用，确定是否需要使用剪贴板 fallback
  Future<void> checkClipboardMode() async {
    _isClipboardMode = !(await isAvailable());
  }

  /// 验证 Socket 文件权限是否安全 (0600)
  Future<bool> verifySocketPermissions() async {
    try {
      final stat = await FileStat.stat(_socketPath);
      // 检查权限为 0600 (所有者读写，其他无权限)
      // stat.mode 包含文件类型位，需要 & 0777 提取权限位
      final permissions = stat.mode & 0x1FF; // 0777 octal = 0x1FF
      return permissions == 0x180; // 0600 octal = 0x180
    } catch (e) {
      return false;
    }
  }

  /// 建立连接，已经连上时什么也不做
  Future<void> connect() async {
    if (_isDisposed) throw StateError('FcitxClient has been disposed');
    if (_socket != null) return;

    // 如果已有连接正在进行，等待它完成
    if (_connectCompleter != null && !_connectCompleter!.isCompleted) {
      await _connectCompleter!.future;
      return;
    }

    final connecting = _connectCompleter = Completer<void>();
    // 没有别人在等时，失败只由本次调用报告
    connecting.future.ignore();
    _setState(FcitxConnectionState.connecting);

    try {
      // [FIX-M1] 权限验证是可选功能，调用方可通过 verifySocketPermissions() 手动检查
      // 不在 connect() 中自动验证，避免无意义的调用

      final opening = Socket.connect(
        InternetAddress(_socketPath, type: InternetAddressType.unix),
        0,
      );
      final socket = await opening.timeout(_connectTimeout, onTimeout: () {
        // 超时之后才连上的没有人用，留着会占住插件
        opening.then((late) => late.destroy(), onError: (_) {});
        throw TimeoutException(null);
      });
      if (_isDisposed) {
        socket.destroy();
        throw FcitxError.connectionFailed;
      }
      _socket = socket;

      // 监听 socket 断开事件 (连接断开检测)
      _socketSubscription = socket.listen(
        (data) {
          final reply = _reply;
          if (identical(_writing, socket) &&
              reply != null &&
              !reply.isCompleted) {
            reply.complete(data.length == 1 ? data.single : 0);
          }
        },
        onDone: () => _handleSocketClosed(socket),
        onError: (e) => _handleSocketClosed(socket),
        cancelOnError: true,
      );

      _inDegradedMode = false;
      _setState(FcitxConnectionState.connected);
      connecting.complete();
    } on TimeoutException {
      _setState(FcitxConnectionState.error);
      _connectCompleter = null; // 重置 Completer，允许下次重试
      connecting.completeError(FcitxError.connectionTimeout);
      throw FcitxError.connectionTimeout;
    } catch (e) {
      _setState(FcitxConnectionState.error);
      _connectCompleter = null; // 重置 Completer，允许下次重试
      connecting
          .completeError(e is FcitxError ? e : FcitxError.connectionFailed);
      if (e is FcitxError) {
        rethrow;
      }
      throw FcitxError.connectionFailed;
    }
  }

  void _failPending(Socket? socket) {
    final reply = _reply;
    if (identical(_writing, socket) && reply != null && !reply.isCompleted) {
      reply.complete(0);
    }
  }

  // [FIX-M4] 提取清理逻辑到单独方法，支持同步回调和异步 dispose
  /// 已经换成别的连接时，旧连接的关闭不影响它
  void _handleSocketClosed(Socket socket) {
    if (_isDisposed || !identical(_socket, socket)) return;
    _failPending(socket);
    _socket = null;
    // 在回调上下文中不 await，但订阅会被后续 dispose 清理
    _socketSubscription?.cancel();
    _socketSubscription = null;
    // 正在写的连接由 sendText 根据结果断开
    if (!identical(_writing, socket)) socket.destroy();
    _setState(FcitxConnectionState.disconnected);
  }

  /// 断开现有连接再重新连接 (托盘操作)，旧连接没有反应时也能恢复
  ///
  /// 插件一次只服务一个连接，必须先断开旧的；正在发送时等它写完。
  Future<void> reconnect() => _exclusive(() async {
        resetDegradedMode();
        final old = _socket;
        if (old != null) _handleSocketClosed(old);
        await connect();
      });

  /// [FIX-H1] 发送和重新连接串行执行
  Future<T> _exclusive<T>(Future<T> Function() action) async {
    if (_isDisposed) throw StateError('FcitxClient has been disposed');
    while (_sendLock != null) {
      await _sendLock;
    }

    final completer = Completer<void>();
    _sendLock = completer.future;
    try {
      return await action();
    } finally {
      _sendLock = null;
      completer.complete();
    }
  }

  /// 发送文本。连接可能要十几秒，[isCancelled] 在写入之前一刻再问一次，
  /// 已取消就不写，返回 false；开始写入之后不再询问
  Future<bool> sendText(String text,
          {bool Function()? isCancelled,
          Future<bool> Function()? focusChanged}) =>
      _exclusive(() async {
        bool cancelled() => isCancelled?.call() ?? false;
        if (_state != FcitxConnectionState.connected &&
            !await _reconnectWithRetry(cancelled)) {
          return false;
        }

        // 重连可能耗时数秒，写入前重新核对录音时的目标。
        if (focusChanged != null && await focusChanged()) {
          throw FcitxError.noFocus;
        }
        // 从这里到写入不能有 await
        if (cancelled()) return false;
        // [FIX-H2] 在使用前检查 socket 是否有效，避免竞态条件下的空指针
        final socket = _socket;
        if (socket == null) {
          throw FcitxError.sendFailed;
        }

        final message = _encodeMessage(text);
        _writing = socket;
        final reply = _reply = Completer<int>();
        try {
          socket.add(message);
          await socket.flush().timeout(_flushTimeout);
          final ack = await reply.future.timeout(_flushTimeout);
          if (ack == 2) throw FcitxError.noFocus;
          // 兼容旧插件的排队确认。未知回复、断线或超时都不能自动重发。
          if (ack != 1 && ack != 3) throw FcitxError.sendFailed;
          // 写的时候对方已经关闭，这个连接不会再用
          if (!identical(_socket, socket)) socket.destroy();
          return true;
        } catch (e) {
          if (e == FcitxError.noFocus) rethrow;
          // 丢掉还没写出去的部分，否则可能在用户重试之后又送达
          socket.destroy();
          _handleSocketClosed(socket);
          throw FcitxError.sendFailed;
        } finally {
          _writing = null;
          _reply = null;
        }
      });

  Uint8List _encodeMessage(String text) {
    final textBytes = utf8.encode(text);
    if (textBytes.length > maxMessageSize) {
      throw FcitxError.messageTooLarge;
    }

    final buffer = ByteData(4 + textBytes.length);
    buffer.setUint32(0, textBytes.length, Endian.little);

    final result = Uint8List(4 + textBytes.length);
    result.setRange(0, 4, buffer.buffer.asUint8List());
    result.setRange(4, 4 + textBytes.length, textBytes);
    return result;
  }

  /// 返回 false 表示已取消，不再重试
  Future<bool> _reconnectWithRetry(bool Function() cancelled) async {
    if (cancelled()) return false;
    // 只在写入前恢复。插件重启后下一次提交可自动重连，不重发上次的内容。
    if (_inDegradedMode) {
      if (!await isAvailable()) throw FcitxError.reconnectFailed;
      if (cancelled()) return false;
      resetDegradedMode();
    }

    for (var i = 0; i < _maxRetries; i++) {
      try {
        await connect();
        return true;
      } catch (e) {
        if (cancelled()) return false;
        if (i < _maxRetries - 1) {
          await Future.delayed(_retryDelay);
          if (cancelled()) return false;
        }
      }
    }
    _inDegradedMode = true;
    throw FcitxError.reconnectFailed;
  }

  /// 重置降级模式，允许下次 sendText 时重新尝试连接
  void resetDegradedMode() {
    _inDegradedMode = false;
  }

  void _setState(FcitxConnectionState newState) {
    if (_isDisposed) return; // 防止向已关闭的 controller 发送事件
    _state = newState;
    _stateController.add(newState);
  }

  Future<void> dispose() async {
    if (_isDisposed) return; // 幂等性: 多次调用不报错
    _isDisposed = true;
    _failPending(_socket);

    // 先更新状态 (在关闭 controller 之前)
    _state = FcitxConnectionState.disconnected;

    // 取消 socket 监听
    await _socketSubscription?.cancel();
    _socketSubscription = null;

    // 关闭 socket
    await _socket?.close();
    _socket = null;

    // 最后关闭 controller
    await _stateController.close();
  }
}
