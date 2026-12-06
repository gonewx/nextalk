import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/polish_constants.dart';
import 'package:voice_capsule/services/hotkey_service.dart';
import 'package:voice_capsule/services/model_manager.dart';
import 'package:voice_capsule/ui/settings/polish_settings_section.dart';

class Saved {
  String? model;
  String? translateTo;
  bool? autoPunctuation;
  int calls = 0;
}

Widget host(
  Saved saved, {
  bool isZh = true,
  HotkeyMode mode = HotkeyMode.system,
  Set<PolishModel> downloaded = const {},
  Future<ModelError> Function(PolishModel, void Function(double))? onDownload,
  String target = 'English',
}) =>
    MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(
                child: PolishSettingsSection(
      isZh: isZh,
      model: PolishModel.qwen35_2b,
      translateTarget: target,
      autoPunctuation: true,
      hotkeyMode: mode,
      isDownloaded: downloaded.contains,
      onDownload: onDownload ?? (_, __) async => ModelError.none,
      onSave: ({model, translateTo, autoPunctuation}) async {
        saved.calls++;
        saved.model = model ?? saved.model;
        saved.translateTo = translateTo ?? saved.translateTo;
        saved.autoPunctuation = autoPunctuation ?? saved.autoPunctuation;
      },
    ))));

void main() {
  testWidgets('切换目标语言后保存新值', (tester) async {
    final saved = Saved();
    await tester.pumpWidget(host(saved));
    await tester.tap(find.byKey(const ValueKey('polish-target-dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('日本語').last);
    await tester.pumpAndSettle();
    expect(saved.translateTo, '日本語');
    expect(saved.calls, 1);
  });

  testWidgets('目标语言选项齐全且保存的值就是选项文字', (tester) async {
    expect(PolishSettingsSection.translateTargets, [
      'English',
      '日本語',
      '한국어',
      'Français',
      'Deutsch',
      'Español',
      'Русский',
      '繁體中文'
    ]);
  });

  testWidgets('已保存的自定义目标语言仍可显示', (tester) async {
    await tester.pumpWidget(host(Saved(), target: 'Italiano'));
    expect(find.text('Italiano'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切换模型与自动补标点开关会保存', (tester) async {
    final saved = Saved();
    await tester.pumpWidget(host(saved));
    await tester.tap(find.byKey(const ValueKey('polish-model-dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('0.8B').last);
    await tester.pumpAndSettle();
    expect(saved.model, '0.8b');
    await tester.tap(find.byKey(const ValueKey('polish-auto-punctuation')));
    await tester.pumpAndSettle();
    expect(saved.autoPunctuation, isFalse);
    expect(find.textContaining('仅对流式 Zipformer 生效'), findsOneWidget);
  });

  testWidgets('系统快捷键模式显示两条命令和推荐脚本写法', (tester) async {
    await tester.pumpWidget(host(Saved()));
    expect(find.textContaining('nextalk --toggle-polish'), findsOneWidget);
    expect(find.textContaining('nextalk --toggle-translate'), findsOneWidget);
    expect(
        find.textContaining('nextalk-toggle.sh toggle-polish'), findsOneWidget);
    expect(find.textContaining('nextalk-toggle.sh toggle-translate'),
        findsOneWidget);
  });

  testWidgets('Portal 模式说明可在桌面快捷键设置里修改', (tester) async {
    await tester.pumpWidget(host(Saved(), mode: HotkeyMode.portal));
    expect(find.textContaining('nextalk --toggle-polish'), findsNothing);
    expect(find.textContaining('快捷键设置'), findsOneWidget);
    await tester.pumpWidget(
        host(Saved(), mode: HotkeyMode.portal, isZh: false));
    expect(find.textContaining('shortcut settings'), findsOneWidget);
  });

  testWidgets('未下载显示下载按钮，下载中显示进度，完成后显示已下载',
      (tester) async {
    final saved = Saved();
    late void Function(double) report;
    final done = Future<ModelError>.delayed(const Duration(seconds: 1),
        () => ModelError.none);
    await tester.pumpWidget(host(saved, onDownload: (model, onProgress) {
      report = onProgress;
      return done;
    }));
    expect(find.text('未下载'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('polish-download')));
    await tester.pump();
    report(0.42);
    await tester.pump();
    expect(find.textContaining('42%'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('已下载'), findsOneWidget);
    expect(find.byKey(const ValueKey('polish-download')), findsNothing);
  });

  testWidgets('下载失败显示错误并可重试', (tester) async {
    await tester.pumpWidget(host(Saved(),
        onDownload: (_, __) async => ModelError.networkError));
    await tester.tap(find.byKey(const ValueKey('polish-download')));
    await tester.pumpAndSettle();
    expect(find.textContaining('下载失败'), findsOneWidget);
    expect(find.byKey(const ValueKey('polish-download')), findsOneWidget);
  });

  testWidgets('已下载模型不显示下载按钮', (tester) async {
    await tester.pumpWidget(
        host(Saved(), downloaded: {PolishModel.qwen35_2b}));
    expect(find.text('已下载'), findsOneWidget);
    expect(find.byKey(const ValueKey('polish-download')), findsNothing);
  });
}
