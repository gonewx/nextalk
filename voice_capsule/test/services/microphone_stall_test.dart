import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/asr/asr_engine.dart';
import 'package:voice_capsule/services/audio_capture.dart';
import 'package:voice_capsule/services/audio_inference_pipeline.dart';
import 'package:voice_capsule/services/voice_level.dart';
import '../audio_inference_pipeline_test.dart'
    show MockASREngine, MockModelManager;

/// 旧录音和新录音的声音用不同的幅度区分
const oldSound = 0.25;
const newSound = 0.5;

/// 每个原生调用都可以卡住；记录顺序，发现重叠使用或释放后使用
class StallingCapture extends AudioCapture {
  final Pointer<Float> memory = calloc<Float>(AudioConfig.framesPerBuffer);
  final log = <String>[];
  double sound = oldSound;
  Completer<void>? openGate, readGate, pendingGate, stopGate;
  Object? readError;
  AudioCaptureError openError = AudioCaptureError.none;
  bool open = false, reading = false, released = false;
  bool overlapped = false;
  int starts = 0, reads = 0;

  /// 和真实的读取一样在后台 isolate 里等
  bool native = false;

  /// 卡住从这一次读取开始的所有读取
  Completer<void> stallReads() => readGate = Completer<void>();

  @override
  Pointer<Float> get buffer => memory;
  @override
  bool get isCapturing => open;

  @override
  Future<AudioCaptureError> start({String? deviceName}) async {
    starts++;
    overlapped |= reading;
    await openGate?.future;
    if (openError == AudioCaptureError.none) open = true;
    return openError;
  }

  @override
  Future<int> readAsync(Pointer<Float> buffer, int samples) async {
    overlapped |= reading;
    reading = true;
    reads++;
    final heard = sound;
    await readGate?.future;
    if (native) {
      await Isolate.run(() => sleep(const Duration(milliseconds: 100)));
    }
    reading = false;
    log.add('read');
    if (readError != null) throw readError!;
    if (released) log.add('写已释放的缓冲区');
    buffer.asTypedList(samples).fillRange(0, samples, heard);
    return samples;
  }

  @override
  Future<int?> pendingFrames() async {
    await pendingGate?.future;
    return 0;
  }

  @override
  Future<void> stop() async {
    open = false;
    await stopGate?.future;
  }

  @override
  void dispose() {
    released = true;
    log.add('release microphone');
  }
}

/// 记下收到的声音；每收到一块多一个字
class ListeningEngine extends MockASREngine {
  final heard = <double>[];
  int total = 0;
  Object? acceptError, resetError;
  late List<String> log;

  @override
  void acceptWaveform(int rate, Pointer<Float> samples, int n) {
    if (disposed) log.add('使用已释放的引擎');
    total++;
    if (acceptError != null) throw acceptError!;
    heard.add(samples[0]);
  }

  @override
  ASRResult getResult() => ASRResult(text: '字' * heard.length);
  @override
  ASRResult finalizeUtterance() {
    if (disposed) log.add('使用已释放的引擎');
    final result = getResult();
    heard.clear();
    return result;
  }

  @override
  void reset() {
    if (resetError != null) throw resetError!;
    heard.clear();
  }

  @override
  void dispose() {
    super.dispose();
    log.add('release engine');
  }
}

const limits = MicrophoneLimits(
  open: Duration(milliseconds: 900),
  read: Duration(milliseconds: 500),
  overdue: Duration(milliseconds: 100),
);

Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

/// 一直不返回算失败，而不是让整个测试卡住
Future<T> soon<T>(Future<T> future, [int ms = 1500]) =>
    future.timeout(Duration(milliseconds: ms),
        onTimeout: () => throw TestFailure('$ms ms 内没有返回'));

void main() {
  late StallingCapture capture;
  late ListeningEngine engine;
  late AudioInferencePipeline pipeline;
  late List<String> results;
  late List<EndpointEvent> events;

  void create(ASREngineType type) {
    capture = StallingCapture();
    engine = ListeningEngine()
      ..setEngineType(type)
      ..log = capture.log;
    pipeline = AudioInferencePipeline(
        audioCapture: capture,
        asrEngine: engine,
        modelManager: MockModelManager(),
        vadConfig: const VadConfig(autoStopOnEndpoint: false),
        limits: limits);
    results = [];
    events = [];
    pipeline.resultStream.listen(results.add);
    pipeline.endpointStream.listen(events.add);
  }

  tearDown(() async {
    for (final gate in [
      capture.openGate,
      capture.readGate,
      capture.pendingGate,
      capture.stopGate
    ]) {
      if (gate?.isCompleted == false) gate!.complete();
    }
    capture.readError = engine.acceptError = engine.resetError = null;
    await wait(20);
    await soon(pipeline.dispose());
    await wait(20);
    expect(capture.overlapped, isFalse, reason: '同一缓冲区被两次录音同时使用');
    expect(capture.log.where((l) => l.contains('已释放')), isEmpty);
    calloc.free(capture.memory);
    VoiceLevel.instance.reset();
  });

  for (final type in [ASREngineType.zipformer, ASREngineType.deepseek]) {
    group(type.name, () {
      setUp(() => create(type));

      /// 开始录音，读到几块之后卡住
      Future<Completer<void>> recordThenStall() async {
        expect(await soon(pipeline.start()), PipelineError.none);
        await wait(150);
        final gate = capture.stallReads();
        await wait(150);
        expect(capture.reading, isTrue);
        expect(engine.heard, isNotEmpty);
        return gate;
      }

      test('取消后读取才返回：不进引擎、没有结果、音量不变', () async {
        final gate = await recordThenStall();
        await soon(pipeline.cancel(), 450);
        expect(pipeline.state, PipelineState.idle);
        final reads = capture.reads, total = engine.total;
        results.clear();
        gate.complete();
        await wait(250);
        expect(engine.total, total);
        expect(results, isEmpty);
        expect(events, isEmpty);
        expect(VoiceLevel.instance.value.value, 0);
        expect(capture.reads, reads, reason: '旧循环应该已经退出');
      });

      test('旧读取没有返回就开始新录音：等它返回，旧声音不进新录音', () async {
        final gate = await recordThenStall();
        await soon(pipeline.cancel(), 450);
        capture.sound = newSound;
        final starting = pipeline.start();
        await wait(200);
        expect(capture.starts, 1, reason: '旧读取还占着缓冲区');
        results.clear();
        capture.readGate = null;
        gate.complete();
        expect(await soon(starting), PipelineError.none);
        await wait(350);
        expect(engine.heard, isNotEmpty);
        expect(engine.heard, everyElement(newSound));
        // 两个循环同时跑时读取次数会翻倍
        final reads = capture.reads;
        await wait(520);
        expect(capture.reads - reads, lessThanOrEqualTo(6));
        expect(await soon(pipeline.stop()), isNotEmpty);
      });

      test('旧读取一直不返回：新录音报麦克风错误；返回之后能录音', () async {
        final gate = await recordThenStall();
        await soon(pipeline.cancel(), 450);
        expect(await soon(pipeline.start()), PipelineError.audioInitFailed);
        // 已经知道它卡住了，再按不用等那么久
        expect(await soon(pipeline.start(), 300), PipelineError.audioInitFailed);
        expect(capture.starts, 1);
        capture
          ..sound = newSound
          ..readGate = null;
        gate.complete();
        await wait(20);
        expect(await soon(pipeline.start()), PipelineError.none);
        await wait(150);
        expect(engine.heard, everyElement(newSound));
      });

      test('释放时读取还在进行：读取返回之后才释放，之后不再使用', () async {
        final gate = await recordThenStall();
        await soon(pipeline.dispose());
        expect(capture.log, isNot(contains('release microphone')));
        expect(capture.log, isNot(contains('release engine')));
        final total = engine.total;
        capture.log.clear();
        gate.complete();
        await wait(50);
        expect(capture.log.first, 'read');
        expect(capture.log.skip(1),
            unorderedEquals(['release microphone', 'release engine']));
        expect(engine.total, total);
      });

      test('取消之后释放，读取仍在进行：同样等它返回', () async {
        final gate = await recordThenStall();
        await soon(pipeline.cancel(), 450);
        await soon(pipeline.dispose());
        expect(capture.released, isFalse);
        expect(engine.disposed, isFalse);
        gate.complete();
        await wait(50);
        expect(capture.released, isTrue);
        expect(engine.disposed, isTrue);
      });

      test('停止途中释放：等在用的读取返回，引擎不会释放后使用', () async {
        final gate = await recordThenStall();
        final stopping = pipeline.stop();
        await wait(50);
        await soon(pipeline.dispose());
        expect(capture.released, isFalse);
        gate.complete();
        await soon(stopping);
        await wait(50);
        expect(capture.released, isTrue);
        expect(engine.disposed, isTrue);
      });

      // === A：打开设备一直不返回 ===

      test('打开设备一直不返回：报麦克风错误，迟到的设备马上关掉', () async {
        capture.openGate = Completer();
        expect(await soon(pipeline.start()), PipelineError.audioInitFailed);
        expect(pipeline.isMicReady, isTrue);
        expect(await soon(pipeline.start(), 300), PipelineError.audioInitFailed);
        expect(capture.starts, 1);
        capture.openGate!.complete();
        await wait(50);
        expect(capture.open, isFalse, reason: '迟到的设备必须关掉');
        expect(pipeline.isRunning, isFalse);
        expect(capture.reads, 0);
        expect(await soon(pipeline.start()), PipelineError.none);
        expect(capture.open, isTrue);
      });

      test('打开要几秒的设备照常录音', () async {
        capture.openGate = Completer();
        Timer(const Duration(milliseconds: 700), capture.openGate!.complete);
        expect(await soon(pipeline.start()), PipelineError.none);
        await wait(150);
        expect(engine.heard, isNotEmpty);
      });

      for (final end in ['取消', '停止', '释放']) {
        test('打开设备途中$end：马上返回，迟到的设备关掉，不开始录音', () async {
          capture.openGate = Completer();
          final starting = pipeline.start();
          await wait(50);
          await soon(
              switch (end) {
                '取消' => pipeline.cancel(),
                '停止' => pipeline.stop(),
                _ => pipeline.dispose(),
              },
              400);
          await soon(starting, 50);
          expect(pipeline.state, PipelineState.idle);
          expect(capture.released, isFalse);
          capture.openGate!.complete();
          await wait(50);
          expect(capture.open, isFalse);
          expect(capture.reads, 0);
          expect(pipeline.state, PipelineState.idle);
        });
      }

      test('打开设备途中取消再开始：等旧的打开返回，只有新的在录音', () async {
        capture.openGate = Completer();
        unawaited(pipeline.start());
        await wait(50);
        await soon(pipeline.cancel(), 50);
        final starting = pipeline.start();
        await wait(200);
        expect(capture.starts, 1);
        capture.openGate!.complete();
        expect(await soon(starting), PipelineError.none);
        expect(capture.starts, 2);
        expect(capture.open, isTrue);
      });

      test('打开设备抛异常：报麦克风错误，下一次正常', () async {
        capture.openGate = Completer();
        final starting = pipeline.start();
        capture.openGate!.completeError(StateError('native'));
        expect(await soon(starting), PipelineError.audioInitFailed);
        capture.openGate = null;
        expect(await soon(pipeline.start()), PipelineError.none);
      });

      // === C：采集循环抛异常 ===

      for (final step in ['读取', '识别']) {
        test('采集循环里$step抛异常：发出错误并保留文字，能停止，下一次正常', () async {
          expect(await soon(pipeline.start()), PipelineError.none);
          await wait(150);
          final before = engine.heard.length;
          expect(before, greaterThan(0));
          if (step == '读取') {
            capture.readError = StateError('native');
          } else {
            engine.acceptError = StateError('native');
          }
          await wait(250);
          final event = events.single;
          expect(event.isFailed, isTrue);
          expect(event.finalText.length,
              type == ASREngineType.deepseek ? 0 : greaterThanOrEqualTo(before));
          expect(capture.open, isFalse, reason: '不再录音，麦克风要关掉');
          await soon(pipeline.stop(), 300);

          capture.readError = engine.acceptError = null;
          capture.sound = newSound;
          expect(await soon(pipeline.start()), PipelineError.none);
          await wait(150);
          expect(engine.heard, everyElement(newSound));
          expect(await soon(pipeline.stop()), isNotEmpty);
        });
      }

      test('正在停止时采集循环抛异常：stop 抛出错误并带着文字，不再发事件', () async {
        final gate = await recordThenStall();
        final heard = engine.heard.length;
        final stopping = pipeline.stop();
        capture.readError = StateError('native');
        gate.complete();
        await expectLater(
            soon(stopping),
            throwsA(isA<RecordingFailedException>().having((e) => e.text, '文字',
                type == ASREngineType.deepseek ? '' : '字' * heard)));
        await wait(20);
        expect(events, isEmpty);
        expect(pipeline.state, PipelineState.idle);
      });

      // === D：收尾时读取卡住 ===

      test('停止时读取一直不返回：到时用已经收到的声音，之后报错直到它返回', () async {
        final gate = await recordThenStall();
        final heard = engine.heard.length;
        expect(await soon(pipeline.stop(), 900), '字' * heard);
        expect(pipeline.state, PipelineState.idle);
        expect(capture.open, isFalse);
        final total = engine.total;
        expect(await soon(pipeline.start(), 300), PipelineError.audioInitFailed);
        capture
          ..sound = newSound
          ..readGate = null;
        gate.complete();
        await wait(50);
        expect(engine.total, total);
        expect(await soon(pipeline.start()), PipelineError.none);
        await wait(150);
        expect(engine.heard, everyElement(newSound));
      });

      for (final step in ['查询积压', '读取尾音', '关闭设备']) {
        test('收尾$step一直不返回：到时交出已经识别的文字', () async {
          expect(await soon(pipeline.start()), PipelineError.none);
          await wait(250);
          final gate = Completer<void>();
          if (step == '查询积压') capture.pendingGate = gate;
          if (step == '关闭设备') capture.stopGate = gate;
          if (step == '读取尾音') {
            // 查询积压时才卡住，这时采集循环已经结束
            capture.pendingGate = Completer();
            Timer(const Duration(milliseconds: 100), () {
              capture.readGate = gate;
              capture.pendingGate!.complete();
            });
          }
          expect(await soon(pipeline.stop()), isNotEmpty);
          expect(pipeline.state, PipelineState.idle);
          expect(capture.reads, greaterThan(0));
        });
      }

      test('一块声音都没有收到就停止：报告麦克风没有反应', () async {
        capture.stallReads();
        expect(await soon(pipeline.start()), PipelineError.none);
        await expectLater(soon(pipeline.stop()),
            throwsA(isA<MicrophoneStalledException>()));
        expect(pipeline.state, PipelineState.idle);
      });

      test('停止时读取卡住，作废后不再等它', () async {
        await recordThenStall();
        final stopping = pipeline.stop();
        await wait(20);
        pipeline.abandonStop();
        await soon(stopping, 100);
        expect(pipeline.state, PipelineState.idle);
      });
    });
  }

  test('云端停止时读取卡住：取消马上返回', () async {
    create(ASREngineType.deepseek);
    await pipeline.start();
    await wait(150);
    capture.stallReads();
    await wait(150);
    final stopping = pipeline.stop();
    await wait(20);
    await soon(pipeline.cancel(), 100);
    expect(await soon(stopping, 50), '');
  });

  test('界面线程忙过了时限，但读取早已返回：尾音不丢', () async {
    create(ASREngineType.zipformer);
    await pipeline.start();
    await wait(150);
    capture.native = true;
    await wait(150);
    final heard = engine.heard.length;
    final stopping = pipeline.stop();
    sleep(limits.read + const Duration(milliseconds: 200));
    // 正在读的一块和至少 300ms 尾音
    expect((await soon(stopping, 3000)).length, greaterThanOrEqualTo(heard + 4));
  });

  for (final returnsAfter in [0, 100, 290, 310, 450]) {
    test('取消还没完成就释放，读取 ${returnsAfter}ms 后返回：引擎收尾之后才释放', () async {
      create(ASREngineType.zipformer);
      await pipeline.start();
      final gate = capture.stallReads();
      await wait(150);
      final cancelling = pipeline.cancel();
      final disposing = pipeline.dispose();
      await wait(returnsAfter);
      gate.complete();
      await soon(Future.wait([cancelling, disposing]));
      await wait(50);
      expect(capture.log, isNot(contains('使用已释放的引擎')));
      expect(capture.log, isNot(contains('写已释放的缓冲区')));
      expect(engine.disposed, isTrue);
      expect(capture.released, isTrue);
    });
  }

  // === E：云端清空引擎抛异常 ===

  for (final step in ['停止', '取消', '上传中取消']) {
    test('云端$step时清空引擎抛异常：回到空闲，下一次正常', () async {
      create(ASREngineType.deepseek);
      await pipeline.start();
      await wait(150);
      engine.resetError = StateError('native');
      if (step == '停止') expect(await soon(pipeline.stop()), isNotEmpty);
      if (step == '取消') await soon(pipeline.cancel());
      if (step == '上传中取消') {
        capture.pendingGate = Completer();
        final stopping = pipeline.stop();
        await wait(20);
        await soon(pipeline.cancel());
        await soon(stopping);
      }
      expect(pipeline.state, PipelineState.idle);
      engine.resetError = null;
      capture.pendingGate?.complete();
      capture.pendingGate = null;
      await wait(20);
      expect(await soon(pipeline.start()), PipelineError.none);
    });
  }
}
