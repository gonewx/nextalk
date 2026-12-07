import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/utils/diagnostic_logger.dart';

/// 每个测试文件在独立进程里运行；本文件对 test 下所有子目录生效。
/// 诊断日志指到临时目录，避免单元测试往用户真实的 diagnostic.log 追加内容
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  final dir = Directory.systemTemp.createTempSync('nextalk_test_data_');
  DiagnosticLogger.dataHomeOverride = dir.path;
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
