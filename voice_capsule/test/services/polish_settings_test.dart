import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/polish_constants.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/services/settings_service.dart';

void main() {
  late Directory dir;
  late File file;
  final settings = SettingsService.instance;
  final defaultThreads = (Platform.numberOfProcessors ~/ 2).clamp(2, 8);

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nextalk_polish_settings_');
    file = File('${dir.path}/settings.yaml');
  });
  tearDown(() async {
    await settings.reload();
    dir.deleteSync(recursive: true);
  });

  Future<void> load(String yaml) => IOOverrides.runZoned(() async {
        file.writeAsStringSync(yaml);
        await settings.reload();
      },
          createFile: (path) => Zone.root.run(() => File(
              path == SettingsConstants.settingsFilePath ? file.path : path)));

  test('PolishModel.fromConfig 与模型常量', () {
    expect(PolishModel.fromConfig('2b'), PolishModel.qwen35_2b);
    expect(PolishModel.fromConfig('0.8b'), PolishModel.qwen35_0_8b);
    expect(PolishModel.fromConfig('x'), PolishModel.qwen35_2b);
    expect(PolishModel.fromConfig(null), PolishModel.qwen35_2b);
    expect(PolishModel.qwen35_2b.fileName, 'Qwen3.5-2B-Q4_K_M.gguf');
    expect(PolishModel.qwen35_2b.sizeBytes, 1280835840);
    expect(PolishModel.qwen35_0_8b.sizeBytes, 532517120);
    expect(PolishModel.qwen35_0_8b.sha256, hasLength(64));
  });

  test('默认值、合法值与非法值', () async {
    await load('polish: {}\n');
    expect(settings.polishModel, PolishModel.qwen35_2b);
    expect(settings.polishCustomModelPath, isNull);
    expect(settings.translateTarget, 'English');
    expect(settings.polishThreads, defaultThreads);
    expect(settings.polishIdleExit, const Duration(minutes: 10));
    expect(settings.polishTimeout, const Duration(seconds: 20));
    expect(settings.polishMaxChars, 500);

    await load('''polish:
  model: 0.8b
  model_path: /tmp/a.gguf
  translate_to: Japanese
  threads: 6
  idle_exit_minutes: 30
  timeout_seconds: 45
  max_chars: 800
''');
    expect(settings.polishModel, PolishModel.qwen35_0_8b);
    expect(settings.polishCustomModelPath, '/tmp/a.gguf');
    expect(settings.translateTarget, 'Japanese');
    expect(settings.polishThreads, 6);
    expect(settings.polishIdleExit, const Duration(minutes: 30));
    expect(settings.polishTimeout, const Duration(seconds: 45));
    expect(settings.polishMaxChars, 800);

    await load('''polish:
  model: x
  model_path: ""
  translate_to: ""
  threads: 0
  idle_exit_minutes: 2000
  timeout_seconds: 1
  max_chars: -5
''');
    expect(settings.polishModel, PolishModel.qwen35_2b);
    expect(settings.polishCustomModelPath, isNull);
    expect(settings.translateTarget, 'English');
    expect(settings.polishThreads, defaultThreads);
    expect(settings.polishIdleExit, const Duration(minutes: 10));
    expect(settings.polishTimeout, const Duration(seconds: 20));
    expect(settings.polishMaxChars, 500);

    await load('polish: invalid\n');
    expect(settings.polishModel, PolishModel.qwen35_2b);
    expect(settings.polishMaxChars, 500);
  });

  test('savePolishSettings 写入后立即生效并清掉缓存的后处理器', () async {
    await load('text:\n  auto_punctuation: true\n');
    final before = settings.textPostProcessor;
    await IOOverrides.runZoned(
        () => settings.savePolishSettings(
            model: '0.8b', translateTo: '日本語', autoPunctuation: false),
        createFile: (path) => Zone.root.run(() => File(
            path == SettingsConstants.settingsFilePath ? file.path : path)));
    expect(settings.polishModel, PolishModel.qwen35_0_8b);
    expect(settings.translateTarget, '日本語');
    expect(settings.autoPunctuation, isFalse);
    expect(identical(settings.textPostProcessor, before), isFalse);
    expect(file.readAsStringSync(), contains('日本語'));
  });

  test('运行时打开自动补标点会触发标点器装配回调', () async {
    await load('text:\n  auto_punctuation: false\n');
    var calls = 0;
    settings.onAutoPunctuationEnabled = () => calls++;
    addTearDown(() => settings.onAutoPunctuationEnabled = null);
    Future<void> save({String? translateTo, bool? autoPunctuation}) =>
        IOOverrides.runZoned(
            () => settings.savePolishSettings(
                translateTo: translateTo, autoPunctuation: autoPunctuation),
            createFile: (path) => Zone.root.run(() => File(
                path == SettingsConstants.settingsFilePath ? file.path : path)));
    await save(translateTo: '日本語');
    expect(calls, 0);
    await save(autoPunctuation: false);
    expect(calls, 0);
    await save(autoPunctuation: true);
    expect(settings.autoPunctuation, isTrue);
    expect(calls, 1);
  });
}
