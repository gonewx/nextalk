import 'dart:async';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/ffi/portaudio_ffi.dart';
import 'package:voice_capsule/services/audio_capture.dart';
import 'package:voice_capsule/services/audio_inference_pipeline.dart';
import 'package:voice_capsule/services/pulse_audio_capture.dart';
import '../audio_inference_pipeline_test.dart'
    show MockASREngine, MockModelManager;

/// 两种后端共用的假原生库：每个调用都可以卡住，记录哪些流还开着，
/// 发现重叠的调用、使用已关闭的流和重复关闭
class FakeNative {
  final gates = <String, Completer<void>>{};
  final log = <String>[];
  final problems = <String>[];
  final openStreams = <int>{};
  final running = <int>{};
  String? inFlight;
  int lastStream = 0;
  int buffer = 0;
  int openFailures = 0, startFailures = 0;

  Completer<void> stall(String name) => gates[name] = Completer<void>();

  Future<T> call<T>(String name, int stream, T Function() result) async {
    if (inFlight != null) problems.add('$name 和 $inFlight 重叠');
    if (stream != 0 && !openStreams.contains(stream)) {
      problems.add('$name 使用已关闭的流');
    }
    inFlight = name;
    log.add(name);
    await Future<void>.delayed(Duration.zero);
    await gates[name]?.future;
    inFlight = null;
    return result();
  }

  int newStream() {
    if (openFailures > 0) {
      openFailures--;
      return 0;
    }
    openStreams.add(++lastStream);
    return lastStream;
  }

  void free(int stream) {
    if (inFlight != null) problems.add('关闭时 $inFlight 还在进行');
    if (!openStreams.remove(stream)) problems.add('重复关闭');
    running.remove(stream);
    log.add('free');
  }

  int write(int address, int samples) {
    buffer = address;
    Pointer<Float>.fromAddress(address)
        .asTypedList(samples)
        .fillRange(0, samples, 0.5);
    return 0;
  }
}

class FakePulse implements PulseNative {
  FakePulse(this.native);
  final FakeNative native;
  @override
  Future<({int stream, String? error})> open(String? deviceName) =>
      native.call('open', 0, () {
        final stream = native.newStream();
        if (stream != 0) native.running.add(stream);
        return (stream: stream, error: stream == 0 ? 'x' : null);
      });
  @override
  Future<int> read(int stream, int buffer, int bytes) => native.call(
      'read', stream, () => native.write(buffer, bytes ~/ sizeOf<Float>()));
  @override
  Future<int> latency(int stream) => native.call('pending', stream, () => 1000);
  @override
  void free(int stream) => native.free(stream);
}

class FakePortAudio implements PortAudioNative {
  FakePortAudio(this.native);
  final FakeNative native;
  @override
  Future<PortAudioOpened> open(String? deviceName, {required bool warmup}) =>
      native.call('open', 0, () {
        final stream = native.newStream();
        return (
          error: stream == 0
              ? AudioCaptureError.streamOpenFailed
              : AudioCaptureError.none,
          stream: stream,
          detail: null,
          fallback: false
        );
      });
  @override
  Future<int> start(int stream) => native.call('start', stream, () {
        if (native.startFailures > 0) {
          native.startFailures--;
          return paInternalError;
        }
        native.running.add(stream);
        return paNoError;
      });
  @override
  Future<int> read(int stream, int buffer, int frames) =>
      native.call('read', stream, () => native.write(buffer, frames));
  @override
  Future<int> readAvailable(int stream) =>
      native.call('pending', stream, () => 16);
  @override
  Future<int> stop(int stream) => native.call('stop', stream, () {
        native.running.remove(stream);
        return paNoError;
      });
  @override
  Future<void> close(int stream) =>
      native.call('close', stream, () => native.free(stream));
}

/// 和真实设备一样每 100ms 到一批声音；每个样本的值是它的序号乘以 [step]，
/// 小到不会被预热门控当成直流漂移
const step = 1 / (1 << 24);

class ClockedPortAudio extends FakePortAudio {
  ClockedPortAudio(super.native);
  final clock = Stopwatch();
  int consumed = 0;
  @override
  Future<int> start(int stream) {
    consumed = 0;
    clock
      ..reset()
      ..start();
    return super.start(stream);
  }

  @override
  Future<int> read(int stream, int buffer, int frames) async {
    final batches = (consumed + frames + 1599) ~/ 1600;
    final due = Duration(milliseconds: 100 * batches) - clock.elapsed;
    if (due > Duration.zero) await Future<void>.delayed(due);
    final samples = Pointer<Float>.fromAddress(buffer).asTypedList(frames);
    for (var i = 0; i < frames; i++) {
      samples[i] = (consumed + i) * step;
    }
    consumed += frames;
    return paNoError;
  }
}

class OrderEngine extends MockASREngine {
  final samples = <double>[];
  @override
  void acceptWaveform(int rate, Pointer<Float> p, int n) =>
      samples.addAll(p.asTypedList(n));
}

Future<void> wait([int ms = 30]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  for (final pulse in [true, false]) {
    group(pulse ? 'PulseAudio' : 'PortAudio', () {
      late FakeNative native;
      late AudioCapture capture;

      setUp(() {
        native = FakeNative();
        capture = AudioCapture(
          createPulse: () =>
              pulse ? PulseAudioCapture(native: FakePulse(native)) : null,
          portAudio: FakePortAudio(native),
          warmupLimit: const Duration(milliseconds: 100),
        );
      });

      tearDown(() async {
        for (final gate in native.gates.values) {
          if (!gate.isCompleted) gate.complete();
        }
        await wait();
        await capture.dispose();
        await wait();
        expect(native.problems, isEmpty);
        expect(native.openStreams, isEmpty, reason: '所有流最后都要关闭');
      });

      Future<void> record() async {
        expect(await capture.warmup(), AudioCaptureError.none);
        expect(await capture.start(), AudioCaptureError.none);
        for (var i = 0; i < 3; i++) {
          expect(await capture.readAsync(capture.buffer, 1600), 1600);
        }
        expect(await capture.pendingFrames(), 16);
      }

      Future<int> read() => capture.readAsync(capture.buffer, 1600);

      test('反复录音：每次都能读，停止后设备不再采集', () async {
        for (var i = 0; i < 3; i++) {
          await record();
          await capture.stop();
          expect(native.running, isEmpty);
          expect(await read(), -1);
        }
      });

      for (final call in ['read', 'pending']) {
        test('$call 没返回就停止、再开始：等它返回，旧的流不影响新的流', () async {
          await record();
          final gate = native.stall(call);
          final pending = call == 'read' ? read() : capture.pendingFrames();
          await wait();
          unawaited(capture.stop());
          expect(capture.isCapturing, isFalse);
          final starting = capture.start();
          await wait();
          expect(native.log.last, call, reason: '它还占着流和缓冲区');

          native.gates.clear();
          gate.complete();
          await pending;
          expect(await starting, AudioCaptureError.none);
          await wait();
          expect(native.running, hasLength(1));
          expect(await read(), 1600);
        });

        test('$call 没返回就释放：返回之后才关闭流、释放缓冲区', () async {
          await record();
          final buffer = capture.buffer.address;
          final gate = native.stall(call);
          unawaited(call == 'read' ? read() : capture.pendingFrames());
          await wait();
          unawaited(capture.stop());
          unawaited(Future.sync(capture.dispose));
          await wait();
          expect(native.openStreams, isNotEmpty);
          // 提前释放的话，同样大小的分配会拿到这块内存，迟到的写入会改掉它
          final others = [for (var i = 0; i < 8; i++) calloc<Float>(1600)];
          expect(others.map((p) => p.address), isNot(contains(buffer)));
          gate.complete();
          await wait();
          expect(native.openStreams, isEmpty);
          for (final p in others) {
            expect(p.asTypedList(1600), everyElement(0));
            calloc.free(p);
          }
        });
      }

      test('卡住的读取期间不能再读，也不能查询', () async {
        await record();
        native.stall('read');
        unawaited(read());
        await wait();
        expect(await read(), -1);
        expect(await capture.pendingFrames(), isNull);
      });

      for (final disposes in [false, true]) {
        test('打开没返回就${disposes ? '释放' : '停止'}：启动失败，迟到的设备关掉', () async {
          expect(await capture.warmup(), AudioCaptureError.none);
          final step = pulse ? 'open' : 'start';
          final gate = native.stall(step);
          final starting = capture.start();
          await wait();
          expect(native.log.last, step);
          unawaited(Future.sync(disposes ? capture.dispose : capture.stop));
          await wait();
          native.gates.clear();
          gate.complete();
          expect(await starting, AudioCaptureError.streamStartFailed);
          await wait();
          expect(native.running, isEmpty);
          expect(capture.isCapturing, isFalse);
          if (!disposes) await record();
        });
      }

      test('音频服务没有反应时启动应用：预热到时返回；恢复后能录音', () async {
        final gate = native.stall('open');
        expect(await capture.warmup(), AudioCaptureError.streamOpenFailed);
        expect(capture.lastErrorDetail, isNotNull);
        final starting = capture.start();
        await wait();
        expect(native.log, ['open'], reason: '预热还在进行');
        native.gates.clear();
        gate.complete();
        expect(await starting, AudioCaptureError.none);
        expect(await read(), 1600);
      });

      test('预热没返回就释放：迟到的设备关掉', () async {
        final gate = native.stall('open');
        await capture.warmup();
        await capture.dispose();
        native.gates.clear();
        gate.complete();
        await wait();
        expect(native.openStreams, isEmpty);
      });

      test('启动失败一次之后能重新打开', () async {
        expect(await capture.warmup(), AudioCaptureError.none);
        pulse ? native.openFailures = 1 : native.startFailures = 1;
        expect(await capture.start(), AudioCaptureError.streamStartFailed);
        expect(native.openStreams, isEmpty);
        await record();
      });
    });
  }

  test('PortAudio：一批声音刚到就停止，不用先等下一批；声音从头开始、不缺不重', () async {
    final engine = OrderEngine();
    final device = ClockedPortAudio(FakeNative());
    final capture = AudioCapture(createPulse: () => null, portAudio: device);
    await capture.warmup();
    final pipeline = AudioInferencePipeline(
        audioCapture: capture,
        asrEngine: engine,
        modelManager: MockModelManager(),
        vadConfig: const VadConfig(autoStopOnEndpoint: false));
    addTearDown(pipeline.dispose);
    final times = <int>[];
    for (var i = 0; i < 5; i++) {
      engine.samples.clear();
      await pipeline.start();
      await wait(520 - device.clock.elapsedMilliseconds);
      final watch = Stopwatch()..start();
      await pipeline.stop();
      times.add(watch.elapsedMilliseconds);
      expect(engine.samples,
          [for (var n = 0; n < engine.samples.length; n++) n * step]);
      expect(engine.samples.length, greaterThanOrEqualTo(7 * 1600),
          reason: '停止前收到的和 300ms 尾音');
    }
    times.sort();
    expect(times[2], lessThan(330), reason: '$times');
  });
}
