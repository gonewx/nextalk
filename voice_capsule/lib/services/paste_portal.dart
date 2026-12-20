import 'dart:async';

import 'package:dbus/dbus.dart';

import '../utils/input_trace.dart';

/// 仅由设置页发起授权。只申请键盘，不捕获屏幕，不持久化授权。
class PastePortal {
  PastePortal({DBusClient Function()? connect})
      : _connect = connect ?? DBusClient.session;
  final DBusClient Function() _connect;
  static final instance = PastePortal();
  static const _name = 'org.freedesktop.portal.Desktop';
  static const _interface = 'org.freedesktop.portal.RemoteDesktop';
  static const _timeout = Duration(seconds: 2);
  DBusClient? _client;
  DBusObjectPath? _session;
  StreamSubscription<DBusSignal>? _closed;

  bool get authorized => _session != null;
  DBusRemoteObject _desktop(DBusClient client) => DBusRemoteObject(client,
      name: _name, path: DBusObjectPath('/org/freedesktop/portal/desktop'));

  Future<bool> available() async {
    final client = _connect();
    try {
      final value = await _desktop(client)
          .getProperty(_interface, 'AvailableDeviceTypes')
          .timeout(_timeout);
      return value.asUint32() & 1 != 0;
    } catch (_) {
      return false;
    } finally {
      await client.close();
    }
  }

  Future<Map<String, DBusValue>> _request(DBusClient client, String method,
      List<DBusValue> args, Map<String, DBusValue> options) async {
    final token = 'nextalk${DateTime.now().microsecondsSinceEpoch}';
    final response = Completer<DBusSignal>();
    final subscription = DBusSignalStream(client,
            sender: _name,
            interface: 'org.freedesktop.portal.Request',
            name: 'Response',
            signature: DBusSignature('ua{sv}'))
        .listen((signal) {
      if (signal.path.value.endsWith('/$token') && !response.isCompleted) {
        response.complete(signal);
      }
    });
    try {
      final reply = await _desktop(client)
          .callMethod(
              _interface,
              method,
              [
                ...args,
                DBusDict.stringVariant(
                    {...options, 'handle_token': DBusString(token)})
              ],
              replySignature: DBusSignature('o'))
          .timeout(_timeout);
      final signal = await response.future.timeout(const Duration(minutes: 2));
      if (signal.path != reply.returnValues.single.asObjectPath() ||
          signal.values.first.asUint32() != 0) {
        throw StateError('未获得键盘授权');
      }
      return signal.values.last.asStringVariantDict();
    } finally {
      await subscription.cancel();
    }
  }

  Future<bool> authorize() async {
    await close();
    final trace = InputTrace()..mark('authorize', 'start', route: 'portal');
    final client = _client = _connect();
    try {
      final created = await _request(client, 'CreateSession', [], {
        'session_handle_token':
            DBusString('nt${DateTime.now().microsecondsSinceEpoch}')
      });
      final handle = created['session_handle']!;
      final path =
          handle is DBusObjectPath ? handle : DBusObjectPath(handle.asString());
      await _request(
          client, 'SelectDevices', [path], {'types': const DBusUint32(1)});
      final grant =
          await _request(client, 'Start', [path, const DBusString('')], {});
      if (grant['devices']!.asUint32() & 1 == 0 || client != _client) {
        throw StateError('键盘不可用');
      }
      _session = path;
      _closed = DBusSignalStream(client,
              sender: _name,
              path: path,
              interface: 'org.freedesktop.portal.Session',
              name: 'Closed')
          .listen((_) {
        if (_client == client) unawaited(close());
      });
      trace.mark('authorize', 'ok', level: 'INFO');
      return true;
    } catch (e) {
      trace.mark(
          'authorize',
          e is TimeoutException
              ? 'timeout'
              : e is StateError
                  ? 'rejected'
                  : 'failed');
      if (_client == client) await close();
      return false;
    }
  }

  Future<void> paste(bool terminal) async {
    final session = _session!;
    final desktop = _desktop(_client!);
    Future<void> key(int sym, int state) async {
      await desktop
          .callMethod(
              _interface,
              'NotifyKeyboardKeysym',
              [
                session,
                DBusDict.stringVariant({}),
                DBusInt32(sym),
                DBusUint32(state)
              ],
              replySignature: DBusSignature(''))
          .timeout(_timeout);
    }

    final held = <int>[];
    var failed = false;
    try {
      // Control_L、Shift_L、v。释放失败也要继续释放其他修饰键。
      for (final sym in [0xffe3, if (terminal) 0xffe1, 0x76]) {
        held.add(sym);
        await key(sym, 1);
      }
    } catch (_) {
      failed = true;
    } finally {
      for (final sym in held.reversed) {
        try {
          await key(sym, 0);
        } catch (_) {
          failed = true;
        }
      }
    }
    if (failed) {
      await close();
      throw StateError('粘贴结果未知');
    }
  }

  Future<void> close() async {
    final client = _client;
    final closed = _closed;
    _session = null;
    _client = null;
    _closed = null;
    await closed?.cancel();
    await client?.close();
  }
}
