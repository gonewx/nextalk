import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/l10n/app_localizations.dart';
import 'package:voice_capsule/services/model_manager.dart';
import 'package:voice_capsule/state/init_state.dart';
import 'package:voice_capsule/ui/init_wizard/download_progress.dart';

Widget buildTestWidget(Widget child) {
  return MaterialApp(home: Scaffold(body: Center(child: child)));
}

void main() {
  testWidgets('大字体、窄窗口、中英文都放得下按钮', (tester) async {
    for (final locale in const [Locale('zh'), Locale('en')]) {
      for (final width in [320.0, 480.0]) {
        tester.view.physicalSize = Size(width, 1600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        for (final state in [
          InitStateData.downloading(progress: .4, downloaded: 1, total: 2),
          InitStateData.error(ModelError.networkError),
        ]) {
          await tester.pumpWidget(MaterialApp(
              locale: locale,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: const TextScaler.linear(2)),
                  child: child!),
              home: Scaffold(
                  body: DownloadProgress(
                      state: state,
                      onSwitchToManual: () {},
                      onCancel: () {},
                      onRetry: () {}))));
          await tester.pump();
          expect(tester.takeException(), isNull, reason: '$locale $width');
        }
      }
    }
  });

  testWidgets('cancelling shows feedback and disables repeated actions',
      (tester) async {
    var actions = 0;
    await tester.pumpWidget(buildTestWidget(DownloadProgress(
      state: const InitStateData(
          phase: InitPhase.downloading, progress: .2, statusMessage: '下载模型文件'),
      cancelling: true,
      onCancel: () => actions++,
      onSwitchToManual: () => actions++,
    )));
    expect(find.textContaining('正在取消'), findsOneWidget);
    expect(
        tester
            .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator))
            .value,
        isNull);
    for (final button
        in tester.widgetList<TextButton>(find.byType(TextButton))) {
      expect(button.onPressed, isNull);
    }
    expect(actions, 0);
  });

  group('DownloadProgress Tests', () {
    testWidgets('displays progress percentage', (tester) async {
      await tester.pumpWidget(buildTestWidget(
        DownloadProgress(
          state: InitStateData.downloading(
            progress: 0.45,
            downloaded: 68 * 1024 * 1024,
            total: 150 * 1024 * 1024,
          ),
          onSwitchToManual: () {},
          onCancel: () {},
        ),
      ));

      expect(find.text('45.0%'), findsOneWidget);
    });

    testWidgets('displays download size', (tester) async {
      await tester.pumpWidget(buildTestWidget(
        DownloadProgress(
          state: InitStateData.downloading(
            progress: 0.45,
            downloaded: 68 * 1024 * 1024,
            total: 150 * 1024 * 1024,
          ),
          onSwitchToManual: () {},
          onCancel: () {},
        ),
      ));

      expect(find.textContaining('68MB'), findsOneWidget);
      expect(find.textContaining('150MB'), findsOneWidget);
    });

    testWidgets('has progress indicator', (tester) async {
      await tester.pumpWidget(buildTestWidget(
        DownloadProgress(
          state: InitStateData.downloading(
            progress: 0.45,
            downloaded: 68 * 1024 * 1024,
            total: 150 * 1024 * 1024,
          ),
          onSwitchToManual: () {},
          onCancel: () {},
        ),
      ));

      expect(find.byType(LinearProgressIndicator), findsOneWidget);
    });

    testWidgets('has switch to manual button', (tester) async {
      await tester.pumpWidget(buildTestWidget(
        DownloadProgress(
          state: InitStateData.downloading(
            progress: 0.45,
            downloaded: 68 * 1024 * 1024,
            total: 150 * 1024 * 1024,
          ),
          onSwitchToManual: () {},
          onCancel: () {},
        ),
      ));

      expect(find.textContaining('手动安装'), findsOneWidget);
    });

    testWidgets('has cancel button', (tester) async {
      await tester.pumpWidget(buildTestWidget(
        DownloadProgress(
          state: InitStateData.downloading(
            progress: 0.45,
            downloaded: 68 * 1024 * 1024,
            total: 150 * 1024 * 1024,
          ),
          onSwitchToManual: () {},
          onCancel: () {},
        ),
      ));

      expect(find.textContaining('取消'), findsOneWidget);
    });

    testWidgets('switch to manual callback works', (tester) async {
      var switched = false;
      await tester.pumpWidget(buildTestWidget(
        DownloadProgress(
          state: InitStateData.downloading(
            progress: 0.45,
            downloaded: 68 * 1024 * 1024,
            total: 150 * 1024 * 1024,
          ),
          onSwitchToManual: () => switched = true,
          onCancel: () {},
        ),
      ));

      await tester.tap(find.textContaining('手动安装'));
      await tester.pump();

      expect(switched, true);
    });

    testWidgets('cancel callback works', (tester) async {
      var cancelled = false;
      await tester.pumpWidget(buildTestWidget(
        DownloadProgress(
          state: InitStateData.downloading(
            progress: 0.45,
            downloaded: 68 * 1024 * 1024,
            total: 150 * 1024 * 1024,
          ),
          onSwitchToManual: () {},
          onCancel: () => cancelled = true,
        ),
      ));

      await tester.tap(find.textContaining('取消'));
      await tester.pump();

      expect(cancelled, true);
    });

    testWidgets('shows retry button on error', (tester) async {
      await tester.pumpWidget(buildTestWidget(
        DownloadProgress(
          state: InitStateData.error(ModelError.networkError),
          onSwitchToManual: () {},
          onCancel: () {},
          onRetry: () {},
        ),
      ));

      expect(find.textContaining('重试'), findsOneWidget);
    });

    testWidgets('shows error message on error', (tester) async {
      await tester.pumpWidget(buildTestWidget(
        DownloadProgress(
          state: InitStateData.error(ModelError.networkError),
          onSwitchToManual: () {},
          onCancel: () {},
          onRetry: () {},
        ),
      ));

      expect(find.textContaining('网络错误'), findsOneWidget);
    });
  });
}
