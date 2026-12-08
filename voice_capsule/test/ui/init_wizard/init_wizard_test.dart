import 'dart:async';

import 'package:dio/dio.dart' show CancelToken;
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
  CancelToken? token;
  EngineType? requested;
  bool ready = false;

  @override
  Future<ModelError> ensureModelReadyForEngine(EngineType engineType,
      {ProgressCallback? onProgress, CancelToken? cancelToken, String? sha256Override}) {
    token = cancelToken;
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

ModelProgress _status(ModelStep step) =>
    ModelProgress(step, attempt: 2, maxAttempts: 3, fraction: .45);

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
        (ModelStep.starting, 'Starting download...'),
        (ModelStep.connecting, 'Downloading (attempt 2/3)...'),
        (ModelStep.downloading, 'Downloading: 45.0%'),
        (ModelStep.retrying, 'Download failed. Retrying in 3 seconds...'),
        (ModelStep.downloaded, 'Download complete'),
        (ModelStep.verifying, 'Verifying...'),
        (ModelStep.extracting, 'Extracting...'),
        (ModelStep.extracted, 'Extraction complete'),
        (ModelStep.startingVad, 'Starting VAD model download...'),
        (ModelStep.ready, 'Model ready'),
      ]) {
        models.progress!(.5, _status(status));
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
    // 与改成步骤之前显示的文字相同
    const shown = {
      ModelStep.starting: '开始下载...',
      ModelStep.startingVad: '开始下载 VAD 模型...',
      ModelStep.connecting: '下载中 (尝试 2/3)...',
      ModelStep.downloading: '下载中: 45.0%',
      ModelStep.retrying: '下载失败，3秒后重试...',
      ModelStep.downloaded: '下载完成',
      ModelStep.verifying: '校验中...',
      ModelStep.extracting: '解压中...',
      ModelStep.extracted: '解压完成',
      ModelStep.ready: '模型已就绪',
    };
    for (final step in ModelStep.values) {
      models.progress!(.5, _status(step));
      await tester.pump();
      expect(
          tester
              .widget<Text>(find.byKey(const ValueKey('download-status')))
              .data,
          shown[step]);
    }
  });

  testWidgets('离开页面只取消本页开始的下载', (tester) async {
    await tester.pumpWidget(_host(models));
    await tester.pumpWidget(const SizedBox());
    expect(models.token, isNull, reason: '没有开始下载，没有东西可取消');

    await tester.pumpWidget(_host(models));
    await tester.tap(find.textContaining('自动下载'));
    await tester.pump(const Duration(milliseconds: 1));
    expect(models.token!.isCancelled, isFalse);
    await tester.pumpWidget(const SizedBox());
    expect(models.token!.isCancelled, isTrue);
    models.download.complete(ModelError.downloadCancelled);
    await tester.pump();
  });

  testWidgets('点取消后可以重新下载', (tester) async {
    await tester.pumpWidget(_host(models));
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.textContaining('自动下载'));
      await tester.pump(const Duration(milliseconds: 1));
      expect(models.token!.isCancelled, isFalse);
      await tester.tap(find.textContaining('取消'));
      expect(models.token!.isCancelled, isTrue);
      models.download.complete(ModelError.downloadCancelled);
      await tester.pump();
      await tester.pump();
    }
    expect(find.textContaining('自动下载'), findsOneWidget);
  });

  testWidgets('完成页：当前引擎可以直接使用，其他引擎要选择', (tester) async {
    final settings = SettingsService.instance;
    addTearDown(settings.resetForTest);
    models.ready = true;
    for (final (actual, locale, text) in [
      (EngineType.zipformer, 'zh', '模型已装好，现在就可以使用。'),
      (EngineType.qwen3Asr, 'zh', '模型已装好，在模型列表里选择它即可使用。'),
      (EngineType.zipformer, 'en', 'The model is installed and ready to use.'),
      (
        EngineType.qwen3Asr,
        'en',
        'The model is installed. Select it from the model list to use it.'
      ),
    ]) {
      settings.setActualEngineType(actual);
      await tester.pumpWidget(_host(models, locale: locale));
      await tester.pump();
      await tester.tap(find.textContaining(locale == 'zh' ? '手动' : 'Manual'));
      await tester.pump();
      final verify = find.text(locale == 'zh' ? '检测模型' : 'Verify Model');
      await tester.ensureVisible(verify);
      await tester.tap(verify);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text(text), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    }
  });
}
