import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/voice_level.dart';

void main() {
  group('levelFromRms', () {
    test('静音与安静环境为 0，满幅为 1', () {
      expect(VoiceLevel.levelFromRms(0), 0);
      expect(VoiceLevel.levelFromRms(0.001), 0);
      expect(VoiceLevel.levelFromRms(1), 1);
    });

    test('普通说话音量落在 0.4 到 0.8 之间', () {
      final level = VoiceLevel.levelFromRms(0.05);
      expect(level, inInclusiveRange(0.4, 0.8));
    });

    test('单调不减', () {
      var last = 0.0;
      for (var i = 0; i <= 1000; i++) {
        final level = VoiceLevel.levelFromRms(i / 1000);
        expect(level, greaterThanOrEqualTo(last));
        last = level;
      }
    });
  });

  group('VoiceLevel', () {
    late Pointer<Float> buffer;
    late VoiceLevel level;

    setUp(() {
      buffer = calloc<Float>(1600);
      level = VoiceLevel.instance;
      level.reset();
    });

    tearDown(() {
      level.reset();
      calloc.free(buffer);
    });

    test('全零数据得到 0', () {
      level.addChunk(buffer, 1600);
      expect(level.value.value, 0);
    });

    test('有声音时大于 0，reset 后回到 0', () {
      for (var i = 0; i < 1600; i++) {
        buffer[i] = i.isEven ? 0.1 : -0.1;
      }
      level.addChunk(buffer, 1600);
      expect(level.value.value, greaterThan(0));
      level.reset();
      expect(level.value.value, 0);
    });

    test('count 为 0 时不变', () {
      for (var i = 0; i < 1600; i++) {
        buffer[i] = 0.1;
      }
      level.addChunk(buffer, 1600);
      final before = level.value.value;
      level.addChunk(buffer, 0);
      expect(level.value.value, before);
    });
  });
}
