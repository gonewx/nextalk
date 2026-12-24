import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'asr_engine.dart';

/// 让本地引擎在常驻的后台 isolate 里加载和识别，界面线程只收发消息
///
/// 声音按顺序排队，[getResult] 是后台最近一次报告的结果，变化时调用 [onResult]。
/// 每次发话有一个编号，收尾或丢弃后加一，迟到的结果按编号忽略。
class BackgroundAsrEngine implements ASREngine, BackgroundRecognizer {
  /// [create] 在后台 isolate 里创建真正的引擎，不能捕获不可发送的对象
  BackgroundAsrEngine(this.engineType, this._create);

  @override
  final ASREngineType engineType;
  final ASREngine Function() _create;

  @override
  void Function()? onResult;

  _Worker? _worker;
  bool _isInitialized = false;
  bool _disposed = false;
  ASRError _lastError = ASRError.none;
  Completer<ASRError>? _loading;
  Completer<ASRResult>? _finalizing;

  int _utterance = 0;
  ASRResult _result = ASRResult.empty();
  bool _endpoint = false;

  /// 后台在这次发话里出错了，下一块声音时抛出
  bool _failed = false;

  @override
  bool get isInitialized => _isInitialized;

  @override
  ASRError get lastError => _lastError;

  /// 后台已经释放模型并退出；没有启动过时立即完成
  @override
  Future<void> get released => _worker?.exited ?? Future.value();

  @override
  Future<ASRError> initialize(ASRConfig config) async {
    if (_disposed) return _lastError = ASRError.notInitialized;
    if (_isInitialized) return ASRError.none;
    final running = _loading;
    if (running != null) return running.future;
    final loading = _loading = Completer<ASRError>();
    try {
      final worker = _worker ??= _Worker(_create, _onMessage, _onExit);
      worker.send(_Load(config));
    } catch (_) {
      _finishLoading(ASRError.recognizerCreateFailed);
    }
    return loading.future;
  }

  void _finishLoading(ASRError error) {
    _lastError = error;
    _isInitialized = error == ASRError.none;
    _loading?.complete(error);
    _loading = null;
  }

  void _onMessage(Object? message) {
    if (_disposed) return;
    switch (message) {
      case _Loaded(:final error):
        _finishLoading(error);
      case _Recognized(:final utterance, :final result, :final endpoint):
        if (utterance != _utterance) return;
        _endpoint = _endpoint || endpoint;
        _result = result;
        onResult?.call();
      case _Failed(:final utterance, :final error):
        if (utterance != _utterance) return;
        _failed = true;
        _lastError = error;
      case _Finalized(:final utterance, :final result):
        // 丢弃时已经用空结果完成
        if (utterance != _utterance - 1) return;
        final finalizing = _finalizing;
        _finalizing = null;
        if (result != null) {
          finalizing?.complete(result);
        } else {
          finalizing?.completeError(StateError('识别失败'));
        }
    }
  }

  /// 后台意外退出：进行中的调用都要返回，下次录音重新加载
  void _onExit() {
    _worker = null;
    _finishLoading(ASRError.notInitialized);
    _failed = true;
    _finalizing?.completeError(StateError('识别进程已退出'));
    _finalizing = null;
  }

  @override
  void acceptWaveform(int sampleRate, Pointer<Float> samples, int n) {
    if (_failed) throw StateError('识别失败');
    if (!_isInitialized || n <= 0) return;
    // 缓冲区马上会被下一次读取覆盖，必须复制
    _worker?.send(_Audio(_utterance, sampleRate,
        Float32List.fromList(samples.asTypedList(n))));
  }

  @override
  ASRResult getResult() => _result;

  @override
  bool isEndpoint() {
    final endpoint = _endpoint;
    _endpoint = false;
    return endpoint;
  }

  void _nextUtterance() {
    _utterance++;
    _result = ASRResult.empty();
    _endpoint = false;
    _failed = false;
  }

  /// 等排队的声音都识别完，返回最终结果
  @override
  FutureOr<ASRResult> finalizeUtterance() {
    final worker = _worker;
    if (!_isInitialized || worker == null) return ASRResult.empty();
    _finalizing?.complete(ASRResult.empty());
    final finalizing = _finalizing = Completer<ASRResult>();
    worker.send(_Finalize(_utterance));
    _nextUtterance();
    return finalizing.future;
  }

  /// 不要这次发话 (包括正在收尾的)：立即返回，排队的声音不再识别
  @override
  void discardUtterance() {
    final worker = _worker;
    _nextUtterance();
    _finalizing?.complete(ASRResult.empty());
    _finalizing = null;
    if (!_isInitialized || worker == null) return;
    worker.skipBefore(_utterance);
    worker.send(const _Discard());
  }

  @override
  void reset() => discardUtterance();

  /// 流的重建由后台在下一块声音前完成，失败时按识别出错处理
  @override
  bool ensureStreamReady() => _isInitialized;

  @override
  void decode() {}

  @override
  bool isReady() => false;

  @Deprecated('收尾请使用 finalizeUtterance()')
  @override
  void inputFinished() {}

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    onResult = null;
    _nextUtterance();
    _finalizing?.complete(ASRResult.empty());
    _finalizing = null;
    _finishLoading(ASRError.notInitialized);
    _worker?.skipBefore(_utterance);
    _worker?.send(const _Dispose());
  }
}

class _Load {
  const _Load(this.config);
  final ASRConfig config;
}

class _Audio {
  const _Audio(this.utterance, this.sampleRate, this.samples);
  final int utterance;
  final int sampleRate;
  final Float32List samples;
}

class _Finalize {
  const _Finalize(this.utterance);
  final int utterance;
}

class _Discard {
  const _Discard();
}

class _Dispose {
  const _Dispose();
}

class _Loaded {
  const _Loaded(this.error);
  final ASRError error;
}

class _Recognized {
  const _Recognized(this.utterance, this.result, this.endpoint);
  final int utterance;
  final ASRResult result;
  final bool endpoint;
}

class _Failed {
  const _Failed(this.utterance, this.error);
  final int utterance;
  final ASRError error;
}

/// [result] 为 null 表示收尾失败
class _Finalized {
  const _Finalized(this.utterance, this.result);
  final int utterance;
  final ASRResult? result;
}

/// 界面一侧的后台 isolate：启动完成前的消息先排队
class _Worker {
  _Worker(ASREngine Function() create, void Function(Object?) onMessage,
      void Function() onExit) {
    _port.handler = (Object? message) {
      if (message is SendPort) {
        _commands = message;
        _waiting.forEach(message.send);
        _waiting.clear();
      } else if (message == null) {
        _finish(onExit);
      } else {
        onMessage(message);
      }
    };
    Isolate.spawn(_run, (create, _port.sendPort, _skipBefore.address),
            onExit: _port.sendPort, debugName: 'nextalk-asr')
        .then((_) {}, onError: (Object _) => _finish(onExit));
  }

  final _port = RawReceivePort();
  final _waiting = <Object>[];
  final _exited = Completer<void>();

  /// 编号更小的发话已经丢弃。后台正忙时收不到消息，所以用共享内存
  final Pointer<Int64> _skipBefore = calloc<Int64>();
  SendPort? _commands;

  Future<void> get exited => _exited.future;

  void send(Object message) {
    final commands = _commands;
    commands == null ? _waiting.add(message) : commands.send(message);
  }

  void skipBefore(int utterance) {
    if (!_exited.isCompleted) _skipBefore.value = utterance;
  }

  void _finish(void Function() onExit) {
    if (_exited.isCompleted) return;
    _port.close();
    calloc.free(_skipBefore);
    _exited.complete();
    onExit();
  }

  static Future<void> _run(
      (ASREngine Function(), SendPort, int) arguments) async {
    final (create, replies, skipAddress) = arguments;
    final skipBefore = Pointer<Int64>.fromAddress(skipAddress);
    final commands = ReceivePort();
    replies.send(commands.sendPort);
    ASREngine? engine;
    // 出错的发话：后面的声音不再送入，已识别的文字仍可由收尾取回
    int? failed;

    await for (final message in commands) {
      switch (message) {
        case _Load(:final config):
          ASRError error;
          try {
            engine ??= create();
            error = await engine.initialize(config);
          } catch (_) {
            error = ASRError.recognizerCreateFailed;
          }
          if (error != ASRError.none) {
            engine?.dispose();
            engine = null;
          }
          replies.send(_Loaded(error));
        case _Audio(:final utterance, :final sampleRate, :final samples):
          if (engine == null ||
              utterance == failed ||
              utterance < skipBefore.value) {
            break;
          }
          try {
            if (!engine.ensureStreamReady()) throw StateError('流不可用');
            _accept(engine, sampleRate, samples);
            replies.send(_Recognized(
                utterance, engine.getResult(), engine.isEndpoint()));
          } catch (_) {
            failed = utterance;
            replies.send(_Failed(utterance, engine.lastError));
          }
        case _Finalize(:final utterance):
          ASRResult? result;
          if (utterance < skipBefore.value) {
            result = ASRResult.empty();
          } else {
            try {
              result = await engine?.finalizeUtterance();
            } catch (_) {}
          }
          replies.send(_Finalized(utterance, result));
        case _Discard():
          try {
            // 流式引擎的 reset() 会留下没解码的帧，只有收尾才重建流
            engine?.engineType == ASREngineType.zipformer
                ? await engine?.finalizeUtterance()
                : engine?.reset();
          } catch (_) {}
        case _Dispose():
          engine?.dispose();
          commands.close();
      }
    }
  }

  static void _accept(ASREngine engine, int sampleRate, Float32List samples) {
    final buffer = calloc<Float>(samples.length);
    try {
      buffer.asTypedList(samples.length).setAll(0, samples);
      engine.acceptWaveform(sampleRate, buffer, samples.length);
      while (engine.isReady()) {
        engine.decode();
      }
    } finally {
      calloc.free(buffer);
    }
  }
}
