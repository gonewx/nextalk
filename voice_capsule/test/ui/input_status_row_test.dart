import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/settings_service.dart';
import 'package:voice_capsule/services/text_injection_service.dart';
import 'package:voice_capsule/ui/settings/input_status_row.dart';

void main() {
  testWidgets('当前可用通道和上一次实际结果分开显示，重新检测可恢复', (tester) async {
    var listener = false;
    TextInjectionService.lastSubmission =
        (backend: 'none', outcome: Delivery.manual, reason: 'focus.missing');
    addTearDown(() => TextInjectionService.lastSubmission = null);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: InputStatusRow(
      isZh: true,
      mode: InjectionMode.auto,
      authorized: false,
      probe: () async => {
        'desktop': 'GNOME',
        'session': 'Wayland',
        'fcitxStatus': listener ? 'listening' : 'stale',
        'inputHelper': true,
        'remoteDesktopKeyboard': true
      },
    ))));
    await tester.pumpAndSettle();
    expect(find.textContaining('无监听'), findsOneWidget);
    expect(find.textContaining('授权键盘'), findsOneWidget);
    listener = true;
    await tester.tap(find.byTooltip('重新检测'));
    await tester.pumpAndSettle();
    expect(find.textContaining('插件正在监听'), findsOneWidget);
    expect(find.textContaining('无法确认输入焦点'), findsOneWidget);
  });

  testWidgets('焦点查询超时和多个活动窗口分别说明', (tester) async {
    addTearDown(() => TextInjectionService.lastSubmission = null);
    for (final (reason, text) in [
      ('focus.timeout', '查询活动窗口超时'),
      ('focus.ambiguous', '找到多个活动窗口'),
    ]) {
      TextInjectionService.lastSubmission =
          (backend: 'none', outcome: Delivery.manual, reason: reason);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: InputStatusRow(
        key: ValueKey(reason),
        isZh: true,
        mode: InjectionMode.auto,
        authorized: false,
        probe: () async => {'fcitxStatus': 'listening'},
      ))));
      await tester.pumpAndSettle();
      expect(find.textContaining(text), findsOneWidget);
    }
  });

  testWidgets('输入位置已改变时说明没有发送，中英文都有', (tester) async {
    addTearDown(() => TextInjectionService.lastSubmission = null);
    TextInjectionService.lastSubmission =
        (backend: 'fcitx5', outcome: Delivery.moved, reason: 'focus.changed');
    for (final (isZh, text) in [
      (true, 'Fcitx5 · 输入位置已改变，未发送'),
      (false, 'Fcitx5 · Focus moved, not sent'),
    ]) {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: InputStatusRow(
        key: ValueKey(isZh),
        isZh: isZh,
        mode: InjectionMode.auto,
        authorized: false,
        probe: () async => {'fcitxStatus': 'listening'},
      ))));
      await tester.pumpAndSettle();
      expect(find.textContaining(text), findsOneWidget);
    }
  });

  testWidgets('只在可以恢复且插件缺失时显示启动按钮', (tester) async {
    for (final (status, recoverable, shown) in [
      ('missing', true, true),
      ('stale', true, true),
      ('missing', false, false),
      ('stale', false, false),
      ('unknown', true, false),
      ('listening', true, false),
    ]) {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: InputStatusRow(
        key: ValueKey('$status$recoverable'),
        isZh: true,
        mode: InjectionMode.auto,
        authorized: false,
        probe: () async =>
            {'fcitxStatus': status, 'fcitxRecoverable': recoverable},
      ))));
      await tester.pumpAndSettle();
      expect(find.text('启动 Fcitx5'), shown ? findsOneWidget : findsNothing,
          reason: '$status $recoverable');
    }
  });
}
