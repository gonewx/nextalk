import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/polish_constants.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/services/language_service.dart';
import 'package:voice_capsule/services/model_manager.dart';
import 'package:voice_capsule/ui/settings/settings_window.dart';

/// 润色模型未下载，下载一直挂起直到测试放行
class PendingPolishModels extends ModelManager {
  final gate = Completer<ModelError>();
  int downloads = 0;

  @override
  bool isEngineReady(EngineType type) => true;

  @override
  String? resolvePolishModelPath(PolishModel m, {String? customPath}) => null;

  @override
  Future<ModelError> ensurePolishModelReady(
    PolishModel m, {
    ProgressCallback? onProgress,
    String? urlOverride,
    String? sha256Override,
  }) {
    downloads++;
    return gate.future;
  }
}

void main() {
  testWidgets('润色模型下载期间设置窗口仍可关闭', (tester) async {
    tester.view.physicalSize = const Size(1000, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    LanguageService.instance.localeNotifier.value = const Locale('en');
    addTearDown(() =>
        LanguageService.instance.localeNotifier.value = const Locale('zh'));
    final models = PendingPolishModels();
    final busy = <bool>[];
    var closed = 0;
    await tester.pumpWidget(MaterialApp(
        home: SettingsWindow(
            modelManager: models,
            onClose: () => closed++,
            onBusyChanged: busy.add,
            initialGeneral: true)));
    await tester.pump();
    final download = find.byKey(const ValueKey('polish-download'));
    await tester.scrollUntilVisible(download, 150,
        scrollable: find
            .descendant(
                of: find.byType(ListView).first,
                matching: find.byType(Scrollable))
            .first);
    await tester.tap(download);
    await tester.pump();
    expect(models.downloads, 1);
    expect(find.textContaining('Downloading'), findsOneWidget);
    expect(busy, isNot(contains(true)));
    final done = find.widgetWithText(TextButton, 'Done');
    expect(tester.widget<TextButton>(done).onPressed, isNotNull);
    await tester.tap(done);
    expect(closed, 1);
    // 窗口关闭（组件卸载）后下载完成，不应报错
    await tester.pumpWidget(const SizedBox());
    models.gate.complete(ModelError.none);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
