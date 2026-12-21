import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/audio_device_service.dart';
import 'package:voice_capsule/services/fcitx_client.dart';
import 'package:voice_capsule/services/fcitx_launcher.dart';
import 'package:voice_capsule/utils/diagnostic_logger.dart';
import 'package:voice_capsule/ui/settings/settings_window.dart';

/// 每个测试文件在独立进程里运行；本文件对 test 下所有子目录生效。
/// 诊断日志指到临时目录，避免单元测试往用户真实的 diagnostic.log 追加内容；
/// 打开设置的用例会枚举录音设备，不能去问用户的音频服务
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  final dir = Directory.systemTemp.createTempSync('nextalk_test_data_');
  DiagnosticLogger.dataHomeOverride = dir.path;
  // 组件测试不访问用户的输入法或桌面总线。
  SettingsWindow.probeInput = () async => {'fcitxStatus': 'listening'};
  FcitxLauncher.instance = FcitxLauncher(
      environment: const {},
      running: () async => true,
      start: () async => false,
      availability: () async => FcitxAvailability.listening);
  AudioDeviceService.instance
    ..enumeratePulse = (() async => [])
    ..enumeratePortAudio = () async => [];
  Directory('${dir.path}/nextalk/logs').createSync(recursive: true);
  // 用例在 testMain 返回之后才运行，清理必须挂在 tearDownAll 上
  tearDownAll(() {
    DiagnosticLogger.dataHomeOverride = null;
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });
  await testMain();
}

/// `flutter test` 的目录参数会把本文件也当作测试文件加载，没有 main 会加载失败
void main() {}
