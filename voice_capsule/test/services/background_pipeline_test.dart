import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/main.dart' show replaceEngine;
import 'package:voice_capsule/services/asr/asr_engine.dart';
import 'package:voice_capsule/services/audio_inference_pipeline.dart';

import '../audio_inference_pipeline_test.dart'
    show MockASREngine, MockAudioCapture, MockModelManager;

/// 识别在后台进行的引擎：结果由测试决定什么时候到
class _BackgroundEngine extends MockASREngine implements BackgroundRecognizer {
  @override
  void Function()? onResult;
  ASRResult result = ASRResult.empty();
  Completer<ASRResult>? finalizing;
  int discards = 0;
  final _released = Completer<void>();

  void arrive(String text) {
    result = ASRResult(text: text);
    onResult?.call();
  }

  @override
  ASRResult getResult() => result;

  @override
  Future<ASRResult> finalizeUtterance() =>
      (finalizing = Completer<ASRResult>()).future;

  @override
  void discardUtterance() {
    discards++;
    result = ASRResult.empty();
    final pending = finalizing;
    if (pending != null && !pending.isCompleted) {
      pending.complete(ASRResult.empty());
    }
  }

  @override
  Future<void> get released => _released.future;

  @override
  void dispose() {
    super.dispose();
    Future<void>.delayed(
        const Duration(milliseconds: 500), _released.complete);
  }
}

/// 只读到一块声音，之后不再有新的
class _OneChunkCapture extends MockAudioCapture {
  int reads = 0;
  final more = Completer<int>();
  @override
  Future<int> readAsync(buffer, samples) =>
      reads++ == 0 ? super.readAsync(buffer, samples) : more.future;
}

void main() {
  late _BackgroundEngine engine;
  late AudioInferencePipeline pipeline;
  AudioInferencePipeline create(MockAudioCapture capture) =>
      AudioInferencePipeline(
          audioCapture: capture,
          asrEngine: engine,
          modelManager: MockModelManager(),
          vadConfig:
              const VadConfig(autoStopOnEndpoint: false, autoReset: false));

  setUp(() => engine = _BackgroundEngine());

  test('结果一到就显示，不等下一块声音；取消后不再显示', () async {
    final capture = _OneChunkCapture();
    pipeline = create(capture);
    final texts = <String>[];
    pipeline.resultStream.listen(texts.add);
    expect(await pipeline.start(), PipelineError.none);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(capture.reads, 2);

    engine.arrive('你好');
    await pumpEventQueue();
    expect(texts, ['你好']);

    final cancelling = pipeline.cancel();
    engine.arrive('你好啊');
    await pumpEventQueue();
    expect(texts, ['你好']);
    capture.more.complete(-1);
    await cancelling;
    await pipeline.dispose();
  });

  test('取消录音时丢弃后台的识别，不等它算完', () async {
    pipeline = create(MockAudioCapture());
    await pipeline.start();
    await pipeline.cancel();
    expect(engine.discards, 1);
    expect(engine.finalizing, isNull);
    expect(pipeline.state, PipelineState.idle);
    await pipeline.dispose();
  });

  test('收尾识别期间按 Esc 马上结束', () async {
    pipeline = create(MockAudioCapture());
    await pipeline.start();
    final stopping = pipeline.stop();
    while (engine.finalizing == null) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    pipeline.abandonStop();
    expect(await stopping.timeout(const Duration(seconds: 1)), '');
    expect(pipeline.state, PipelineState.idle);
    await pipeline.dispose();
  });

  test('退出时等后台释放模型', () async {
    pipeline = create(MockAudioCapture());
    final watch = Stopwatch()..start();
    await pipeline.dispose();
    expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(490));
  });

  group('切换引擎', () {
    late _BackgroundEngine next;
    setUp(() {
      next = _BackgroundEngine();
      pipeline = create(MockAudioCapture());
    });
    tearDown(() => pipeline.dispose());

    test('新引擎加载失败时抛异常，旧引擎照常可用', () async {
      await expectLater(
          replaceEngine(pipeline, next,
              load: (_) async => ASRError.recognizerCreateFailed,
              waitUntilIdle: () async {}),
          throwsStateError);
      expect(next.isDisposed, isTrue);
      expect(engine.isDisposed, isFalse);
      expect(await pipeline.start(), PipelineError.none);
      await pipeline.cancel();
    });

    test('加载期间仍用旧引擎，空闲之后才换', () async {
      final idle = Completer<void>();
      final replacing = replaceEngine(pipeline, next,
          load: (_) async => ASRError.none, waitUntilIdle: () => idle.future);
      await pumpEventQueue();
      expect(engine.isDisposed, isFalse);
      idle.complete();
      await replacing;
      expect(engine.isDisposed, isTrue);
      expect(next.isDisposed, isFalse);
    });
  });
}
