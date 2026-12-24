import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/asr/asr_engine.dart';
import 'package:voice_capsule/services/asr/background_asr_engine.dart';

/// 在后台 isolate 里运行的假引擎：每个样本值代表一个动作，解码用阻塞的 sleep 模拟
class _FakeEngine implements ASREngine {
  static const slow = 0.5;
  static const boom = 0.9;

  String _text = '';
  bool _endpoint = false;
  @override
  bool isInitialized = false;
  @override
  ASRError lastError = ASRError.none;
  @override
  ASREngineType get engineType => ASREngineType.sensevoice;

  @override
  Future<ASRError> initialize(ASRConfig config) async {
    sleep(const Duration(milliseconds: 200));
    if (config.modelDir == 'bad') return lastError = ASRError.modelNotFound;
    if (config.modelDir == 'throws') throw StateError('load');
    isInitialized = true;
    return lastError = ASRError.none;
  }

  @override
  void acceptWaveform(int sampleRate, Pointer<Float> samples, int n) {
    final value = samples[0];
    if ((value - boom).abs() < 0.01) throw StateError('boom');
    if ((value - slow).abs() < 0.01) sleep(const Duration(milliseconds: 400));
    _text += '$n,';
    _endpoint = true;
  }

  @override
  void decode() {}
  @override
  bool isReady() => false;
  @override
  ASRResult getResult() => ASRResult(text: _text, lang: 'zh');
  @override
  bool isEndpoint() {
    final value = _endpoint;
    _endpoint = false;
    return value;
  }

  @override
  void reset() {
    _text = '';
    _endpoint = false;
  }

  @override
  ASRResult finalizeUtterance() {
    final result = ASRResult(text: '$_text完');
    reset();
    return result;
  }

  @override
  bool ensureStreamReady() => isInitialized;
  @override
  void inputFinished() {}
  @override
  void dispose() => isInitialized = false;
}

ASREngine _create() => _FakeEngine();

const _config = SenseVoiceConfig(modelDir: 'ok', vadModelPath: '');

void main() {
  late BackgroundAsrEngine engine;
  late Pointer<Float> buffer;

  setUp(() {
    engine = BackgroundAsrEngine(ASREngineType.sensevoice, _create);
    buffer = calloc<Float>(16);
  });
  tearDown(() async {
    engine.dispose();
    await engine.released;
    calloc.free(buffer);
  });

  void accept(int n, [double value = 0.1]) {
    buffer[0] = value;
    engine.acceptWaveform(16000, buffer, n);
    // 调用一返回缓冲区就会被下一次读取覆盖
    buffer[0] = _FakeEngine.boom;
  }

  /// 期间界面线程最长一次没有响应的时间
  Future<Duration> longestStall(Future<void> Function() body) async {
    var longest = Duration.zero;
    var running = true;
    final watch = Stopwatch()..start();
    final ticking = () async {
      while (running) {
        watch.reset();
        await Future<void>.delayed(const Duration(milliseconds: 5));
        if (watch.elapsed > longest) longest = watch.elapsed;
      }
    }();
    await body();
    running = false;
    await ticking;
    return longest;
  }

  test('加载和识别都不占用界面线程', () async {
    final stall = await longestStall(() async {
      expect(await engine.initialize(_config), ASRError.none);
      accept(3, _FakeEngine.slow);
      expect((await engine.finalizeUtterance()).text, '3,完');
    });
    // 假引擎加载阻塞 200ms、解码阻塞 400ms
    expect(stall, lessThan(const Duration(milliseconds: 180)));
  });

  test('加载失败返回具体原因，之后可以再试', () async {
    const bad = SenseVoiceConfig(modelDir: 'bad', vadModelPath: '');
    expect(await engine.initialize(bad), ASRError.modelNotFound);
    expect(engine.lastError, ASRError.modelNotFound);
    expect(engine.isInitialized, isFalse);
    expect(engine.ensureStreamReady(), isFalse);

    expect(await engine.initialize(_config), ASRError.none);
    expect(engine.isInitialized, isTrue);
  });

  test('加载时抛异常当作加载失败', () async {
    const throws = SenseVoiceConfig(modelDir: 'throws', vadModelPath: '');
    expect(
        await engine.initialize(throws), ASRError.recognizerCreateFailed);
    expect(engine.isInitialized, isFalse);
  });

  test('同时加载两次只加载一次', () async {
    final results = await Future.wait(
        [engine.initialize(_config), engine.initialize(_config)]);
    expect(results, [ASRError.none, ASRError.none]);
  });

  test('有新结果时通知，停顿只报告一次', () async {
    await engine.initialize(_config);
    var updates = 0;
    engine.onResult = () => updates++;
    accept(3);
    expect(engine.getResult().text, isEmpty);
    await _until(() => updates == 1);
    expect(engine.getResult(), const ASRResult(text: '3,', lang: 'zh'));
    expect(engine.isEndpoint(), isTrue);
    expect(engine.isEndpoint(), isFalse);
  });

  test('收尾包含排队的声音，不带进下一次', () async {
    await engine.initialize(_config);
    accept(1, _FakeEngine.slow);
    accept(2);
    accept(3);
    expect((await engine.finalizeUtterance()).text, '1,2,3,完');
    expect(engine.getResult().isEmpty, isTrue);
    accept(4);
    expect((await engine.finalizeUtterance()).text, '4,完');
  });

  test('丢弃时不等正在进行的识别，排队的声音也不再识别', () async {
    await engine.initialize(_config);
    for (var i = 0; i < 5; i++) {
      accept(1, _FakeEngine.slow);
    }
    final pending = Future.value(engine.finalizeUtterance());
    final watch = Stopwatch()..start();
    engine.discardUtterance();
    expect((await pending).isEmpty, isTrue);
    expect(watch.elapsedMilliseconds, lessThan(150));

    accept(7);
    expect((await engine.finalizeUtterance()).text, '7,完');
    // 五段各 400ms，只有已经开始的那一段需要等
    expect(watch.elapsedMilliseconds, lessThan(1200));
  });

  test('丢弃之后，上一次迟到的结果不会出现', () async {
    await engine.initialize(_config);
    accept(1, _FakeEngine.slow);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    engine.discardUtterance();
    var updates = 0;
    engine.onResult = () => updates++;
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(updates, 0);
    expect(engine.getResult().isEmpty, isTrue);
  });

  test('识别出错时下一块抛异常，收尾仍能取回已识别的文字', () async {
    await engine.initialize(_config);
    accept(1);
    accept(1, _FakeEngine.boom);
    await _until(() {
      try {
        accept(1);
        return false;
      } on StateError {
        return true;
      }
    });
    expect((await engine.finalizeUtterance()).text, startsWith('1,'));
    accept(5);
    expect((await engine.finalizeUtterance()).text, '5,完');
  });

  test('没有加载时收尾返回空，不抛异常', () async {
    expect((await engine.finalizeUtterance()).isEmpty, isTrue);
    engine.discardUtterance();
    accept(1);
  });

  test('释放时未完成的收尾和加载都会返回', () async {
    final loading = engine.initialize(_config);
    engine.dispose();
    expect(await loading, isNot(ASRError.none));
    await engine.released;

    engine = BackgroundAsrEngine(ASREngineType.sensevoice, _create);
    await engine.initialize(_config);
    accept(1, _FakeEngine.slow);
    final pending = Future.value(engine.finalizeUtterance());
    engine.dispose();
    expect((await pending).isEmpty, isTrue);
    await engine.released;
    expect(engine.isInitialized, isFalse);
  });
}

Future<void> _until(bool Function() done) async {
  for (var i = 0; i < 400; i++) {
    if (done()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('等不到');
}
