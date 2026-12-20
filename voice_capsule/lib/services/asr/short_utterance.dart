import 'dart:ffi';

import 'package:ffi/ffi.dart';

/// 只为单个短词保留本次按键内的原始音频，避免 VAD 裁掉起音。
/// 长录音、多段语音和纯静音不走整段解码。
class ShortUtterance {
  ShortUtterance(this.sampleRate);

  final int sampleRate;
  Pointer<Float> _buffer = nullptr;
  int _length = 0;
  bool _shortSegment = false;
  bool _discarded = false;

  void add(Pointer<Float> samples, int count) {
    if (_discarded || count <= 0) return;
    final capacity = sampleRate * 5;
    if (_length + count > capacity) {
      _discard();
      return;
    }
    if (_buffer == nullptr) _buffer = calloc<Float>(capacity);
    (_buffer + _length)
        .asTypedList(count)
        .setAll(0, samples.asTypedList(count));
    _length += count;
  }

  // 只处理不超过 750ms 的极短语音，避免改写已有充分上下文的分段结果。
  void noteSegment(int count) {
    if (_discarded) return;
    if (_shortSegment || count <= 0 || count > sampleRate * 3 ~/ 4) {
      _discard();
      return;
    }
    _shortSegment = true;
  }

  T? decode<T>(T Function(Pointer<Float>, int) recognize) {
    if (!_shortSegment || _length == 0) return null;
    return recognize(_buffer, _length);
  }

  void _discard() {
    if (_buffer != nullptr) calloc.free(_buffer);
    _buffer = nullptr;
    _length = 0;
    _shortSegment = false;
    _discarded = true;
  }

  void reset() {
    _discard();
    _discarded = false;
  }
}
