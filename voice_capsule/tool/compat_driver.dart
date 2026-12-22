// 只在隔离构建中编译。通过匿名管道发送请求，绝不打开全局测试接口。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:voice_capsule/utils/input_trace.dart';
import 'package:voice_capsule/utils/diagnostic_logger.dart';
import 'package:voice_capsule/services/fcitx_client.dart';
import 'package:voice_capsule/services/gnome_inject_client.dart';
import 'package:voice_capsule/services/paste_portal.dart';
import 'package:voice_capsule/services/settings_service.dart';
import 'package:voice_capsule/services/text_injection_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final root = env['XDG_RUNTIME_DIR'];
  if (root == null ||
      root != env['HOME'] ||
      !File('$root/isolated').existsSync() ||
      File('$root/isolated').readAsStringSync() != env['DISPLAY'] ||
      env['DBUS_SESSION_BUS_ADDRESS'] == null) {
    exit(2);
  }
  await DiagnosticLogger.instance.initialize();
  final desktop = DesktopInput();
  final service = TextInjectionService(desktop: desktop);
  final fcitx = FcitxClient();
  final gnome = GnomeInjectClient();
  void reply(Map<String, dynamic> msg) =>
      stdout.writeln('NT ${jsonEncode(msg)}');
  reply({'ready': true});
  await for (final line
      in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    InputTrace? trace;
    try {
      final req = jsonDecode(line) as Map<String, dynamic>;
      if (req['op'] == 'capture') {
        service.captureTarget(fcitx: fcitx, gnome: gnome);
        // 与焦点切换测试同步，不能在快照完成前通知控制端。
        await service.targetCaptured;
        reply({'captured': true});
        continue;
      }
      if (req['op'] == 'clipboard') {
        reply({'ok': await desktop.clipboard(req['action'], req['text'])});
        continue;
      }
      if (req['op'] == 'authorize') {
        reply({'ok': await PastePortal.instance.authorize()});
        continue;
      }
      final mode = InjectionMode.values.byName(req['mode']);
      trace = InputTrace(steps: []);
      if (req['captured'] != true) {
        service.captureTarget(fcitx: fcitx, gnome: gnome);
      }
      final watch = Stopwatch()..start();
      final result = await service.inject(
          trace: trace,
          text: req['text'],
          mode: mode,
          fcitx: fcitx,
          gnome: gnome,
          cancelled: () => req['cancel'] == true,
          prepare: () async {});
      reply({
        'outcome': result.name,
        'backend': trace.backend,
        'trace_id': trace.id,
        'steps': trace.steps,
        if (trace.failure != null) 'diagnostic': trace.failure,
        'ms': watch.elapsedMicroseconds / 1000
      });
    } catch (e) {
      reply({
        'error': e.runtimeType.toString(),
        if (trace != null) ...{
          'trace_id': trace.id,
          'steps': trace.steps,
          'backend': trace.backend
        }
      });
    }
  }
  await fcitx.dispose();
  await gnome.dispose();
  await PastePortal.instance.close();
  exit(0);
}
