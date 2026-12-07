import 'dart:ffi';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// 麦克风音量 (0-1)，供界面上的圆点跟随声音起伏
///
/// 采集线程每处理一个音频块调用 [addChunk]，只做一遍求和，不分配内存。
class VoiceLevel {
  VoiceLevel._();

  static final VoiceLevel instance = VoiceLevel._();

  /// 当前音量，0 表示安静
  final ValueNotifier<double> value = ValueNotifier<double>(0);

  /// 用一块音频的均方根更新音量；[count] 不大于 0 时保持不变
  void addChunk(Pointer<Float> buffer, int count) {
    if (count <= 0) return;
    var sum = 0.0;
    for (var i = 0; i < count; i++) {
      final v = buffer[i];
      sum += v * v;
    }
    value.value = levelFromRms(math.sqrt(sum / count));
  }

  /// 录音结束时归零
  void reset() {
    value.value = 0;
  }

  /// 均方根转音量：-50 dB 为 0，-10 dB 为 1，中间线性
  static double levelFromRms(double rms) {
    if (rms <= 0) return 0;
    final db = 20 * math.log(rms) / math.ln10;
    return ((db + 50) / 40).clamp(0.0, 1.0);
  }
}
