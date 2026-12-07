import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/ffi/portaudio_ffi.dart';
import 'package:voice_capsule/services/audio_capture.dart';

import 'services/native_call_lifetime_test.dart' show FakeNative, FakePortAudio;

/// 打开时返回指定的错误
class FailingPortAudio extends FakePortAudio {
  FailingPortAudio(this.error) : super(FakeNative());
  final AudioCaptureError error;
  @override
  Future<PortAudioOpened> open(String? deviceName,
          {required bool warmup}) async =>
      (error: error, stream: 0, detail: null, fallback: false);
}

void main() {
  group('PortAudioBindings', () {
    test('FFI 绑定加载成功', () {
      expect(() => PortAudioBindings(), returnsNormally);
    });

    test('可以获取错误文本', () {
      final bindings = PortAudioBindings();
      // paNoError 应该返回 "Success" 或类似文本
      final text = bindings.errorText(paNoError);
      expect(text, isNotEmpty);
    });
  });

  group('AudioConfig', () {
    test('采样率为 16kHz', () {
      expect(AudioConfig.sampleRate, equals(16000));
    });

    test('单声道', () {
      expect(AudioConfig.channels, equals(1));
    });

    test('缓冲区大小为 100ms', () {
      // 16kHz * 0.1s = 1600 samples
      expect(AudioConfig.framesPerBuffer, equals(1600));
    });
  });

  group('AudioCapture', () {
    // 用假的原生库，不打开麦克风；真实设备见 audio_capture_integration_test.dart
    test('初始化和清理流程', () async {
      final native = FakeNative();
      final capture = AudioCapture(
          createPulse: () => null, portAudio: FakePortAudio(native));
      expect(await capture.start(), AudioCaptureError.none);
      expect(capture.isCapturing, isTrue);
      expect(capture.isInitialized, isTrue);

      capture.dispose();
      expect(capture.isCapturing, isFalse);
      await pumpEventQueue();
      expect(native.openStreams, isEmpty);
      expect(native.problems, isEmpty);
    });

    test('停止后可以重新开始，读取写进同一个缓冲区', () async {
      final native = FakeNative();
      final capture = AudioCapture(
          createPulse: () => null, portAudio: FakePortAudio(native));
      for (var i = 0; i < 2; i++) {
        expect(await capture.start(), AudioCaptureError.none);
        final buffer = capture.buffer;
        expect(await capture.readAsync(buffer, AudioConfig.framesPerBuffer),
            AudioConfig.framesPerBuffer);
        // 启动后第一次读取分两段，后一段接着写
        expect(
            native.buffer - buffer.address,
            inExclusiveRange(
                -1, AudioConfig.framesPerBuffer * sizeOf<Float>()));
        expect(capture.buffer.address, buffer.address);
        expect(buffer[AudioConfig.framesPerBuffer - 1], 0.5);
        await capture.stop();
        expect(capture.isCapturing, isFalse);
      }
      capture.dispose();
      await pumpEventQueue();
      expect(native.problems, isEmpty);
    });

    test('未初始化时访问 buffer 抛出 StateError', () {
      final capture = AudioCapture();
      expect(() => capture.buffer, throwsStateError);
    });

    test('多次 dispose 不抛异常', () {
      final capture = AudioCapture();
      expect(() {
        capture.dispose();
        capture.dispose();
      }, returnsNormally);
    });

    test('未启动时 stop 不抛异常', () async {
      final capture = AudioCapture();
      await expectLater(capture.stop(), completes);
    });

    test('未初始化时 readAsync 返回 -1 且设置 lastReadError', () async {
      final capture = AudioCapture();
      // 未调用 start()，直接调用 readAsync
      expect(capture.lastReadError, equals(AudioCaptureError.none));

      // 创建临时缓冲区
      final buffer = calloc<Float>(100);
      final result = await capture.readAsync(buffer, 100);

      expect(result, equals(-1));
      expect(capture.lastReadError, equals(AudioCaptureError.readFailed));

      calloc.free(buffer);
    });

    test('设备不可用返回正确错误', () async {
      for (final error in [
        AudioCaptureError.noInputDevice,
        AudioCaptureError.deviceUnavailable,
        AudioCaptureError.initializationFailed,
      ]) {
        final capture = AudioCapture(
            createPulse: () => null, portAudio: FailingPortAudio(error));
        expect(await capture.start(), error);
        expect(capture.isCapturing, isFalse);
        capture.dispose();
      }
    });
  });

  group('AudioCaptureError', () {
    test('包含所有预期的错误类型', () {
      expect(AudioCaptureError.values, contains(AudioCaptureError.none));
      expect(
        AudioCaptureError.values,
        contains(AudioCaptureError.initializationFailed),
      );
      expect(
        AudioCaptureError.values,
        contains(AudioCaptureError.noInputDevice),
      );
      expect(
        AudioCaptureError.values,
        contains(AudioCaptureError.deviceUnavailable),
      );
      expect(
        AudioCaptureError.values,
        contains(AudioCaptureError.streamOpenFailed),
      );
      expect(
        AudioCaptureError.values,
        contains(AudioCaptureError.streamStartFailed),
      );
      expect(AudioCaptureError.values, contains(AudioCaptureError.readFailed));
    });
  });
}
