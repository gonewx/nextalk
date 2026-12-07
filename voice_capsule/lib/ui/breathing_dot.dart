import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../constants/capsule_colors.dart';
import '../services/animation_ticker_service.dart';

/// 呼吸红点组件
/// Story 3-3: 状态机与动画系统
/// 缩放取自全局 AnimationTickerService，只在动画期间占用它
class BreathingDot extends StatefulWidget {
  const BreathingDot({
    super.key,
    this.color = CapsuleColors.accentRed,
    this.size = 30.0,
    this.animate = true,
  });

  /// 圆点颜色
  final Color color;

  /// 圆点尺寸 (直径)
  final double size;

  /// 是否启用动画
  final bool animate;

  @override
  State<BreathingDot> createState() => _BreathingDotState();
}

class _BreathingDotState extends State<BreathingDot>
    with SingleTickerProviderStateMixin {
  Ticker? _ticker;
  bool _tickerCreated = false;

  /// 正在占用全局 ticker
  bool _acquired = false;

  /// 自己的 ticker 会随 TickerMode 暂停，全局的不会，需要一起放开
  void _syncGlobalTicker(bool needed) {
    if (needed == _acquired) return;
    _acquired = needed;
    final service = AnimationTickerService.instance;
    needed ? service.acquire() : service.release();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncGlobalTicker(widget.animate && TickerMode.valuesOf(context).enabled);
  }

  @override
  void initState() {
    super.initState();
    if (widget.animate) {
      _startTicker();
    }
  }

  void _startTicker() {
    if (_tickerCreated) {
      // Ticker 已创建，只需重新启动
      _ticker?.start();
      return;
    }
    _ticker = createTicker((_) {
      // 每帧触发重绘，使用全局 ticker 的值
      if (mounted) setState(() {});
    });
    _tickerCreated = true;
    _ticker!.start();
  }

  void _stopTicker() {
    _ticker?.stop();
    // 不 dispose ticker，保留以便重用
  }

  @override
  void didUpdateWidget(BreathingDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.animate != oldWidget.animate) {
      if (widget.animate) {
        _startTicker();
      } else {
        _stopTicker();
      }
      _syncGlobalTicker(widget.animate && TickerMode.valuesOf(context).enabled);
    }
  }

  @override
  void dispose() {
    _syncGlobalTicker(false);
    _ticker?.stop();
    _ticker?.dispose();
    _ticker = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 使用全局的动画值
    final scale = AnimationTickerService.instance.breathingScale;

    return Transform.scale(
      scale: scale,
      child: Container(
        width: widget.size,
        height: widget.size,
        decoration: BoxDecoration(
          color: widget.color,
          shape: BoxShape.circle,
          // 光晕效果：随呼吸律动
          boxShadow: [
            BoxShadow(
              color: widget.color.withValues(alpha: 0.6),
              blurRadius: 8 * scale,
              spreadRadius: 1,
            ),
          ],
        ),
      ),
    );
  }
}
