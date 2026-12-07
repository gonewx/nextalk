import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show OverflowBoxFit;
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../constants/capsule_colors.dart';
import '../services/language_service.dart';
import '../services/polish/polish_service.dart';
import '../state/capsule_state.dart';
import 'voice_orb.dart';

/// 是否有内容要用卡片显示；没有时只显示圆点
bool hasCardContent(CapsuleStateData data) {
  return switch (data.state) {
    CapsuleState.idle || CapsuleState.warmingUp => false,
    CapsuleState.polishing ||
    CapsuleState.copiedToClipboard ||
    CapsuleState.error =>
      true,
    _ => data.recognizedText.trim().isNotEmpty,
  };
}

/// 语音窗口的全部内容：没有内容时是圆点，有内容时是左侧带圆点的卡片
///
/// 向下展开时以窗口顶部为基准，[expandUpward] 为真时以窗口底部为基准，
/// 窗口放大前后圆点在屏幕上的位置基本不变。
class VoicePanel extends StatelessWidget {
  const VoicePanel({
    super.key,
    required this.data,
    required this.translateTarget,
    this.actions,
    this.expandUpward = false,
    this.onRegionChanged,
  });

  final CapsuleStateData data;

  /// 设置里的翻译目标语言，用作译文行的标签
  final String translateTarget;

  /// 错误状态的操作按钮，放在卡片内
  final Widget? actions;

  /// 窗口向上展开，卡片贴窗口底部
  final bool expandUpward;

  /// 每次排版后报告圆点或卡片在窗口内的范围，用来限制鼠标点击区域
  final ValueChanged<Rect>? onRegionChanged;

  static const Key cardKey = ValueKey('voice-card');

  static const double cardWidth = 380;

  /// 向上展开时卡片下方留给阴影的空间
  static const double cardBottomMargin = 24;

  @override
  Widget build(BuildContext context) {
    // 再大就放不进 280 高的窗口
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.2,
      child: _Panel(
        data: data,
        translateTarget: translateTarget,
        actions: actions,
        expandUpward: expandUpward,
        onRegionChanged: onRegionChanged,
      ),
    );
  }
}

// 尺寸取自原型
const double _fontSize = 17;
const double _doneFontSize = 14;
const double _lineHeight = 26;
const int _maxLines = 3;
const EdgeInsets _cardPadding = EdgeInsets.fromLTRB(70, 16, 18, 10);
const double _labelGap = 10;
const double _maxLabelWidth = 84;
const double _tickWidth = 16;

/// 圆点单独显示和在卡片内的画布边长
const double _orbSize = 150;
const double _dockedOrbSize = 75;

/// 圆点接收鼠标的范围：本体约 60，大音量时更大，不含扩散的光波
const double _dotHitSize = 96;

/// 圆点中心到卡片左边的距离
const double _dockedOrbX = 36;

/// 圆点窗口高度的一半，放大后圆点到基准边的距离不变
const double _dotCenter = 60;

/// 字体放大后的行高
double _scaledLineHeight(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(_fontSize) / _fontSize * _lineHeight;

bool _reducedMotion(BuildContext context) =>
    MediaQuery.disableAnimationsOf(context);

/// 固定行高的文字样式，emoji 和回退字体不会撑高某一行
TextStyle _textStyle(double size, Color color) => TextStyle(
      color: color,
      fontSize: size,
      height: _lineHeight / size,
      fontWeight: FontWeight.w400,
      letterSpacing: 0,
    );

StrutStyle _strut(double size) => StrutStyle(
    fontSize: size, height: _lineHeight / size, forceStrutHeight: true);

class _Panel extends StatefulWidget {
  const _Panel({
    required this.data,
    required this.translateTarget,
    required this.actions,
    required this.expandUpward,
    required this.onRegionChanged,
  });

  final CapsuleStateData data;
  final String translateTarget;
  final Widget? actions;
  final bool expandUpward;
  final ValueChanged<Rect>? onRegionChanged;

  @override
  State<_Panel> createState() => _PanelState();
}

class _PanelState extends State<_Panel> with SingleTickerProviderStateMixin {
  static const _dockCurve = Cubic(.3, 1.1, .4, 1);
  static const _flipCurve = Cubic(.2, 1.25, .35, 1);

  // preserve：系统减少动画时仍保留淡入
  late final AnimationController _open = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 340),
    animationBehavior: AnimationBehavior.preserve,
    value: hasCardContent(widget.data) ? 1 : 0,
  );
  late final Animation<double> _opacity =
      CurvedAnimation(parent: _open, curve: const Interval(0, 140 / 340));

  /// 展开前已经有圆点，需要从中间移过去
  bool _fromDot = false;

  /// 等本帧结束后报告的范围
  Rect? _region;

  void _onLayout(Rect region) {
    if (widget.onRegionChanged == null) return;
    if (_region == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final region = _region!;
        _region = null;
        if (mounted) widget.onRegionChanged?.call(region);
      });
    }
    _region = region;
  }

  @override
  void didUpdateWidget(_Panel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final hasCard = hasCardContent(widget.data);
    if (hasCard == hasCardContent(oldWidget.data)) return;
    if (hasCard) {
      _fromDot = orbPhaseFor(oldWidget.data) != null;
      _open.forward(from: 0);
    } else {
      // 收起不做动画：窗口隐藏时动画会停住，下次显示会闪出旧文字
      _open.value = 0;
    }
  }

  @override
  void dispose() {
    _open.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final data = widget.data;
    final phase = orbPhaseFor(data);
    if (phase == null) return const SizedBox.shrink();
    final hasCard = hasCardContent(data);
    final reduced = _reducedMotion(context);

    double dock() {
      if (!hasCard) return 0;
      if (reduced || !_fromDot) return 1;
      return _dockCurve.transform(_open.value);
    }

    return CustomMultiChildLayout(
      delegate: _PanelLayout(
        animation: _open,
        dock: dock,
        upward: widget.expandUpward,
        dockedOrbY: _cardPadding.top + _scaledLineHeight(context) / 2,
        onLayout: _onLayout,
      ),
      children: [
        if (hasCard)
          LayoutId(
            id: _PanelSlot.card,
            child: FadeTransition(
              opacity: _opacity,
              child: AnimatedBuilder(
                animation: _open,
                builder: (context, child) => Transform(
                  alignment: widget.expandUpward
                      ? Alignment.bottomCenter
                      : Alignment.topCenter,
                  transform: _flip(reduced ? 1 : _flipCurve.transform(_open.value)),
                  child: child,
                ),
                child: _VoiceCard(
                  key: VoicePanel.cardKey,
                  data: data,
                  phase: phase,
                  translateTarget: widget.translateTarget,
                  actions: widget.actions,
                ),
              ),
            ),
          ),
        LayoutId(
          id: _PanelSlot.orb,
          child: _DragArea(
            child: AnimatedBuilder(
              animation: _open,
              builder: (context, _) => VoiceOrb(
                phase: phase,
                size: lerpDouble(_orbSize, _dockedOrbSize, dock())!,
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 卡片以靠近圆点的一边为轴翻开，[t] 为 1 时没有变换
  Matrix4 _flip(double t) {
    if (t == 1) return Matrix4.identity();
    final angle = 38 * math.pi / 180 * (1 - t);
    return Matrix4.identity()
      ..setEntry(3, 2, 1 / 900)
      ..rotateX(widget.expandUpward ? -angle : angle)
      ..multiply(Matrix4.diagonal3Values(
          lerpDouble(.5, 1, t)!, lerpDouble(.4, 1, t)!, 1));
  }
}

enum _PanelSlot { card, orb }

/// 卡片高度不受窗口限制，窗口还没放大时多出的部分由窗口裁掉
class _PanelLayout extends MultiChildLayoutDelegate {
  _PanelLayout({
    required Animation<double> animation,
    required this.dock,
    required this.upward,
    required this.dockedOrbY,
    required this.onLayout,
  }) : super(relayout: animation);

  /// 圆点从中间 (0) 到卡片左侧 (1) 的进度
  final double Function() dock;
  final bool upward;

  /// 卡片内圆点中心到卡片顶部的距离，与第一行文字对齐
  final double dockedOrbY;

  /// 圆点或卡片所在的范围
  final ValueChanged<Rect> onLayout;

  @override
  void performLayout(Size size) {
    var orb = Offset(size.width / 2, upward ? size.height - _dotCenter : _dotCenter);
    var region = Rect.fromCircle(center: orb, radius: _dotHitSize / 2);
    if (hasChild(_PanelSlot.card)) {
      final card = layoutChild(_PanelSlot.card,
          const BoxConstraints.tightFor(width: VoicePanel.cardWidth));
      final origin = Offset(
        (size.width - card.width) / 2,
        upward
            ? size.height - VoicePanel.cardBottomMargin - card.height
            : _dotCenter - dockedOrbY,
      );
      positionChild(_PanelSlot.card, origin);
      region = origin & card;
      orb = Offset.lerp(orb, origin + Offset(_dockedOrbX, dockedOrbY), dock())!;
    }
    final orbSize = layoutChild(_PanelSlot.orb, const BoxConstraints());
    positionChild(_PanelSlot.orb, orb - orbSize.center(Offset.zero));
    onLayout(region);
  }

  // dock 是随组件更新的闭包，无法比较；卡片约束不变时不会重新排版
  @override
  bool shouldRelayout(_PanelLayout oldDelegate) => true;
}

class _RowData {
  const _RowData({
    required this.id,
    required this.text,
    this.label,
    this.done = false,
    this.ticked = false,
    this.waiting = false,
  });

  final String id;
  final String text;
  final String? label;

  /// 已完成：暗色小字，一行
  final bool done;
  final bool ticked;

  /// 还没出字，显示的是提示
  final bool waiting;
}

class _VoiceCard extends StatefulWidget {
  const _VoiceCard({
    super.key,
    required this.data,
    required this.phase,
    required this.translateTarget,
    required this.actions,
  });

  final CapsuleStateData data;
  final OrbPhase phase;
  final String translateTarget;
  final Widget? actions;

  @override
  State<_VoiceCard> createState() => _VoiceCardState();
}

class _VoiceCardState extends State<_VoiceCard> {
  /// 卡片已经显示过，之后加在下面的行才需要展开动画
  bool _shown = false;

  @override
  void didUpdateWidget(_VoiceCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    _shown = true;
  }

  @override
  Widget build(BuildContext context) {
    // 底板、文字、圆点各自重绘，互不牵连
    return Stack(
      children: [
        Positioned.fill(
          child: RepaintBoundary(
            child: TweenAnimationBuilder<Color?>(
              tween: ColorTween(end: _glowFor(widget.phase)),
              duration: const Duration(milliseconds: 400),
              builder: (context, glow, _) =>
                  CustomPaint(painter: _CardPainter(glow!)),
            ),
          ),
        ),
        // 拖动区垫在内容下面，按钮不在它里面
        const Positioned.fill(child: _DragArea(child: SizedBox.expand())),
        RepaintBoundary(
          child: Padding(
            padding: _cardPadding,
            child: widget.data.state == CapsuleState.error
                ? _buildError()
                : IgnorePointer(child: _buildRows(context)),
          ),
        ),
      ],
    );
  }

  Widget _buildError() {
    final actions = widget.actions;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _DragArea(
          child: _ErrorMessage(
            message: widget.data.displayMessage,
            // 剪贴板里可能是刚复制的文字，点提示不能覆盖它
            copyable: widget.data.errorType != CapsuleErrorType.textIncomplete,
          ),
        ),
        if (actions != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Align(
              alignment: Alignment.centerRight,
              // 三个英文按钮在放大字体时也要排得下
              child: MediaQuery.withClampedTextScaling(
                  maxScaleFactor: 1.1, child: actions),
            ),
          )
        else
          const SizedBox(height: 6),
      ],
    );
  }

  Widget _buildRows(BuildContext context) {
    final rows = _rows();
    final labelWidth = _labelWidth(context, rows);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, row) in rows.indexed)
          _CardRow(
            key: ValueKey(row.id),
            row: row,
            labelWidth: labelWidth,
            unfold: _shown && i > 0,
          ),
        const SizedBox(height: 4),
        _buildFooter(),
      ],
    );
  }

  List<_RowData> _rows() {
    final lang = LanguageService.instance;
    final data = widget.data;
    final original = data.recognizedText.trim();
    if (data.state != CapsuleState.polishing) {
      return [if (original.isNotEmpty) _RowData(id: 'original', text: original)];
    }
    final translating = data.polishStage == PolishStage.translating;
    final partial = data.polishPartial.trim();
    final polished = translating ? data.polished.trim() : partial;
    return [
      _RowData(
        id: 'original',
        label: lang.tr('card_original'),
        text: original,
        done: true,
      ),
      if (!translating || polished.isNotEmpty)
        _RowData(
          id: 'polished',
          label: lang.tr('card_polished'),
          text: polished.isEmpty ? lang.tr('polishing_hint') : polished,
          waiting: polished.isEmpty,
          done: translating,
          ticked: translating,
        ),
      if (translating)
        _RowData(
          id: 'translated',
          label: translateTargetLabel(widget.translateTarget, isZh: lang.isZh),
          text: partial.isEmpty ? lang.tr('translating_hint') : partial,
          waiting: partial.isEmpty,
        ),
    ];
  }

  /// 各行标签同宽，取最宽的一个；自定义语言名称过长时省略，不挤掉译文
  double _labelWidth(BuildContext context, List<_RowData> rows) {
    var width = 0.0;
    for (final row in rows) {
      if (row.label == null) continue;
      final painter = TextPainter(
        text: TextSpan(
            text: row.label,
            style: DefaultTextStyle.of(context).style.merge(_labelStyle)),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
      )..layout();
      width = math.max(width, painter.width);
      painter.dispose();
    }
    return math.min(width.ceilToDouble(), _maxLabelWidth);
  }

  Widget _buildFooter() {
    final lang = LanguageService.instance;
    if (widget.data.state == CapsuleState.copiedToClipboard) {
      return Text(
        lang.tr('clipboard_paste_hint'),
        style: const TextStyle(
            color: CapsuleColors.success, fontSize: 13, height: 1.5, letterSpacing: 0),
      );
    }
    // 收尾 (processing) 期间 Esc 仍会放弃本次输入，所以提示保留
    return Text(
      lang.tr(widget.data.state == CapsuleState.polishing
          ? 'esc_use_original_hint'
          : 'esc_cancel_hint'),
      textAlign: TextAlign.right,
      style: const TextStyle(
          color: CapsuleColors.textHint, fontSize: 12, height: 1.6, letterSpacing: 0),
    );
  }
}

final TextStyle _labelStyle = _textStyle(13, CapsuleColors.textHint);

/// 一行内容：标签、文字、完成标记
class _CardRow extends StatefulWidget {
  const _CardRow({
    super.key,
    required this.row,
    required this.labelWidth,
    required this.unfold,
  });

  final _RowData row;
  final double labelWidth;

  /// 首次出现时像折页一样展开
  final bool unfold;

  @override
  State<_CardRow> createState() => _CardRowState();
}

class _CardRowState extends State<_CardRow> with TickerProviderStateMixin {
  static const _unfoldCurve = Cubic(.2, 1.1, .4, 1);

  late final AnimationController _unfold = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 300),
    animationBehavior: AnimationBehavior.preserve,
    value: widget.unfold ? 0 : 1,
  );

  /// 从当前内容 (0) 收成已完成的一行 (1)
  late final AnimationController _settle = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 240),
    value: widget.row.done ? 1 : 0,
  );

  /// 收起前的高度
  double _fromHeight = 0;

  /// 收起前没有标签，标签要跟着滑出
  bool _labelAppears = false;

  @override
  void initState() {
    super.initState();
    if (widget.unfold) _unfold.forward();
  }

  @override
  void didUpdateWidget(_CardRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    final done = widget.row.done;
    if (done == oldWidget.row.done) return;
    if (!done || _reducedMotion(context)) {
      _settle.value = done ? 1 : 0;
      return;
    }
    _fromHeight = (context.findRenderObject()! as RenderBox).size.height;
    _labelAppears = oldWidget.row.label == null;
    _settle.forward(from: 0);
  }

  @override
  void dispose() {
    _unfold.dispose();
    _settle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduced = _reducedMotion(context);
    return AnimatedBuilder(
      animation: _unfold,
      builder: (context, child) {
        final t = _unfold.value;
        if (t == 1) return _frame(1, 1, 0, child!);
        return _frame(
          const Interval(0, 200 / 300).transform(t),
          reduced ? 1 : const Interval(0, 260 / 300, curve: Curves.easeOut).transform(t),
          reduced ? 0 : 55 * math.pi / 180 * (1 - _unfoldCurve.transform(t)),
          child!,
        );
      },
      child: AnimatedBuilder(
        animation: _settle,
        builder: (context, _) =>
            _buildContent(context, Curves.ease.transform(_settle.value)),
      ),
    );
  }

  Widget _frame(double opacity, double height, double angle, Widget child) {
    return ClipRect(
      child: Align(
        alignment: Alignment.topLeft,
        heightFactor: height,
        child: Opacity(
          opacity: opacity,
          child: Transform(
            alignment: Alignment.topCenter,
            transform: angle == 0
                ? Matrix4.identity()
                : (Matrix4.identity()
                  ..setEntry(3, 2, 1 / 500)
                  ..rotateX(angle)),
            child: child,
          ),
        ),
      ),
    );
  }

  Widget _buildContent(BuildContext context, double settled) {
    final row = widget.row;
    final lineHeight = _scaledLineHeight(context);
    final label = _labelAppears ? settled : 1.0;
    return ConstrainedBox(
      // 高度从原来的几行平滑收到一行
      constraints: BoxConstraints(
          minHeight: row.done && settled < 1
              ? lerpDouble(_fromHeight, lineHeight, settled)!
              : 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (row.label != null) ...[
            SizedBox(
              width: widget.labelWidth * label,
              child: Text(
                row.label!,
                maxLines: 1,
                softWrap: false,
                overflow: label < 1 ? TextOverflow.clip : TextOverflow.ellipsis,
                style: _labelStyle,
                strutStyle: _strut(13),
              ),
            ),
            SizedBox(width: _labelGap * label),
          ],
          Expanded(
            child: row.done
                ? _buildDone(settled)
                : _LatestLines(
                    text: row.text,
                    maxHeight: lineHeight * _maxLines,
                    color: row.waiting
                        ? CapsuleColors.textHint
                        : CapsuleColors.textWhite,
                  ),
          ),
          if (row.ticked)
            SizedBox(
              width: (_tickWidth + 4) * settled,
              height: lineHeight,
              child: Opacity(
                opacity: settled,
                child: const Align(
                  alignment: Alignment.centerRight,
                  child: Icon(Icons.check_rounded,
                      size: _tickWidth, color: CapsuleColors.success),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildDone(double settled) {
    final size = lerpDouble(_fontSize, _doneFontSize, settled)!;
    return Text(
      _firstLine(widget.row.text),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: _textStyle(
          size, CapsuleColors.textWhite.withValues(alpha: 1 - .38 * settled)),
      strutStyle: _strut(size),
    );
  }

  /// 一行放不下这么多字，后面的不用参与排版
  static const int _firstLineChars = 200;

  static String _firstLine(String text) => text.characters
      .take(_firstLineChars)
      .toString()
      .replaceAll(RegExp(r'\s+'), ' ');
}

/// 最多显示 [maxHeight] 高，更长时显示末尾
///
/// 整段文字只排版一次并贴底裁切：行高固定，裁切总在行边界上，不会切坏字符；
/// 换行从头计算，追加文字时已有的行不变。
class _LatestLines extends StatelessWidget {
  const _LatestLines(
      {required this.text, required this.maxHeight, required this.color});

  final String text;
  final double maxHeight;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return ClipRect(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: OverflowBox(
          fit: OverflowBoxFit.deferToChild,
          alignment: Alignment.bottomLeft,
          minHeight: 0,
          maxHeight: double.infinity,
          child: Text(
            text,
            style: _textStyle(_fontSize, color),
            strutStyle: _strut(_fontSize),
          ),
        ),
      ),
    );
  }
}

/// 拖动时移动窗口
///
/// 不用 window_manager 的 DragToMoveArea：它双击会最大化窗口，里面的单击还要等
/// 双击判定 (300 ms)。
class _DragArea extends StatelessWidget {
  const _DragArea({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => GestureDetector(
        behavior: HitTestBehavior.translucent,
        // 只有拖动一种手势时，按下还没移动就算开始拖动
        onTap: () {},
        onPanStart: (_) => windowManager.startDragging(),
        child: child,
      );
}

/// 错误信息，[copyable] 时点击复制
class _ErrorMessage extends StatefulWidget {
  const _ErrorMessage({required this.message, required this.copyable});

  final String message;
  final bool copyable;

  @override
  State<_ErrorMessage> createState() => _ErrorMessageState();
}

class _ErrorMessageState extends State<_ErrorMessage> {
  Timer? _copiedTimer;

  bool get _copied => _copiedTimer != null;

  @override
  void didUpdateWidget(_ErrorMessage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.message != oldWidget.message) _clearCopied();
  }

  @override
  void dispose() {
    _clearCopied();
    super.dispose();
  }

  void _clearCopied() {
    _copiedTimer?.cancel();
    _copiedTimer = null;
  }

  Future<void> _copy() async {
    final message = widget.message;
    await Clipboard.setData(ClipboardData(text: message));
    if (!mounted || message != widget.message) return;
    setState(() {
      _clearCopied();
      _copiedTimer = Timer(const Duration(milliseconds: 1500),
          () => setState(() => _copiedTimer = null));
    });
  }

  @override
  Widget build(BuildContext context) {
    final lang = LanguageService.instance;
    if (!widget.copyable) {
      return Text(
        widget.message,
        maxLines: _maxLines,
        overflow: TextOverflow.ellipsis,
        style: _textStyle(_fontSize, CapsuleColors.textWhite),
        strutStyle: _strut(_fontSize),
      );
    }
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: _copy,
        child: Stack(
          children: [
            // 显示“已复制”时原文仍占位，卡片高度不变
            Visibility(
              visible: !_copied,
              maintainSize: true,
              maintainAnimation: true,
              maintainState: true,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      widget.message,
                      maxLines: _maxLines,
                      overflow: TextOverflow.ellipsis,
                      style: _textStyle(_fontSize, CapsuleColors.textWhite),
                      strutStyle: _strut(_fontSize),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    lang.tr('copy'),
                    style: _textStyle(12, CapsuleColors.textHint),
                    strutStyle: _strut(12),
                  ),
                ],
              ),
            ),
            if (_copied)
              Text(
                lang.tr('notify_copied'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _textStyle(_fontSize, CapsuleColors.success),
                strutStyle: _strut(_fontSize),
              ),
          ],
        ),
      ),
    );
  }
}

/// 圆点映在卡片上的光，录音、润色、翻译的数值取自原型的 GLOW
Color _glowFor(OrbPhase phase) => switch (phase) {
      OrbPhase.preparing => const Color.fromRGBO(255, 71, 87, 0),
      OrbPhase.recording => const Color.fromRGBO(255, 71, 87, .26),
      OrbPhase.processing => const Color.fromRGBO(255, 71, 87, .1),
      OrbPhase.polishing => const Color.fromRGBO(110, 110, 255, .28),
      OrbPhase.translating => const Color.fromRGBO(0, 190, 200, .24),
      _ => phase.base.withValues(alpha: .2),
    };

/// 卡片底板：分层阴影、描边、渐变底色、上下边缘高光和圆点的反光
class _CardPainter extends CustomPainter {
  _CardPainter(this.glow);

  final Color glow;

  static const Radius _radius = Radius.circular(20);

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final card = RRect.fromRectAndRadius(rect, _radius);

    // 原型的大阴影左右超出窗口会被切断，这里收窄并减小模糊
    canvas.drawRRect(
        card.shift(const Offset(0, 16)).deflate(12),
        Paint()
          ..color = const Color.fromRGBO(0, 0, 0, .5)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 10));
    canvas.drawRRect(
        card.shift(const Offset(0, 3)),
        Paint()
          ..color = const Color.fromRGBO(0, 0, 0, .28)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3));
    canvas.drawDRRect(card.inflate(1), card,
        Paint()..color = const Color.fromRGBO(255, 255, 255, .1));

    // CSS 160deg 渐变线
    const angle = 160 * math.pi / 180;
    final dir = Offset(math.sin(angle), -math.cos(angle));
    final half = dir * (size.width * dir.dx.abs() + size.height * dir.dy.abs()) / 2;
    canvas.drawRRect(
        card,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment(-half.dx / size.width * 2, -half.dy / size.height * 2),
            end: Alignment(half.dx / size.width * 2, half.dy / size.height * 2),
            colors: const [
              Color.fromRGBO(54, 57, 63, .96),
              Color.fromRGBO(22, 23, 26, .97),
              Color.fromRGBO(16, 17, 19, .98),
            ],
            stops: const [0, .45, 1],
          ).createShader(rect));

    canvas.save();
    canvas.clipRRect(card);
    canvas.translate(44, 36);
    canvas.scale(1, 120 / 170);
    const reach = Rect.fromLTRB(-119, -119, 119, 119);
    canvas.drawRect(
        reach,
        Paint()
          ..shader = RadialGradient(colors: [glow, glow.withValues(alpha: 0)])
              .createShader(reach));
    canvas.restore();

    Path edge(double dy) => Path.combine(PathOperation.difference,
        Path()..addRRect(card), Path()..addRRect(card.shift(Offset(0, dy))));
    canvas.drawPath(
        edge(1), Paint()..color = const Color.fromRGBO(255, 255, 255, .28));
    canvas.drawPath(edge(-1), Paint()..color = const Color.fromRGBO(0, 0, 0, .6));
  }

  @override
  bool shouldRepaint(_CardPainter oldDelegate) => oldDelegate.glow != glow;
}
