import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/l10n/app_localizations.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/ui/init_wizard/manual_install_guide.dart';

Widget buildTestWidget(Widget child) {
  return MaterialApp(home: Scaffold(body: Center(child: child)));
}

void main() {
  testWidgets('大字体、窄窗口、中英文都放得下按钮', (tester) async {
    for (final locale in const [Locale('zh'), Locale('en')]) {
      for (final width in [320.0, 480.0]) {
        tester.view.physicalSize = Size(width, 3000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(MaterialApp(
            locale: locale,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: const TextScaler.linear(2)),
                child: child!),
            home: Scaffold(
                body: SingleChildScrollView(
                    child: ManualInstallGuide(
                        onCopyLink: (_) {},
                        onOpenDirectory: () {},
                        onVerifyModel: () {},
                        onSwitchToAuto: () {},
                        engineType: EngineType.sensevoice,
                        modelUrl: 'https://example.com/${'a' * 80}.tar.bz2',
                        vadUrl: 'https://example.com/${'b' * 80}.onnx',
                        targetPath: '/home/user/.local/share/nextalk/models',
                        expectedStructure: 'models/',
                        vadExpectedStructure: 'models/vad/')))));
        await tester.pump();
        expect(tester.takeException(), isNull, reason: '$locale $width');
      }
    }
  });

  group('ManualInstallGuide Tests', () {
    // 默认测试参数
    const testEngineType = EngineType.zipformer;
    const testModelUrl = 'https://example.com/model.tar.bz2';
    const testTargetPath = '~/.local/share/nextalk/models/zipformer/';
    const testExpectedStructure = '''
zipformer/
├── encoder.onnx
├── decoder.onnx
└── tokens.txt''';

    testWidgets('displays title', (tester) async {
      await tester.pumpWidget(buildTestWidget(
        ManualInstallGuide(
          onCopyLink: (_) {},
          onOpenDirectory: () {},
          onVerifyModel: () {},
          onSwitchToAuto: () {},
          engineType: testEngineType,
          modelUrl: testModelUrl,
          targetPath: testTargetPath,
          expectedStructure: testExpectedStructure,
        ),
      ));

      expect(find.textContaining('手动安装'), findsOneWidget);
    });

    testWidgets('displays step 1 download link', (tester) async {
      await tester.pumpWidget(buildTestWidget(
        ManualInstallGuide(
          onCopyLink: (_) {},
          onOpenDirectory: () {},
          onVerifyModel: () {},
          onSwitchToAuto: () {},
          engineType: testEngineType,
          modelUrl: testModelUrl,
          targetPath: testTargetPath,
          expectedStructure: testExpectedStructure,
        ),
      ));

      expect(find.textContaining('下载'), findsWidgets);
    });

    testWidgets('displays step 2 target path', (tester) async {
      await tester.pumpWidget(buildTestWidget(
        ManualInstallGuide(
          onCopyLink: (_) {},
          onOpenDirectory: () {},
          onVerifyModel: () {},
          onSwitchToAuto: () {},
          engineType: testEngineType,
          modelUrl: testModelUrl,
          targetPath: testTargetPath,
          expectedStructure: testExpectedStructure,
        ),
      ));

      expect(find.textContaining('解压'), findsOneWidget);
    });

    testWidgets('has copy link button', (tester) async {
      await tester.pumpWidget(buildTestWidget(
        ManualInstallGuide(
          onCopyLink: (_) {},
          onOpenDirectory: () {},
          onVerifyModel: () {},
          onSwitchToAuto: () {},
          engineType: testEngineType,
          modelUrl: testModelUrl,
          targetPath: testTargetPath,
          expectedStructure: testExpectedStructure,
        ),
      ));

      expect(find.textContaining('复制链接'), findsOneWidget);
    });

    testWidgets('has open directory button', (tester) async {
      await tester.pumpWidget(buildTestWidget(
        ManualInstallGuide(
          onCopyLink: (_) {},
          onOpenDirectory: () {},
          onVerifyModel: () {},
          onSwitchToAuto: () {},
          engineType: testEngineType,
          modelUrl: testModelUrl,
          targetPath: testTargetPath,
          expectedStructure: testExpectedStructure,
        ),
      ));

      expect(find.textContaining('打开目录'), findsOneWidget);
    });

    testWidgets('has verify model button', (tester) async {
      await tester.pumpWidget(buildTestWidget(
        ManualInstallGuide(
          onCopyLink: (_) {},
          onOpenDirectory: () {},
          onVerifyModel: () {},
          onSwitchToAuto: () {},
          engineType: testEngineType,
          modelUrl: testModelUrl,
          targetPath: testTargetPath,
          expectedStructure: testExpectedStructure,
        ),
      ));

      expect(find.textContaining('检测模型'), findsOneWidget);
    });

    testWidgets('has switch to auto button', (tester) async {
      await tester.pumpWidget(buildTestWidget(
        ManualInstallGuide(
          onCopyLink: (_) {},
          onOpenDirectory: () {},
          onVerifyModel: () {},
          onSwitchToAuto: () {},
          engineType: testEngineType,
          modelUrl: testModelUrl,
          targetPath: testTargetPath,
          expectedStructure: testExpectedStructure,
        ),
      ));

      expect(find.textContaining('自动下载'), findsOneWidget);
    });

    testWidgets('copy link callback works', (tester) async {
      String? copiedUrl;
      await tester.pumpWidget(buildTestWidget(
        ManualInstallGuide(
          onCopyLink: (url) => copiedUrl = url,
          onOpenDirectory: () {},
          onVerifyModel: () {},
          onSwitchToAuto: () {},
          engineType: testEngineType,
          modelUrl: testModelUrl,
          targetPath: testTargetPath,
          expectedStructure: testExpectedStructure,
        ),
      ));

      await tester.tap(find.textContaining('复制链接'));
      await tester.pump();

      expect(copiedUrl, testModelUrl);
    });

    testWidgets('verify model callback works', (tester) async {
      var verified = false;
      await tester.pumpWidget(buildTestWidget(
        ManualInstallGuide(
          onCopyLink: (_) {},
          onOpenDirectory: () {},
          onVerifyModel: () => verified = true,
          onSwitchToAuto: () {},
          engineType: testEngineType,
          modelUrl: testModelUrl,
          targetPath: testTargetPath,
          expectedStructure: testExpectedStructure,
        ),
      ));

      await tester.tap(find.textContaining('检测模型'));
      await tester.pump();

      expect(verified, true);
    });
  });
}
