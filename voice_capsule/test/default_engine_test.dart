import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:voice_capsule/app/nextalk_app.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/main.dart';
import 'package:voice_capsule/services/asr/engine_initializer.dart';
import 'package:voice_capsule/services/language_service.dart';
import 'package:voice_capsule/services/model_manager.dart';
import 'package:voice_capsule/services/punctuation_service.dart';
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

  Future<void> restart(Set<EngineType> installed) async {
    settings.resetForTest();
    await redirected(
        () => settings.initialize(isInstalled: installed.contains));
  }

  Future<void> load(String? yaml, [Set<EngineType> installed = const {}]) {
    if (yaml != null) file.writeAsStringSync(yaml);
    return restart(installed);
  }

  final notices = <String>[];

  /// 走 main.dart 启动时的同一个函数；一个模型都没有时是首选的引擎
  Future<EngineType> startedEngine(Set<EngineType> installed) async {
    var engine = settings.engineType;
    try {
      final result = await createStartupEngine(_Models(installed),
          notify: (message) async => notices.add(message));
      result.engine.dispose();
      engine = result.actualEngineType;
    } on EngineNotAvailableException {
      expect(installed, isEmpty);
    }
    settings.setActualEngineType(engine);
    return engine;
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('nextalk_default_engine_');
    file = File('${dir.path}/settings.yaml');
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    await prefs.clear();
    notices.clear();
    settings.onEngineSwitch = null;
  });

  tearDown(() {
    settings.resetForTest();
    settings.onEngineSwitch = null;
    dir.deleteSync(recursive: true);
  });

  test('新安装生成的配置选 Zipformer，只把它写成默认推荐', () async {
    await load(null);
    expect(settings.engineType, EngineType.zipformer);
    expect(file.readAsStringSync(), SettingsConstants.defaultSettingsYaml);
    for (final (zh, word) in [(true, '推荐'), (false, 'recommended')]) {
      final text = SettingsConstants.settingsYaml(zh: zh);
      final model = loadYaml(text)['model'];
      expect(model['engine'], 'zipformer');
      expect(model['zipformer'].containsKey('type'), isFalse,
          reason: '版本在设置里选，配置里的 type 不起作用');
      final recommended =
          text.split('\n').where((line) => line.contains(word)).toList();
      expect(recommended, hasLength(1));
      expect(recommended.single, contains('# zipformer:'));
    }
  });

  test('英文模板里没有中文说明', () {
    final cjk = RegExp('[\\u4e00-\\u9fff]');
    // 填充词和加空格的例子本来就是中文
    final lines = SettingsConstants.settingsYaml(zh: false)
        .split('\n')
        .where((l) => cjk.hasMatch(l) && !l.contains('嗯') && !l.contains('用Python写'));
    expect(lines, isEmpty);
  });

  test('配置文件只有本人能读写：新生成的，和已经写了密钥的', () async {
    int mode() => file.statSync().mode & 0x1ff;
    await load(null);
    expect(mode(), 0x180);
    const yaml = 'model:\n  deepseek:\n    api_key: "k"\n';
    file.writeAsStringSync(yaml);
    Process.runSync('chmod', ['664', file.path]);
    await restart({});
    expect(mode(), 0x180);
    expect(file.readAsStringSync(), yaml);
    // 没有密钥的不动
    file.writeAsStringSync('model:\n  engine: zipformer\n');
    Process.runSync('chmod', ['664', file.path]);
    await restart({});
    expect(mode(), 0x1b4);
  });

  group('选过引擎之后手改 engine', () {
    setUp(() async {
      await load('model:\n  engine: zipformer\n');
      await redirected(() => settings.setEngineType(EngineType.qwen3Asr));
      await restart({});
      expect(settings.engineType, EngineType.qwen3Asr);
    });

    test('重启后生效，再重启也不变；之后在界面选的照样生效', () async {
      for (var i = 0; i < 2; i++) {
        await load(i == 0 ? 'model:\n  engine: sensevoice # 我改的\n' : null);
        expect(settings.engineType, EngineType.sensevoice);
        expect(settings.savedEngineType, EngineType.sensevoice);
      }
      await redirected(() => settings.setEngineType(EngineType.zipformer));
      await restart({});
      expect(settings.engineType, EngineType.zipformer);
    });

    test('写错名字、删掉、或文件解析不了时，仍用选过的', () async {
      for (final yaml in [
        'model:\n  engine: whisper\n',
        'text:\n  auto_correct: true\n',
        'model: "没有闭合\n',
      ]) {
        await load(yaml);
        expect(settings.engineType, EngineType.qwen3Asr, reason: yaml);
      }
    });

    test('删掉之后再写上，也生效', () async {
      await load('text:\n  auto_correct: true\n');
      await load('model:\n  engine: sensevoice\n');
      expect(settings.engineType, EngineType.sensevoice);
    });
  });

  test('旧版本留下的不一致不算手改：升级后不切换，之后再改才生效', () async {
    await prefs.setString(SettingsConstants.keyEngineType, 'qwen3_asr');
    for (var i = 0; i < 2; i++) {
      await load('model:\n  engine: zipformer\n');
      expect(settings.engineType, EngineType.qwen3Asr);
    }
    await load('model:\n  engine: sensevoice\n');
    expect(settings.engineType, EngineType.sensevoice);
  });

  test('升级时文件解析不了：修好后不会切换', () async {
    await prefs.setString(SettingsConstants.keyEngineType, 'qwen3_asr');
    await load('model: "没有闭合\n');
    await load('model:\n  engine: zipformer\n');
    expect(settings.engineType, EngineType.qwen3Asr);
  });

  test('通知服务卡住时不影响启动', () async {
    final never = Completer<void>();
    final result = await EngineInitializer(_Models({EngineType.zipformer}),
            notify: (_) => never.future)
        .initialize(preferredType: EngineType.qwen3Asr)
        .timeout(const Duration(seconds: 2));
    result.engine.dispose();
    expect(result.fallbackOccurred, isTrue);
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
      for (final only in [EngineType.qwen3Asr, EngineType.sensevoice]) {
        await load('model:\n  type: int8\n', {only});
        expect(settings.savedEngineType, isNull);
        expect(await startedEngine({only}), only);
      }
    });
  });

  // 保存的引擎 × 已装的模型：每格都与升级前实际用的相同，只有没有保存引擎
  // 又一个模型都没有时不同 (新安装)
  group('保存的引擎 × 已装的模型', () {
    const q = EngineType.qwen3Asr, s = EngineType.sensevoice;
    const z = EngineType.zipformer;
    const sets = <Set<EngineType>>[
      {}, {z}, {s}, {q}, {z, s}, {z, q}, {s, q}, {z, s, q} //
    ];
    final rows = <(String, String?, String?, EngineType?, List<EngineType>)>[
      // 名字、SharedPreferences、YAML、保存的引擎、升级前各列实际用的
      ('SharedPreferences 是 zipformer', 'zipformer', 'model:\n  engine: qwen3_asr\n', z, [z, z, s, q, z, z, s, z]),
      ('SharedPreferences 是 qwen3_asr，没有文件', 'qwen3_asr', null, q, [q, z, s, q, s, q, q, q]),
      ('YAML 是 zipformer', null, 'model:\n  engine: zipformer\n', z, [z, z, s, q, z, z, s, z]),
      ('YAML 是 sensevoice', null, 'model:\n  engine: sensevoice\n', s, [s, z, s, q, s, z, s, s]),
      ('YAML 是 qwen3_asr', null, 'model:\n  engine: qwen3_asr\n', q, [q, z, s, q, s, q, q, q]),
      ('YAML 没有 engine', null, 'model:\n  type: int8\n', null, [q, z, s, q, s, q, q, q]),
      ('YAML 的 engine 无效', null, 'model:\n  engine: whisper\n', null, [q, z, s, q, s, q, q, q]),
      ('YAML 的 engine 不是文字', null, 'model:\n  engine: 3\n', null, [q, z, s, q, s, q, q, q]),
      ('YAML 无法解析', null, 'model: [\n', null, [q, z, s, q, s, q, q, q]),
      ('SharedPreferences 无效', 'whisper', 'model:\n  engine: sensevoice\n', null, [q, z, s, q, s, q, q, q]),
      ('没有文件', null, null, null, [q, z, s, q, s, q, q, q]),
    ];
    for (final (name, saved, yaml, choice, before) in rows) {
      for (final (i, installed) in sets.indexed) {
        final now = choice == null && installed.isEmpty ? z : before[i];
        test('$name，装了 ${installed.map((e) => e.name)}：${now.name}', () async {
          if (saved != null) {
            await prefs.setString(SettingsConstants.keyEngineType, saved);
          }
          await load(yaml, installed);
          // 第二次启动时，没有文件的人已经有了生成的文件
          for (var start = 0; start < 2; start++) {
            expect(await startedEngine(installed), now, reason: '第 $start 次');
            if (choice == null) {
              expect(notices, isEmpty);
              final shown = settings.savedEngineType ?? settings.actualEngineType;
              expect(installed.isEmpty || installed.contains(shown), isTrue,
                  reason: '有能用的模型就不打开设置');
            } else {
              expect(settings.savedEngineType, choice);
            }
            await restart(installed);
          }
          if (yaml != null) expect(file.readAsStringSync(), yaml);
          expect(prefs.getString(SettingsConstants.keyEngineType), saved);
        });
      }
    }
  });

  group('新安装', () {
    const q = EngineType.qwen3Asr, z = EngineType.zipformer;

    test('只下载了 Qwen3-ASR、没有点选就重启：直接用它，点选后保存', () async {
      await load(null);
      expect(loadYaml(file.readAsStringSync())['model']['engine'], 'zipformer');
      expect(await startedEngine({}), z);
      for (var i = 0; i < 2; i++) {
        await restart({q});
        expect(await startedEngine({q}), q);
        expect(settings.savedEngineType, q, reason: '文件与实际引擎一致');
        expect(
            file.readAsStringSync(),
            SettingsConstants.defaultSettingsYaml.replaceFirst(
                '\n  engine: zipformer\n', '\n  engine: "qwen3_asr"\n'));
        expect(prefs.getKeys(), isEmpty);
        expect(notices, isEmpty);
      }
      expect(await redirected(() => settings.switchEngineType(q)), isTrue);
      await restart({q, z});
      expect(settings.savedEngineType, q);
      expect(await startedEngine({q, z}), q);
    });

    test('没有点选、一直在用 Qwen3-ASR，再装别的模型，不自动切换', () async {
      for (final other in [EngineType.sensevoice, z]) {
        await prefs.clear();
        if (file.existsSync()) file.deleteSync();
        await load(null);
        for (final installed in [
          {q},
          {q, other},
          {q, other}
        ]) {
          await restart(installed);
          expect(await startedEngine(installed), q, reason: '$installed');
        }
        expect(notices, isEmpty);
        // 正在用的被删除，改用装着的，和选过引擎的人一样通知
        await restart({other});
        expect(await startedEngine({other}), other);
        expect(notices, hasLength(1));
        notices.clear();
        expect(settings.savedEngineType, q);
      }
    });

    test('之后在文件里手写 zipformer：生效', () async {
      await load(null);
      await restart({q});
      await startedEngine({q});
      await load('model:\n  engine: zipformer\n', {q, z});
      expect(settings.savedEngineType, z);
      expect(await startedEngine({q, z}), z);
    });

    test('手写过别的引擎，再写回 zipformer：是自己选的，不改写', () async {
      await load(null);
      await load('model:\n  engine: sensevoice\n', {EngineType.sensevoice});
      const yaml = 'model:\n  engine: zipformer # 我写的\n';
      await load(yaml, {q});
      expect(settings.savedEngineType, z);
      expect(file.readAsStringSync(), yaml);
    });

    test('点选引擎后清掉未保存标记', () async {
      await load(null);
      expect(prefs.getKeys(), {SettingsConstants.keyUnsavedEngine});
      settings.setActualEngineType(q);
      expect(await redirected(() => settings.switchEngineType(q)), isTrue);
      expect(prefs.getKeys(),
          {SettingsConstants.keyEngineType, SettingsConstants.keyYamlEngine});
    });

    test('老用户的文件没有 engine，曾经一个模型都没有：文件不变，也不自动切换', () async {
      const yaml = '# 我的\nmodel:\n  type: int8\n';
      await load(yaml);
      for (final installed in [
        {q},
        {q, z}
      ]) {
        await restart(installed);
        expect(await startedEngine(installed), q);
      }
      expect(file.readAsStringSync(), yaml);
      expect(notices, isEmpty);
    });

    test('文件写不进去：照常启动，用装着的模型', () async {
      await load(null);
      final before = file.readAsStringSync();
      Process.runSync('chmod', ['500', dir.path]);
      addTearDown(() => Process.runSync('chmod', ['700', dir.path]));
      await restart({q});
      expect(await startedEngine({q}), q);
      expect(notices, isEmpty);
      Process.runSync('chmod', ['700', dir.path]);
      expect(file.readAsStringSync(), before);
      await restart({q});
      expect(settings.savedEngineType, q);
    });

    test('用 Zipformer 之后再装别的模型，不自动切换', () async {
      for (final yaml in [null, 'model:\n  type: int8\n']) {
        await prefs.clear();
        if (file.existsSync()) file.deleteSync();
        await load(yaml);
        await restart({z});
        expect(await startedEngine({z}), z);
        await restart({z, q});
        expect(await startedEngine({z, q}), z);
        expect(notices, isEmpty);
      }
    });
  });

  group('点选', () {
    const q = EngineType.qwen3Asr, s = EngineType.sensevoice;

    test('回退后点选正在用的引擎：保存，不重建', () async {
      await load('model:\n  engine: zipformer # 我选的\n', {q});
      expect(await startedEngine({q}), q);
      var rebuilt = 0;
      settings.onEngineSwitch = (_) async => rebuilt++;
      expect(await redirected(() => settings.switchEngineType(q)), isTrue);
      expect(rebuilt, 0);
      expect(prefs.getString(SettingsConstants.keyEngineType), 'qwen3_asr');
      expect(file.readAsStringSync(), 'model:\n  engine: "qwen3_asr" # 我选的\n');
      await restart({q});
      notices.clear();
      expect(await startedEngine({q}), q);
      expect(notices, isEmpty);
    });

    test('文件里没有 engine：点选后加上，注释和其他设置不变', () async {
      await load('# 我的配置\nmodel:\n  type: int8 # 版本\ntext:\n  a: 1 # 别的\n', {q});
      expect(await startedEngine({q}), q);
      expect(await redirected(() => settings.switchEngineType(q)), isTrue);
      expect(file.readAsStringSync(),
          '# 我的配置\nmodel:\n  type: int8 # 版本\n  engine: "qwen3_asr"\ntext:\n  a: 1 # 别的\n');
      expect(settings.savedEngineType, q);
    });

    test('engine 后面是空的：点选后填上', () async {
      await load('model:\n  engine:\n  type: int8\ntext:\n  a: 1 # 别的\n', {q});
      expect(await startedEngine({q}), q);
      expect(await redirected(() => settings.switchEngineType(q)), isTrue);
      final yaml = loadYaml(file.readAsStringSync());
      expect(yaml['model'], {'engine': 'qwen3_asr', 'type': 'int8'});
      expect(file.readAsStringSync(), contains('a: 1 # 别的'));
    });

    test('空的 engine 后面有注释、写成 ~ 或 null：只改这个值', () async {
      for (final (empty, filled) in [
        ('engine: # 选一个', 'engine: "qwen3_asr" # 选一个'),
        ('engine: ~ # 选一个', 'engine: "qwen3_asr" # 选一个'),
        ('engine: null', 'engine: "qwen3_asr"'),
        ('engine:', 'engine: "qwen3_asr"'),
      ]) {
        for (final (before, after) in [
          ('# 我的\nmodel:\n  # 引擎\n  ', '\n  type: int8 # 版本\ntext:\n  a: 1\n'),
          ('model:\n  type: int8 # 版本\n  ', '\n# 别的\ntext:\n  a: 1\n'),
          ('model:\n  type: int8 # 版本\n  ', ''),
          ('model:\n  ', '\n'),
        ]) {
          await prefs.clear();
          await load('$before$empty$after', {q});
          await startedEngine({q});
          expect(await redirected(() => settings.switchEngineType(q)), isTrue);
          expect(file.readAsStringSync(), '$before$filled$after');
          expect(settings.savedEngineType, q);
        }
      }
    });

    test('空文件和只有注释的文件：能保存，注释不变', () async {
      for (final yaml in ['', '# 我的配置\n', '# 没有换行']) {
        await prefs.clear();
        await load(yaml, {q, s});
        await startedEngine({q, s});
        settings.onEngineSwitch = (_) async {};
        expect(await redirected(() => settings.switchEngineType(s)), isTrue);
        final saved = file.readAsStringSync();
        expect(saved, startsWith(yaml));
        expect(loadYaml(saved), {
          'model': {'engine': 'sensevoice'}
        });
        expect(settings.savedEngineType, s);
      }
    });

    testWidgets('文件无法解析：不改动，说明配置文件格式有误；修好后能切换', (tester) async {
      for (final yaml in ['model: [\n', 'a: 1\na: 2\n', '- 1\n']) {
        for (final (zh, text) in [(true, '格式有误'), (false, 'invalid format')]) {
          await tester.runAsync(() async {
            await prefs.clear();
            await LanguageService.instance.switchLanguage(zh ? 'zh' : 'en');
            await load(yaml, {q, s});
          });
          settings.setActualEngineType(q);
          settings.onEngineSwitch = (_) async {};

          Future<void> choose() async {
            await tester.runAsync(() => redirected(() async {
                  await tester.tap(find.text('SenseVoice').first);
                  // 磁盘忙时保存要久一些，等到不再显示进度
                  for (var i = 0;
                      i < 20 ||
                          i < 1000 &&
                              find
                                  .byType(LinearProgressIndicator)
                                  .evaluate()
                                  .isNotEmpty;
                      i++) {
                    await tester.pump(const Duration(milliseconds: 20));
                    await Future<void>.delayed(const Duration(milliseconds: 10));
                  }
                }));
          }

          tester.view.physicalSize = const Size(1200, 2400);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          await tester.pumpWidget(MaterialApp(
              home: SettingsWindow(
                  key: UniqueKey(),
                  modelManager: _Models({q, s}),
                  onClose: () {},
                  onBusyChanged: (_) {})));
          await tester.pump();
          await choose();
          // 顶部常驻的配置错误说明之外，切换失败也说明原因
          final banner = find.byKey(const ValueKey('config-parse-error'));
          int outsideBanner(Finder f) =>
              f.evaluate().length -
              find.descendant(of: banner, matching: f).evaluate().length;
          expect(banner, findsOneWidget);
          expect(outsideBanner(find.textContaining(text)), 1);
          expect(outsideBanner(find.textContaining('settings.yaml')), 1);
          expect(file.readAsStringSync(), yaml);

          file.writeAsStringSync('model:\n  type: int8\n');
          await choose();
          expect(find.textContaining(text), findsNothing);
          expect(banner, findsNothing);
          expect(settings.savedEngineType, s);
        }
      }
    });

    test('没有保存过的人切换失败：留在原来用的引擎', () async {
      await load('model:\n  type: int8\n', {s, EngineType.zipformer});
      expect(await startedEngine({s, EngineType.zipformer}), s);
      settings.onEngineSwitch = (_) async => throw StateError('引擎忙碌');
      expect(
          await redirected(
              () => settings.switchEngineType(EngineType.zipformer)),
          isFalse);
      expect(settings.savedEngineType, s);
    });
  });

  group('Zipformer 版本', () {
    test('旧模板里的 int8 不起作用，仍加载 standard', () async {
      await load('model:\n  zipformer:\n    type: int8\n');
      expect(settings.modelType, ModelType.standard);
    });

    test('设置里选的保存下来，不改别的 type', () async {
      const other = 'audio:\n  type: usb # 别的\nmodel:\n  engine: zipformer\n';
      await load(other);
      await redirected(() => settings.switchModelType(ModelType.int8));
      expect(file.readAsStringSync(), other);
      await restart({});
      expect(settings.modelType, ModelType.int8);

      await load('$other  zipformer:\n    type: int8 # 版本\n');
      await redirected(() => settings.switchModelType(ModelType.standard));
      expect(file.readAsStringSync(),
          '$other  zipformer:\n    type: standard # 版本\n');
      await restart({});
      expect(settings.modelType, ModelType.standard);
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

    testWidgets('没有配置文件，只装了 Qwen3-ASR：两次启动都不打开', (tester) async {
      const installed = {EngineType.qwen3Asr};
      await tester.runAsync(() => load(null, installed));
      for (var i = 0; i < 2; i++) {
        expect(await opens(tester, installed, EngineType.qwen3Asr), false);
        await tester.runAsync(() => restart(installed));
      }
    });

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
    tearDown(PunctuationService.resetForTest);

    test('Zipformer 装好之后才下载', () async {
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

    group('main.dart 的接线', () {
      late StreamController<CapsuleStateData> states;
      late _Models models;
      late int loads;

      setUp(() {
        states = StreamController.broadcast(sync: true);
        models = _Models({EngineType.zipformer});
        loads = 0;
      });
      tearDown(() async {
        settings.onAutoPunctuationEnabled = null;
        settings.onModelInstalled = null;
        await states.close();
      });

      Future<void> wire() {
        wireModelSetup(models, states.stream, () async => loads++);
        return pumpEventQueue();
      }

      Future<void> record() {
        states.add(CapsuleStateData.listening());
        states.add(CapsuleStateData.idle());
        return pumpEventQueue();
      }

      test('模型是自己放进目录的：录音结束后下载；录音中不下载', () async {
        models.installed = {};
        await wire();
        models.installed = {EngineType.zipformer};
        states.add(CapsuleStateData.listening());
        await pumpEventQueue();
        expect(models.punctuationRequests, 0);
        states.add(CapsuleStateData.idle());
        await pumpEventQueue();
        expect(models.punctuationRequests, 1);
      });

      test('非网络错误之后，录音不再发请求；打开开关时再试', () async {
        models.punctuationError = ModelError.extractionFailed;
        await wire();
        expect(models.punctuationRequests, 1);
        PunctuationService.clock = () => const Duration(days: 1);
        await record();
        await record();
        expect(models.punctuationRequests, 1);
        settings.onAutoPunctuationEnabled!();
        await pumpEventQueue();
        expect(models.punctuationRequests, 2);
      });

      test('网络错误之后，到了时间录音才再试', () async {
        var now = Duration.zero;
        PunctuationService.clock = () => now;
        await wire();
        await record();
        expect(models.punctuationRequests, 1);
        now = const Duration(minutes: 1);
        await record();
        expect(models.punctuationRequests, 2);
      });

      test('关闭自动补标点时，什么时机都不下载', () async {
        await load('model:\n  engine: zipformer\ntext:\n  auto_punctuation: false\n');
        settings.setActualEngineType(EngineType.zipformer);
        await wire();
        await record();
        await settings.onModelInstalled!();
        await pumpEventQueue();
        expect(models.punctuationRequests, 0);
        expect(loads, 1, reason: '引擎照常加载');
      });

      test('当前引擎的模型装好后加载引擎，再下载标点模型；其他引擎的不加载', () async {
        models.installed = {};
        await wire();
        models.installed = {EngineType.qwen3Asr};
        await settings.onModelInstalled!();
        expect(loads, 0);
        models.installed = {EngineType.zipformer};
        await settings.onModelInstalled!();
        await pumpEventQueue();
        expect(loads, 1);
        expect(models.punctuationRequests, 1);
      });
    });
  });
}
