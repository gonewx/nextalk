import 'dart:async';
import 'dart:ffi';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/asr/asr_engine.dart';
import 'package:voice_capsule/services/audio_inference_pipeline.dart';
import 'package:voice_capsule/services/audio_capture.dart';
import 'package:voice_capsule/services/voice_level.dart';
import '../audio_inference_pipeline_test.dart'
    show MockAudioCapture, MockASREngine, MockModelManager;

/// 一个 100ms 块的形状：直流偏移 + 正弦交流分量，结果按硬件满量程削顶
typedef Chunk = ({double dc, double ac});

/// 按脚本逐块输出音频，脚本用完后输出安静的稳定音频
class ScriptedCapture extends MockAudioCapture {
  ScriptedCapture(this.script);
  final List<Chunk> script;
  int index = 0;

  @override
  Future<int> readAsync(Pointer<Float> buffer, int samples) async {
    final c = index < script.length ? script[index] : (dc: 0.0, ac: 0.005);
    index++;
    for (var i = 0; i < samples; i++) {
      final v = c.dc + c.ac * ((i % 32) < 16 ? 1 : -1);
      buffer[i] = v.clamp(-1.075, 1.075);
    }
    return samples;
  }
}

/// 第 [holdAt] 次读取挂起，直到测试放行并带着响亮的音频返回
class HeldCapture extends ScriptedCapture {
  HeldCapture(this.holdAt) : super(const []);
  final int holdAt;
  final Completer<void> release = Completer<void>();
  final Completer<void> held = Completer<void>();

  /// 释放后迟到的读取仍会写缓冲区，测试里不真正释放，避免写已释放内存
  @override
  void dispose() {}

  @override
  Future<int> readAsync(Pointer<Float> buffer, int samples) async {
    if (index == holdAt) {
      index++;
      held.complete();
      await release.future;
      for (var i = 0; i < samples; i++) {
        buffer[i] = (i % 32) < 16 ? 0.2 : -0.2;
      }
      return samples;
    }
    return super.readAsync(buffer, samples);
  }
}

/// 读到第 [failAt] 次时报告设备丢失
class LostCapture extends ScriptedCapture {
  LostCapture(this.failAt) : super(const []);
  final int failAt;

  @override
  Future<int> readAsync(Pointer<Float> buffer, int samples) async {
    if (index >= failAt) {
      setReadError(AudioCaptureError.deviceUnavailable);
      return -1;
    }
    return super.readAsync(buffer, samples);
  }
}

/// 收尾时记下当时的音量
class FinalizingEngine extends RecordingEngine {
  double? levelAtFinalize;
  int chunksAtFinalize = 0;

  @override
  ASRResult finalizeUtterance() {
    levelAtFinalize = VoiceLevel.instance.value.value;
    chunksAtFinalize = chunkMaxAbs.length;
    return super.finalizeUtterance();
  }
}

class RecordingEngine extends MockASREngine {
  final List<double> chunkMaxAbs = [];
  @override
  void acceptWaveform(int rate, Pointer<Float> samples, int n) {
    var m = 0.0;
    for (var i = 0; i < n; i++) {
      final a = samples[i].abs();
      if (a > m) m = a;
    }
    chunkMaxAbs.add(m);
  }
}

/// 实测板载声卡空闲 3 分钟后的冷启动形状 (每 100ms)：
/// 正向饱和 → 正负翻转过渡 → 负向饱和 → 直流衰减
const List<Chunk> coldStart = [
  (dc: 1.075, ac: 0.0),
  (dc: 1.075, ac: 0.0),
  (dc: -0.268, ac: 0.41), // 过渡块：未削顶，但不能据此判为就绪
  (dc: -1.075, ac: 0.0),
  (dc: -1.075, ac: 0.0),
  (dc: -1.075, ac: 0.0),
  (dc: -1.075, ac: 0.0),
  (dc: -0.914, ac: 0.1), // 仍削顶
  (dc: -0.547, ac: 0.05),
  (dc: -0.396, ac: 0.03),
  (dc: -0.25, ac: 0.02),
];

AudioInferencePipeline build(ScriptedCapture c, RecordingEngine e) =>
    AudioInferencePipeline(
        audioCapture: c, asrEngine: e, modelManager: MockModelManager());

void main() {
  test('麦克风未挂起：首块稳定即就绪', () async {
    final capture = ScriptedCapture(const []);
    final engine = RecordingEngine();
    final pipeline = build(capture, engine);
    addTearDown(pipeline.dispose);
    await pipeline.start();
    await pipeline.micReady.timeout(const Duration(milliseconds: 300));
    expect(pipeline.isMicReady, true);
    expect(engine.chunkMaxAbs, isNotEmpty);
    await pipeline.stop();
  });

  test('冷启动瞬态期间不就绪，饱和块不送入引擎，稳定后就绪', () async {
    final capture = ScriptedCapture(coldStart);
    final engine = RecordingEngine();
    final pipeline = build(capture, engine);
    addTearDown(pipeline.dispose);
    await pipeline.start();
    expect(pipeline.isMicReady, false);
    await pipeline.micReady.timeout(const Duration(seconds: 3));
    // 第 9、10 块 (下标 8、9) 是首次连续两个稳定块
    expect(capture.index, inInclusiveRange(10, 11));
    await pipeline.stop();
    expect(engine.chunkMaxAbs, isNotEmpty);
    expect(engine.chunkMaxAbs.every((m) => m < 0.98), true,
        reason: '削顶块不应送入引擎');
  });

  test('持续削顶的设备超时兜底就绪，不卡在预热态', () async {
    final capture =
        ScriptedCapture(List.filled(100, (dc: 1.075, ac: 0.0)));
    final engine = RecordingEngine();
    final pipeline = build(capture, engine);
    addTearDown(pipeline.dispose);
    await pipeline.start();
    await pipeline.micReady.timeout(const Duration(seconds: 3));
    expect(pipeline.isMicReady, true);
    await pipeline.stop();
  });

  test('预热期间停止也会释放 micReady 等待者', () async {
    final capture =
        ScriptedCapture(List.filled(100, (dc: 1.075, ac: 0.0)));
    final pipeline = build(capture, RecordingEngine());
    addTearDown(pipeline.dispose);
    await pipeline.start();
    expect(pipeline.isMicReady, false);
    await pipeline.stop();
    await pipeline.micReady.timeout(const Duration(milliseconds: 100));
  });

  group('音量', () {
    setUp(() => VoiceLevel.instance.reset());
    tearDown(() => VoiceLevel.instance.reset());

    test('预热期间不更新音量，就绪后更新，停止后归零', () async {
      final seen = <({double level, bool ready})>[];
      late AudioInferencePipeline pipeline;
      void listener() => seen.add((
            level: VoiceLevel.instance.value.value,
            ready: pipeline.isMicReady,
          ));
      final capture = ScriptedCapture(coldStart);
      pipeline = build(capture, RecordingEngine());
      addTearDown(pipeline.dispose);
      VoiceLevel.instance.value.addListener(listener);
      addTearDown(() => VoiceLevel.instance.value.removeListener(listener));
      await pipeline.start();
      expect(pipeline.isMicReady, false);
      expect(VoiceLevel.instance.value.value, 0);
      await pipeline.micReady.timeout(const Duration(seconds: 3));
      // 脚本用完后的安静块 (交流 0.005) 在就绪后产生非零音量
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(VoiceLevel.instance.value.value, greaterThan(0));
      expect(seen, isNotEmpty);
      expect(seen.every((e) => e.ready || e.level == 0), true,
          reason: '就绪前不应出现非零音量');
      await pipeline.stop();
      expect(VoiceLevel.instance.value.value, 0);
    });

    test('停止时尾音照常送入引擎，收尾识别之前音量已归零', () async {
      final engine = FinalizingEngine();
      final pipeline = build(ScriptedCapture(const []), engine);
      addTearDown(pipeline.dispose);
      await pipeline.start();
      await pipeline.micReady.timeout(const Duration(seconds: 1));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(VoiceLevel.instance.value.value, greaterThan(0));
      final before = engine.chunkMaxAbs.length;
      await pipeline.stop();
      expect(engine.levelAtFinalize, 0);
      expect(engine.chunksAtFinalize - before, greaterThanOrEqualTo(3),
          reason: '至少 300ms 尾音');
    });

    test('取消后音量归零', () async {
      final pipeline = build(ScriptedCapture(const []), RecordingEngine());
      addTearDown(pipeline.dispose);
      await pipeline.start();
      await pipeline.micReady.timeout(const Duration(seconds: 1));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(VoiceLevel.instance.value.value, greaterThan(0));
      await pipeline.cancel();
      expect(VoiceLevel.instance.value.value, 0);
    });

    test('取消后挂起的读取迟到返回，音量仍为 0', () async {
      final capture = HeldCapture(3);
      final pipeline = build(capture, RecordingEngine());
      addTearDown(pipeline.dispose);
      await pipeline.start();
      await capture.held.future;
      await pipeline.cancel();
      expect(VoiceLevel.instance.value.value, 0);
      capture.release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(VoiceLevel.instance.value.value, 0);
    });

    test('释放后挂起的读取迟到返回，音量仍为 0', () async {
      final capture = HeldCapture(3);
      final pipeline = build(capture, RecordingEngine());
      await pipeline.start();
      await capture.held.future;
      await pipeline.dispose();
      expect(VoiceLevel.instance.value.value, 0);
      capture.release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(VoiceLevel.instance.value.value, 0);
    });

    test('正常停止时在途读取仍送入引擎，音量最终为 0', () async {
      final capture = HeldCapture(3);
      final engine = RecordingEngine();
      final pipeline = build(capture, engine);
      addTearDown(pipeline.dispose);
      await pipeline.start();
      await capture.held.future;
      final before = engine.chunkMaxAbs.length;
      final stopping = pipeline.stop();
      capture.release.complete();
      await stopping;
      expect(engine.chunkMaxAbs.skip(before).any((m) => m > 0.15), true,
          reason: '在途块必须送入引擎，否则丢尾音');
      expect(VoiceLevel.instance.value.value, 0);
    });

    test('设备丢失后音量归零', () async {
      final pipeline = build(LostCapture(4), RecordingEngine());
      addTearDown(pipeline.dispose);
      var sawSound = false;
      void listener() {
        if (VoiceLevel.instance.value.value > 0) sawSound = true;
      }
      VoiceLevel.instance.value.addListener(listener);
      addTearDown(() => VoiceLevel.instance.value.removeListener(listener));
      await pipeline.start();
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(sawSound, true);
      expect(pipeline.lastError, PipelineError.deviceUnavailable);
      expect(VoiceLevel.instance.value.value, 0);
    });

    test('监听器抛异常不会中断采集循环', () async {
      // ChangeNotifier 把监听器异常上报给 FlutterError，这里接住以免判测试失败
      final reported = <FlutterErrorDetails>[];
      final oldHandler = FlutterError.onError;
      FlutterError.onError = reported.add;
      addTearDown(() => FlutterError.onError = oldHandler);
      final capture = ScriptedCapture(const []);
      final pipeline = build(capture, RecordingEngine());
      addTearDown(pipeline.dispose);
      void bad() => throw StateError('listener boom');
      VoiceLevel.instance.value.addListener(bad);
      addTearDown(() => VoiceLevel.instance.value.removeListener(bad));
      await pipeline.start();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(capture.index, greaterThan(2));
      expect(reported, isNotEmpty);
      await pipeline.stop();
    });
  });
}
