import 'dart:math' as math;

import 'package:flutter/scheduler.dart';

import '../constants/animation_constants.dart';

/// 全局动画 Ticker 服务
///
/// 使用单例模式，所有呼吸圆点共享同一个 ticker。只在有圆点显示时运行：
/// 运行中的 ticker 会让引擎一直出帧，窗口隐藏时不能留着。
class AnimationTickerService {
  AnimationTickerService._();
  static final AnimationTickerService instance = AnimationTickerService._();

  Ticker? _ticker;
  Duration _elapsed = Duration.zero;
  bool _isRunning = false;
  int _users = 0;

  /// 呼吸动画周期 (毫秒)
  int get _breathingPeriodMs => AnimationConstants.breathingPeriod.inMilliseconds;

  /// 是否正在运行
  bool get isRunning => _isRunning;

  /// 获取呼吸动画当前值 [0.0, 1.0]
  double get breathingValue {
    if (!_isRunning) return 0.0;
    final ms = _elapsed.inMilliseconds % _breathingPeriodMs;
    return ms / _breathingPeriodMs;
  }

  /// 获取呼吸缩放值 (已计算好的 scale)
  double get breathingScale {
    final normalizedSin = (1 + math.sin(breathingValue * 2 * math.pi)) / 2;
    return AnimationConstants.breathingBaseScale +
        AnimationConstants.breathingAmplitude * normalizedSin;
  }

  /// 圆点开始动画时调用，与 [release] 成对
  void acquire() {
    _users++;
    start();
  }

  /// 圆点停止动画时调用，最后一个停止后 ticker 也停止
  void release() {
    if (--_users == 0) stop();
  }

  /// 启动 ticker
  void start() {
    if (_isRunning) return;

    _ticker = Ticker(_onTick);
    _ticker!.start();
    _isRunning = true;
  }

  void _onTick(Duration elapsed) {
    _elapsed = elapsed;
  }

  /// 停止 ticker
  void stop() {
    _ticker?.stop();
    _ticker?.dispose();
    _ticker = null;
    _isRunning = false;
    _elapsed = Duration.zero;
  }
}
