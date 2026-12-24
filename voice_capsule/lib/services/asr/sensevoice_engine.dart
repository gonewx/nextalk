// Copyright (c) 2025 Nextalk Project
// Story 2-7: SenseVoice 离线 ASR 引擎实现
//
// SenseVoiceEngine 使用 VAD + 离线识别的伪流式方案：
// 1. Silero VAD 检测语音活动
// 2. VAD 检测到语音段后送入 SenseVoice 识别
// 3. 识别结果通过同步接口返回

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../../ffi/sherpa_ffi.dart';
import '../../ffi/sherpa_offline_bindings.dart';
import '../../ffi/sherpa_vad_bindings.dart';
import 'asr_engine.dart';
import 'short_utterance.dart';
import 'worker_threads.dart';

/// SenseVoice 离线 ASR 引擎
///
/// 使用 Silero VAD + SenseVoice 离线模型实现伪流式语音识别。
///
/// 工作流程:
/// 1. 音频数据送入 VAD 检测
/// 2. VAD 检测到语音段结束时，提取语音段
/// 3. 对语音段进行离线识别
/// 4. 返回识别结果 (含 text, lang, emotion)
///
/// 特点:
/// - 按段落输出文字，用户体验接近流式
/// - 支持语言自动检测 (zh/en/ja/ko/yue)
/// - 支持情感识别 (NEUTRAL/HAPPY/SAD/ANGRY)
/// - 支持 ITN (Inverse Text Normalization) 自动标点
class SenseVoiceEngine implements ASREngine {
  Pointer<SherpaOnnxVoiceActivityDetector>? _vad;
  Pointer<SherpaOnnxOfflineRecognizer>? _recognizer;
  bool _isInitialized = false;
  ASRError _lastError = ASRError.none;
  DynamicLibrary? _lib;

  /// 最近一次识别结果
  ASRResult _lastResult = ASRResult.empty();

  /// PTT 累积模式：累积所有段落的文本
  String _accumulatedText = '';

  /// 是否检测到端点 (语音段结束)
  bool _hasEndpoint = false;

  /// 配置缓存
  SenseVoiceConfig? _config;
  ShortUtterance? _shortUtterance;

  /// 是否启用调试日志
  final bool enableDebugLog;

  /// 创建 SenseVoiceEngine 实例
  ///
  /// [enableDebugLog] 是否启用调试日志输出 (默认 false)
  SenseVoiceEngine({this.enableDebugLog = false});

  @override
  ASREngineType get engineType => ASREngineType.sensevoice;

  @override
  bool get isInitialized => _isInitialized;

  @override
  ASRError get lastError => _lastError;

  @override
  Future<ASRError> initialize(ASRConfig config) async {
    if (_isInitialized) {
      return ASRError.none;
    }

    if (config is! SenseVoiceConfig) {
      _lastError = ASRError.invalidConfig;
      return _lastError;
    }

    _config = config;

    // 1. 检查模型目录存在
    final modelDir = Directory(config.modelDir);
    if (!modelDir.existsSync()) {
      _lastError = ASRError.modelNotFound;
      return _lastError;
    }

    // 2. 检查 VAD 模型存在
    final vadModelFile = File(config.vadModelPath);
    if (!vadModelFile.existsSync()) {
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ❌ VAD 模型不存在: ${config.vadModelPath}');
      }
      _lastError = ASRError.vadInitFailed;
      return _lastError;
    }

    // 3. 查找 SenseVoice 模型文件
    final modelPath = _findSenseVoiceModel(config.modelDir);
    final tokensPath = '${config.modelDir}/tokens.txt';

    if (modelPath == null) {
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ❌ 未找到 SenseVoice 模型文件');
      }
      _lastError = ASRError.modelFileMissing;
      return _lastError;
    }

    if (!File(tokensPath).existsSync()) {
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ❌ tokens.txt 不存在: $tokensPath');
      }
      _lastError = ASRError.modelFileMissing;
      return _lastError;
    }

    // 4. 加载动态库
    try {
      _lib = loadSherpaLibrary();
      SherpaOnnxOfflineBindings.init(_lib!);
      SherpaOnnxVadBindings.init(_lib!);
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✅ 动态库加载并初始化成功');
      }
    } catch (e) {
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ❌ 动态库加载失败: $e');
      }
      _lastError = ASRError.libraryLoadFailed;
      return _lastError;
    }

    // 5. 初始化 VAD
    final vadError = _initializeVad(config);
    if (vadError != ASRError.none) {
      return vadError;
    }

    // 6. 初始化离线识别器
    final recognizerError = _initializeRecognizer(config, modelPath, tokensPath);
    if (recognizerError != ASRError.none) {
      _destroyVad();
      return recognizerError;
    }

    _shortUtterance = ShortUtterance(config.sampleRate);
    _isInitialized = true;
    _lastError = ASRError.none;

    if (enableDebugLog) {
      // ignore: avoid_print
      print('[SenseVoiceEngine] ✅ SenseVoice 引擎初始化成功');
      // ignore: avoid_print
      print('[SenseVoiceEngine] 模型: $modelPath');
      // ignore: avoid_print
      print('[SenseVoiceEngine] VAD: ${config.vadModelPath}');
    }

    // 预热 VAD：发送静音数据触发 onnxruntime JIT 编译
    // 避免第一次录音时因 JIT 编译延迟导致丢失语音
    _warmupVad();

    return ASRError.none;
  }

  /// 预热 VAD 模型
  ///
  /// 发送静音数据触发 onnxruntime 的 JIT 编译，
  /// 避免第一次实际使用时因编译延迟导致丢失语音。
  void _warmupVad() {
    if (_vad == null) return;

    final warmupSamples = 512 * 10; // 10 个 VAD 窗口的静音数据
    final silenceBuffer = calloc<Float>(warmupSamples);

    try {
      // 填充静音数据 (全零)
      for (var i = 0; i < warmupSamples; i++) {
        silenceBuffer[i] = 0.0;
      }

      // 送入 VAD 预热
      SherpaOnnxVadBindings.voiceActivityDetectorAcceptWaveform(
          _vad!, silenceBuffer, warmupSamples);

      // 重置 VAD 状态
      SherpaOnnxVadBindings.voiceActivityDetectorReset(_vad!);

      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✅ VAD 预热完成');
      }
    } finally {
      calloc.free(silenceBuffer);
    }

    // 同时预热离线识别模型
    _warmupRecognizer();
  }

  /// 预热离线识别模型
  ///
  /// 发送一小段静音数据进行识别，触发 SenseVoice 模型的 JIT 编译。
  void _warmupRecognizer() {
    if (_recognizer == null) return;

    // 创建一段 0.5 秒的静音数据 (16000 * 0.5 = 8000 samples)
    final warmupSamples = 8000;
    final silenceBuffer = calloc<Float>(warmupSamples);

    try {
      // 填充静音数据
      for (var i = 0; i < warmupSamples; i++) {
        silenceBuffer[i] = 0.0;
      }

      // 创建离线流并进行识别
      final stream = SherpaOnnxOfflineBindings.createOfflineStream(_recognizer!);
      if (stream != nullptr) {
        // 送入静音数据
        SherpaOnnxOfflineBindings.acceptWaveformOffline(
          stream,
          _config?.sampleRate ?? 16000,
          silenceBuffer,
          warmupSamples,
        );

        // 解码 (触发 JIT 编译)
        SherpaOnnxOfflineBindings.decodeOfflineStream(_recognizer!, stream);

        // 销毁流
        SherpaOnnxOfflineBindings.destroyOfflineStream(stream);

        if (enableDebugLog) {
          // ignore: avoid_print
          print('[SenseVoiceEngine] ✅ 离线识别模型预热完成');
        }
      }
    } finally {
      calloc.free(silenceBuffer);
    }
  }

  /// 查找 SenseVoice 模型文件
  String? _findSenseVoiceModel(String modelDir) => findModelFile(modelDir);

  /// 两种精度都在时固定用 int8：识别结果基本一致，占用的内存小得多
  static String? findModelFile(String modelDir) {
    try {
      final names = [
        for (final entity in Directory(modelDir).listSync())
          if (entity is File) entity.path.split('/').last,
      ]..sort();
      for (final name in ['model.int8.onnx', 'model.onnx']) {
        if (names.contains(name)) return '$modelDir/$name';
      }
      for (final name in names) {
        if (name.contains('sense') && name.endsWith('.onnx')) {
          return '$modelDir/$name';
        }
      }
    } catch (_) {/* 目录不存在或读不了 */}
    return null;
  }

  /// 初始化 VAD
  ASRError _initializeVad(SenseVoiceConfig config) {
    final vadConfig = calloc<SherpaOnnxVadModelConfig>();

    try {
      // Silero VAD 配置
      vadConfig.ref.sileroVad.model = config.vadModelPath.toNativeUtf8();
      vadConfig.ref.sileroVad.threshold = config.vadThreshold;
      vadConfig.ref.sileroVad.minSilenceDuration = config.minSilenceDuration;
      vadConfig.ref.sileroVad.minSpeechDuration = config.minSpeechDuration;
      vadConfig.ref.sileroVad.maxSpeechDuration = config.maxSpeechDuration;
      vadConfig.ref.sileroVad.windowSize = config.vadWindowSize;

      // 通用配置
      vadConfig.ref.sampleRate = config.sampleRate;
      // 每 32ms 就算一次，多线程只会让 onnxruntime 一直空转
      vadConfig.ref.numThreads = 1;
      vadConfig.ref.provider = config.provider.toNativeUtf8();
      vadConfig.ref.debug = enableDebugLog ? 1 : 0;

      // Ten VAD 配置 (不使用，设置为空)
      vadConfig.ref.tenVad.model = nullptr;
      vadConfig.ref.tenVad.threshold = 0.0;
      vadConfig.ref.tenVad.minSilenceDuration = 0.0;
      vadConfig.ref.tenVad.minSpeechDuration = 0.0;
      vadConfig.ref.tenVad.maxSpeechDuration = 0.0;
      vadConfig.ref.tenVad.windowSize = 0;

      // 创建 VAD (bufferSizeInSeconds = 30.0)
      _vad = nameWorkerThreads(() =>
          SherpaOnnxVadBindings.createVoiceActivityDetector(vadConfig, 30.0));

      // 释放配置字符串
      calloc.free(vadConfig.ref.sileroVad.model);
      calloc.free(vadConfig.ref.provider);
      calloc.free(vadConfig);

      if (_vad == null || _vad == nullptr) {
        if (enableDebugLog) {
          // ignore: avoid_print
          print('[SenseVoiceEngine] ❌ VAD 创建失败');
        }
        _lastError = ASRError.vadInitFailed;
        return _lastError;
      }

      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✅ VAD 初始化成功');
        // ignore: avoid_print
        print(
            '[SenseVoiceEngine] VAD 配置: windowSize=${config.vadWindowSize}, threshold=${config.vadThreshold}');
      }

      return ASRError.none;
    } catch (e) {
      calloc.free(vadConfig);
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ❌ VAD 初始化异常: $e');
      }
      _lastError = ASRError.vadInitFailed;
      return _lastError;
    }
  }

  /// 初始化离线识别器
  ASRError _initializeRecognizer(
      SenseVoiceConfig config, String modelPath, String tokensPath) {
    if (enableDebugLog) {
      // ignore: avoid_print
      print('[SenseVoiceEngine] 开始初始化离线识别器...');
      // ignore: avoid_print
      print('[SenseVoiceEngine] modelPath: $modelPath');
      // ignore: avoid_print
      print('[SenseVoiceEngine] tokensPath: $tokensPath');
    }

    final recognizerConfig = calloc<SherpaOnnxOfflineRecognizerConfig>();

    if (enableDebugLog) {
      // ignore: avoid_print
      print('[SenseVoiceEngine] 已分配配置内存，开始设置字段...');
    }

    try {
      // 特征配置
      recognizerConfig.ref.featConfig.sampleRate = config.sampleRate;
      recognizerConfig.ref.featConfig.featureDim = 80;
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✓ featConfig 设置完成');
      }

      // SenseVoice 模型配置
      recognizerConfig.ref.modelConfig.senseVoice.model =
          modelPath.toNativeUtf8();
      recognizerConfig.ref.modelConfig.senseVoice.language =
          config.language.toNativeUtf8();
      recognizerConfig.ref.modelConfig.senseVoice.useItn = config.useItn ? 1 : 0;
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✓ senseVoice 配置设置完成');
      }

      // 其他模型配置 (空字符串)
      recognizerConfig.ref.modelConfig.transducer.encoder = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.transducer.decoder = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.transducer.joiner = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.paraformer.model = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.nemoCtc.model = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.whisper.encoder = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.whisper.decoder = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.whisper.language = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.whisper.task = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.whisper.tailPaddings = 0;
      recognizerConfig.ref.modelConfig.tdnn.model = ''.toNativeUtf8();
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✓ 基础模型配置设置完成');
      }

      // 通用模型配置
      recognizerConfig.ref.modelConfig.tokens = tokensPath.toNativeUtf8();
      recognizerConfig.ref.modelConfig.numThreads = config.numThreads;
      recognizerConfig.ref.modelConfig.debug = enableDebugLog ? 1 : 0;
      recognizerConfig.ref.modelConfig.provider = config.provider.toNativeUtf8();
      recognizerConfig.ref.modelConfig.modelType = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.modelingUnit = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.bpeVocab = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.telespeechCtc = ''.toNativeUtf8();
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✓ 通用模型配置设置完成');
      }

      // 新增模型配置 (sherpa-onnx v1.12.20+)
      // Moonshine 配置
      recognizerConfig.ref.modelConfig.moonshine.preprocessor = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.moonshine.encoder = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.moonshine.uncachedDecoder = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.moonshine.cachedDecoder = ''.toNativeUtf8();
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✓ moonshine 配置设置完成');
      }

      // FireRedAsr 配置
      recognizerConfig.ref.modelConfig.fireRedAsr.encoder = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.fireRedAsr.decoder = ''.toNativeUtf8();
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✓ fireRedAsr 配置设置完成');
      }

      // Dolphin 配置
      recognizerConfig.ref.modelConfig.dolphin.model = ''.toNativeUtf8();
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✓ dolphin 配置设置完成');
      }

      // Zipformer CTC 配置
      recognizerConfig.ref.modelConfig.zipformerCtc.model = ''.toNativeUtf8();
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✓ zipformerCtc 配置设置完成');
      }

      // Canary 配置
      recognizerConfig.ref.modelConfig.canary.encoder = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.canary.decoder = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.canary.srcLang = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.canary.tgtLang = ''.toNativeUtf8();
      recognizerConfig.ref.modelConfig.canary.usePnc = 0;
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✓ canary 配置设置完成');
      }

      // Wenet CTC 配置
      recognizerConfig.ref.modelConfig.wenetCtc.model = ''.toNativeUtf8();
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✓ wenetCtc 配置设置完成');
      }

      // Omnilingual ASR CTC 配置 (v1.12.20 新增)
      recognizerConfig.ref.modelConfig.omnilingual.model = ''.toNativeUtf8();
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✓ omnilingual 配置设置完成');
      }

      // LM 配置
      recognizerConfig.ref.lmConfig.model = ''.toNativeUtf8();
      recognizerConfig.ref.lmConfig.scale = 1.0;
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✓ LM 配置设置完成');
      }

      // 解码配置
      recognizerConfig.ref.decodingMethod = 'greedy_search'.toNativeUtf8();
      recognizerConfig.ref.maxActivePaths = 4;
      recognizerConfig.ref.hotwordsFile = ''.toNativeUtf8();
      recognizerConfig.ref.hotwordsScore = 1.5;
      recognizerConfig.ref.ruleFsts = ''.toNativeUtf8();
      recognizerConfig.ref.ruleFars = ''.toNativeUtf8();
      recognizerConfig.ref.blankPenalty = 0.0;
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✓ 解码配置设置完成');
      }

      // 同音替换配置
      recognizerConfig.ref.hr.dictDir = ''.toNativeUtf8(); // unused but required
      recognizerConfig.ref.hr.lexicon = ''.toNativeUtf8();
      recognizerConfig.ref.hr.ruleFsts = ''.toNativeUtf8();
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✓ HR 配置设置完成');
        // ignore: avoid_print
        print('[SenseVoiceEngine] 所有配置完成，准备调用 createOfflineRecognizer...');
      }

      // 创建识别器
      _recognizer =
          nameWorkerThreads(() => SherpaOnnxOfflineBindings
              .createOfflineRecognizer(recognizerConfig));
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] createOfflineRecognizer 调用完成');
      }

      // 释放配置字符串
      _freeRecognizerConfigStrings(recognizerConfig);
      calloc.free(recognizerConfig);

      if (_recognizer == null || _recognizer == nullptr) {
        if (enableDebugLog) {
          // ignore: avoid_print
          print('[SenseVoiceEngine] ❌ 离线识别器创建失败');
        }
        _lastError = ASRError.recognizerCreateFailed;
        return _lastError;
      }

      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ✅ 离线识别器初始化成功');
      }

      return ASRError.none;
    } catch (e) {
      calloc.free(recognizerConfig);
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ❌ 离线识别器初始化异常: $e');
      }
      _lastError = ASRError.recognizerCreateFailed;
      return _lastError;
    }
  }

  /// 释放识别器配置中分配的字符串内存
  void _freeRecognizerConfigStrings(
      Pointer<SherpaOnnxOfflineRecognizerConfig> c) {
    // SenseVoice 配置
    calloc.free(c.ref.modelConfig.senseVoice.model);
    calloc.free(c.ref.modelConfig.senseVoice.language);

    // Transducer 配置
    calloc.free(c.ref.modelConfig.transducer.encoder);
    calloc.free(c.ref.modelConfig.transducer.decoder);
    calloc.free(c.ref.modelConfig.transducer.joiner);

    // Paraformer 配置
    calloc.free(c.ref.modelConfig.paraformer.model);

    // NeMo CTC 配置
    calloc.free(c.ref.modelConfig.nemoCtc.model);

    // Whisper 配置
    calloc.free(c.ref.modelConfig.whisper.encoder);
    calloc.free(c.ref.modelConfig.whisper.decoder);
    calloc.free(c.ref.modelConfig.whisper.language);
    calloc.free(c.ref.modelConfig.whisper.task);

    // Tdnn 配置
    calloc.free(c.ref.modelConfig.tdnn.model);

    // 通用模型配置
    calloc.free(c.ref.modelConfig.tokens);
    calloc.free(c.ref.modelConfig.provider);
    calloc.free(c.ref.modelConfig.modelType);
    calloc.free(c.ref.modelConfig.modelingUnit);
    calloc.free(c.ref.modelConfig.bpeVocab);
    calloc.free(c.ref.modelConfig.telespeechCtc);

    // Moonshine 配置
    calloc.free(c.ref.modelConfig.moonshine.preprocessor);
    calloc.free(c.ref.modelConfig.moonshine.encoder);
    calloc.free(c.ref.modelConfig.moonshine.uncachedDecoder);
    calloc.free(c.ref.modelConfig.moonshine.cachedDecoder);

    // FireRedAsr 配置
    calloc.free(c.ref.modelConfig.fireRedAsr.encoder);
    calloc.free(c.ref.modelConfig.fireRedAsr.decoder);

    // Dolphin 配置
    calloc.free(c.ref.modelConfig.dolphin.model);

    // Zipformer CTC 配置
    calloc.free(c.ref.modelConfig.zipformerCtc.model);

    // Canary 配置
    calloc.free(c.ref.modelConfig.canary.encoder);
    calloc.free(c.ref.modelConfig.canary.decoder);
    calloc.free(c.ref.modelConfig.canary.srcLang);
    calloc.free(c.ref.modelConfig.canary.tgtLang);

    // Wenet CTC 配置
    calloc.free(c.ref.modelConfig.wenetCtc.model);

    // Omnilingual ASR CTC 配置
    calloc.free(c.ref.modelConfig.omnilingual.model);

    // LM 配置
    calloc.free(c.ref.lmConfig.model);

    // 解码配置
    calloc.free(c.ref.decodingMethod);
    calloc.free(c.ref.hotwordsFile);
    calloc.free(c.ref.ruleFsts);
    calloc.free(c.ref.ruleFars);

    // 同音替换配置
    calloc.free(c.ref.hr.dictDir);
    calloc.free(c.ref.hr.lexicon);
    calloc.free(c.ref.hr.ruleFsts);
  }

  @override
  void acceptWaveform(int sampleRate, Pointer<Float> samples, int n) {
    if (!_isInitialized || _vad == null) return;

    _shortUtterance?.add(samples, n);
    // 将音频数据送入 VAD
    SherpaOnnxVadBindings.voiceActivityDetectorAcceptWaveform(_vad!, samples, n);

    // 检查是否有检测到的语音段
    _processVadSegments();
  }

  /// 处理 VAD 检测到的语音段
  void _processVadSegments() {
    // 检查 VAD 队列是否为空
    while (SherpaOnnxVadBindings.voiceActivityDetectorEmpty(_vad!) == 0) {
      _hasEndpoint = true;

      // 获取语音段
      final segment = SherpaOnnxVadBindings.voiceActivityDetectorFront(_vad!);

      if (segment != nullptr) {
        // 对语音段进行识别
        _shortUtterance?.noteSegment(segment.ref.n);
        final result = _recognizeSamples(segment.ref.samples, segment.ref.n);
        if (result.isNotEmpty) {
          // PTT 累积模式：将新段落追加到累积文本
          if (_accumulatedText.isNotEmpty) {
            _accumulatedText += result.text;
          } else {
            _accumulatedText = result.text;
          }
          // 更新 _lastResult，使用累积的文本
          _lastResult = ASRResult(
            text: _accumulatedText,
            lang: result.lang,
            emotion: result.emotion,
            tokens: result.tokens,
            timestamps: result.timestamps,
          );
        }

        // 销毁语音段
        SherpaOnnxVadBindings.destroySpeechSegment(segment);
      }

      // 弹出已处理的段
      SherpaOnnxVadBindings.voiceActivityDetectorPop(_vad!);
    }
  }

  ASRResult _recognizeSamples(Pointer<Float> samples, int sampleCount) {
    if (_recognizer == null || samples == nullptr || sampleCount <= 0) {
      return ASRResult.empty();
    }

    // 创建离线流
    final stream = SherpaOnnxOfflineBindings.createOfflineStream(_recognizer!);
    if (stream == nullptr) {
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ❌ 创建离线流失败');
      }
      return ASRResult.empty();
    }

    try {
      // 送入语音段音频
      SherpaOnnxOfflineBindings.acceptWaveformOffline(
        stream,
        _config?.sampleRate ?? 16000,
        samples,
        sampleCount,
      );

      // 解码
      SherpaOnnxOfflineBindings.decodeOfflineStream(_recognizer!, stream);

      // 获取结果
      final result = _getStreamResult(stream);

      // 销毁流
      SherpaOnnxOfflineBindings.destroyOfflineStream(stream);

      if (enableDebugLog && result.isNotEmpty) {
        // ignore: avoid_print
        print(
            '[SenseVoiceEngine] 识别结果: ${result.text.length} 字 (lang=${result.lang}, emotion=${result.emotion})');
      }

      return result;
    } catch (e) {
      SherpaOnnxOfflineBindings.destroyOfflineStream(stream);
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ❌ 识别异常: ${e.runtimeType}');
      }
      return ASRResult.empty();
    }
  }

  /// 从离线流获取识别结果
  ASRResult _getStreamResult(Pointer<SherpaOnnxOfflineStream> stream) {
    // 获取结构化结果
    final resultPtr = SherpaOnnxOfflineBindings.getOfflineStreamResult(stream);

    if (resultPtr == nullptr) {
      return ASRResult.empty();
    }

    try {
      final text = resultPtr.ref.text != nullptr
          ? resultPtr.ref.text.toDartString()
          : '';
      final lang = resultPtr.ref.lang != nullptr
          ? resultPtr.ref.lang.toDartString()
          : null;
      final emotion = resultPtr.ref.emotion != nullptr
          ? resultPtr.ref.emotion.toDartString()
          : null;

      // 解析 tokens 和 timestamps
      List<String> tokens = [];
      List<double> timestamps = [];

      final count = resultPtr.ref.count;
      if (count > 0) {
        // 从 tokensArr 获取 tokens
        if (resultPtr.ref.tokensArr != nullptr) {
          for (int i = 0; i < count; i++) {
            final tokenPtr = resultPtr.ref.tokensArr[i];
            if (tokenPtr != nullptr) {
              tokens.add(tokenPtr.toDartString());
            }
          }
        }

        // 从 timestamps 数组获取时间戳
        if (resultPtr.ref.timestamps != nullptr) {
          for (int i = 0; i < count; i++) {
            timestamps.add(resultPtr.ref.timestamps[i]);
          }
        }
      }

      // 销毁结果
      SherpaOnnxOfflineBindings.destroyOfflineRecognizerResult(resultPtr);

      return ASRResult(
        text: text.trim(),
        lang: lang?.isNotEmpty == true ? lang : null,
        emotion: emotion?.isNotEmpty == true ? emotion : null,
        tokens: tokens,
        timestamps: timestamps,
      );
    } catch (e) {
      SherpaOnnxOfflineBindings.destroyOfflineRecognizerResult(resultPtr);
      if (enableDebugLog) {
        // ignore: avoid_print
        print('[SenseVoiceEngine] ❌ 结果解析异常: ${e.runtimeType}');
      }
      return ASRResult.empty();
    }
  }

  @override
  void decode() {
    // SenseVoice 是离线引擎，解码在 acceptWaveform 时自动完成
    // 此方法为空实现，保持接口一致性
  }

  @override
  bool isReady() {
    // SenseVoice 引擎始终返回 false
    // 因为它不使用流式解码的 isReady 机制
    return false;
  }

  @override
  ASRResult getResult() {
    return _lastResult;
  }

  @override
  bool isEndpoint() {
    final result = _hasEndpoint;
    // 重置标志 (调用一次后清除)
    _hasEndpoint = false;
    return result;
  }

  /// 清空本会话累积状态 (语义与 reset() 的清理一致)
  void _clearSessionState() {
    _shortUtterance?.reset();
    _lastResult = ASRResult.empty();
    _accumulatedText = '';
    _hasEndpoint = false;
  }

  @override
  void reset() {
    if (!_isInitialized || _vad == null) return;

    // 重置 VAD
    SherpaOnnxVadBindings.voiceActivityDetectorReset(_vad!);

    // 清空结果和累积文本
    _clearSessionState();
  }

  /// flush VAD 并处理最后一个语音段。
  ///
  /// 离线引擎的结果全靠 VAD 分段后推理产出，所以这一步是出结果的必要环节
  /// (与流式 transducer 不同，那边的 inputFinished 是空操作)。
  void _flushVadAndProcess() {
    if (!_isInitialized || _vad == null) return;

    // 刷新 VAD，处理剩余缓冲区数据
    SherpaOnnxVadBindings.voiceActivityDetectorFlush(_vad!);

    // 处理可能的最后一个语音段
    _processVadSegments();
  }

  /// 结束当前发话，返回含尾帧的完整结果，并清空本会话累积状态。
  ///
  /// 顺序不可颠倒: 先 flush VAD 解出尾段 → 取结果 → 清空累积缓冲。
  /// 若先清空再 flush，flush 出的尾段会被 append 进已清空的缓冲，
  /// 结果丢尾字 (与 38e9e9c 的修复目标相悖)。清理逻辑放在 finally 中，
  /// 即使 flush/取结果抛出异常也保证执行。
  ///
  /// 清理后引擎状态与 [reset] 一致: 原生侧重置 VAD 内部窗口状态
  /// (voiceActivityDetectorReset，防止残留窗口并入下一次发话首段)，
  /// Dart 侧清空 _lastResult/_accumulatedText/_hasEndpoint。
  /// 保证「返回后引擎可安全接收下一次发话」。这是会话隔离的唯一保障:
  /// pipeline 自 38e9e9c 起不再调用 reset()，跨会话文本拼接 (issue #4)
  /// 全靠此处清理杜绝。
  @override
  ASRResult finalizeUtterance() {
    if (!_isInitialized || _vad == null) return ASRResult.empty();

    try {
      _flushVadAndProcess();
      // 短词切段后可能连语言都判错，不能只在预览为空时重试。
      // 用整段结果替换预览，避免重复拼接；整段无结果时保留原文。
      final whole = _shortUtterance?.decode(_recognizeSamples);
      if (whole != null && whole.isNotEmpty) return whole;
      return getResult();
    } finally {
      // 原生侧: 重置 VAD 内部窗口状态，防止残留音频并入下一次发话首段
      SherpaOnnxVadBindings.voiceActivityDetectorReset(_vad!);
      // Dart 侧: 清空本会话累积状态，语义与 reset() 对齐
      _clearSessionState();
    }
  }

  /// 离线引擎没有 OnlineStream，收尾只重置 VAD 状态、不销毁任何原生对象，
  /// 因此不存在流重建失败的恢复场景 —— 只要引擎已初始化即为就绪。
  @override
  bool ensureStreamReady() => _isInitialized && _vad != null;

  /// ⚠️ 注意: 此方法只 flush VAD 处理尾段，**不会**清空累积缓冲/结果状态，
  /// 调用后引擎仍残留本会话文本。收尾（含会话隔离清理）请使用
  /// [finalizeUtterance]。
  @Deprecated('收尾请使用 finalizeUtterance()，它对流式引擎才真正有效')
  @override
  void inputFinished() {
    _flushVadAndProcess();
  }

  /// 销毁 VAD
  void _destroyVad() {
    if (_vad != null && _vad != nullptr) {
      SherpaOnnxVadBindings.destroyVoiceActivityDetector(_vad!);
      _vad = null;
    }
  }

  @override
  void dispose() {
    // 销毁 VAD
    _destroyVad();

    // 销毁离线识别器
    if (_recognizer != null && _recognizer != nullptr) {
      SherpaOnnxOfflineBindings.destroyOfflineRecognizer(_recognizer!);
      _recognizer = null;
    }

    _isInitialized = false;
    _lib = null;
    _config = null;
    _clearSessionState();
  }
}

