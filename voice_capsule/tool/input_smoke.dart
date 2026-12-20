// 由 scripts/test/test-input-x11.sh 在独立 Xvfb 上运行。
import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:voice_capsule/services/settings_service.dart';
import 'package:voice_capsule/services/text_injection_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.environment['NEXTALK_XVFB'] != Platform.environment['DISPLAY'] ||
      DesktopInput.wayland) {
    exit(2);
  }
  final desktop = DesktopInput();
  final target = await desktop.focus();
  if (target == null || !target.endsWith(':Nt-entry.py')) exit(3);
  final result =
      await desktop.send(target, '粘贴😀', InjectionMode.paste, () => false);
  stdout.writeln('粘贴结果 $result');
  if (result != Delivery.submitted) exit(4);
  final old = await Process.run('xclip', ['-out', '-selection', 'clipboard']);
  if (old.stdout != '原文') exit(5);
  if (!await desktop.clipboard('Begin', '临时')) exit(6);
  final other = await Process.start(
      'xclip', ['-in', '-selection', 'clipboard', '-quiet']);
  other.stdin.write('后来复制');
  await other.stdin.close();
  await other.stderr
      .transform(const SystemEncoding().decoder)
      .firstWhere((line) => line.contains('Waiting'))
      .timeout(const Duration(seconds: 2));
  await desktop.clipboard('End');
  final latest =
      await Process.run('xclip', ['-out', '-selection', 'clipboard']);
  if (latest.stdout != '后来复制') exit(7);
  exit(0);
}
