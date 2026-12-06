import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../constants/capsule_colors.dart';
import '../services/language_service.dart';
import 'gradient_text_flow.dart';

/// 胶囊文本预览组件
/// Story 3-2: 胶囊 UI 组件
/// Story 3-3: 新增 isProcessing 支持处理中样式
/// Story 3-7: 新增 isError 支持点击复制错误信息
class CapsuleTextPreview extends StatefulWidget {
  const CapsuleTextPreview({
    super.key,
    required this.text,
    this.showHint = true,
    this.hintText = '正在聆听...',
    this.isProcessing = false,
    this.isError = false,
    this.trailingHint,
    this.polishPartial,
    this.polishHint,
  });

  /// 显示的文本内容
  final String text;

  /// 是否显示提示文字 (text 为空时)
  final bool showHint;

  /// 提示文字内容
  final String hintText;

  /// 是否处于处理中状态 (AC6: 文字颜色降低透明度)
  final bool isProcessing;

  /// Story 3-7: 是否处于错误状态 (支持点击复制)
  final bool isError;

  /// 提示文字后的次要操作提示 (如 "Esc 取消")，仅在显示提示文字时出现
  final String? trailingHint;

  /// 润色中的模型输出；非 null 时 text 显示为暗色上行，本字段显示在下一行
  final String? polishPartial;

  /// 润色中 polishPartial 为空时显示的阶段提示 (如 "正在润色…")
  final String? polishHint;

  /// 润色输出单行最多显示的尾部字数 (超出时显示最新生成的部分)
  static const int polishTailChars = 20;

  @override
  State<CapsuleTextPreview> createState() => _CapsuleTextPreviewState();
}

class _CapsuleTextPreviewState extends State<CapsuleTextPreview> {
  bool _showCopied = false;

  Future<void> _copyToClipboard() async {
    final textToCopy =
        widget.text.isEmpty && widget.showHint ? widget.hintText : widget.text;

    await Clipboard.setData(ClipboardData(text: textToCopy));

    setState(() => _showCopied = true);

    // 1.5 秒后恢复原文本
    Future.delayed(const Duration(milliseconds: 1500), () {
      if (mounted) {
        setState(() => _showCopied = false);
      }
    });
  }

  Widget _buildPolishing(String partial) {
    final tail = partial.length > CapsuleTextPreview.polishTailChars
        ? '…${partial.substring(partial.length - CapsuleTextPreview.polishTailChars)}'
        : partial;
    final showHint = partial.isEmpty;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          widget.text,
          style: CapsuleTextStyles.processingText.copyWith(fontSize: 14),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.left,
        ),
        const SizedBox(height: 4),
        Text(
          showHint ? (widget.polishHint ?? '') : tail,
          style: (showHint
                  ? CapsuleTextStyles.hintText
                  : CapsuleTextStyles.primaryText)
              .copyWith(fontSize: 16),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.left,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final partial = widget.polishPartial;
    if (partial != null) return _buildPolishing(partial);

    final displayText =
        widget.text.isEmpty && widget.showHint ? widget.hintText : widget.text;
    final isHint = widget.text.isEmpty && widget.showHint;

    // 确定文字样式: 处理中 > 提示 > 主文字
    TextStyle style;
    if (widget.isProcessing) {
      style = CapsuleTextStyles.processingText;
    } else if (isHint) {
      style = CapsuleTextStyles.hintText;
    } else {
      style = CapsuleTextStyles.primaryText;
    }

    // Story 3-7: 错误状态下显示复制提示或原文本
    // Story 3-8: 使用国际化文本
    final lang = LanguageService.instance;
    final finalText = _showCopied ? lang.tr('notify_copied') : displayText;
    final finalStyle =
        _showCopied ? style.copyWith(color: Colors.green.shade300) : style;

    // Story 3-7: 错误状态下可点击复制
    if (widget.isError) {
      return MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: _copyToClipboard,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  finalText,
                  style: finalStyle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.left,
                ),
              ),
              if (!_showCopied) ...[
                const SizedBox(width: 6),
                Text(
                  lang.tr('copy'),
                  style: TextStyle(
                    fontSize: 12,
                    color: style.color?.withOpacity(0.6),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    // 识别文本使用渐变文字流效果（非 hint、非 processing、非 error）
    final useGradientFlow = !isHint && !widget.isProcessing && !widget.isError;

    if (useGradientFlow && widget.text.isNotEmpty) {
      return GradientTextFlowWithFade(
        text: widget.text,
        baseColor: CapsuleColors.textWhite,
        maxFontSize: 18.0,
        minFontSize: 11.0,
        maxOpacity: 1.0,
        minOpacity: 0.35,
        visibleCharCount: 25,
        fadeWidth: 20.0,
      );
    }

    final hintLabel = Text(
      displayText,
      style: style,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      textAlign: TextAlign.left,
    );

    final trailing = widget.trailingHint;
    if (isHint && !widget.isProcessing && trailing != null) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(child: hintLabel),
          const SizedBox(width: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(4),
              border: Border.all(
                color: CapsuleColors.textHint.withValues(alpha: 0.5),
              ),
            ),
            child: Text(
              trailing,
              maxLines: 1,
              style: TextStyle(
                fontSize: 11,
                height: 1.0,
                color: CapsuleColors.textHint.withValues(alpha: 0.8),
              ),
            ),
          ),
        ],
      );
    }

    return hintLabel;
  }
}
