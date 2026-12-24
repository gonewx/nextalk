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
import 'package:voice_capsule/state/capsule_state.dart';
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

  /// 读取马上返回错误：音频服务不在了，或麦克风断开
  bool readFails = false, lost = false;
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
  AudioCaptureError get lastReadError =>
      lost ? AudioCaptureError.deviceUnavailable : AudioCaptureError.readFailed;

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
    if (readFails || lost) return -1;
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
  void Function()? onAccept;
  late List<String> log;

  @override
  void acceptWaveform(int rate, Pointer<Float> samples, int n) {
    if (disposed) log.add('使用已释放的引擎');
    total++;
    if (acceptError != null) throw acceptError!;
    heard.add(samples[0]);
    onAccept?.call();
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

/// 用例里的时间都是假的：只有 [wait] 和 [soon] 会让它前进，机器再慢结果也一样
late WidgetTester time;

Future<void> wait(int ms) async {
  for (var i = 0; i < ms; i += 10) {
    await time.pump(const Duration(milliseconds: 10));
  }
}

/// 最多等 [ms]；一直不返回算失败，而不是让整个测试卡住
Future<T> soon<T>(Future<T> future, [int ms = 1500]) async {
  var done = false;
  unawaited(
      future.then<void>((_) => done = true, onError: (Object _) => done = true));
  await time.pump();
  for (var i = 0; i < ms && !done; i += 10) {
    await time.pump(const Duration(milliseconds: 10));
  }
  if (!done) throw TestFailure('$ms ms 内没有返回');
  return future;
}

Future<Object> failure(Future<Object?> future) async {
  try {
    await soon(future);
  } on TestFailure {
    rethrow;
  } catch (e) {
    return e;
  }
  throw TestFailure('应该抛出异常');
}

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

  Future<void> release() async {
    for (final gate in [
      capture.openGate,
      capture.readGate,
      capture.pendingGate,
      capture.stopGate
    ]) {
      if (gate?.isCompleted == false) gate!.complete();
    }
    capture.readError = engine.acceptError = engine.resetError = null;
    capture.readFails = capture.lost = false;
    await wait(20);
    await soon(pipeline.dispose());
    await wait(20);
    expect(capture.overlapped, isFalse, reason: '同一缓冲区被两次录音同时使用');
    expect(capture.log.where((l) => l.contains('已释放')), isEmpty);
    calloc.free(capture.memory);
    VoiceLevel.instance.reset();
  }

  /// 流水线和它的计时器都在假时钟里创建、在假时钟里收拾
  void micTest(String name, ASREngineType type, Future<void> Function() body) {
    testWidgets(name, (tester) async {
      time = tester;
      create(type);
      try {
        await body();
      } finally {
        await release();
      }
    });
  }

  for (final type in [ASREngineType.zipformer, ASREngineType.deepseek]) {
    group(type.name, () {
      void test(String name, Future<void> Function() body) =>
          micTest(name, type, body);

      final cloud = type == ASREngineType.deepseek;

      /// 录音中断后留下的文字：本地在事件里；云端还没有上传，由 stop 返回
      Future<String> interruptedText() async {
        final event = events.single;
        expect(event.isUploadPending, cloud);
        final text = await soon(pipeline.stop(), 300);
        await wait(20);
        expect(events, hasLength(1));
        expect(cloud ? event.finalText : text, '', reason: '文字只能出现一次');
        return cloud ? text : event.finalText;
      }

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
        // 假的读取不等声音，由循环限速为每 50ms 一次
        expect(capture.reads - reads, lessThanOrEqualTo(11));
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
          expect(events.single.isFailed, isTrue);
          expect(capture.open, isFalse, reason: '不再录音，麦克风要关掉');
          expect((await interruptedText()).length, greaterThanOrEqualTo(before));

          capture.readError = engine.acceptError = null;
          capture.sound = newSound;
          expect(await soon(pipeline.start()), PipelineError.none);
          await wait(150);
          expect(engine.heard, everyElement(newSound));
          expect(await soon(pipeline.stop()), isNotEmpty);
        });
      }

      test('正在停止时采集循环抛异常：本地抛出错误并带着文字，云端照常上传', () async {
        final gate = await recordThenStall();
        final heard = engine.heard.length;
        final stopping = pipeline.stop();
        capture.readError = StateError('native');
        gate.complete();
        if (cloud) {
          expect(await soon(stopping), '字' * heard);
        } else {
          expect(await failure(stopping),
              isA<RecordingFailedException>().having((e) => e.text, '文字', '字' * heard));
        }
        await wait(20);
        expect(events, isEmpty);
        expect(pipeline.state, PipelineState.idle);
      });

      // === 录音途中麦克风没有声音了 ===

      test('录音途中读取卡住：到时结束录音，文字还在，迟到的声音不进来', () async {
        expect(await soon(pipeline.start()), PipelineError.none);
        await wait(250);
        final gate = capture.stallReads();
        await wait(400);
        expect(events, isEmpty, reason: '还没到时限');
        await wait(300);
        expect(events.single.isStalled, isTrue);
        expect(capture.open, isFalse);
        expect(VoiceLevel.instance.value.value, 0);
        final heard = engine.total;
        expect(await interruptedText(), '字' * heard);

        expect(await soon(pipeline.start(), 300), PipelineError.audioInitFailed);
        capture
          ..sound = newSound
          ..readGate = null;
        gate.complete();
        await wait(50);
        expect(engine.total, heard);
        expect(await soon(pipeline.start()), PipelineError.none);
        await wait(150);
        expect(engine.heard, everyElement(newSound));
      });

      test('第一块声音可以等得和打开设备一样久；一直没有就结束', () async {
        capture.stallReads();
        expect(await soon(pipeline.start()), PipelineError.none);
        await wait(700);
        expect(events, isEmpty);
        await wait(300);
        expect(events.single.isStalled, isTrue);
        expect(pipeline.isMicReady, isTrue);
        if (cloud) {
          expect(await failure(pipeline.stop()), isA<MicrophoneStalledException>());
        } else {
          expect(await interruptedText(), '');
        }
      });

      test('读取短暂卡住又恢复：继续录音', () async {
        final gate = await recordThenStall();
        await wait(200);
        capture.readGate = null;
        gate.complete();
        await wait(1000);
        expect(events, isEmpty);
        expect(pipeline.isRunning, isTrue);
        expect(await soon(pipeline.stop()), isNotEmpty);
        expect(pipeline.isTextIncomplete, isFalse);
      });

      test('读取一直报错 (音频服务重启)：到时结束录音，文字还在', () async {
        expect(await soon(pipeline.start()), PipelineError.none);
        await wait(250);
        final heard = engine.total;
        capture.readFails = true;
        await wait(400);
        expect(events, isEmpty);
        await wait(400);
        expect(events.single.isStalled, isTrue);
        expect(capture.open, isFalse);
        expect(await interruptedText(), '字' * heard);
      });

      test('读取报错几次又恢复，反复多次：继续录音', () async {
        expect(await soon(pipeline.start()), PipelineError.none);
        for (var i = 0; i < 4; i++) {
          capture.readFails = true;
          await wait(300);
          capture.readFails = false;
          await wait(200);
        }
        expect(events, isEmpty);
        expect(await soon(pipeline.stop()), isNotEmpty);
        expect(pipeline.isTextIncomplete, isFalse);
      });

      test('读取正在报错时停止：交出文字，并说明可能不完整', () async {
        expect(await soon(pipeline.start()), PipelineError.none);
        await wait(250);
        capture.readFails = true;
        await wait(150);
        expect(await soon(pipeline.stop()), isNotEmpty);
        expect(pipeline.isTextIncomplete, isTrue);
        capture.readFails = false;
        expect(await soon(pipeline.start()), PipelineError.none);
        await wait(150);
        expect(await soon(pipeline.stop()), isNotEmpty);
        expect(pipeline.isTextIncomplete, isFalse);
      });

      test('读尾音时抛异常：交出文字，并说明可能不完整', () async {
        final gate = await recordThenStall();
        final stopping = pipeline.stop();
        capture.readGate = null;
        // 正在读的一块有效，之后的尾音抛异常
        engine.onAccept = () => capture.readError = StateError('native');
        gate.complete();
        expect(await soon(stopping), '字' * engine.total);
        expect(pipeline.isTextIncomplete, isTrue);
      });

      for (final stopping in [false, true]) {
        test('${stopping ? '停止' : '录音'}途中麦克风断开：文字还在', () async {
          final gate = await recordThenStall();
          final heard = engine.total;
          final stop = stopping ? pipeline.stop() : null;
          capture.lost = true;
          gate.complete();
          if (stop != null && cloud) {
            expect(await soon(stop), '字' * heard);
            expect(events, isEmpty);
          } else {
            await wait(50);
            expect(events.single.isDeviceLost, isTrue);
            if (stop != null) {
              expect(await soon(stop), '');
              expect(events.single.finalText, '字' * heard);
            } else {
              expect(capture.open, isFalse);
              expect(await interruptedText(), '字' * heard);
            }
          }
          capture.lost = false;
          capture.readGate = null;
          expect(await soon(pipeline.start()), PipelineError.none);
        });
      }

      // === D：收尾时读取卡住 ===

      test('停止时读取一直不返回：到时用已经收到的声音，之后报错直到它返回', () async {
        final gate = await recordThenStall();
        final heard = engine.heard.length;
        expect(await soon(pipeline.stop(), 900), '字' * heard);
        expect(pipeline.isTextIncomplete, isTrue);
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
        expect(await failure(pipeline.stop()), isA<MicrophoneStalledException>());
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

  micTest('云端停止时读取卡住：取消马上返回', ASREngineType.deepseek, () async {
    await pipeline.start();
    await wait(150);
    capture.stallReads();
    await wait(150);
    final stopping = pipeline.stop();
    await wait(20);
    await soon(pipeline.cancel(), 100);
    expect(await soon(stopping, 50), '');
  });

  /// 界面线程真的忙住，只能用真实时间；不比较耗时，只看结果
  test('界面线程忙过了时限，但读取早已返回：不算卡住，尾音不丢', () async {
    create(ASREngineType.zipformer);
    Future<void> real(int ms) =>
        Future<void>.delayed(Duration(milliseconds: ms));
    capture.native = true;
    await pipeline.start();
    for (final stopping in [false, true]) {
      // 读取开始之后马上忙住。更早到期的计时器会让所有到期的计时器排在读取结果前面
      while (!capture.reading) {
        await real(5);
      }
      final heard = engine.total;
      final text = stopping ? pipeline.stop() : null;
      Timer(const Duration(milliseconds: 1), () {});
      sleep(limits.read + const Duration(milliseconds: 200));
      if (text != null) {
        // 正在读的一块和至少一块尾音
        expect((await text).length, greaterThanOrEqualTo(heard + 2));
      } else {
        while (engine.total < heard + 2 && events.isEmpty) {
          await real(20);
        }
      }
      expect(events.where((e) => e.isVadTriggered == false && !stopping),
          isEmpty);
    }
    await pipeline.dispose();
    calloc.free(capture.memory);
  });

  for (final returnsAfter in [0, 100, 290, 310, 450]) {
    micTest('取消还没完成就释放，读取 ${returnsAfter}ms 后返回：引擎收尾之后才释放',
        ASREngineType.zipformer, () async {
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

  /// 门控用系统时钟计时。只等得更久，不比较耗时
  test('打开设备很慢：门控从打开之后计时，削顶的第一块不进引擎', () async {
    create(ASREngineType.zipformer);
    capture
      ..openGate = Completer()
      ..sound = 1.0;
    final slow = AudioInferencePipeline(
        audioCapture: capture,
        asrEngine: engine,
        modelManager: MockModelManager());
    final starting = slow.start();
    await Future<void>.delayed(const Duration(milliseconds: 1600));
    capture.openGate!.complete();
    expect(await starting, PipelineError.none);
    expect(capture.reads, greaterThan(0));
    expect(engine.total, 0);
    expect(slow.isMicReady, isFalse);
    await slow.dispose();
    await pipeline.dispose();
    calloc.free(capture.memory);
  });

  test('事件、结果和界面状态打印出来不带识别的文字', () {
    const said = '明天下午三点';
    final printed = [
      EndpointEvent(
          finalText: said,
          isVadTriggered: false,
          durationMs: 1,
          latencyStats: LatencyStats.empty()),
      const RecordingFailedException(said),
      const ASRResult(text: said),
      CapsuleStateData.listening(text: said),
      CapsuleStateData.error(CapsuleErrorType.socketError, preservedText: said),
    ].map((e) => '$e').toList();
    for (final line in printed) {
      expect(line, isNot(contains(said)));
    }
    expect(printed.first, contains('${said.length}'));
  });

  // === E：云端清空引擎抛异常 ===

  for (final step in ['停止', '取消', '上传中取消']) {
    micTest('云端$step时清空引擎抛异常：回到空闲，下一次正常', ASREngineType.deepseek,
        () async {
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
