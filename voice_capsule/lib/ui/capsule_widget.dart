import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';
import '../constants/capsule_colors.dart';
import '../constants/window_constants.dart';
import '../services/language_service.dart';
import '../services/polish/polish_service.dart';
import '../state/capsule_state.dart';
import 'capsule_text_preview.dart';
import 'cursor_blink.dart';
import 'state_indicator.dart';

/// 胶囊核心 Widget
/// Story 3-2: 胶囊 UI 组件
/// Story 3-3: 新增状态机和动画支持
class CapsuleWidget extends StatelessWidget {
  const CapsuleWidget({
    super.key,
    this.text = '',
    this.showHint = true,
    this.hintText = '正在聆听...',
    this.stateData,
  });

  /// 显示的文本内容
  final String text;

  /// 是否显示提示文字 (text 为空时)
  final bool showHint;

  /// 提示文字内容
  final String hintText;

  /// 状态数据 (Story 3-3 新增)
  /// 为 null 时使用默认的 listening 状态向后兼容
  final CapsuleStateData? stateData;

  /// 状态指示器区域尺寸
  static const double _indicatorSize = 30.0;

  /// 光标区域宽度
  static const double _cursorAreaWidth = 12.0;

  /// 内边距
  static const double _horizontalPadding = 25.0;

  @override
  Widget build(BuildContext context) {
    // 默认使用 listening 状态以保持向后兼容
    final effectiveState = stateData ?? CapsuleStateData.listening(text: text);
    final isProcessing = effectiveState.state == CapsuleState.processing;
    final isError = effectiveState.state == CapsuleState.error;
    final isPolishing = effectiveState.state == CapsuleState.polishing;
    final showCursor = effectiveState.state == CapsuleState.listening;
    final isRecording =
        showCursor || effectiveState.state == CapsuleState.warmingUp;

    // SCP-002: 胶囊内显示识别的文字（剪贴板模式时提示在胶囊外显示）
    final String displayText;
    if (isError) {
      displayText = effectiveState.displayMessage;
    } else {
      displayText = text;
    }

    return DragToMoveArea(
      // 使用 window_manager 提供的 DragToMoveArea 替代手动 GestureDetector
      // 解决 Linux 上 gdk_device_get_source 断言失败警告
      child: Center(
        child: Container(
          constraints: const BoxConstraints(
            minWidth: WindowConstants.capsuleMinWidth,
            maxWidth: WindowConstants.capsuleWidth,
          ),
          height: WindowConstants.capsuleHeight,
          decoration: BoxDecoration(
            // AC3: 背景色
            color: CapsuleColors.background,
            // AC2: 圆角
            borderRadius: BorderRadius.circular(WindowConstants.capsuleRadius),
            // AC4: 内发光描边
            border: Border.all(
              color: CapsuleColors.borderGlow,
              width: 1.5, // 与参考项目一致
            ),
            // AC5: 外部阴影
            boxShadow: const [
              BoxShadow(
                color: CapsuleColors.shadow,
                blurRadius: 20.0,
                spreadRadius: 2.0,
                offset: Offset(0, 4),
              ),
            ],
          ),
          // AC9: 内边距
          padding: const EdgeInsets.symmetric(horizontal: _horizontalPadding),
          // 允许波纹溢出胶囊边界
          clipBehavior: Clip.none,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // AC6: 左侧状态指示器区域 (Story 3-3 替换为 StateIndicator)
              StateIndicator(
                stateData: effectiveState,
                size: _indicatorSize,
              ),
              const SizedBox(width: 15), // 与参考项目一致

              // AC7: 中间文本预览区
              Flexible(
                child: CapsuleTextPreview(
                  text: displayText,
                  showHint: showHint,
                  hintText: hintText,
                  isProcessing: isProcessing,
                  isError: isError,
                  // 聆听中提示可按 Esc 取消本次输入
                  trailingHint: isRecording
                      ? LanguageService.instance.tr('esc_cancel_hint')
                      : null,
                  // 润色中：原文 (翻译阶段为润色结果) 下方追加模型输出
                  polishPartial:
                      isPolishing ? effectiveState.polishPartial : null,
                  polishHint: isPolishing
                      ? LanguageService.instance.tr(
                          effectiveState.polishStage == PolishStage.translating
                              ? 'translating_hint'
                              : 'polishing_hint')
                      : null,
                ),
              ),

              const SizedBox(width: 5), // 与参考项目一致

              // AC8: 右侧光标区 (Story 3-3 替换为 CursorBlink)
              if (showCursor)
                const CursorBlink()
              else
                const SizedBox(width: _cursorAreaWidth),
            ],
          ),
        ),
      ),
    );
  }
}
