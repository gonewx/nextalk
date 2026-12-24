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

/// 记下每次打开的设备
class _NamedPulse extends FakePulse {
  _NamedPulse(super.native);
  final opened = <String?>[];
  @override
  Future<({int stream, String? error})> open(String? deviceName) {
    opened.add(deviceName);
    return super.open(deviceName);
  }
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

class _NamedPortAudio extends FakePortAudio {
  _NamedPortAudio(super.native, this.names);
  final List<String?> names;
  @override
  Future<PortAudioOpened> open(String? deviceName, {required bool warmup}) {
    names.add(deviceName);
    return super.open(deviceName, warmup: warmup);
  }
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

      test('预热之后、第一次录音之前，没有在采集的流', () async {
        expect(await capture.warmup(), AudioCaptureError.none);
        expect(native.running, isEmpty);
        if (pulse) expect(native.openStreams, isEmpty);
        expect(await capture.start(), AudioCaptureError.none);
        expect(await read(), 1600);
        await capture.stop();
        expect(native.running, isEmpty);
      });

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

  group('启动时 libpulse 连不上', () {
    final service = AudioDeviceService.instance;
    late FakeNative pulse, port;
    late _NamedPulse device;
    late AudioCapture capture;
    late int created;
    late List<AudioInputDevice>? listed;

    AudioInputDevice mic(String name, String description) => AudioInputDevice(
        index: 0,
        paDeviceIndex: -1,
        name: name,
        description: description,
        status: DeviceAvailability.available);

    setUp(() {
      pulse = FakeNative()..openFailures = 1;
      port = FakeNative();
      device = _NamedPulse(pulse);
      created = 0;
      listed = [mic('alsa_input.usb', 'USB 麦克风')];
      capture = AudioCapture(
          createPulse: () {
            created++;
            return PulseAudioCapture(native: device);
          },
          portAudio: FakePortAudio(port),
          pulseRetryLimit: const Duration(milliseconds: 100));
      service
        ..invalidateCache()
        ..enumeratePulse = (() async => listed)
        ..enumeratePortAudio = () async => [mic('pipewire', 'pipewire')];
    });

    tearDown(() async {
      for (final native in [pulse, port]) {
        for (final gate in native.gates.values) {
          if (!gate.isCompleted) gate.complete();
        }
      }
      await wait();
      await capture.dispose();
      await wait();
      service.invalidateCache();
      for (final native in [pulse, port]) {
        expect(native.problems, isEmpty);
        expect(native.openStreams, isEmpty, reason: '所有流最后都要关闭');
      }
    });

    group('录音设备', () {
      late String chosen;
      late List<String> missing;
      setUp(() {
        pulse.openFailures = 0;
        chosen = 'default';
        missing = [];
        listed = [
          mic('alsa_input.usb', 'USB 麦克风'),
          mic('alsa_input.bt', '蓝牙耳机'),
        ];
        capture = AudioCapture(
            createPulse: () => PulseAudioCapture(native: device),
            portAudio: FakePortAudio(port),
            configuredDevice: () => chosen,
            onDeviceFallback: missing.add);
      });

      Future<String?> recordedFrom() async {
        expect(await capture.start(), AudioCaptureError.none);
        await capture.stop();
        return device.opened.last;
      }

      test('在设置里换了麦克风，下次录音就用新的', () async {
        await capture.warmup(deviceName: chosen);
        expect(await recordedFrom(), isNull);
        chosen = '蓝牙耳机';
        expect(await recordedFrom(), 'alsa_input.bt');
        chosen = 'USB 麦克风';
        expect(await recordedFrom(), 'alsa_input.usb');
        chosen = 'default';
        expect(await recordedFrom(), isNull);
        expect(missing, isEmpty);
      });

      test('换了麦克风却暂时读不到列表：不用原来的，读到后换上', () async {
        chosen = 'USB 麦克风';
        await capture.warmup(deviceName: chosen);
        final all = listed;
        listed = null;
        chosen = '蓝牙耳机';
        expect(await recordedFrom(), isNull);
        expect(missing, isEmpty, reason: '说不准设备在不在');
        listed = all;
        expect(await recordedFrom(), 'alsa_input.bt');
      });

      test('没有换麦克风时不重新枚举', () async {
        chosen = '蓝牙耳机';
        await capture.warmup(deviceName: chosen);
        var asked = 0;
        service.enumeratePulse = () async {
          asked++;
          return listed;
        };
        await recordedFrom();
        await recordedFrom();
        expect(asked, 0);
      });

      test('启动时找不到选定的麦克风：用默认的，提示一次；接上后换回', () async {
        chosen = '蓝牙耳机';
        final all = listed!;
        listed = [all.first];
        await capture.warmup(deviceName: chosen);
        expect(missing, ['蓝牙耳机']);
        expect(await recordedFrom(), isNull);
        expect(await recordedFrom(), isNull);
        expect(missing, ['蓝牙耳机']);
        listed = all;
        expect(await recordedFrom(), 'alsa_input.bt');
        listed = [all.first];
        pulse.openFailures = 1;
        expect(await recordedFrom(), isNull);
        expect(missing, ['蓝牙耳机', '蓝牙耳机']);
      });

      test('拔掉选定的麦克风后打不开：改用默认的继续录音', () async {
        chosen = '蓝牙耳机';
        await capture.warmup(deviceName: chosen);
        listed = [listed!.first];
        pulse.openFailures = 1;
        expect(await recordedFrom(), isNull);
        expect(missing, ['蓝牙耳机']);
      });

      test('麦克风还在却打不开：照常报错，不悄悄换别的', () async {
        chosen = '蓝牙耳机';
        await capture.warmup(deviceName: chosen);
        pulse.openFailures = 1;
        expect(await capture.start(), AudioCaptureError.streamStartFailed);
        expect(missing, isEmpty);
      });

      test('使用 PortAudio 时换麦克风：用新的名称重新打开', () async {
        final names = <String?>[];
        capture = AudioCapture(
            createPulse: () => null,
            portAudio: _NamedPortAudio(port, names),
            configuredDevice: () => chosen);
        await capture.warmup(deviceName: chosen);
        expect(await capture.start(), AudioCaptureError.none);
        await capture.stop();
        chosen = 'pulse';
        expect(await capture.start(), AudioCaptureError.none);
        await capture.stop();
        expect(await capture.start(), AudioCaptureError.none);
        await capture.stop();
        expect(names, ['default', 'pulse']);
      });
    });

    Future<void> record(FakeNative used) async {
      expect(await capture.start(), AudioCaptureError.none);
      expect(await capture.readAsync(capture.buffer, 1600), 1600);
      expect(used.running, hasLength(1));
      expect((used == pulse ? port : pulse).running, isEmpty);
      expect(await capture.pendingFrames(), 16);
      await capture.stop();
      expect(used.running, isEmpty);
    }

    test('恢复后下一次录音换回，关掉 PortAudio 的流，之后不再重试', () async {
      expect(await capture.warmup(), AudioCaptureError.none);
      expect(port.openStreams, hasLength(1));
      await record(pulse);
      expect(port.openStreams, isEmpty);
      await record(pulse);
      expect(created, 2);
    });

    test('一直连不上：每次录音都能用 PortAudio', () async {
      pulse.openFailures = 4;
      await capture.warmup();
      await record(port);
      await record(port);
      expect(created, 3);
      pulse.openFailures = 0;
      await record(pulse);
    });

    test('启动时两种都失败，恢复后能录音', () async {
      port.openFailures = 1;
      expect(await capture.warmup(), AudioCaptureError.streamOpenFailed);
      await record(pulse);
    });

    test('设置里选的设备：换回后仍是它；暂时不在列表里就先不换', () async {
      listed = null;
      await capture.warmup(deviceName: 'USB 麦克风');
      device.opened.clear();
      await record(port);
      listed = [mic('alsa_input.pci', '内置')];
      await record(port);
      expect(device.opened, isEmpty);
      listed = [mic('alsa_input.pci', '内置'), mic('alsa_input.usb', 'USB 麦克风')];
      await record(pulse);
      expect(device.opened, everyElement('alsa_input.usb'));
    });

    test('没有反应：到时用 PortAudio，不重复等；迟到的成功不打断录音，下次换回',
        () async {
      await capture.warmup();
      final gate = pulse.stall('open');
      final sw = Stopwatch()..start();
      expect(await capture.start(), AudioCaptureError.none);
      expect(sw.elapsedMilliseconds, inInclusiveRange(90, 400));
      await capture.stop();
      sw.reset();
      expect(await capture.start(), AudioCaptureError.none);
      expect(sw.elapsedMilliseconds, lessThan(90), reason: '上一次还没返回');
      expect(created, 2);
      pulse.gates.clear();
      gate.complete();
      await wait();
      expect(pulse.openStreams, isEmpty, reason: '录音途中不留着第二个流');
      expect(await capture.readAsync(capture.buffer, 1600), 1600);
      expect(port.running, hasLength(1));
      await capture.stop();
      await record(pulse);
      expect(created, 2);
    });

    for (final disposes in [false, true]) {
      test('重试途中${disposes ? '释放' : '停止'}：启动失败，迟到的流关掉', () async {
        await capture.warmup();
        final gate = pulse.stall('open');
        final starting = capture.start();
        await wait();
        await (disposes ? capture.dispose() : capture.stop());
        pulse.gates.clear();
        gate.complete();
        expect(await starting, AudioCaptureError.streamStartFailed);
        await wait();
        expect(pulse.openStreams, isEmpty);
        expect(port.running, isEmpty);
        expect(capture.isCapturing, isFalse);
        if (!disposes) await record(pulse);
      });
    }

    test('上一次的读取还没返回：先等它，再试 libpulse', () async {
      pulse.openFailures = 2;
      await capture.warmup();
      await capture.start();
      final gate = port.stall('read');
      final reading = capture.readAsync(capture.buffer, 1600);
      await wait();
      unawaited(capture.stop());
      final starting = capture.start();
      await wait();
      expect(created, 2);
      port.gates.clear();
      gate.complete();
      await reading;
      expect(await starting, AudioCaptureError.none);
      expect(created, 3);
      expect(pulse.running, hasLength(1));
    });

    test('没有 libpulse：不重试', () async {
      var asked = 0;
      final plain = AudioCapture(
          createPulse: () {
            asked++;
            return null;
          },
          portAudio: FakePortAudio(port));
      await plain.warmup();
      expect(await plain.start(), AudioCaptureError.none);
      await plain.stop();
      await plain.dispose();
      expect(asked, 1);
    });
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
