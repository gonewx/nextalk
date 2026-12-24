import 'dart:async';
import 'dart:ffi';

import '../constants/settings_constants.dart';
import 'asr/asr_engine.dart';
import 'audio_capture.dart';
import 'model_manager.dart';
import 'settings_service.dart';
import 'voice_level.dart';

/// 流水线状态枚举
enum PipelineState {
  idle,
  initializing,
  running,
  stopping,
  error,
}

/// 流水线错误类型
enum PipelineError {
  none,
  audioInitFailed,
  modelNotReady,
  recognizerFailed,
  deviceUnavailable,
}

/// 延迟统计信息 (AC5: 端到端延迟 < 200ms)
class LatencyStats {
  final int sampleCount;
  final double avgLatencyMs;
  final double maxLatencyMs;
  final int overThresholdCount;

  const LatencyStats({
    required this.sampleCount,
    required this.avgLatencyMs,
    required this.maxLatencyMs,
    required this.overThresholdCount,
  });

  factory LatencyStats.empty() => const LatencyStats(
        sampleCount: 0,
        avgLatencyMs: 0,
        maxLatencyMs: 0,
        overThresholdCount: 0,
      );

  @override
  String toString() =>
      'LatencyStats(samples: $sampleCount, avg: ${avgLatencyMs.toStringAsFixed(1)}ms, '
      'max: ${maxLatencyMs.toStringAsFixed(1)}ms, over200ms: $overThresholdCount)';
}

/// VAD 端点事件 (Story 2-6)
class EndpointEvent {
  /// 最终识别文本
  final String finalText;

  /// 是否由 VAD 自动触发 (true: VAD, false: 手动 stop)
  final bool isVadTriggered;

  /// 端点触发前的识别时长 (毫秒)
  final int durationMs;

  /// 延迟统计
  final LatencyStats latencyStats;

  /// Story 3-7: 是否由设备断开触发
  final bool isDeviceLost;

  /// 录音途中出错，已经停止；finalText 是出错前识别出的文字
  final bool isFailed;

  /// 录音途中麦克风一直没有反应，已经停止
  final bool isStalled;

  /// 云端录音中断，声音还没有上传：文字由 [AudioInferencePipeline.stop] 返回
  final bool isUploadPending;

  const EndpointEvent({
    required this.finalText,
    required this.isVadTriggered,
    required this.durationMs,
    required this.latencyStats,
    this.isDeviceLost = false,
    this.isFailed = false,
    this.isStalled = false,
    this.isUploadPending = false,
  });

  @override
  String toString() =>
      'EndpointEvent(text: ${finalText.length} 字, vad: $isVadTriggered, duration: ${durationMs}ms, deviceLost: $isDeviceLost)';
}

/// VAD 配置 (Story 2-6)
class VadConfig {
  /// 是否启用 VAD 自动停止
  final bool autoStopOnEndpoint;

  /// 端点触发后是否自动重置流状态 (用于连续识别)
  final bool autoReset;

  /// 自定义 Rule 2 静音阈值 (秒)，null 表示使用 SherpaConfig 默认值
  /// 注意: 此值在 start() 时传递给 Sherpa，运行时修改需重启 Pipeline
  final double? silenceThresholdSec;

  const VadConfig({
    this.autoStopOnEndpoint = true,
    this.autoReset = false,
    this.silenceThresholdSec,
  });

  /// 默认配置: 自动停止，不自动重置
  factory VadConfig.defaultConfig() => const VadConfig();

  /// 连续识别配置: 不停止，自动重置
  factory VadConfig.continuous() => const VadConfig(
        autoStopOnEndpoint: false,
        autoReset: true,
      );
}

/// 等麦克风的上限。原生调用无法中断，到时只是不再等它
class MicrophoneLimits {
  const MicrophoneLimits({
    this.open = const Duration(seconds: 10),
    this.read = const Duration(seconds: 2),
    this.overdue = const Duration(seconds: 1),
  });

  /// 打开设备，以及打开后的第一次读取：蓝牙耳机切换到通话模式要几秒
  final Duration open;

  /// 已经有声音之后的一次读取，平时 100ms
  final Duration read;

  /// 已经超时的调用，新录音再等它多久
  final Duration overdue;
}

/// 停止时麦克风一直没有返回，也没有识别出文字
class MicrophoneStalledException implements Exception {
  const MicrophoneStalledException();
}

/// 录音为什么中断
enum _Interruption { deviceLost, stalled, failed }

/// 正在停止时采集循环出错；[text] 是出错前识别出的文字
class RecordingFailedException implements Exception {
  const RecordingFailedException(this.text);
  final String text;

  /// 不带文字，它可能进入日志
  @override
  String toString() => 'RecordingFailedException';
}

/// 一次录音。作废之后，它的循环和迟到的读取不能再碰引擎、音量、结果和状态
class _Recording {
  /// 不再采集新的声音；正在读的这一块仍然有效
  bool stopRequested = false;

  /// 正在停止时采集循环抛了异常，由 stop() 抛出
  RecordingFailedException? failure;

  /// 采集已经中断，没有尾音可读
  bool interrupted = false;

  /// 麦克风没有反应，后面的声音没有收到
  bool stalled = false;

  /// 读取连续报错的计时；null 表示上一次读取正常
  Timer? _failing;
  bool _failedTooLong = false;

  /// 读取报错，返回是否已经连续 [limit]。短暂的错误会自己恢复
  bool readFailed(Duration limit) {
    _failing ??= Timer(limit, () => _failedTooLong = true);
    return _failedTooLong;
  }

  void readSucceeded() {
    _failing?.cancel();
    _failing = null;
    _failedTooLong = false;
  }

  /// 设备已经为这次录音打开
  bool opened = false;

  /// 已经收到过声音
  bool heard = false;

  /// 采集循环；null 表示还没开始，从不抛异常
  Future<void>? loop;
  final firstChunk = Completer<void>(); // 首帧处理完成信号 (冷启动优化)
  final _abandoned = Completer<void>();

  bool get isAbandoned => _abandoned.isCompleted;
  Future<void> get whenAbandoned => _abandoned.future;
  void abandon() {
    readSucceeded();
    if (!isAbandoned) _abandoned.complete();
  }
}

/// 还没返回的设备调用，包括排在它后面的
class _DeviceCall {
  _DeviceCall(this.limit, this.overdue);
  final Duration limit;

  /// 已经等过一次完整的上限
  bool overdue;
  late final Future<void> done;
}

/// 音频-推理流水线
///
/// 将音频采集和语音识别整合为一体的流水线服务。
/// 实现零拷贝数据流: PortAudio -> ASREngine (同一内存指针)
///
/// 使用示例:
/// ```dart
/// final pipeline = AudioInferencePipeline(
///   audioCapture: audioCapture,
///   asrEngine: ZipformerEngine(),
///   modelManager: modelManager,
/// );
///
/// pipeline.resultStream.listen((text) => print('识别: $text'));
/// await pipeline.start();
/// // ... 录音中 ...
/// final finalText = await pipeline.stop();
/// await pipeline.dispose();
/// ```
class AudioInferencePipeline {
  // === 常量定义 ===
  /// 默认 Rule2 静音阈值 (秒) - 与 ZipformerConfig 默认值保持一致
  static const double kDefaultRule2Silence = 1.2;
  // === 依赖注入 (通过构造函数传入，便于测试) ===
  final AudioCapture _audioCapture;
  ASREngine _asrEngine; // 改为 ASREngine 抽象接口
  final ModelManager _modelManager;

  // === 配置选项 ===
  final bool enableDebugLog;
  final MicrophoneLimits limits;

  // === 状态管理 ===
  final StreamController<String> _resultController =
      StreamController.broadcast();
  final StreamController<PipelineState> _stateController =
      StreamController.broadcast();
  final StreamController<EndpointEvent> _endpointController =
      StreamController.broadcast(); // Story 2-6: VAD 端点事件流
  PipelineState _state = PipelineState.idle;
  PipelineError _lastError = PipelineError.none;
  /// 最近一次录音
  _Recording? _recording;
  _DeviceCall? _deviceCall;
  Future<String>? _cloudStop;
  Future<void>? _localStop;
  Future<void>? _cancelInFlight;
  bool _cloudCancelled = false;
  bool get isCloud => _asrEngine.engineType == ASREngineType.deepseek;
  String _lastEmittedText = ''; // 用于去重
  DateTime _lastChunkTime = DateTime.now();
  bool _isDisposed = false; // M1 修复: 防止在关闭后访问 StreamController

  // Story 2-6: VAD 相关状态
  VadConfig _vadConfig = VadConfig.defaultConfig();
  DateTime? _recordingStartTime;
  bool _vadTriggeredStop = false; // 防止 VAD 和 stop() 发送重复事件

  // 麦克风预热门控：板载声卡从挂起恢复时，前 ~0.8s 采样钉死在满量程
  // (语音被抹掉)，随后直流漂移约 1s。门控期间丢弃饱和块，稳定后才发出 micReady，
  // UI 据此从"麦克风准备中"切到"正在聆听"，引导用户在可用时再开口。
  static const double _kWarmupSaturation = 0.98; // 视为削顶的幅度
  static const double _kWarmupMaxDc = 0.6; // 块均值超过此值视为未稳定
  static const int _kWarmupStableChunks = 2; // 出现过瞬态后需连续稳定的块数
  static const int _kWarmupTimeoutMs = 1500; // 兜底：最长门控时长
  Completer<void> _micReadyCompleter = Completer<void>()..complete();
  bool _sawWarmupTransient = false;
  int _warmupStableChunks = 0;
  DateTime? _warmupStartTime;

  // AC5 延迟测量 (H1 修复)
  static const int _latencyThresholdMs = 200;
  final List<double> _latencySamples = [];
  double _maxLatencyMs = 0;

  // === 构造函数 ===
  AudioInferencePipeline({
    required AudioCapture audioCapture,
    required ASREngine asrEngine,
    required ModelManager modelManager,
    this.enableDebugLog = false,
    VadConfig? vadConfig, // Story 2-6: 可选 VAD 配置
    this.limits = const MicrophoneLimits(),
  })  : _audioCapture = audioCapture,
        _asrEngine = asrEngine,
        _modelManager = modelManager {
    if (vadConfig != null) {
      _vadConfig = vadConfig;
    }
  }

  // === 公开接口 ===

  /// 识别结果流 (去重后的文本)
  Stream<String> get resultStream => _resultController.stream;

  /// 状态变化流
  Stream<PipelineState> get stateStream => _stateController.stream;

  /// Story 2-6: VAD 端点事件流
  Stream<EndpointEvent> get endpointStream => _endpointController.stream;

  /// 是否正在运行
  bool get isRunning => _state == PipelineState.running;

  /// 当前状态
  PipelineState get state => _state;

  /// 最近一次错误
  PipelineError get lastError => _lastError;

  /// Story 3-7: 获取更详细的 ASR 错误 (AC9: 显示具体原因)
  ASRError get lastASRError => _asrEngine.lastError;

  /// 麦克风输出已稳定（本次录音）。未在录音时为已完成状态。
  Future<void> get micReady => _micReadyCompleter.future;

  /// 麦克风输出是否已稳定
  bool get isMicReady => _micReadyCompleter.isCompleted;

  /// Story 2-6: 当前 VAD 配置
  VadConfig get vadConfig => _vadConfig;

  /// Story 2-6: 设置 VAD 配置 (仅在 idle 状态有效)
  ///
  /// 返回 true 表示设置成功，返回 false 表示当前状态不允许修改。
  /// 注意: 如果 Pipeline 正在运行，配置将不会生效，需要先调用 stop()。
  bool setVadConfig(VadConfig config) {
    if (_state != PipelineState.idle) {
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[Pipeline] ⚠️ setVadConfig 失败: 当前状态为 $_state，需要 idle 状态');
      }
      return false;
    }
    _vadConfig = config;
    return true;
  }

  /// 热切换模型版本 (Zipformer int8/standard)
  ///
  /// 注意：由于 onnxruntime 的限制，运行时切换模型需要重启应用。
  /// 此方法仅保存配置，不进行实际切换。
  ///
  /// 返回 true 表示配置已保存（需要重启生效），false 表示失败
  Future<bool> switchModelType(ModelType modelType) async {
    // 配置已在 SettingsService 中保存，这里只返回成功
    // 实际切换会在下次应用启动时生效
    return true;
  }

  /// Story 2-7: 切换 ASR 引擎 (Zipformer ↔ SenseVoice)
  ///
  /// 注意：由于 onnxruntime 的限制，切换引擎需要销毁并重建 Pipeline。
  /// 此操作会停止当前录音，释放旧引擎资源，然后创建新引擎。
  ///
  /// [newEngine] 新的 ASR 引擎实例，应当已经加载好：旧引擎在这里释放
  ///
  /// 返回 [PipelineError.none] 表示成功
  Future<PipelineError> switchEngine(ASREngine newEngine) async {
    // 1. 如果正在运行，先停止
    if (_state == PipelineState.running) {
      await stop();
    }

    // 2. 释放旧引擎资源 (但不关闭 StreamController)
    _asrEngine.dispose();

    // 3. 替换为新引擎
    _asrEngine = newEngine;

    // 4. 重置状态
    _lastError = PipelineError.none;
    _lastEmittedText = '';

    if (enableDebugLog) {
      // ignore: avoid_print
      print('[Pipeline] 🔄 引擎已切换为: ${newEngine.engineType}');
    }

    return PipelineError.none;
  }

  /// Story 2-7: 获取当前引擎类型
  ASREngineType get currentEngineType => _asrEngine.engineType;

  /// 构造引擎配置 (start() 与 main._preInitializeEngine 共用，杜绝配置漂移)
  ///
  /// 引擎对已初始化实例直接返回，配置不一致会被静默忽略，
  /// 因此预初始化必须与运行期使用完全相同的配置。
  ///
  /// [silenceThresholdSec] 为 null 时使用 [kDefaultRule2Silence]，
  /// 与 VadConfig.silenceThresholdSec 的语义一致；仅对 Zipformer 生效，
  /// SenseVoice 的端点检测由独立 VAD 模型负责，忽略该参数。
  static ASRConfig buildEngineConfig({
    required ASREngineType engineType,
    required ModelManager modelManager,
    double? silenceThresholdSec,
  }) {
    if (engineType == ASREngineType.deepseek) {
      return DeepSeekConfig(apiKey: SettingsService.instance.deepseekApiKey);
    }
    final silenceThreshold = silenceThresholdSec ?? kDefaultRule2Silence;
    final useInt8 = SettingsService.instance.isInitialized
        ? SettingsService.instance.modelType == ModelType.int8
        : true; // 默认使用 int8

    if (engineType == ASREngineType.qwen3Asr) {
      final settings = SettingsService.instance;
      return Qwen3AsrConfig(
        modelDir: modelManager.getModelPathForEngine(EngineType.qwen3Asr),
        vadModelPath: modelManager.vadModelFilePath,
        numThreads: settings.qwen3AsrNumThreads,
        maxNewTokens: settings.qwen3AsrMaxNewTokens,
        hotwords: settings.qwen3AsrHotwords,
      );
    }
    if (engineType == ASREngineType.zipformer) {
      return ZipformerConfig(
        modelDir: modelManager.getModelPathForEngine(EngineType.zipformer),
        useInt8Model: useInt8,
        // 多线程时 onnxruntime 在两块之间空转，占满两个多核，每次解码只快约 15ms
        numThreads: 1,
        sampleRate: 16000,
        enableEndpoint: true, // Story 2-6: VAD 端点检测
        rule1MinTrailingSilence: 2.4,
        rule2MinTrailingSilence: silenceThreshold,
        rule3MinUtteranceLength: 20.0,
      );
    } else {
      // SenseVoice 配置
      final language =
          SettingsService.instance.senseVoiceLanguage.trim().toLowerCase();
      return SenseVoiceConfig(
        modelDir: modelManager.getModelPathForEngine(EngineType.sensevoice),
        vadModelPath: modelManager.vadModelFilePath,
        useItn: SettingsService.instance.senseVoiceUseItn,
        language: _senseVoiceLanguages.contains(language) ? language : 'auto',
      );
    }
  }

  static const _senseVoiceLanguages = {'auto', 'zh', 'en', 'ja', 'ko', 'yue'};

  /// 获取延迟统计信息 (AC5: 端到端延迟 < 200ms)
  LatencyStats get latencyStats {
    if (_latencySamples.isEmpty) {
      return LatencyStats.empty();
    }
    final sum = _latencySamples.reduce((a, b) => a + b);
    final overCount =
        _latencySamples.where((l) => l > _latencyThresholdMs).length;
    return LatencyStats(
      sampleCount: _latencySamples.length,
      avgLatencyMs: sum / _latencySamples.length,
      maxLatencyMs: _maxLatencyMs,
      overThresholdCount: overCount,
    );
  }

  /// 启动流水线
  ///
  /// 初始化音频采集和识别引擎，然后开始采集循环。
  ///
  /// 返回错误类型:
  /// - [PipelineError.none] 成功
  /// - [PipelineError.modelNotReady] 模型未就绪
  /// - [PipelineError.recognizerFailed] Sherpa 初始化失败
  /// - [PipelineError.audioInitFailed] 音频设备初始化失败，或一直没有反应
  ///
  /// 等设备有上限，见 [MicrophoneLimits]。启动途中 [cancel]、[stop] 会让它马上返回
  /// [PipelineError.none]，但不开始录音；迟到的设备自己关掉。
  Future<PipelineError> start() async {
    if (_state == PipelineState.running) {
      return PipelineError.none;
    }

    if (_state == PipelineState.stopping || _isDisposed) {
      return PipelineError.recognizerFailed;
    }
    _recording?.abandon();
    final recording = _recording = _Recording();
    _cloudCancelled = false;
    _lastEmittedText = '';
    _setState(PipelineState.initializing);

    // AC5: 重置延迟统计
    _latencySamples.clear();
    _maxLatencyMs = 0;

    // Story 2-6: 重置 VAD 状态
    _recordingStartTime = DateTime.now();
    _vadTriggeredStop = false;

    // 1. 检查当前引擎的模型就绪状态
    final engineType = switch (_asrEngine.engineType) {
      ASREngineType.zipformer => EngineType.zipformer,
      ASREngineType.sensevoice => EngineType.sensevoice,
      ASREngineType.qwen3Asr => EngineType.qwen3Asr,
      ASREngineType.deepseek => EngineType.deepseek,
    };
    if (!isCloud && !_modelManager.isEngineReady(engineType)) {
      _setError(PipelineError.modelNotReady);
      return _lastError;
    }

    // 2. 初始化 ASREngine (使用 VadConfig 中的静音阈值和 SettingsService 中的模型类型)
    // 配置构造与预初始化共用 buildEngineConfig，杜绝配置漂移
    final config = buildEngineConfig(
      engineType: _asrEngine.engineType,
      modelManager: _modelManager,
      silenceThresholdSec: _vadConfig.silenceThresholdSec,
    );

    final asrError = await _asrEngine.initialize(config);
    if (recording.isAbandoned) return _abandonedStart;
    if (asrError != ASRError.none) {
      _setError(PipelineError.recognizerFailed);
      return _lastError;
    }

    // initialize() 在已初始化时早退，不会重建流。若上一次收尾时流重建失败，
    // 必须在这里恢复，否则引擎会静默失效（按键无反应且无报错）。
    if (!_asrEngine.ensureStreamReady()) {
      _setError(PipelineError.recognizerFailed);
      return _lastError;
    }

    // 3. 重置预热门控，然后启动 AudioCapture
    _micReadyCompleter = Completer<void>();
    _sawWarmupTransient = false;
    _warmupStableChunks = 0;
    _textIncomplete = false;

    final opened = await _openMicrophone(recording);
    if (recording.isAbandoned) {
      if (recording.opened) _closeMicrophone();
      return _abandonedStart;
    }
    if (!opened) {
      recording.abandon();
      _markMicReady();
      _setError(PipelineError.audioInitFailed);
      return _lastError;
    }

    // 后台识别的结果在两块声音之间到达，不等下一块就显示
    if (_asrEngine case final BackgroundRecognizer engine) {
      engine.onResult = () {
        if (recording.isAbandoned || _state != PipelineState.running) return;
        _publishResult(_asrEngine.getResult(), _lastChunkTime);
      };
    }

    // 4. 更新状态并启动采集循环。门控从设备打开之后计时，打开可能要几秒
    _warmupStartTime = DateTime.now();
    _setState(PipelineState.running);
    recording.loop = _runCaptureLoop(recording); // 不 await，后台运行

    // 5. 等待首帧处理完成，避免冷启动丢失语音 (最长等待 150ms)
    await recording.firstChunk.future.timeout(
      const Duration(milliseconds: 150),
      onTimeout: () {
        if (enableDebugLog) {
          // ignore: avoid_print
          print('[Pipeline] ⚠️ 首帧等待超时，继续执行');
        }
      },
    );

    return PipelineError.none;
  }

  PipelineError get _abandonedStart =>
      _isDisposed ? PipelineError.recognizerFailed : PipelineError.none;

  /// 启动途中不再需要这次录音
  void _abandonStart() {
    _recording?.abandon();
    _markMicReady();
    _setState(PipelineState.idle);
  }

  /// 打开麦克风。失败、抛异常或到时没有返回都是 false
  Future<bool> _openMicrophone(_Recording recording) async {
    // 上一次的读取或打开还占着缓冲区和设备，一起用会混进旧声音。
    // 已经知道它卡住时只再等一小会儿
    final previous = _deviceCall;
    if (previous != null &&
        !await _returned(previous.done,
            previous.overdue ? limits.overdue : previous.limit, recording)) {
      return false;
    }
    final opening = _callDevice(() async {
      final error = await _audioCapture.start();
      if (error != AudioCaptureError.none) return false;
      // 迟到了：关掉设备也算在这次调用里，下一次录音会等它
      if (recording.isAbandoned) {
        await _audioCapture.stop();
        return false;
      }
      return recording.opened = true;
    }, limits.open);
    if (!await _returned(opening, limits.open, recording)) return false;
    try {
      return await opening;
    } catch (e) {
      // ignore: avoid_print
      print('[Pipeline] ⚠️ 打开麦克风失败: ${e.runtimeType}');
      return false;
    }
  }

  /// 调用设备，并记下它还没有返回。所有会阻塞的设备调用都经过这里
  Future<T> _callDevice<T>(Future<T> Function() call, Duration limit) {
    final previous = _deviceCall;
    final current = _deviceCall = _DeviceCall(
        previous != null && previous.limit > limit ? previous.limit : limit,
        previous?.overdue ?? false);
    final result = Future<T>.sync(call);
    current.done = Future.wait([
      if (previous != null) previous.done,
      result.then<void>((_) {}, onError: (Object _) {}),
    ]).then((_) {
      if (identical(_deviceCall, current)) _deviceCall = null;
    });
    return result;
  }

  /// 等设备返回，最多 [limit]；到时或 [recording] 作废时不再等，返回 false
  ///
  /// 界面线程忙的时间不算：计时器迟到多久就再等多久 (最多 [limit])，至少让已经到达的消息先处理。
  Future<bool> _returned(Future<void> call, Duration limit,
      [_Recording? recording]) async {
    final watch = Stopwatch()..start();
    final returned = Future.any<bool?>([
      call.then((_) => true, onError: (Object _) => true),
      if (recording != null) recording.whenAbandoned.then((_) => false),
    ]);
    var result = await returned.timeout(limit, onTimeout: () => null);
    if (result == null) {
      var late = watch.elapsed - limit;
      if (late.isNegative) late = Duration.zero;
      if (late > limit) late = limit;
      result = await returned.timeout(late, onTimeout: () => null);
    }
    if (result != null) return result;
    _deviceCall?.overdue = true;
    // ignore: avoid_print
    print('[Pipeline] ⚠️ 麦克风 ${limit.inMilliseconds}ms 没有反应');
    return false;
  }

  /// 最近一次 [stop] 时麦克风没有反应，后面说的话可能不在结果里
  bool get isTextIncomplete => _textIncomplete;
  bool _textIncomplete = false;

  /// 停止流水线
  ///
  /// 停止采集，处理剩余数据，返回最终识别结果。
  ///
  /// 麦克风不再返回时，到时用已经收到的声音；什么都没识别出来则抛
  /// [MicrophoneStalledException]。采集循环在停止途中出错时抛
  /// [RecordingFailedException] (云端照常上传)。录音途中的中断已经发出事件，见 [EndpointEvent]。
  Future<String> stop() async {
    if (_state == PipelineState.initializing) {
      _abandonStart();
      return '';
    }
    if (isCloud) {
      if (_cloudStop != null) return _cloudStop!;
      if (_state != PipelineState.running) return "";
      final pending = _stopCloud();
      _cloudStop = pending;
      try {
        return await pending;
      } finally {
        _cloudStop = null;
      }
    }
    if (_state != PipelineState.running) {
      return _lastEmittedText;
    }

    _setState(PipelineState.stopping);
    final recording = _recording!..stopRequested = true;
    final stopped = Completer<void>();
    _localStop = stopped.future;

    try {
      return await _finishLocal(recording);
    } finally {
      // 收尾抛异常也要关掉麦克风、回到空闲，否则之后每次录音都启动失败
      recording.abandon();
      _closeMicrophone();
      // 注意: 不再调用 _asrEngine.reset() —— 会话隔离已由 finalizeUtterance()
      // 内部的流重建承担。上游 Reset() 不清特征提取器，残留帧会串入下一次发话。
      _resetVoiceLevel();
      _markMicReady();
      _lastEmittedText = '';
      _vadTriggeredStop = false; // Story 2-6: 重置标志
      _recordingStartTime = null; // Story 2-6: 清空录音开始时间
      _setState(PipelineState.idle);
      _localStop = null;
      stopped.complete();
    }
  }

  /// 关麦克风，不等它：设备可能没有反应，下一次打开之前会等它完成。
  /// 失败只记录，不能丢掉识别结果或停在半路
  void _closeMicrophone() {
    unawaited(_callDevice(_audioCapture.stop, limits.read)
        .catchError((Object e) {
      // ignore: avoid_print
      print('[Pipeline] ⚠️ 关闭麦克风失败: ${e.runtimeType}');
    }));
  }

  /// 清空引擎；失败只记录，不能停在半路
  void _resetEngine() {
    try {
      _asrEngine.reset();
    } catch (e) {
      // ignore: avoid_print
      print('[Pipeline] ⚠️ 清空识别引擎失败: ${e.runtimeType}');
    }
  }

  /// 等采集循环结束，读完尾音。之后这次录音作废，迟到的读取不再有效
  Future<void> _finishCapture(_Recording recording) async {
    // 必须等在飞读取结束，避免收尾与采集循环共用同一缓冲区。
    if (!await _returned(recording.loop!, limits.read, recording)) {
      recording.stalled = !recording.isAbandoned;
    } else if (!_vadTriggeredStop && !recording.interrupted) {
      await _drainTailAudio(recording);
    }
    _textIncomplete = recording.stalled;
    recording.abandon();
    // 收尾识别或上传可能要几秒，圆点不能停在最后的音量
    _resetVoiceLevel();
  }

  /// 本地引擎收尾：读完尾音，取最终结果
  Future<String> _finishLocal(_Recording recording) async {
    await _finishCapture(recording);
    if (_isDisposed) return '';
    // 引擎已经收过尾，文字在异常或事件里
    if (recording.failure != null) throw recording.failure!;
    if (recording.interrupted && !recording.stalled) return '';

    // 结束本次发话并取最终结果。
    // 由引擎自行处理尾帧: 流式模型末尾不足一个 chunk 的音频进不了解码循环，
    // 必须补静音 padding 才能解出最后几个字，同时重建流避免残留串入下一次。
    //
    // VAD 触发的停止已在 _handleEndpoint() 收过尾并重建了流，此处不得重复
    // 收尾 —— 否则会给全新空流再灌一遍 padding、多跑一次解码和流重建，
    // 也违反 finalizeUtterance() "一次发话只调用一次"的契约。
    final finalResult = _vadTriggeredStop
        ? _asrEngine.getResult()
        : await _asrEngine.finalizeUtterance();
    if (recording.stalled && finalResult.text.isEmpty) {
      throw const MicrophoneStalledException();
    }

    // Story 2-6: 发送手动停止事件 (仅当不是 VAD 触发时)
    if (!_vadTriggeredStop && !_isDisposed && !_endpointController.isClosed) {
      final durationMs = _recordingStartTime != null
          ? DateTime.now().difference(_recordingStartTime!).inMilliseconds
          : 0;
      final event = EndpointEvent(
        finalText: finalResult.text,
        isVadTriggered: false,
        durationMs: durationMs,
        latencyStats: latencyStats,
      );
      _endpointController.add(event);
      await null; // 让事件先于 stop() 的返回值送达
    }

    return finalResult.text;
  }

  /// 读取尾音；失败时用已经收到的声音继续识别，和读取返回错误一样
  Future<void> _drainTailAudio(_Recording recording) async {
    try {
      await _readTailAudio(recording);
    } catch (e) {
      if (!recording.isAbandoned) recording.stalled = true;
      // ignore: avoid_print
      print('[Pipeline] ⚠️ 读取尾音失败: ${e.runtimeType}');
    }
  }

  /// 固定停止时的待读量，避免持续录音让“排空”永远追不上末尾。
  /// 至少再读一块；查不到待读量时读 300ms。
  /// 麦克风到时没有返回就不再读：那次读取还占着缓冲区。
  Future<void> _readTailAudio(_Recording recording) async {
    Future<bool> returned(Future<void> call) async {
      if (await _returned(call, limits.read, recording)) return true;
      recording.stalled = !recording.isAbandoned;
      return false;
    }

    final querying = _callDevice(_audioCapture.pendingFrames, limits.read);
    if (!await returned(querying)) return;
    final pending = await querying;
    const block = AudioConfig.framesPerBuffer;
    var remaining = pending == null
        ? block * 3
        : pending > block
            ? pending
            : block;
    var drained = 0;
    while (remaining > 0 && !recording.isAbandoned) {
      final requested = remaining < AudioConfig.framesPerBuffer
          ? remaining
          : AudioConfig.framesPerBuffer;
      final buffer = _audioCapture.buffer;
      final reading = _callDevice(
          () => _audioCapture.readAsync(buffer, requested), limits.read);
      if (!await returned(reading)) break;
      final count = await reading;
      if (recording.isAbandoned) break;
      if (count <= 0) {
        recording.stalled = true;
        break;
      }
      _asrEngine.acceptWaveform(AudioConfig.sampleRate, buffer, count);
      while (_asrEngine.isReady()) {
        _asrEngine.decode();
      }
      remaining -= count;
      drained += count;
    }
    if (enableDebugLog) {
      // ignore: avoid_print
      print('[Pipeline] 尾音收尾: pendingFrames=$pending, drainedFrames=$drained');
    }
  }

  /// 云端收尾：先彻底停止采集，再发送请求。取消不会走上传路径。
  Future<String> _stopCloud() async {
    _setState(PipelineState.stopping);
    final recording = _recording!..stopRequested = true;
    try {
      await _finishCapture(recording);
      _closeMicrophone();
      if (_cloudCancelled || _isDisposed) return '';
      final result = await _asrEngine.finalizeUtterance();
      if (_cloudCancelled || _isDisposed) return '';
      if (recording.stalled && result.text.isEmpty) {
        throw const MicrophoneStalledException();
      }
      return result.text;
    } finally {
      recording.abandon();
      _markMicReady();
      _resetVoiceLevel();
      _closeMicrophone();
      _resetEngine();
      _lastEmittedText = '';
      _recordingStartTime = null;
      _setState(PipelineState.idle);
    }
  }

  /// 正在停止的录音已经作废，不用再等麦克风
  void abandonStop() {
    if (_state != PipelineState.stopping) return;
    _recording?.abandon();
    _discardInBackground();
  }

  /// 不等后台正在进行的识别；引擎不在后台运行时返回 false
  bool _discardInBackground() {
    if (_asrEngine case final BackgroundRecognizer engine) {
      engine.discardUtterance();
      return true;
    }
    return false;
  }

  /// 取消本次录音并丢弃结果 (Esc 取消)
  ///
  /// 与 [stop] 的区别：不排空尾音、不发送端点事件，尽快释放麦克风。
  /// 仍需调用一次 finalizeUtterance() 重建流，否则本次残留音频会串入下一次发话。
  Future<void> cancel() async {
    if (_cancelInFlight != null) return _cancelInFlight!;
    final pending = _cancelRecording();
    _cancelInFlight = pending;
    try {
      await pending;
    } finally {
      _cancelInFlight = null;
    }
  }

  Future<void> _cancelRecording() async {
    if (_state == PipelineState.initializing) {
      _abandonStart();
      return;
    }
    if (isCloud && _state == PipelineState.stopping) {
      _cloudCancelled = true;
      _recording?.abandon();
      _resetEngine();
      try {
        await _cloudStop;
      } catch (_) {}
      return;
    }
    if (_state != PipelineState.running) return;

    _setState(PipelineState.stopping);
    final recording = _recording!..abandon();
    await _waitForLoop(recording);
    _closeMicrophone();

    // VAD 触发的停止已在 _handleEndpoint() 收过尾，不得重复收尾
    if (!_vadTriggeredStop) {
      try {
        if (isCloud) {
          _resetEngine();
        } else if (!_discardInBackground()) {
          await _asrEngine.finalizeUtterance();
        }
      } catch (e) {
        if (enableDebugLog) {
          // ignore: avoid_print
          print('[Pipeline] ⚠️ cancel 收尾失败: ${e.runtimeType}');
        }
      }
    }

    _markMicReady();
    _resetVoiceLevel();
    _lastEmittedText = '';
    _vadTriggeredStop = false;
    _recordingStartTime = null;
    _setState(PipelineState.idle);
  }

  /// 作废之后等采集循环退出，通常不到 100ms；麦克风没有反应时不等它
  Future<void> _waitForLoop(_Recording recording) async {
    await recording.loop
        ?.timeout(const Duration(milliseconds: 300), onTimeout: () {});
  }

  /// 释放所有资源
  Future<void> dispose() async {
    // M1 修复: 标记已释放，防止后续访问 StreamController
    _isDisposed = true;
    _markMicReady();
    _resetVoiceLevel();
    if (_state == PipelineState.initializing) _abandonStart();
    if (isCloud) await cancel();
    final recording = _recording;
    recording?.abandon();

    // 1. 如果正在运行或正在停止，先确保停止
    if (_state == PipelineState.running || _state == PipelineState.stopping) {
      _discardInBackground();
      await _waitForLoop(recording!);
      _closeMicrophone();
    }

    // 2. 关闭 StreamController
    await _resultController.close();
    await _stateController.close();
    await _endpointController.close(); // Story 2-6: 关闭端点事件流

    // 3. 释放原生资源。还有调用没返回时，它可能还在写缓冲区，收尾也可能还要用引擎：
    //    等它们返回再释放，一直不返回就不释放；退出应用不能被它卡住
    final release = Future.wait([
      if (_deviceCall != null) _deviceCall!.done,
      if (recording?.loop != null) recording!.loop!,
      if (_localStop != null) _localStop!,
    ]).then((_) async {
      _asrEngine.dispose();
      await _audioCapture.dispose();
      return true;
    });
    final released = await release.timeout(const Duration(milliseconds: 300),
        onTimeout: () {
      // ignore: avoid_print
      print('[Pipeline] ⚠️ 麦克风没有反应，返回之后再释放');
      return false;
    });
    // 后台还在识别时退出进程会崩溃，等它算完当前这一段
    if (_asrEngine case final BackgroundRecognizer engine when released) {
      await engine.released
          .timeout(const Duration(seconds: 3), onTimeout: () {});
    }

    // 4. 清理状态
    _state = PipelineState.idle;
    _latencySamples.clear();
    _maxLatencyMs = 0;
  }

  // === 私有方法 ===

  /// 采集-推理循环，从不抛异常
  Future<void> _runCaptureLoop(_Recording recording) async {
    try {
      await _captureLoop(recording);
    } catch (e) {
      // ignore: avoid_print
      print('[Pipeline] ❌ 录音出错: ${e.runtimeType}');
      if (!recording.isAbandoned) {
        await _interrupt(recording, _Interruption.failed);
      }
    }
    if (!recording.firstChunk.isCompleted) recording.firstChunk.complete();
    if (recording.isAbandoned) return;

    // Story 2-6: VAD 自动停止时的清理逻辑
    // 注意: 不再调用 _asrEngine.reset() —— VAD 端点路径的 _handleEndpoint()
    // 已通过 finalizeUtterance() 重建了流，此时 stream 是全新的，无需 reset。
    _markMicReady(); // 循环退出 (含设备丢失/VAD 停止) 时释放等待者
    if (_vadTriggeredStop && _state == PipelineState.running) {
      _closeMicrophone();
      _lastEmittedText = '';
      _vadTriggeredStop = false;
      _recordingStartTime = null;
      _setState(PipelineState.idle);
    }
  }

  Future<void> _captureLoop(_Recording recording) async {
    final stopwatch = Stopwatch();
    // 读取本身会等到新的声音。这里只防止读取立刻返回时空转；
    // 不能接近一块的长度，否则每块多等一点，录得越久越落后
    const targetDurationMs = 50;
    bool stopping() =>
        recording.stopRequested ||
        recording.isAbandoned ||
        _state != PipelineState.running;

    while (!stopping()) {
      stopwatch.reset();
      stopwatch.start();

      await _processSingleChunk(recording);

      // 首帧处理完成后，通知 start() 可以返回
      if (!recording.firstChunk.isCompleted) recording.firstChunk.complete();

      // 提前检查停止标志
      if (stopping()) break;

      stopwatch.stop();

      // 性能监控: 记录超过阈值的情况
      if (enableDebugLog && stopwatch.elapsedMilliseconds > 20) {
        // ignore: avoid_print
        print('[Pipeline] 处理耗时: ${stopwatch.elapsedMilliseconds}ms');
      }

      // 可中断的延迟: 每 10ms 检查一次停止标志
      final elapsedMs = stopwatch.elapsedMilliseconds;
      if (elapsedMs < targetDurationMs) {
        await _interruptibleDelay(targetDurationMs - elapsedMs, stopping);
      }
    }
  }

  /// 采集中断：结束录音，已经收到的声音和文字都留着，从不抛异常。
  ///
  /// 正在停止时，云端把它当作采集结束照常上传；录音途中则发事件，文字只走一条路：
  /// 本地在事件里，云端还没有上传，由 [stop] 返回。
  Future<void> _interrupt(_Recording recording, _Interruption cause) async {
    _resetVoiceLevel();
    recording.stopRequested = true;
    if (cause == _Interruption.stalled) recording.stalled = true;
    final stopping = _state != PipelineState.running;
    if (stopping && (isCloud || recording.stalled)) {
      recording.interrupted = true;
      return;
    }
    final text = isCloud ? '' : await _finalizeKeptText();
    if (recording.isAbandoned) return;
    recording.interrupted = true;
    if (_state != PipelineState.running && cause == _Interruption.failed) {
      recording.failure = RecordingFailedException(text);
      return;
    }
    if (!_endpointController.isClosed) {
      _endpointController.add(EndpointEvent(
        finalText: text,
        isVadTriggered: false,
        durationMs: _recordingStartTime != null
            ? DateTime.now().difference(_recordingStartTime!).inMilliseconds
            : 0,
        latencyStats: latencyStats,
        isDeviceLost: cause == _Interruption.deviceLost,
        isFailed: cause == _Interruption.failed,
        isStalled: cause == _Interruption.stalled,
        isUploadPending: isCloud,
      ));
    }
    if (enableDebugLog) {
      final what = switch (cause) {
        _Interruption.deviceLost => '设备丢失',
        _Interruption.stalled => '麦克风没有反应',
        _Interruption.failed => '录音出错',
      };
      // ignore: avoid_print
      print('[Pipeline] 🔌 $what，已保存文本: ${text.length} 字');
    }
    if (_state != PipelineState.running) return;
    _markMicReady();
    _closeMicrophone();
    if (isCloud) return;
    recording.abandon();
    _lastEmittedText = '';
    _setError(switch (cause) {
      _Interruption.deviceLost => PipelineError.deviceUnavailable,
      _Interruption.stalled => PipelineError.audioInitFailed,
      _Interruption.failed => PipelineError.recognizerFailed,
    });
  }

  /// 本地引擎：录音意外中断时取出已经识别的文字，并让引擎不带残留；从不抛异常
  Future<String> _finalizeKeptText() async {
    try {
      final result = await _asrEngine.finalizeUtterance();
      if (result.text.isNotEmpty) return result.text;
    } catch (e) {
      // 忽略解码错误，使用已有的文本
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[Pipeline] ⚠️ 获取已识别的文字失败: ${e.runtimeType}');
      }
    }
    return _lastEmittedText;
  }

  /// 可中断的延迟，每 10ms 检查一次停止标志
  Future<void> _interruptibleDelay(
      int totalMs, bool Function() stopping) async {
    const checkIntervalMs = 10;
    var remainingMs = totalMs;

    while (remainingMs > 0 && !stopping()) {
      final delayMs =
          remainingMs > checkIntervalMs ? checkIntervalMs : remainingMs;
      await Future.delayed(Duration(milliseconds: delayMs));
      remainingMs -= delayMs;
    }
  }

  /// 处理单个音频块
  Future<void> _processSingleChunk(_Recording recording) async {
    // AC5 延迟测量: 记录音频采集开始时间
    final chunkStartTime = _lastChunkTime = DateTime.now();

    // 零拷贝: 直接使用 AudioCapture 的内部缓冲区
    // 异步读取: 阻塞等待碎片发生在后台 isolate，UI 可实时渲染部分结果
    final levelEpoch = _levelEpoch;
    final buffer = _audioCapture.buffer;
    final limit = recording.heard ? limits.read : limits.open;
    final reading = _callDevice(
        () => _audioCapture.readAsync(buffer, AudioConfig.framesPerBuffer),
        limit);
    final returned = await _returned(reading, limit);

    // 迟到的读取：缓冲区、引擎和状态都已经不属于这次录音
    if (recording.isAbandoned) return;
    if (!returned) return _interrupt(recording, _Interruption.stalled);
    final samplesRead = await reading;
    if (recording.isAbandoned) return;

    // 错误检查: read() 返回 -1 表示错误
    if (samplesRead == -1) {
      // Story 3-7: 设备丢失时发送 EndpointEvent 并保存已识别文本
      if (_audioCapture.lastReadError == AudioCaptureError.deviceUnavailable) {
        return _interrupt(recording, _Interruption.deviceLost);
      }
      // 音频服务重启之后，这个流的读取一直报错。正在停止时由读尾音判断
      if (recording.readFailed(limits.read) && !recording.stopRequested) {
        return _interrupt(recording, _Interruption.stalled);
      }
      return;
    }

    if (samplesRead > 0) {
      recording.heard = true;
      recording.readSucceeded();
      // 麦克风预热门控：未稳定的块不送入引擎
      if (!_micReadyCompleter.isCompleted &&
          !_passWarmupGate(buffer, samplesRead)) {
        return;
      }

      // 就绪后才更新音量 (含使门控就绪的这一块)；放在解码之前，慢解码不会拖延它
      if (_micReadyCompleter.isCompleted && levelEpoch == _levelEpoch) {
        _updateVoiceLevel(buffer, samplesRead);
      }

      // 同一指针传给 ASREngine (零拷贝)
      _asrEngine.acceptWaveform(AudioConfig.sampleRate, buffer, samplesRead);

      // 解码并获取结果 (仅当有足够数据时)
      while (_asrEngine.isReady()) {
        _asrEngine.decode();
      }

      final result = _asrEngine.getResult();
      _publishResult(result, chunkStartTime);

      // Story 2-6: VAD 端点检测
      final isEndpointDetected = _asrEngine.isEndpoint();
      // 调试：只在有识别结果或端点检测时打印
      if (enableDebugLog && (result.text.isNotEmpty || isEndpointDetected)) {
        // ignore: avoid_print
        print('[Pipeline] 识别: ${result.text.length} 字, endpoint: $isEndpointDetected');
      }
      if (isEndpointDetected && !_vadTriggeredStop) {
        await _handleEndpoint(recording);
      }
    }
  }

  /// 发送部分结果；去重: 只在文本变化时发送事件
  void _publishResult(ASRResult result, DateTime chunkStartTime) {
    if (result.text.isEmpty || result.text == _lastEmittedText) return;
    // AC5 延迟测量: 计算端到端延迟 (音频采集到结果输出)
    final latencyMs =
        DateTime.now().difference(chunkStartTime).inMilliseconds.toDouble();
    _latencySamples.add(latencyMs);
    if (latencyMs > _maxLatencyMs) {
      _maxLatencyMs = latencyMs;
    }
    if (enableDebugLog && latencyMs > _latencyThresholdMs) {
      // ignore: avoid_print
      print(
          '[Pipeline] ⚠️ 延迟超标: ${latencyMs.toStringAsFixed(1)}ms > ${_latencyThresholdMs}ms');
    }

    _lastEmittedText = result.text;
    // M1 修复: 检查 StreamController 是否已关闭
    if (!_isDisposed && !_resultController.isClosed) {
      _resultController.add(result.text);
    }
  }

  /// 预热门控判定。返回 true 表示该块可送入引擎。
  ///
  /// 首块即稳定 (麦克风未挂起) 时立即就绪；一旦见过削顶/大直流块，
  /// 需连续 [_kWarmupStableChunks] 个稳定块才就绪，避免瞬态正负翻转的
  /// 过渡块被误判为稳定。超时兜底，防止持续削顶的设备卡在预热态。
  bool _passWarmupGate(Pointer<Float> buffer, int count) {
    var maxAbs = 0.0;
    var sum = 0.0;
    for (var i = 0; i < count; i++) {
      final v = buffer[i];
      sum += v;
      final a = v < 0 ? -v : v;
      if (a > maxAbs) maxAbs = a;
    }
    final mean = sum / count;
    final stable = maxAbs < _kWarmupSaturation &&
        mean.abs() < _kWarmupMaxDc;

    if (stable) {
      _warmupStableChunks++;
    } else {
      _sawWarmupTransient = true;
      _warmupStableChunks = 0;
    }
    final required = _sawWarmupTransient ? _kWarmupStableChunks : 1;
    final elapsedMs = _warmupStartTime == null
        ? 0
        : DateTime.now().difference(_warmupStartTime!).inMilliseconds;
    final timedOut = elapsedMs >= _kWarmupTimeoutMs;

    if (_warmupStableChunks >= required || timedOut) {
      if (enableDebugLog || _sawWarmupTransient) {
        // ignore: avoid_print
        print('[Pipeline] 🎙️ 麦克风就绪: ${elapsedMs}ms'
            '${_sawWarmupTransient ? " (检测到冷启动瞬态)" : ""}'
            '${timedOut ? " (超时兜底)" : ""}');
      }
      _markMicReady();
      return true;
    }
    // 已稳定但尚未满足连续块数的块照常送入，不丢有效语音
    return stable;
  }

  /// 更新音量；界面监听器的异常不能打断采集循环
  void _updateVoiceLevel(Pointer<Float> buffer, int count) {
    try {
      VoiceLevel.instance.addChunk(buffer, count);
    } catch (_) {}
  }

  /// 音量世代：每次归零加一。读取前记下，迟到的块 (取消/释放后才返回) 世代已变，不得再更新音量
  int _levelEpoch = 0;

  /// 录音结束时音量归零，同样不让监听器异常外泄
  void _resetVoiceLevel() {
    _levelEpoch++;
    try {
      VoiceLevel.instance.reset();
    } catch (_) {}
  }

  void _markMicReady() {
    if (!_micReadyCompleter.isCompleted) _micReadyCompleter.complete();
  }

  /// Story 2-6: 处理 VAD 端点检测
  Future<void> _handleEndpoint(_Recording recording) async {
    try {
      // PTT 累积模式：不调用 inputFinished()，只获取当前结果
      // inputFinished() 会使引擎进入"结束"状态，导致后续音频无法累积
      final isPttAccumulateMode =
          !_vadConfig.autoStopOnEndpoint && !_vadConfig.autoReset;

      // 非 PTT 累积模式：结束本次发话段，拿含尾帧的完整结果。
      // finalizeUtterance() 在引擎内补静音 padding 解出尾字、重建流隔离下一次
      // 发话，替换原来的 inputFinished() → decode 循环 → reset()。
      // PTT 累积模式则只读当前结果，绝不收尾，否则后续音频无法继续累积。
      final finalResult = isPttAccumulateMode
          ? _asrEngine.getResult()
          : await _asrEngine.finalizeUtterance();
      if (recording.isAbandoned) return;

      // 2. 计算录音时长
      final durationMs = _recordingStartTime != null
          ? DateTime.now().difference(_recordingStartTime!).inMilliseconds
          : 0;

      // 3. 创建并发送端点事件
      final event = EndpointEvent(
        finalText: finalResult.text,
        isVadTriggered: true,
        durationMs: durationMs,
        latencyStats: latencyStats,
      );
      if (!_isDisposed && !_endpointController.isClosed) {
        _endpointController.add(event);
      }

      if (enableDebugLog) {
        // ignore: avoid_print
        print(
            '[Pipeline] 🎯 VAD 端点 (PTT累积=$isPttAccumulateMode): ${finalResult.text.length} 字');
      }

      // 4. 根据配置决定后续行为
      if (_vadConfig.autoStopOnEndpoint) {
        _vadTriggeredStop = true; // 标记 VAD 触发，防止 stop() 重复发送事件
        recording.stopRequested = true;
        _resetVoiceLevel();
      } else if (_vadConfig.autoReset) {
        // 流已由上面的 finalizeUtterance() 重建，无需再 reset()。
        // (autoReset 必然走非 PTT 累积分支，所以收尾一定已发生。)
        _lastEmittedText = '';
        _recordingStartTime = DateTime.now();
      }
      // PTT 累积模式 (!autoStopOnEndpoint && !autoReset)：什么都不做，继续累积
    } catch (e) {
      // FFI 层或其他异常处理
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[Pipeline] ⚠️ _handleEndpoint 异常: ${e.runtimeType}');
      }
      if (recording.isAbandoned) return;
      // 即使出错也尝试停止，避免用户无感知
      recording.stopRequested = true;
      _resetVoiceLevel();
    }
  }

  /// 更新状态并发送事件
  void _setState(PipelineState newState) {
    if (_state != newState) {
      _state = newState;
      // M1 修复: 检查 StreamController 是否已关闭
      if (!_isDisposed && !_stateController.isClosed) {
        _stateController.add(newState);
      }
    }
  }

  /// 设置错误状态
  void _setError(PipelineError error) {
    _lastError = error;
    _setState(PipelineState.error);
  }
}
