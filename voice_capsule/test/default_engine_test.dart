import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:voice_capsule/app/nextalk_app.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/main.dart';
import 'package:voice_capsule/services/asr/engine_initializer.dart';
import 'package:voice_capsule/services/model_manager.dart';
import 'package:voice_capsule/services/settings_service.dart';
import 'package:voice_capsule/services/window_service.dart';
import 'package:voice_capsule/state/capsule_state.dart';
import 'package:voice_capsule/ui/settings/settings_window.dart';
import 'package:yaml/yaml.dart';

class _Models extends ModelManager {
  _Models(this.installed);

  Set<EngineType> installed;
  int punctuationRequests = 0;
  ModelError punctuationError = ModelError.networkError;

  @override
  bool isEngineReady(EngineType engineType) => installed.contains(engineType);

  @override
  Future<ModelError> ensurePunctuationModelReady(
      {ProgressCallback? onProgress,
      String? urlOverride,
      String? sha256Override}) async {
    punctuationRequests++;
    return punctuationError;
  }
}

/// 新安装默认用 Zipformer；已经保存的选择不变
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final settings = SettingsService.instance;
  late Directory dir;
  late File file;
  late SharedPreferences prefs;

  /// 配置文件换到临时目录，不碰用户的配置
  Future<T> redirected<T>(Future<T> Function() body) => IOOverrides.runZoned(
      body,
      createFile: (path) => Zone.root.run(() => File(
          path == SettingsConstants.settingsFilePath ? file.path : path)),
      createDirectory: (path) => Zone.root.run(() => Directory(
          path == SettingsConstants.configDir ? dir.path : path)));

  Future<void> load(String? yaml) async {
    if (yaml != null) file.writeAsStringSync(yaml);
    await redirected(() async {
      await settings.initialize();
      await settings.reload();
    });
  }

  Future<EngineType> startedEngine(Set<EngineType> installed) async {
    final result = await EngineInitializer(_Models(installed),
            notify: (_) async {})
        .initialize(preferredType: settings.engineType);
    result.engine.dispose();
    return result.actualEngineType;
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('nextalk_default_engine_');
    file = File('${dir.path}/settings.yaml');
    if (!settings.isInitialized) {
      SharedPreferences.setMockInitialValues({});
    }
    prefs = await SharedPreferences.getInstance();
    await prefs.clear();
  });

  tearDown(() => dir.deleteSync(recursive: true));

  test('新安装生成的配置选 Zipformer，只把它写成默认推荐', () async {
    await load(null);
    expect(settings.engineType, EngineType.zipformer);
    expect(file.readAsStringSync(), SettingsConstants.defaultSettingsYaml);
    for (final (zh, word) in [(true, '推荐'), (false, 'recommended')]) {
      final text = SettingsConstants.settingsYaml(zh: zh);
      final model = loadYaml(text)['model'];
      expect(model['engine'], 'zipformer');
      expect(model['zipformer']['type'], 'int8');
      final recommended =
          text.split('\n').where((line) => line.contains(word)).toList();
      expect(recommended, hasLength(1));
      expect(recommended.single, contains('# zipformer:'));
    }
  });

  group('已有用户升级', () {
    test('配置写着 qwen3_asr 时仍用 Qwen3-ASR，文件不变', () async {
      const yaml = 'model:\n  engine: qwen3_asr # 我选的\n';
      await load(yaml);
      expect(settings.savedEngineType, EngineType.qwen3Asr);
      expect(await startedEngine({EngineType.qwen3Asr, EngineType.zipformer}),
          EngineType.qwen3Asr);
      expect(file.readAsStringSync(), yaml);
      expect(prefs.getKeys(), isEmpty);
    });

    test('SharedPreferences 里的选择优先', () async {
      await prefs.setString(SettingsConstants.keyEngineType, 'qwen3_asr');
      await load('model:\n  engine: zipformer\n');
      expect(settings.engineType, EngineType.qwen3Asr);
      expect(prefs.getString(SettingsConstants.keyEngineType), 'qwen3_asr');
    });

    test('没有保存引擎，只装了别的模型：用已装的', () async {
      await load('model:\n  type: int8\n');
      expect(settings.savedEngineType, isNull);
      for (final only in [EngineType.qwen3Asr, EngineType.sensevoice]) {
        expect(await startedEngine({only}), only);
      }
    });
  });

  group('启动时打开设置', () {
    late StreamController<CapsuleStateData> states;

    /// 以 [actual] 为实际引擎启动界面，返回是否打开了设置
    Future<bool> opens(
        WidgetTester tester, Set<EngineType> installed, EngineType actual) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
          const MethodChannel('window_manager'),
          (call) async => call.method == 'getBounds'
              ? {'x': 0.0, 'y': 0.0, 'width': 800.0, 'height': 600.0}
              : call.method.startsWith('is')
                  ? false
                  : null);
      messenger.setMockMethodCallHandler(
          const MethodChannel('nextalk/window'), (_) async => null);
      final display = {
        'id': '1',
        'name': '1',
        'size': {'width': 1920.0, 'height': 1080.0},
        'visiblePosition': {'dx': 0.0, 'dy': 0.0},
        'visibleSize': {'width': 1920.0, 'height': 1080.0},
        'scaleFactor': 1.0
      };
      messenger.setMockMethodCallHandler(
          const MethodChannel('dev.leanflutter.plugins/screen_retriever'),
          (call) async => switch (call.method) {
                'getCursorScreenPoint' => {'dx': 0.0, 'dy': 0.0},
                'getAllDisplays' => {
                    'displays': [display]
                  },
                _ => display,
              });
      await WindowService.instance.initialize();
      settings.setActualEngineType(actual);
      states = StreamController<CapsuleStateData>.broadcast();
      await tester.pumpWidget(NextalkApp(
          stateController: states, modelManager: _Models(installed)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final open = find.byType(SettingsWindow).evaluate().isNotEmpty;
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      await WindowService.instance.dispose();
      await states.close();
      return open;
    }

    testWidgets('没有保存引擎：已装的模型能用就不打开，什么都没装才打开', (tester) async {
      await tester.runAsync(() => load('model:\n  type: int8\n'));
      expect(
          await opens(tester, {EngineType.qwen3Asr}, EngineType.qwen3Asr), false);
      expect(await opens(tester, {}, EngineType.zipformer), true);
    });

    testWidgets('保存的引擎没有装好：照旧打开', (tester) async {
      await tester.runAsync(() => load('model:\n  engine: qwen3_asr\n'));
      expect(await opens(tester, {EngineType.sensevoice}, EngineType.sensevoice),
          true);
    });
  });

  group('标点模型', () {
    setUp(() async {
      await load(null);
      settings.setActualEngineType(EngineType.zipformer);
    });

    test('Zipformer 装好之后才下载，失败后下次再试', () async {
      final models = _Models({});
      await setUpPunctuatorIfZipformer(models);
      expect(models.punctuationRequests, 0, reason: '还没有选定模型，不先下载');

      models.installed = {EngineType.zipformer};
      await setUpPunctuatorIfZipformer(models);
      await setUpPunctuatorIfZipformer(models);
      expect(models.punctuationRequests, 2);
    });

    test('其他引擎不下载', () async {
      settings.setActualEngineType(EngineType.qwen3Asr);
      final models = _Models({EngineType.zipformer, EngineType.qwen3Asr});
      await setUpPunctuatorIfZipformer(models);
      expect(models.punctuationRequests, 0);
    });
  });
}
