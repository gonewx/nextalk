import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/app/nextalk_app.dart';
import 'package:voice_capsule/state/capsule_state.dart';
import 'package:voice_capsule/ui/voice_card.dart';
import 'package:voice_capsule/ui/voice_orb.dart';

import '../helpers/ready_model_manager.dart';

/// 辅助函数: 验证文本显示在卡片中
void expectTextInCard(WidgetTester tester, String text) {
  expect(
      find.descendant(
          of: find.byKey(VoicePanel.cardKey), matching: find.text(text)),
      findsOneWidget);
}

/// 辅助函数: 验证只有圆点，没有卡片和文字
void expectDotOnly(WidgetTester tester) {
  expect(find.byType(VoiceOrb), findsOneWidget);
  expect(find.byKey(VoicePanel.cardKey), findsNothing);
  expect(find.byType(Text), findsNothing);
}

void main() {
  group('NextalkApp', () {
    late StreamController<CapsuleStateData> stateController;
    late ReadyModelManager testModelManager;

    setUp(() {
      stateController = StreamController<CapsuleStateData>.broadcast();
      // 默认模拟模型已就绪，显示正常胶囊 UI
      testModelManager = ReadyModelManager();
    });

    tearDown(() async {
      await stateController.close();
    });

    testWidgets('应该正确渲染 VoicePanel', (tester) async {
      await tester.pumpWidget(NextalkApp(
        stateController: stateController,
        modelManager: testModelManager,
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.byType(VoicePanel), findsOneWidget);
    });

    testWidgets('初始状态应该是 listening (便于开发调试)', (tester) async {
      await tester.pumpWidget(NextalkApp(
        stateController: stateController,
        modelManager: testModelManager,
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // listening 状态 (无文本) 应该只显示圆点
      expectDotOnly(tester);
    });

    testWidgets('listening 状态 (无文本) 应该只显示圆点', (tester) async {
      await tester.pumpWidget(NextalkApp(
        stateController: stateController,
        modelManager: testModelManager,
      ));
      await tester.pump(); // 首帧

      stateController.add(CapsuleStateData.listening());
      await tester.pump(); // 等待状态更新
      await tester.pump(const Duration(milliseconds: 100)); // 等待动画第一帧

      expectDotOnly(tester);
    });

    testWidgets('listening 状态 (有文本) 应该显示识别文本', (tester) async {
      await tester.pumpWidget(NextalkApp(
        stateController: stateController,
        modelManager: testModelManager,
      ));
      await tester.pump();

      stateController.add(CapsuleStateData.listening(text: '你好'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expectTextInCard(tester, '你好');
    });

    testWidgets('processing 状态应该继续显示文本', (tester) async {
      await tester.pumpWidget(NextalkApp(
        stateController: stateController,
        modelManager: testModelManager,
      ));
      await tester.pump();

      stateController.add(CapsuleStateData.processing(text: '你好世界'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expectTextInCard(tester, '你好世界');
    });

    testWidgets('error 状态 (socketError) 应该显示错误消息', (tester) async {
      await tester.pumpWidget(NextalkApp(
        stateController: stateController,
        modelManager: testModelManager,
      ));
      await tester.pump();

      stateController.add(CapsuleStateData.error(CapsuleErrorType.socketError));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('Fcitx5 连接错误'), findsOneWidget);
    });

    testWidgets('error 状态 (audioInitFailed) 应该显示错误消息', (tester) async {
      await tester.pumpWidget(NextalkApp(
        stateController: stateController,
        modelManager: testModelManager,
      ));
      await tester.pump();

      stateController
          .add(CapsuleStateData.error(CapsuleErrorType.audioInitFailed));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('音频设备初始化失败'), findsOneWidget);
    });

    testWidgets('麦克风错误可以关闭', (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(NextalkApp(
        stateController: stateController,
        modelManager: testModelManager,
      ));
      for (final type in [
        CapsuleErrorType.audioNoDevice,
        CapsuleErrorType.audioDeviceBusy,
        CapsuleErrorType.audioInitFailed,
      ]) {
        stateController.add(CapsuleStateData.error(type));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('刷新检测'), findsOneWidget);
        expect(find.text('关闭'), findsOneWidget);
      }
    });

    testWidgets('状态流转: idle -> listening -> processing -> idle',
        (tester) async {
      await tester.pumpWidget(NextalkApp(
        stateController: stateController,
        modelManager: testModelManager,
      ));
      await tester.pump();

      // idle -> listening (无文本)
      stateController.add(CapsuleStateData.listening());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expectDotOnly(tester);

      // listening (有文本)
      stateController.add(CapsuleStateData.listening(text: '你好'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expectTextInCard(tester, '你好');

      // listening -> processing
      stateController.add(CapsuleStateData.processing(text: '你好世界'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expectTextInCard(tester, '你好世界');

      // processing -> idle
      stateController.add(CapsuleStateData.idle());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      // idle 状态文本清空
      expect(find.text('你好世界'), findsNothing);
    });

    testWidgets('连续的状态更新都应该显示', (tester) async {
      await tester.pumpWidget(NextalkApp(
        stateController: stateController,
        modelManager: testModelManager,
      ));
      await tester.pump();

      // 发送多个状态更新，确保订阅正常工作
      stateController.add(CapsuleStateData.listening(text: '测试1'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expectTextInCard(tester, '测试1');

      stateController.add(CapsuleStateData.listening(text: '测试2'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expectTextInCard(tester, '测试2');
    });
  });
}
