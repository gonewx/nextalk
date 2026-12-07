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
}
