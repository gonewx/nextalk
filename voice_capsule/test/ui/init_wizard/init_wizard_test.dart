import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/l10n/app_localizations.dart';
import 'package:voice_capsule/services/model_manager.dart';
import 'package:voice_capsule/services/settings_service.dart';
import 'package:voice_capsule/ui/init_wizard/init_wizard.dart';

class _Models extends ModelManager {
  /// 每次请求新建，属于用例的假时钟
  late Completer<ModelError> download;
  ProgressCallback? progress;
  EngineType? requested;
  bool ready = false;

  @override
  Future<ModelError> ensureModelReadyForEngine(EngineType engineType,
      {ProgressCallback? onProgress}) {
    requested = engineType;
    progress = onProgress;
    download = Completer();
    return download.future;
  }

  @override
  ModelStatus checkModelStatusForEngine(EngineType engineType) =>
      ready ? ModelStatus.ready : ModelStatus.notFound;

  @override
  ModelStatus checkVadModelStatus() => ModelStatus.notFound;
}

Widget _host(_Models models,
        {EngineType engine = EngineType.zipformer, String locale = 'zh'}) =>
    MaterialApp(
        locale: Locale(locale),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        // 测试字体的英文字母是方块，约为真实字体的两倍宽
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(.5)),
            child: child!),
        home: Scaffold(
            body: InitWizard(
                modelManager: models,
                targetEngineType: engine,
                embedded: true,
                onCompleted: () {})));

void main() {
  late _Models models;
  late int installed;

  setUp(() {
    models = _Models();
    installed = 0;
    SettingsService.instance.onModelInstalled = () async => installed++;
  });
  tearDown(() => SettingsService.instance.onModelInstalled = null);

  testWidgets('自动下载 Zipformer 成功后通知一次，失败不通知', (tester) async {
    await tester.pumpWidget(_host(models));
    await tester.tap(find.textContaining('自动下载'));
    await tester.pump(const Duration(milliseconds: 1));
    expect(models.requested, EngineType.zipformer);
    models.download.complete(ModelError.networkError);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(installed, 0);

    await tester.tap(find.text('重试'));
    await tester.pump(const Duration(milliseconds: 1));
    models.download.complete(ModelError.none);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('初始化完成'), findsOneWidget);
    expect(installed, 1);
  });

  testWidgets('手动安装 Zipformer 不要求 VAD，检测成功后通知一次', (tester) async {
    await tester.pumpWidget(_host(models));
    await tester.tap(find.textContaining('手动'));
    await tester.pump();
    expect(find.textContaining('VAD'), findsNothing);

    Future<void> verify() async {
      await tester.ensureVisible(find.text('检测模型'));
      await tester.tap(find.text('检测模型'));
      await tester.pump();
    }

    await verify();
    expect(find.textContaining('未就绪'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(installed, 0);

    models.ready = true;
    await verify();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('初始化完成'), findsOneWidget);
    expect(installed, 1);
  });

  group('英文界面没有中文', () {
    void expectEnglish(WidgetTester tester) {
      final texts = [
        for (final w in tester.widgetList<Text>(find.byType(Text))) w.data ?? '',
        for (final w
            in tester.widgetList<SelectableText>(find.byType(SelectableText)))
          w.data ?? '',
      ];
      expect(texts.where(RegExp('[一-龥]').hasMatch), isEmpty);
    }

    testWidgets('下载页各阶段的说明和错误', (tester) async {
      await tester.pumpWidget(
          _host(models, engine: EngineType.zipformer, locale: 'en'));
      await tester.pump();
      expectEnglish(tester);
      expect(find.text('Zipformer (Streaming)'), findsOneWidget);
      await tester.tap(find.textContaining('Auto Download'));
      await tester.pump(const Duration(milliseconds: 1));
      expectEnglish(tester);

      // ModelManager 会发出的全部说明
      for (final (status, shown) in [
        ('开始下载 Zipformer (流式)...', 'Starting download...'),
        ('下载中 (尝试 2/3)...', 'Downloading (attempt 2/3)...'),
        ('下载中: 45.0%', 'Downloading: 45.0%'),
        ('下载失败，3秒后重试...', 'Download failed. Retrying in 3 seconds...'),
        ('下载完成', 'Download complete'),
        ('校验中...', 'Verifying...'),
        ('解压中...', 'Extracting...'),
        ('解压中 (后台处理)...', 'Extracting...'),
        ('解压完成', 'Extraction complete'),
        ('开始下载 VAD 模型...', 'Starting VAD model download...'),
        ('VAD 模型准备完成', 'Model ready'),
        ('Zipformer (流式) 模型已就绪', 'Model ready'),
      ]) {
        models.progress!(.5, status);
        await tester.pump();
        expect(
            tester
                .widget<Text>(find.byKey(const ValueKey('download-status')))
                .data,
            shown);
        expectEnglish(tester);
      }

      // 权限不足不能重试，放在最后
      for (final error in ModelError.values.where((e) =>
          e != ModelError.none && e != ModelError.permissionDenied).followedBy(
          [ModelError.permissionDenied])) {
        models.download.complete(error);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 1));
        expect(find.textContaining('Download Failed'), findsOneWidget);
        expectEnglish(tester);
        if (error == ModelError.permissionDenied) break;
        await tester.tap(find.text('Retry'));
        await tester.pump(const Duration(milliseconds: 1));
      }
    });

    testWidgets('手动安装的 VAD 步骤和检测失败', (tester) async {
      for (final engine in [EngineType.sensevoice, EngineType.qwen3Asr]) {
        await tester.pumpWidget(_host(models, engine: engine, locale: 'en'));
        await tester.pump();
        expectEnglish(tester);
        await tester.tap(find.textContaining('Manual'));
        await tester.pump();
        expect(find.text('Download the VAD model (voice activity detection):'),
            findsOneWidget);
        expect(find.text('VAD model structure:'), findsOneWidget);
        expectEnglish(tester);
        for (final asrReady in [false, true]) {
          models.ready = asrReady;
          await tester.ensureVisible(find.text('Verify Model'));
          await tester.tap(find.text('Verify Model'));
          await tester.pump();
          expect(find.textContaining('not ready'), findsOneWidget);
          expectEnglish(tester);
          await tester.pump(const Duration(seconds: 2));
        }
        await tester.pumpWidget(const SizedBox());
      }
    });
  });

  testWidgets('中文界面的下载说明照旧', (tester) async {
    await tester.pumpWidget(_host(models));
    await tester.tap(find.textContaining('自动下载'));
    await tester.pump(const Duration(milliseconds: 1));
    for (final status in ['下载中: 45.0%', '下载中 (尝试 2/3)...', '校验中...', '解压完成']) {
      models.progress!(.5, status);
      await tester.pump();
      expect(find.text(status), findsOneWidget);
    }
  });
}
