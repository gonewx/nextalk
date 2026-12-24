import 'asr_engine.dart';
import 'background_asr_engine.dart';
import 'deepseek_asr_engine.dart';
import 'sensevoice_engine.dart';
import 'qwen3_asr_engine.dart';
import 'zipformer_engine.dart';

/// ASR 引擎工厂
///
/// 根据引擎类型创建对应的 ASR 引擎实例。
class ASREngineFactory {
  ASREngineFactory._();

  /// 创建 ASR 引擎。本地引擎在后台 isolate 里加载和识别，不占用界面线程
  static ASREngine create(
    ASREngineType engineType, {
    bool enableDebugLog = false,
  }) =>
      engineType == ASREngineType.deepseek
          ? DeepSeekAsrEngine()
          : BackgroundAsrEngine(
              engineType,
              () => createDirect(engineType, enableDebugLog: enableDebugLog));

  /// 创建在当前 isolate 里运行的引擎
  ///
  /// [engineType] 引擎类型
  /// [enableDebugLog] 是否启用调试日志
  ///
  /// 返回对应类型的 ASR 引擎实例
  static ASREngine createDirect(
    ASREngineType engineType, {
    bool enableDebugLog = false,
  }) {
    switch (engineType) {
      case ASREngineType.deepseek:
        return DeepSeekAsrEngine();
      case ASREngineType.qwen3Asr:
        return Qwen3AsrEngine(enableDebugLog: enableDebugLog);
      case ASREngineType.zipformer:
        return ZipformerEngine(enableDebugLog: enableDebugLog);
      case ASREngineType.sensevoice:
        return SenseVoiceEngine(enableDebugLog: enableDebugLog);
    }
  }

  /// 根据引擎类型创建对应的配置
  ///
  /// [engineType] 引擎类型
  /// [modelDir] 模型目录
  /// [vadModelPath] VAD 模型路径 (离线引擎需要)
  /// [useInt8Model] 是否使用 int8 模型 (仅 Zipformer)
  /// [enableEndpoint] 是否启用端点检测 (仅 Zipformer)
  /// [rule2MinTrailingSilence] VAD 静音阈值 (仅 Zipformer)
  static ASRConfig createConfig(
    ASREngineType engineType, {
    required String modelDir,
    String? vadModelPath,
    bool useInt8Model = true,
    bool enableEndpoint = true,
    double rule2MinTrailingSilence = 1.2,
    bool useItn = true,
    String language = 'auto',
    int numThreads = 2,
    int maxNewTokens = 128,
    String hotwords = '',
    String apiKey = '',
  }) {
    switch (engineType) {
      case ASREngineType.deepseek:
        return DeepSeekConfig(apiKey: apiKey);
      case ASREngineType.zipformer:
        return ZipformerConfig(
          modelDir: modelDir,
          useInt8Model: useInt8Model,
          enableEndpoint: enableEndpoint,
          rule2MinTrailingSilence: rule2MinTrailingSilence,
        );
      case ASREngineType.qwen3Asr:
        if (vadModelPath == null) {
          throw ArgumentError('Qwen3-ASR 引擎需要 vadModelPath');
        }
        return Qwen3AsrConfig(
          modelDir: modelDir,
          vadModelPath: vadModelPath,
          numThreads: numThreads,
          maxNewTokens: maxNewTokens,
          hotwords: hotwords,
        );
      case ASREngineType.sensevoice:
        if (vadModelPath == null) {
          throw ArgumentError('SenseVoice 引擎需要 vadModelPath');
        }
        return SenseVoiceConfig(
          modelDir: modelDir,
          vadModelPath: vadModelPath,
          useItn: useItn,
          language: language,
        );
    }
  }
}
