import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/services/hotkey_service.dart';
import 'package:voice_capsule/services/language_service.dart';
import 'package:voice_capsule/services/model_manager.dart';
import 'package:voice_capsule/services/settings_service.dart';
import 'package:voice_capsule/ui/settings/settings_window.dart';
import 'package:voice_capsule/ui/settings/shortcut_section.dart';
import 'package:voice_capsule/ui/settings/zipformer_section.dart';

class _Models extends ModelManager {
  @override
  bool isEngineReady(EngineType type) => true;
}

Widget _host(Widget child) =>
    MaterialApp(home: Scaffold(body: SingleChildScrollView(child: child)));

void main() {
  const commands = [
    'nextalk-toggle',
    'nextalk-toggle polish',
    'nextalk-toggle translate'
  ];

  testWidgets('手动绑定时三条命令在一起，只有一种写法，可以复制', (tester) async {
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(
        _host(const ShortcutSection(isZh: true, mode: HotkeyMode.system)));
    expect(find.textContaining('nextalk --toggle'), findsNothing);
    for (final command in commands) {
      expect(find.text(command), findsOneWidget);
      await tester.tap(find.byKey(ValueKey('copy-$command')));
      await tester.pump();
      expect(clipboard, command);
      expect(find.text('已复制'), findsOneWidget);
    }
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('已复制'), findsNothing);
  });

  testWidgets('复制后马上关闭设置，没有遗留的计时器', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (_) async => null);
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(
        _host(const ShortcutSection(isZh: true, mode: HotkeyMode.system)));
    await tester.tap(find.byKey(const ValueKey('copy-nextalk-toggle')));
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  testWidgets('桌面自动注册时显示按键，不显示命令', (tester) async {
    await tester.pumpWidget(
        _host(const ShortcutSection(isZh: true, mode: HotkeyMode.portal)));
    expect(find.textContaining('nextalk-toggle'), findsNothing);
    expect(find.text('Super+Z'), findsOneWidget);
    expect(find.text('Super+Shift+Z'), findsOneWidget);
    expect(find.text('未绑定'), findsOneWidget);
    await tester.pumpWidget(
        _host(const ShortcutSection(isZh: false, mode: HotkeyMode.portal)));
    expect(find.textContaining('shortcut settings'), findsOneWidget);
  });

  testWidgets('自动补标点：保存新值，保存失败时说明', (tester) async {
    bool? saved;
    var fail = false;
    await tester.pumpWidget(_host(ZipformerSection(
        isZh: true,
        variant: ModelType.standard,
        autoPunctuation: true,
        onVariant: (_) {},
        onSave: ({model, translateTo, autoPunctuation}) async {
          if (fail) throw StateError('yaml');
          saved = autoPunctuation;
        })));
    await tester.tap(find.byKey(const ValueKey('polish-auto-punctuation')));
    await tester.pumpAndSettle();
    expect(saved, isFalse);
    expect(find.textContaining('保存失败'), findsNothing);
    fail = true;
    await tester.tap(find.byKey(const ValueKey('polish-auto-punctuation')));
    await tester.pumpAndSettle();
    expect(find.textContaining('保存失败'), findsOneWidget);
  });

  testWidgets('模型版本的选择会传出去', (tester) async {
    ModelType? picked;
    await tester.pumpWidget(_host(ZipformerSection(
        isZh: true,
        variant: ModelType.standard,
        autoPunctuation: true,
        onVariant: (value) => picked = value,
        onSave: ({model, translateTo, autoPunctuation}) async {})));
    await tester.tap(find.byKey(const ValueKey('zipformer-variant')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('INT8').last);
    await tester.pumpAndSettle();
    expect(picked, ModelType.int8);
  });

  testWidgets('分组顺序固定，宽窗口里下拉框左右对齐', (tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    LanguageService.instance.localeNotifier.value = const Locale('zh');
    await tester.pumpWidget(MaterialApp(
        home: SettingsWindow(
            modelManager: _Models(),
            onClose: () {},
            onBusyChanged: (_) {},
            initialGeneral: true)));
    await tester.pump();
    final tops = [
      for (final title in ['通用', '快捷键', '润色与翻译', 'Zipformer 识别', '版本与更新'])
        tester.getTopLeft(find.text(title)).dy
    ];
    expect(tops, [...tops]..sort());
    final boxes = [
      for (final key in [
        'polish-model-dropdown',
        'polish-target-dropdown',
        'zipformer-variant'
      ])
        tester.getRect(find.byKey(ValueKey(key)))
    ];
    expect(boxes.map((b) => b.left).toSet(), hasLength(1));
    expect(boxes.map((b) => b.right).toSet(), hasLength(1));
  });

  testWidgets('配置文件写错时在设置窗口顶部说明，改好后消失', (tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    LanguageService.instance.localeNotifier.value = const Locale('zh');
    final error = SettingsService.instance.configParseError;
    addTearDown(() => error.value = null);
    error.value = const ConfigParseError(line: 24, message: 'Unexpected end of file.');
    await tester.pumpWidget(MaterialApp(
        home: SettingsWindow(
            modelManager: _Models(),
            onClose: () {},
            onBusyChanged: (_) {},
            initialGeneral: true)));
    await tester.pump();
    expect(find.byKey(const ValueKey('config-parse-error')), findsOneWidget);
    expect(find.textContaining('第 24 行附近格式有误'), findsOneWidget);
    error.value = null;
    await tester.pump();
    expect(find.byKey(const ValueKey('config-parse-error')), findsNothing);
  });
}
