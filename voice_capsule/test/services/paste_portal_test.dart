import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/paste_portal.dart';

class _Portal extends DBusObject {
  _Portal() : super(DBusObjectPath('/org/freedesktop/portal/desktop'));
  int granted = 1;
  int? requested;
  bool failKey = false;
  final keys = <int>[];

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    if (call.name == 'NotifyKeyboardKeysym') {
      final sym = call.values[2].asInt32();
      final pressed = call.values[3].asUint32() == 1;
      keys.add(pressed ? sym : -sym);
      if (pressed && sym == 118 && failKey) {
        return DBusMethodErrorResponse.failed('test');
      }
      return DBusMethodSuccessResponse();
    }
    final options = call.values.last.asStringVariantDict();
    if (call.name == 'SelectDevices') {
      requested = options['types']!.asUint32();
    }
    final token = options['handle_token']!.asString();
    final request = DBusObjectPath('/request/$token');
    // 故意先发 Response 再回方法，验证快速回复不会丢失。
    await client!.emitSignal(
        path: request,
        interface: 'org.freedesktop.portal.Request',
        name: 'Response',
        values: [
          const DBusUint32(0),
          DBusDict.stringVariant({
            'session_handle': const DBusString('/session/test'),
            'devices': DBusUint32(granted)
          })
        ]);
    return DBusMethodSuccessResponse([request]);
  }
}

void main() {
  late PastePortal paste;
  late _Portal portal;
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('nt-portal');
    final server = DBusServer();
    final address = await server.listenAddress(DBusAddress.unix(dir: dir));
    final owner = DBusClient(address);
    portal = _Portal();
    await owner.registerObject(portal);
    await owner.requestName('org.freedesktop.portal.Desktop');
    paste = PastePortal(connect: () => DBusClient(address));
    addTearDown(() async {
      await paste.close();
      await owner.close();
      await server.close();
      await dir.delete(recursive: true);
    });
  });

  test('只申请键盘，终端多按 Shift，按反序释放', () async {
    expect(await paste.authorize(), isTrue);
    expect(portal.requested, 1);
    await paste.paste(false);
    await paste.paste(true);
    expect(portal.keys,
        [65507, 118, -118, -65507, 65507, 65505, 118, -118, -65505, -65507]);
  });
  test('键盘权限被拒绝时关闭会话', () async {
    portal.granted = 0;
    expect(await paste.authorize(), isFalse);
    expect(paste.authorized, isFalse);
    expect(portal.keys, isEmpty);
  });
  test('按键中途失败仍归还修饰键并断开', () async {
    portal.failKey = true;
    expect(await paste.authorize(), isTrue);
    await expectLater(paste.paste(true), throwsStateError);
    expect(portal.keys, [65507, 65505, 118, -118, -65505, -65507]);
    expect(paste.authorized, isFalse);
  });
}
