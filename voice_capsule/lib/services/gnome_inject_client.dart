import 'dart:async';

import 'package:dbus/dbus.dart';

/// GNOME Shell 扩展注入客户端 (三级注入链的第二级)
///
/// 对应扩展 `addons/gnome/nextalk@gonewx.com`：扩展在 gnome-shell 进程内
/// 导出 D-Bus 方法 `CommitText(s)→(s)`，优先通过 IBus Panel 提交，失败后
/// 回退到 `Main.inputMethod.commit()`（GNOME OSK 上屏通道）。新扩展另有
/// `GetFocusToken` 和 `CommitTextIfFocused`，由 GNOME Shell 核对窗口有没有变。
/// 用于 fcitx5 socket 不可用的
/// GNOME/ibus 环境（如 Fedora 默认会话）直接上屏识别文本。
///
/// 设计要点（对齐 spec-fix-fedora-inject-clipboard-fallback）：
/// - dest 为 `org.gnome.Shell`（扩展挂在 gnome-shell 自身连接上，无自持 bus name）
/// - `isAvailable()` 用短超时（500ms）Introspect 探测，结果缓存避免每次提交都探测
/// - `commitText()` 失败时使可用性缓存失效，下次提交重新探测
/// - 非 GNOME 桌面 / 扩展未启用：探测失败静默降级，不抛异常

/// D-Bus 常量
class GnomeInjectConstants {
  GnomeInjectConstants._();

  static const String busName = 'org.gnome.Shell';
  static const String objectPath = '/com/gonewx/nextalk/Inject';
  static const String interfaceName = 'com.gonewx.nextalk.Inject';
}

/// GNOME 注入 D-Bus 交互抽象层
///
/// 抽出接口是为了在单测中注入 fake，不依赖真实 session bus
/// （对齐 portal_hotkey_service 的 GlobalShortcutsBackend 注入模式）。
abstract class GnomeInjectBackend {
  /// 探测扩展 D-Bus 接口是否已导出（短超时）。
  ///
  /// gnome-shell 对未知路径的 Introspect 会返回空节点而非报错，
  /// 因此实现必须检查返回的接口列表中是否包含目标接口。
  /// 非 GNOME 桌面（org.gnome.Shell 名字不存在）会抛 D-Bus 错误。
  Future<bool> probe();

  /// 调用扩展 CommitText，返回扩展的结果串（'OK' 或 'ERR: ...'）。
  Future<String> commitText(String text);

  /// 扩展能否核对窗口，由 [probe] 设置；旧扩展为 false。
  bool get hasFocusToken;

  /// 当前窗口的标识，没有窗口或当前窗口是 Nextalk 自己时为空字符串。
  Future<String> focusToken();

  /// 当前窗口与 [token] 一致才提交，否则返回 'ERR: focus changed'，
  /// 没有可用窗口时返回 'ERR: no focus'；[token] 为空时不核对。
  Future<String> commitTextIfFocused(String text, String token);

  /// 释放底层连接。
  Future<void> dispose();
}

/// 基于 package:dbus 的真实实现
class DBusGnomeInjectBackend implements GnomeInjectBackend {
  DBusGnomeInjectBackend({
    DBusClient? client,
    Duration? probeTimeout,
    Duration? commitTimeout,
  })  : _client = client ?? DBusClient.session(),
        _probeTimeout = probeTimeout ?? const Duration(milliseconds: 500),
        _commitTimeout = commitTimeout ?? const Duration(seconds: 2) {
    _object = DBusRemoteObject(
      _client,
      name: GnomeInjectConstants.busName,
      path: DBusObjectPath(GnomeInjectConstants.objectPath),
    );
  }

  final DBusClient _client;

  /// 可用性探测超时——短，快速判定接口缺失（spec: ≤500ms）
  final Duration _probeTimeout;

  /// CommitText 调用超时——commit 在 shell 内同步完成，略放宽兜底
  final Duration _commitTimeout;

  late final DBusRemoteObject _object;

  @override
  bool hasFocusToken = false;

  @override
  Future<bool> probe() async {
    final node = await _object.introspect().timeout(_probeTimeout);
    final exported = node.interfaces
        .where((i) => i.name == GnomeInjectConstants.interfaceName);
    hasFocusToken = exported.any((i) => i.methods
        .map((method) => method.name)
        .toSet()
        .containsAll(const ['GetFocusToken', 'CommitTextIfFocused']));
    return exported.isNotEmpty;
  }

  Future<String> _call(
      String method, List<DBusValue> values, Duration timeout) async {
    final result = await _object
        .callMethod(
          GnomeInjectConstants.interfaceName,
          method,
          values,
          replySignature: DBusSignature('s'),
        )
        .timeout(timeout);
    return result.returnValues[0].asString();
  }

  @override
  Future<String> commitText(String text) =>
      _call('CommitText', [DBusString(text)], _commitTimeout);

  @override
  Future<String> focusToken() =>
      _call('GetFocusToken', const [], _probeTimeout);

  @override
  Future<String> commitTextIfFocused(String text, String token) => _call(
      'CommitTextIfFocused', [DBusString(text), DBusString(token)], _commitTimeout);

  @override
  Future<void> dispose() async {
    await _client.close();
  }
}

/// GNOME 注入客户端（可用性缓存 + 失败降级语义）
class GnomeInjectClient {
  bool uncertain = false;
  // 仅当扩展明确报告两个接口均在调用提交前拒绝时，才允许尝试已授权的 Portal。
  bool rejectedBeforeCommit = false;

  /// 录音开始后换了窗口，扩展明确没有提交
  bool focusChanged = false;

  /// 扩展明确没有提交，因为当前没有输入焦点，可以重试
  bool noFocus = false;

  /// 扩展能否核对窗口，由 [isAvailable] 探测；旧扩展为 false
  bool get hasFocusToken => _backend?.hasFocusToken ?? false;

  // 扩展在调用 im.commit() 之前返回的原因。异常不在其中，那时可能已经提交。
  static const _imRejected =
      r'X11/XWayland target not reachable via text-input|Main\.inputMethod is null|no active text input in focused window';
  static final _noFocusReply = RegExp(
      r'^ERR: panel\(no focused ibus input context\); im\((no focused window|'
      '$_imRejected'
      r')\)$');
  static final _rejectedReply = RegExp(
      r'^ERR: panel\((ibus panel service unavailable|focus state unknown|no focused ibus input context)\); im\(('
      '$_imRejected'
      r')\)$');

  /// [backend] 可注入 fake 用于测试；缺省时首次使用才懒加载真实 D-Bus 连接
  /// （避免在无 session bus 的环境构造即抛异常）。
  /// [negativeCacheTtl] 负结果缓存有效期，测试可传 Duration.zero 立即过期。
  GnomeInjectClient({GnomeInjectBackend? backend, Duration? negativeCacheTtl})
      : _backend = backend,
        _negativeCacheTtl = negativeCacheTtl ?? const Duration(seconds: 3);

  GnomeInjectBackend? _backend;
  bool? _availableCache;
  DateTime? _negativeCachedAt;

  /// 负结果缓存 TTL：登录自启动时应用可能早于 gnome-shell 完成扩展加载，
  /// 首探 false 若永久缓存会导致"扩展已启用却一直剪贴板"直到重启应用；
  /// 过期重探即可自愈。正结果仍长期缓存（Wayland 下禁用扩展需重登，
  /// 应用随会话重启；运行中失效由 commitText 失败路径兜底）。
  final Duration _negativeCacheTtl;
  bool _isDisposed = false;

  /// 获取（懒加载）backend；构造失败（如无 session bus）时抛异常，
  /// 由调用处 catch 后视为不可用。
  GnomeInjectBackend _obtainBackend() => _backend ??= DBusGnomeInjectBackend();

  /// 扩展是否可用（短超时探测，正结果长期缓存、负结果按 TTL 缓存）
  Future<bool> isAvailable() async {
    if (_isDisposed) return false;

    final cached = _availableCache;
    if (cached == true) return true;
    if (cached == false) {
      final at = _negativeCachedAt;
      if (at != null && DateTime.now().difference(at) < _negativeCacheTtl) {
        return false;
      }
      // 负缓存过期，重新探测
    }

    try {
      _availableCache = await _obtainBackend().probe();
    } catch (e) {
      // 非 GNOME 桌面 / 扩展未启用 / D-Bus 超时：静默降级
      // doctor --json 的标准输出必须只包含诊断结果。
      _availableCache = false;
    }
    if (_availableCache == false) {
      _negativeCachedAt = DateTime.now();
    }
    return _availableCache!;
  }

  Future<String> _target = Future.value('');

  /// 最近一次 [captureTarget] 的结果，取不到时为空字符串，从不报错。
  /// 新的录音会换掉它，前一段要提前取出，再交给 [commitTextTo]。
  Future<String> get target => _target;

  /// 记住当前窗口，提交时由扩展核对。从不抛异常，失败时提交前不核对。
  Future<void> captureTarget() => _target = _focusToken();

  Future<String> _focusToken() async {
    try {
      if (!await isAvailable()) return '';
      final backend = _obtainBackend();
      return backend.hasFocusToken ? await backend.focusToken() : '';
    } catch (_) {
      // 查不到不等于窗口变了。
      return '';
    }
  }

  /// 提交文本，返回是否成功；新扩展会核对 [captureTarget] 记住的窗口
  Future<bool> commitText(String text) async => commitTextTo(text, await target);

  /// 提交到 [token] 对应的窗口，为空时不核对
  ///
  /// 空文本不调用后端直接返回 false（由调用方收尾）；
  /// 任何失败（D-Bus 超时/异常/扩展返回 ERR）返回 false 并使可用性缓存失效，
  /// D-Bus 异常时 uncertain 为 true，调用方保留文字并等待确认。
  Future<bool> commitTextTo(String text, String token) async {
    uncertain = false;
    rejectedBeforeCommit = false;
    focusChanged = false;
    noFocus = false;
    if (_isDisposed || text.isEmpty) return false;

    try {
      final backend = _obtainBackend();
      final result = backend.hasFocusToken
          ? await backend.commitTextIfFocused(text, token)
          : await backend.commitText(text);
      if (result == 'OK') return true;
      // 扩展工作正常，不必重新探测。
      if (result == 'ERR: focus changed') {
        focusChanged = true;
        return false;
      }
      if (result == 'ERR: no focus') {
        noFocus = true;
        return false;
      }
      noFocus = _noFocusReply.hasMatch(result);
      rejectedBeforeCommit = _rejectedReply.hasMatch(result);
      // 没有焦点时可能重试，由调用方记录最后的结果。
      // ignore: avoid_print
      if (!noFocus) print('[GnomeInjectClient] ❌ CommitText 返回失败');
    } catch (e) {
      uncertain = true;
      // ignore: avoid_print
      print('[GnomeInjectClient] ❌ CommitText 调用异常: ${e.runtimeType}');
    }
    _availableCache = null; // 失败使缓存失效，下次提交重新探测
    return false;
  }

  /// 释放资源（幂等）
  Future<void> dispose() async {
    if (_isDisposed) return;
    _isDisposed = true;
    await _backend?.dispose();
    _backend = null;
  }
}
