import 'dart:async';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/ffi/portaudio_ffi.dart';
import 'package:voice_capsule/services/audio_capture.dart';
import 'package:voice_capsule/services/audio_device_service.dart';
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

/// 每个样本的值是它的序号乘以 [step]，小到不会被预热门控当成直流漂移
const step = 1 / (1 << 24);

/// 记下每次读取的长度，以及读取时 start 是否已经返回
class CountingPortAudio extends FakePortAudio {
  CountingPortAudio(super.native);
  final reads = <int>[];
  int consumed = 0;
  @override
  Future<int> start(int stream) {
    consumed = 0;
    reads.clear();
    return super.start(stream);
  }

  @override
  Future<int> read(int stream, int buffer, int frames) async {
    reads.add(frames);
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
        pulse ? native.openFailures = 1 : native.startFailures = 2;
        expect(await capture.start(), AudioCaptureError.streamStartFailed);
        expect(native.openStreams, isEmpty);
        await record();
      });
    });
  }

  test('PortAudio：启动时先读 20ms，第一块接着读剩下的，声音不缺不重', () async {
    // 声音一批一批到。先读 20ms 之后，每次读取都在一批到达之后，停止时不用等在途的读取
    final engine = OrderEngine();
    final device = CountingPortAudio(FakeNative());
    final capture = AudioCapture(createPulse: () => null, portAudio: device);
    await capture.warmup();
    expect(await capture.start(), AudioCaptureError.none);
    expect(device.reads, [320], reason: 'start 返回之前已经读过');
    await capture.stop();

    final pipeline = AudioInferencePipeline(
        audioCapture: capture,
        asrEngine: engine,
        modelManager: MockModelManager(),
        vadConfig: const VadConfig(autoStopOnEndpoint: false));
    addTearDown(pipeline.dispose);
    for (var i = 0; i < 3; i++) {
      engine.samples.clear();
      await pipeline.start();
      await wait(120);
      await pipeline.stop();
      expect(device.reads.take(3), [320, 1280, 1600]);
      expect(engine.samples.length, device.consumed);
      expect(engine.samples,
          [for (var n = 0; n < engine.samples.length; n++) n * step]);
    }
  });

  group('PortAudio 的全局状态', () {
    final service = AudioDeviceService.instance;
    final found = [
      AudioInputDevice(
          index: 0,
          paDeviceIndex: 3,
          name: 'pipewire',
          description: 'pipewire',
          status: DeviceAvailability.available)
    ];
    late FakeNative native;
    late AudioCapture capture;
    late Completer<void> gate;

    setUp(() {
      native = FakeNative();
      capture = AudioCapture(
          createPulse: () => null,
          portAudio: FakePortAudio(native),
          warmupLimit: const Duration(milliseconds: 100));
      gate = Completer();
      service
        ..invalidateCache()
        ..enumeratePulse = (() async => null)
        ..enumeratePortAudio = () => native.call('enumerate', 0, () => found);
    });

    tearDown(() async {
      for (final gate in native.gates.values) {
        if (!gate.isCompleted) gate.complete();
      }
      await wait();
      await capture.dispose();
      service.invalidateCache();
      expect(native.problems, isEmpty, reason: '两个线程同时改全局状态');
      expect(portAudioCalls.isBusy, isFalse);
    });

    test('枚举设备时打开麦克风：等枚举结束', () async {
      gate = native.stall('enumerate');
      final devices = service.loadInputDevices();
      await wait();
      final opening = capture.start();
      await wait();
      expect(native.log, ['enumerate']);
      gate.complete();
      expect(await devices, found);
      expect(await opening, AudioCaptureError.none);
      expect(native.log.take(2), ['enumerate', 'open']);
    });

    test('打开一直不返回时枚举设备：等它返回；重复刷新只枚举一次', () async {
      gate = native.stall('open');
      expect(await capture.warmup(), AudioCaptureError.streamOpenFailed);
      final lists = [
        for (var i = 0; i < 3; i++) service.loadInputDevices(forceRefresh: true)
      ];
      await wait();
      expect(native.log, ['open']);
      gate.complete();
      for (final list in lists) {
        expect(await list, found);
      }
      expect(native.log.where((c) => c == 'enumerate'), hasLength(1));
      expect(await service.loadInputDevices(), found);
      expect(native.log.where((c) => c == 'enumerate'), hasLength(1),
          reason: '5 秒内用缓存');
    });

    test('打开一直不返回时 libpulse 失败过一次：刷新重新问 libpulse，不重复排队', () async {
      var pulse = 0;
      var works = false;
      final mic = [
        AudioInputDevice(
            index: 0,
            paDeviceIndex: -1,
            name: 'usb',
            description: 'USB',
            status: DeviceAvailability.available)
      ];
      service.enumeratePulse = () async {
        pulse++;
        return works ? mic : null;
      };
      gate = native.stall('open');
      await capture.warmup();
      final stuck = [
        for (var i = 0; i < 3; i++)
          service.loadInputDevices(forceRefresh: true)
      ];
      await wait();
      stuck.add(service.loadInputDevices(forceRefresh: true));
      await wait();
      expect(pulse, 2);
      works = true;
      expect(
          await service
              .loadInputDevices(forceRefresh: true)
              .timeout(const Duration(seconds: 5)),
          mic);
      expect(native.log, ['open']);
      gate.complete();
      for (final list in stuck) {
        expect(await list, found);
      }
      expect(native.log.where((c) => c == 'enumerate'), hasLength(1));
      expect(await service.loadInputDevices(), mic, reason: '迟到的列表不能盖掉新的');
    });

    test('正在关闭时枚举：等关闭结束', () async {
      await capture.warmup();
      gate = native.stall('close');
      unawaited(Future.sync(capture.dispose));
      await wait();
      final devices = service.loadInputDevices();
      await wait();
      expect(native.log.last, 'close');
      gate.complete();
      expect(await devices, found);
    });

    test('正在录音时可以枚举，不打断读取', () async {
      await capture.warmup();
      await capture.start();
      expect(await service.loadInputDevices(), found);
      expect(await capture.readAsync(capture.buffer, 1600), 1600);
    });

    test('预热时打开的流已经失效 (音频服务重启过)：同一次启动里重新打开', () async {
      await capture.warmup();
      native.startFailures = 1;
      expect(await capture.start(), AudioCaptureError.none);
      expect(native.openStreams, hasLength(1));
      expect(await capture.readAsync(capture.buffer, 1600), 1600);
    });

    test('重新打开之后还是启动失败：报错，只试一次', () async {
      await capture.warmup();
      native.startFailures = 5;
      expect(await capture.start(), AudioCaptureError.streamStartFailed);
      expect(native.log.where((c) => c == 'open'), hasLength(2));
      expect(native.openStreams, isEmpty);
      native.startFailures = 0;
      expect(await capture.start(), AudioCaptureError.none);
    });

    test('重新打开途中停止：不录音', () async {
      await capture.warmup();
      native.startFailures = 1;
      gate = native.stall('close');
      final starting = capture.start();
      await wait();
      await capture.stop();
      gate.complete();
      expect(await starting, AudioCaptureError.streamStartFailed);
      expect(native.running, isEmpty);
    });

    test('libpulse 能枚举时不碰 PortAudio', () async {
      service.enumeratePulse = () async => found;
      expect(await service.loadInputDevices(), found);
      expect(native.log, isEmpty);
    });

    test('枚举抛异常：返回空列表，之后还能打开麦克风', () async {
      service.enumeratePortAudio =
          () => native.call('enumerate', 0, () => throw StateError('native'));
      expect(await service.loadInputDevices(), isEmpty);
      expect(await capture.start(), AudioCaptureError.none);
    });
  });
}
