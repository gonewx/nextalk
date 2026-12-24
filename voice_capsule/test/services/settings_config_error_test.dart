import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/types.dart';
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

  Future<void> load(String yaml) async {
    file.writeAsStringSync(yaml);
    await redirected(() => settings.initialize(isInstalled: (_) => true));
  }

  group('选择录音设备', () {
    for (final name in [
      'Scarlett 2i2: Analog Stereo',
      'USB #2 Mic',
      '[Mono] "Mic"',
      '@麦克风',
      '*',
      r'back\slash',
    ]) {
      test('名称 $name 原样存取，其余配置不受影响', () async {
        await load('# 注释\naudio:\n  input_device: default # 说明\n'
            'text:\n  replacements:\n    "派森": "Python"\n');
        await redirected(() => settings.setAudioInputDevice(name));
        expect(settings.audioInputDevice, name);

        await redirected(settings.reload);
        expect(settings.configParseError.value, isNull);
        expect(settings.audioInputDevice, name);
        expect(settings.textPostProcessor.replacements, {'派森': 'Python'});
        expect(file.readAsStringSync(), contains('# 注释'));
        expect(file.readAsStringSync(), contains('# 说明'));
        expect(dir.listSync(), hasLength(1), reason: '不留下临时文件');
      });
    }

    test('没有 audio 段时加上', () async {
      await load('model:\n  engine: zipformer\n');
      await redirected(() => settings.setAudioInputDevice('A: B'));
      await redirected(settings.reload);
      expect(settings.audioInputDevice, 'A: B');
    });

    test('配置文件已经写坏时不再改它', () async {
      await load(broken);
      await redirected(() => settings.setAudioInputDevice('麦克风'));
      expect(file.readAsStringSync(), broken);
    });
  });

  group('值的类型写错时用默认值，不抛异常', () {
    for (final yaml in [
      'audio:\n  input_device: 2\nmodel:\n  type: 8\n'
          '  zipformer:\n    custom_url: 1\n'
          '  sensevoice:\n    custom_url: 1\n    language: 3\n',
      'audio: default\nmodel: zipformer\n',
      'audio: [1]\nmodel:\n  zipformer: a\n  sensevoice: [b]\n',
    ]) {
      test(yaml.split('\n').first, () async {
        await load(yaml);
        expect(settings.audioInputDevice, 'default');
        expect(settings.modelType, SettingsConstants.defaultModelType);
        expect(settings.zipformerCustomUrl, isNull);
        expect(settings.senseVoiceCustomUrl, isNull);
        expect(settings.senseVoiceLanguage,
            SettingsConstants.defaultSenseVoiceLanguage);
        expect(settings.engineType, isNotNull);
        expect(settings.customModelUrl, isNull);
      });
    }
  });

  test('配置目录不可写时照常启动，用默认值', () async {
    final blocked = File('${dir.path}/blocked')..writeAsStringSync('');
    await IOOverrides.runZoned(
        () => settings.initialize(isInstalled: (_) => true),
        createFile: (path) => Zone.root.run(() => File(
            path == SettingsConstants.settingsFilePath
                ? '${blocked.path}/settings.yaml'
                : path)),
        createDirectory: (path) => Zone.root.run(() => Directory(
            path == SettingsConstants.configDir ? blocked.path : path)));
    expect(settings.isInitialized, isTrue);
    expect(settings.audioInputDevice, 'default');
  });

  test('偏好文件损坏：改名保留，用空的偏好启动', () async {
    final prefs = File('${dir.path}/shared_preferences.json')
      ..writeAsStringSync('{"flutter.a": tr');
    settings.preferencesFiles = [prefs.path];
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = _FileStore(prefs);
    await redirected(() => settings.initialize(isInstalled: (_) => true));
    expect(settings.isInitialized, isTrue);
    expect(prefs.existsSync(), isFalse);
    expect(File('${prefs.path}.corrupt').readAsStringSync(), '{"flutter.a": tr');
  });
}

/// 和 Linux 上一样，文件不是合法 JSON 时抛异常
class _FileStore extends InMemorySharedPreferencesStore {
  _FileStore(this.file) : super.empty();
  final File file;
  @override
  Future<Map<String, Object>> getAllWithParameters(
      GetAllParameters parameters) async {
    if (file.existsSync()) jsonDecode(file.readAsStringSync());
    return super.getAllWithParameters(parameters);
  }
}
