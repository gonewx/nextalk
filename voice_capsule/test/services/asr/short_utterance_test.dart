import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/asr/short_utterance.dart';

void main() {
  late ShortUtterance audio;
  late Pointer<Float> chunk;

  setUp(() {
    audio = ShortUtterance(4);
    chunk = calloc<Float>(4);
  });
  tearDown(() {
    audio.reset();
    calloc.free(chunk);
  });

  List<double>? read() => audio.decode((p, n) => p.asTypedList(n).toList());

  test('单短词保留起音和收尾，不受采集缓冲区复用影响', () {
    chunk.asTypedList(4).setAll(0, [0.125, 0.25, 0.5, 1]);
    audio.add(chunk, 4);
    audio.noteSegment(2);
    chunk[0] = -0.25;
    audio.add(chunk, 1);
    expect(read(), [0.125, 0.25, 0.5, 1, -0.25]);
    audio.reset();
    audio.add(chunk, 1);
    expect(read(), isNull);
    audio.noteSegment(1);
    expect(read(), [-0.25]);
  });

  test('无语音、多段和长句均不整段解码', () {
    audio.add(chunk, 4);
    expect(read(), isNull);
    audio.noteSegment(2);
    audio.noteSegment(1);
    expect(read(), isNull);
    audio.reset();
    audio.add(chunk, 4);
    audio.add(chunk, 4);
    audio.noteSegment(4);
    expect(read(), isNull);
  });

  test('超过五秒后放弃缓存，下一次录音仍可用', () {
    for (var i = 0; i < 5; i++) {
      audio.add(chunk, 4);
    }
    audio.noteSegment(3);
    expect(read(), hasLength(20));
    audio.add(chunk, 1);
    audio.add(chunk, 4);
    expect(read(), isNull);
    audio.reset();
    audio.add(chunk, 2);
    audio.noteSegment(2);
    expect(read(), hasLength(2));
  });
}
