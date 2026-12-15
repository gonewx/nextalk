import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/services/settings_service.dart';

/// settings.yaml 写错时记下出错位置，改好后重新读取即清除
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final settings = SettingsService.instance;
  late Directory dir;
  late File file;

  /// 配置文件换到临时目录，不碰用户的配置
  Future<T> redirected<T>(Future<T> Function() body) => IOOverrides.runZoned(
      body,
      createFile: (path) => Zone.root.run(() => File(
          path == SettingsConstants.settingsFilePath ? file.path : path)),
      createDirectory: (path) => Zone.root.run(() => Directory(
          path == SettingsConstants.configDir ? dir.path : path)));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('nextalk_config_error_');
    file = File('${dir.path}/settings.yaml');
    settings.resetForTest();
  });

  tearDown(() async {
    settings.resetForTest();
    await dir.delete(recursive: true);
  });

  const broken = 'model:\n'
      '  engine: zipformer\n'
      'text:\n'
      '  replacements:\n'
      '    "自杀": "治沙“\n';

  test('引号没闭合时记下行号，不带文件内容', () async {
    file.writeAsStringSync(broken);
    await redirected(() => settings.initialize(isInstalled: (_) => true));

    final error = settings.configParseError.value;
    expect(error, isNotNull);
    expect(error!.line, 5);
    expect(error.message, isNot(contains('治沙')));
    // 不覆盖用户写错的文件
    expect(file.readAsStringSync(), broken);
  });

  test('改好后重新读取，错误清除，替换词典生效', () async {
    file.writeAsStringSync(broken);
    await redirected(() => settings.initialize(isInstalled: (_) => true));
    expect(settings.configParseError.value, isNotNull);

    file.writeAsStringSync(broken.replaceFirst('“', '"'));
    await redirected(settings.reload);

    expect(settings.configParseError.value, isNull);
    expect(settings.textPostProcessor.replacements, {'自杀': '治沙'});
  });

  test('读取出错但不是格式问题时，没有行号也不崩溃', () async {
    file.writeAsBytesSync([0xff, 0xfe, 0x00]);
    await redirected(() => settings.initialize(isInstalled: (_) => true));

    final error = settings.configParseError.value;
    expect(error, isNotNull);
    expect(error!.line, isNull);
  });
}
