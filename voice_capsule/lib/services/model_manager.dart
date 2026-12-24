import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../constants/polish_constants.dart';
import '../constants/settings_constants.dart';
import '../constants/qwen3_asr_constants.dart';
import '../utils/diagnostic_logger.dart';
import 'settings_service.dart';

/// 模型状态枚举
enum ModelStatus {
  notFound, // 模型不存在
  incomplete, // 模型不完整 (部分文件缺失)
  corrupted, // 模型损坏 (校验失败)
  ready, // 模型就绪
  downloading, // 正在下载
  extracting, // 正在解压
}

/// 没有安装解压需要的程序
class _MissingProgram implements Exception {
  const _MissingProgram(this.error);

  final ModelError error;
}

/// 模型管理错误类型
enum ModelError {
  none,
  networkError,
  diskSpaceError,
  checksumMismatch,
  extractionFailed,
  permissionDenied,
  downloadCancelled,
  tarMissing, // 没有安装 tar，下载好的包保留
  bzip2Missing, // 没有安装 bzip2，下载好的包保留
}

/// 准备模型的步骤，界面按语言显示文字
enum ModelStep {
  starting, // 开始下载
  startingVad, // 开始下载 VAD 模型
  connecting, // 正在连接 (带次数)
  downloading, // 正在下载 (带百分比)
  retrying, // 下载失败，稍后重试
  downloaded, // 下载完成
  verifying, // 正在校验
  extracting, // 正在解压
  extracted, // 解压完成
  ready, // 模型就绪
}

/// 准备模型的进度说明
class ModelProgress {
  const ModelProgress(this.step,
      {this.attempt = 0, this.maxAttempts = 0, this.fraction = 0});

  final ModelStep step;

  /// 第几次下载，只用于 [ModelStep.connecting]
  final int attempt;
  final int maxAttempts;

  /// 当前文件下载了多少 (0-1)，只用于 [ModelStep.downloading]
  final double fraction;
}

/// 下载进度回调 (progress: 整体 0-1, status: 当前步骤, downloaded: 已下载字节, total: 总字节)
typedef ProgressCallback = void Function(double progress, ModelProgress status,
    {int downloaded, int total});

// ===== Story 2-7: 多引擎模型配置 =====

/// 模型配置 (用于多引擎支持)
class ModelConfig {
  /// 模型显示名称
  final String displayName;

  /// 模型目录名 (在 models/ 下的子目录)
  final String dirName;

  /// 压缩包内顶层目录名 (解压时剥离)
  final String archiveTopDir;

  /// 默认下载 URL
  final String defaultUrl;

  /// SHA256 校验值 (null 表示跳过校验)
  final String? sha256;

  /// 必需的模型文件前缀列表 (用于完整性检查)
  final List<String> requiredFilePrefixes;

  /// 是否为单文件模型 (如 silero_vad.onnx)
  final bool isSingleFile;

  /// 解压后占用的空间 (字节)，下载前用来判断磁盘够不够
  final int installedBytes;

  const ModelConfig({
    required this.displayName,
    required this.dirName,
    required this.archiveTopDir,
    required this.defaultUrl,
    this.sha256,
    this.requiredFilePrefixes = const [],
    this.isSingleFile = false,
    this.installedBytes = 0,
  });
}

/// 预定义模型配置
class ModelConfigs {
  ModelConfigs._();

  /// Zipformer 流式模型 (中英双语)
  static const zipformer = ModelConfig(
    displayName: 'Zipformer (流式)',
    dirName: 'zipformer',
    archiveTopDir: 'sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20',
    defaultUrl:
        'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/'
        'sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20.tar.bz2',
    sha256: '27ffbd9ee24ad186d99acc2f6354d7992b27bcab490812510665fa8f9389c5f8',
    requiredFilePrefixes: ['encoder', 'decoder', 'joiner'],
    installedBytes: 556522064,
  );

  /// SenseVoice 离线模型 (多语言，int8，约 163 MB)。
  /// 以前装的是同时含 fp32 的 1 GB 旧包，装好的照常使用
  static const sensevoice = ModelConfig(
    displayName: 'SenseVoice (离线)',
    dirName: 'sensevoice',
    archiveTopDir: 'sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17',
    defaultUrl:
        'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/'
        'sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17.tar.bz2',
    sha256: '7d1efa2138a65b0b488df37f8b89e3d91a60676e416f515b952358d83dfd347e',
    requiredFilePrefixes: ['model'],
    installedBytes: 240506435,
  );

  /// 官方发布附件已核验 SHA256，量化模型约 838 MiB。
  static const qwen3Asr = ModelConfig(
    displayName: 'Qwen3-ASR 0.6B (离线)',
    dirName: 'qwen3_asr',
    archiveTopDir: 'sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25',
    defaultUrl:
        'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/'
        'sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2',
    sha256: '393f8a14e2f5fb96746aaab342997a40641001fbd5bf9592a080a8329178ee96',
    requiredFilePrefixes: ['conv_frontend', 'encoder', 'decoder'],
    installedBytes: 987015347,
  );

  /// Silero VAD 模型（已核验官方发布文件的 SHA256）
  static const sileroVad = ModelConfig(
    displayName: 'Silero VAD',
    dirName: 'vad',
    archiveTopDir: '', // 单文件，无顶层目录
    defaultUrl:
        'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/'
        'silero_vad.onnx',
    sha256: '9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6',
    requiredFilePrefixes: ['silero_vad'],
    isSingleFile: true,
  );

  /// CT-Transformer 中英标点模型 (int8，约 62 MiB)，仅 Zipformer 使用
  static const punctuation = ModelConfig(
    displayName: 'CT-Transformer 标点 (int8)',
    dirName: 'punct',
    archiveTopDir:
        'sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8',
    defaultUrl:
        'https://github.com/k2-fsa/sherpa-onnx/releases/download/punctuation-models/'
        'sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8.tar.bz2',
    sha256: 'c0d5aa5f8eeb686032345e180bedf39319dc2e0556781c6264bcadba8328a6e1',
    requiredFilePrefixes: ['model.int8.onnx'],
    installedBytes: 79736098,
  );

  /// 根据引擎类型获取配置
  static ModelConfig forEngine(EngineType type) {
    switch (type) {
      case EngineType.deepseek:
        throw StateError("云端引擎没有本地模型");
      case EngineType.zipformer:
        return zipformer;
      case EngineType.sensevoice:
        return sensevoice;
      case EngineType.qwen3Asr:
        return qwen3Asr;
    }
  }
}

class ModelManager {
  // === 向后兼容: 原有 Zipformer 配置 ===
  static const String _modelName =
      'sherpa-onnx-streaming-zipformer-bilingual-zh-en';
  static const String _archiveName =
      'sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20';
  static const String _defaultDownloadUrl =
      'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/'
      '$_archiveName.tar.bz2';
  static const String _expectedSha256 =
      '27ffbd9ee24ad186d99acc2f6354d7992b27bcab490812510665fa8f9389c5f8';

  /// 解压用的 tar，测试可以替换
  @visibleForTesting
  static String tarCommand = 'tar';

  /// 读取代理设置的环境变量，测试可以替换
  @visibleForTesting
  static Map<String, String> environment = Platform.environment;

  static String? _env(String name) {
    for (final key in [name, name.toUpperCase()]) {
      final value = environment[key]?.trim();
      if (value != null && value.isNotEmpty) return value;
    }
    return null;
  }

  static bool _bypassesProxy(Uri uri) {
    final host = uri.host.toLowerCase();
    for (var entry in (_env('no_proxy') ?? '').toLowerCase().split(',')) {
      entry = entry.trim();
      if (entry == '*') return true;
      final port = RegExp(r'^([^:]+):(\d+)$').firstMatch(entry);
      if (port != null) {
        if (int.parse(port[2]!) != uri.port) continue;
        entry = port[1]!;
      }
      entry = entry.replaceFirst(RegExp(r'^\*?\.'), '');
      if (entry.isNotEmpty && (host == entry || host.endsWith('.$entry'))) {
        return true;
      }
    }
    return false;
  }

  /// 按环境变量选下载用的代理。Dart 不支持 socks 代理，跳过它用下一个
  @visibleForTesting
  static String findProxy(Uri uri) {
    if (_bypassesProxy(uri)) return 'DIRECT';
    for (final name in [
      if (uri.scheme == 'https') 'https_proxy',
      if (uri.scheme == 'http') 'http_proxy',
      'all_proxy',
      'http_proxy',
      'https_proxy',
    ]) {
      final value = _env(name);
      if (value == null) continue;
      final proxy =
          Uri.tryParse(value.contains('://') ? value : 'http://$value');
      if (proxy == null ||
          proxy.host.isEmpty ||
          !const ['http', 'https'].contains(proxy.scheme)) {
        DiagnosticLogger.instance.warn('model', '下载模型时不使用 $name：只支持 HTTP 代理');
        continue;
      }
      final colon = proxy.userInfo.indexOf(':');
      var login = '';
      if (colon > 0 && colon < proxy.userInfo.length - 1) {
        try {
          login = '${Uri.decodeComponent(proxy.userInfo.substring(0, colon))}:'
              '${Uri.decodeComponent(proxy.userInfo.substring(colon + 1))}@';
        } catch (_) {/* 转义写错，不带账号 */}
      }
      return 'PROXY $login${proxy.host}:${proxy.port}';
    }
    return 'DIRECT';
  }

  /// 目录所在的分区和剩余字节数，查不到时为 null；测试可以替换
  @visibleForTesting
  static Future<(String mount, int free)?> Function(String path) diskSpace =
      _diskSpace;

  static Future<(String, int)?> _diskSpace(String path) async {
    var dir = Directory(path);
    while (!dir.existsSync() && dir.parent.path != dir.path) {
      dir = dir.parent;
    }
    try {
      final result = await Process.run('df', ['-P', '-k', dir.path],
              environment: {'LC_ALL': 'C'})
          .timeout(const Duration(seconds: 5));
      final match = RegExp(r'\s(\d+)\s+\d+%\s+(/.*)$')
          .firstMatch('${result.stdout}'.trim().split('\n').last);
      if (match == null) return null;
      return (match[2]!, int.parse(match[1]!) * 1024);
    } catch (_) {
      return null;
    }
  }

  /// 放不下还没下载的 [download] 字节和解压后的 [installed] 字节时，报磁盘空间不足
  static Future<void> _checkDiskSpace(
      String tempPath, int download, int installed) async {
    final temp = await diskSpace(File(tempPath).parent.path);
    final models = installed > 0 ? await diskSpace(_modelBaseDir) : null;
    final same = models != null && models.$1 == temp?.$1;
    if (temp != null && temp.$2 < download + (same ? installed : 0) ||
        models != null && !same && models.$2 < installed) {
      throw const FileSystemException(
          '磁盘空间不足', null, OSError('No space left on device', 28));
    }
  }

  /// 正在退出应用；测试之间要换新的
  @visibleForTesting
  static CancelToken exiting = CancelToken();

  /// 退出应用时调用：结束正在解压的 tar，不等它。下载好的包保留，下次接着用
  static void stopExtracting() => exiting.cancel();

  /// 下载时这么久没有收到数据就算网络错误，重试时接着下载
  @visibleForTesting
  static Duration stallTimeout = const Duration(seconds: 60);

  // === Story 3-7: 新增公开静态属性 ===

  /// 获取模型下载 URL (优先使用自定义 URL)
  static String get downloadUrl {
    // 优先使用 SettingsService 中的自定义 URL (本 getter 仅服务 Zipformer 遗留路径)
    if (SettingsService.instance.isInitialized) {
      final customUrl = SettingsService.instance.zipformerCustomUrl;
      if (customUrl != null && customUrl.isNotEmpty) {
        return customUrl;
      }
    }
    return _defaultDownloadUrl;
  }

  /// 获取模型根目录路径 (用于手动安装引导显示)
  static String get modelDirectory => _modelBaseDir;

  /// 仅测试使用：覆盖数据目录，避免写入真实用户目录
  @visibleForTesting
  static String? dataHomeOverride;

  /// XDG 数据目录 (遵循 XDG Base Directory 规范)
  static String get _xdgDataHome {
    if (dataHomeOverride != null) return dataHomeOverride!;
    final xdgData = Platform.environment['XDG_DATA_HOME'];
    if (xdgData != null && xdgData.isNotEmpty) return xdgData;
    final home = Platform.environment['HOME']!;
    return '$home/.local/share';
  }

  /// 模型根目录
  static String get _modelBaseDir => '$_xdgDataHome/nextalk/models';

  /// 当前模型目录路径 (同步属性)
  String get modelPath => '$_modelBaseDir/$_modelName';

  /// 临时下载文件路径
  String get _tempFilePath => '$_xdgDataHome/nextalk/temp_model.tar.bz2';

  /// 检查临时文件状态（异步，需要请求服务器获取预期大小）
  /// 返回 (是否存在, 已下载字节数, 预期总字节数)
  Future<(bool exists, int downloaded, int expected)>
      checkTempFileStatus() async {
    final tempFile = File(_tempFilePath);
    if (!tempFile.existsSync()) {
      return (false, 0, 0);
    }
    final downloaded = tempFile.lengthSync();

    // 通过 HEAD 请求获取服务器文件大小
    int expected = 0;
    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 10);
      client.findProxy = findProxy;
      final uri = Uri.parse(downloadUrl);
      final request = await client.headUrl(uri);
      final response = await request.close();
      expected = response.contentLength;
      await response.drain<void>();
      client.close(force: true);
    } catch (e) {
      print('[ModelManager] 获取服务器文件大小失败: $e');
    }

    return (true, downloaded, expected);
  }

  /// 在目录中查找指定前缀的模型文件
  bool _hasModelFile(String prefix) {
    final dir = Directory(modelPath);
    if (!dir.existsSync()) return false;
    try {
      return dir.listSync().any((f) {
        final name = f.path.split('/').last;
        return name.startsWith(prefix) && name.endsWith('.onnx');
      });
    } catch (_) {
      return false;
    }
  }

  /// 检查模型状态
  ModelStatus checkModelStatus() {
    final dir = Directory(modelPath);
    if (!dir.existsSync()) {
      return ModelStatus.notFound;
    }

    // 检查必要文件 (使用前缀匹配，与 SherpaService._findModelFile 一致)
    if (!_hasModelFile('encoder')) return ModelStatus.incomplete;
    if (!_hasModelFile('decoder')) return ModelStatus.incomplete;
    if (!_hasModelFile('joiner')) return ModelStatus.incomplete;
    if (!File('$modelPath/tokens.txt').existsSync()) {
      return ModelStatus.incomplete;
    }

    return ModelStatus.ready;
  }

  /// 快捷属性: 模型是否就绪
  bool get isModelReady => checkModelStatus() == ModelStatus.ready;

  // === Story 3-7: 新增实例方法 ===

  /// 使用 xdg-open 打开模型目录 (AC6: 打开目录按钮)
  /// 如果目录不存在则先创建
  Future<void> openModelDirectory() async {
    final dir = Directory(modelDirectory);
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    await Process.run('xdg-open', [modelDirectory]);
  }

  final _redownload = <EngineType>{};
  bool _redownloadVad = false;

  /// 模型文件齐全却加载不了：下次下载时不再当作已就绪。
  /// 不先删除，新的装好时才替换，下载失败时旧文件还在
  void requestRedownload(EngineType engineType, {bool vadOnly = false}) {
    if (!vadOnly) _redownload.add(engineType);
    if (vadOnly) _redownloadVad = true;
  }

  /// 下载模型 (支持代理、重试、进度回调、断点续传)
  Future<String> downloadModel({
    ProgressCallback? onProgress,
    int maxRetries = 3,
  }) =>
      _downloadFile(
        url: downloadUrl,
        tempPath: _tempFilePath,
        onProgress: onProgress,
        maxRetries: maxRetries,
      );

  /// 流式计算文件 SHA256 (内存友好)
  Future<String> _computeSha256(String filePath) async {
    final file = File(filePath);
    var output = sha256.convert([]);

    // 使用流式读取，分块计算哈希
    final sink = sha256.startChunkedConversion(
      ChunkedConversionSink.withCallback((chunks) {
        output = chunks.single;
      }),
    );

    await for (final chunk in file.openRead()) {
      sink.add(chunk);
    }
    sink.close();

    return output.toString();
  }

  /// 校验文件 SHA256
  Future<bool> verifyChecksum(String filePath,
      {ProgressCallback? onProgress}) async {
    onProgress?.call(0.0, const ModelProgress(ModelStep.verifying), downloaded: 0, total: 0);
    final actual = await _computeSha256(filePath);
    onProgress?.call(1.0, const ModelProgress(ModelStep.verifying), downloaded: 0, total: 0);

    if (actual != _expectedSha256) {
      print('SHA256 不匹配: 期望 $_expectedSha256, 实际 $actual');
      return false;
    }
    return true;
  }

  /// 解压模型文件
  Future<void> extractModel(String archivePath,
      {ProgressCallback? onProgress}) async {
    onProgress?.call(0.0, const ModelProgress(ModelStep.extracting),
        downloaded: 0, total: 0);
    await _installArchive(archivePath, modelPath, _archiveName,
        (dir) => _isCompleteModelDir(dir, ModelConfigs.zipformer));
    onProgress?.call(1.0, const ModelProgress(ModelStep.extracted),
        downloaded: 0, total: 0);
  }

  /// 确保模型就绪 (检查 → 下载 → 校验 → 解压)
  Future<ModelError> ensureModelReady({
    ProgressCallback? onProgress,
  }) async {
    // 1. 检查现有模型
    final status = checkModelStatus();
    if (status == ModelStatus.ready) {
      onProgress?.call(1.0, const ModelProgress(ModelStep.ready), downloaded: 0, total: 0);
      return ModelError.none;
    }

    final tempFile = File(_tempFilePath);
    bool downloadCompleted = false; // 标记下载是否完成

    try {
      // 2. 下载 (0% - 60%)
      onProgress?.call(0.0, const ModelProgress(ModelStep.starting), downloaded: 0, total: 0);
      await downloadModel(
        onProgress: (p, s, {int downloaded = 0, int total = 0}) =>
            onProgress?.call(p * 0.6, s, downloaded: downloaded, total: total),
        maxRetries: 3,
      );
      downloadCompleted = true; // 下载完成

      // 3. 校验 (60% - 70%)
      print('[ModelManager] 开始校验...');
      onProgress?.call(0.6, const ModelProgress(ModelStep.verifying), downloaded: 0, total: 0);
      final valid = await verifyChecksum(
        _tempFilePath,
        onProgress: (p, s, {int downloaded = 0, int total = 0}) =>
            onProgress?.call(0.6 + p * 0.1, s, downloaded: 0, total: 0),
      );
      if (!valid) {
        print('[ModelManager] 校验失败，删除临时文件');
        tempFile.deleteSync();
        return ModelError.checksumMismatch;
      }
      print('[ModelManager] 校验通过');

      // 4. 解压 (70% - 100%)
      print('[ModelManager] 开始解压...');
      onProgress?.call(0.7, const ModelProgress(ModelStep.extracting), downloaded: 0, total: 0);
      await extractModel(
        _tempFilePath,
        onProgress: (p, s, {int downloaded = 0, int total = 0}) =>
            onProgress?.call(0.7 + p * 0.3, s, downloaded: 0, total: 0),
      );

      // 5. 清理临时文件
      if (tempFile.existsSync()) {
        tempFile.deleteSync();
      }

      onProgress?.call(1.0, const ModelProgress(ModelStep.ready), downloaded: 0, total: 0);
      return ModelError.none;
    } on DioException catch (e) {
      // 网络错误和取消：保留临时文件以便断点续传
      print('[ModelManager] DioException: ${e.type}, 保留临时文件');
      if (e.type == DioExceptionType.cancel) {
        return ModelError.downloadCancelled;
      }
      return ModelError.networkError;
    } on FileSystemException catch (e) {
      // 文件系统错误：只在下载完成后删除临时文件
      if (downloadCompleted) {
        _cleanupTempFile(tempFile);
      }
      return _fileError(e);
    } catch (e) {
      // 其他错误：只在下载完成后（校验/解压阶段）删除临时文件
      print('[ModelManager] 捕获异常 (${e.runtimeType}): $e');
      print('[ModelManager] 下载已完成: $downloadCompleted');
      if (downloadCompleted) {
        // 校验或解压阶段错误，删除可能损坏的文件
        _cleanupTempFile(tempFile);
        return ModelError.extractionFailed;
      } else {
        // 下载阶段错误，保留临时文件以便断点续传
        return ModelError.networkError;
      }
    }
  }

  void _cleanupTempFile(File tempFile) {
    try {
      if (tempFile.existsSync()) tempFile.deleteSync();
    } catch (_) {}
  }

  // ===== Story 2-7: 多引擎模型管理 =====

  /// 获取指定引擎的模型目录路径
  String getModelPathForEngine(EngineType engineType) {
    final config = ModelConfigs.forEngine(engineType);
    return '$_modelBaseDir/${config.dirName}';
  }

  /// 获取 VAD 模型目录路径
  String get vadModelPath => '$_modelBaseDir/${ModelConfigs.sileroVad.dirName}';

  /// 获取 VAD 模型文件路径
  String get vadModelFilePath => '$vadModelPath/silero_vad.onnx';

  /// 检查指定引擎的模型状态
  ModelStatus checkModelStatusForEngine(EngineType engineType) {
    final config = ModelConfigs.forEngine(engineType);
    final modelDir = Directory(getModelPathForEngine(engineType));

    if (!modelDir.existsSync()) {
      return ModelStatus.notFound;
    }

    return _isCompleteModelDir(modelDir.path, config)
        ? ModelStatus.ready
        : ModelStatus.incomplete;
  }

  /// 目录里是否有识别需要的全部文件
  bool _isCompleteModelDir(String dir, ModelConfig config) {
    if (config == ModelConfigs.qwen3Asr) {
      return Qwen3AsrConstants.hasRequiredFiles(dir);
    }
    return config.requiredFilePrefixes
            .every((prefix) => _hasModelFileInDir(dir, prefix)) &&
        // 除了单文件模型都有 tokens.txt
        (config.isSingleFile || File('$dir/tokens.txt').existsSync());
  }

  /// 检查 VAD 模型状态
  ModelStatus checkVadModelStatus() {
    final vadFile = File(vadModelFilePath);
    if (!vadFile.existsSync()) {
      return ModelStatus.notFound;
    }
    return vadFile.lengthSync() > 0
        ? ModelStatus.ready
        : ModelStatus.incomplete;
  }

  /// 检查指定引擎的模型是否就绪
  bool isModelReadyForEngine(EngineType engineType) {
    return checkModelStatusForEngine(engineType) == ModelStatus.ready;
  }

  /// 检查 VAD 模型是否就绪
  bool get isVadModelReady => checkVadModelStatus() == ModelStatus.ready;

  /// 检查 SenseVoice 引擎是否完全就绪 (模型 + VAD)
  bool get isSenseVoiceReady {
    return isModelReadyForEngine(EngineType.sensevoice) && isVadModelReady;
  }

  /// 检查指定引擎是否完全就绪 (统一入口)
  ///
  /// - Zipformer: 只需要 ASR 模型
  /// - SenseVoice / Qwen3-ASR: 需要 ASR 模型 + VAD 模型
  bool isEngineReady(EngineType engineType) {
    switch (engineType) {
      case EngineType.deepseek:
        return SettingsService.instance.hasDeepSeekConfig;
      case EngineType.zipformer:
        return isModelReadyForEngine(EngineType.zipformer);
      case EngineType.sensevoice:
        return isSenseVoiceReady;
      case EngineType.qwen3Asr:
        return isModelReadyForEngine(engineType) && isVadModelReady;
    }
  }

  /// 检查是否有任何引擎可用 (用于判断是否需要显示初始化向导)
  bool get hasAnyEngineReady {
    return EngineType.values
        .where((e) => e != EngineType.deepseek)
        .any(isEngineReady);
  }

  /// 在指定目录中查找模型文件
  bool _hasModelFileInDir(String dirPath, String prefix) {
    final dir = Directory(dirPath);
    if (!dir.existsSync()) return false;
    try {
      return dir.listSync().any((f) {
        final name = f.path.split('/').last;
        return name.startsWith(prefix) && name.endsWith('.onnx');
      });
    } catch (_) {
      return false;
    }
  }

  /// 获取引擎模型的下载 URL (用于自动下载，会考虑自定义 URL)
  String getDownloadUrlForEngine(EngineType engineType) {
    final config = ModelConfigs.forEngine(engineType);

    // 优先使用配置文件中的自定义 URL
    if (SettingsService.instance.isInitialized) {
      final customUrl = _getCustomUrlForEngine(engineType);
      if (customUrl != null && customUrl.isNotEmpty) {
        return customUrl;
      }
    }
    return config.defaultUrl;
  }

  /// 获取引擎模型的官方默认下载 URL (用于手动安装向导，始终显示官方地址)
  String getDefaultDownloadUrlForEngine(EngineType engineType) {
    return ModelConfigs.forEngine(engineType).defaultUrl;
  }

  /// 获取 VAD 模型下载 URL
  String get vadDownloadUrl => ModelConfigs.sileroVad.defaultUrl;

  /// 从配置获取引擎的自定义 URL
  String? _getCustomUrlForEngine(EngineType engineType) {
    return switch (engineType) {
      EngineType.deepseek => null,
      EngineType.zipformer => SettingsService.instance.zipformerCustomUrl,
      EngineType.sensevoice => SettingsService.instance.senseVoiceCustomUrl,
      EngineType.qwen3Asr => SettingsService.instance.qwen3AsrCustomUrl,
    };
  }

  /// 获取引擎模型的期望目录结构描述
  /// Story 2-7: 解压时会剥离压缩包顶层目录，所以文件直接在引擎目录下
  String getExpectedStructureForEngine(EngineType engineType) {
    final config = ModelConfigs.forEngine(engineType);
    switch (engineType) {
      case EngineType.deepseek:
        return "";
      case EngineType.qwen3Asr:
        return 'models/${config.dirName}/\n'
            '${Qwen3AsrConstants.requiredFiles.map((name) => '  $name').join('\n')}\n';
      case EngineType.zipformer:
        return '''
models/${config.dirName}/
├── encoder-epoch-*.onnx
├── decoder-epoch-*.onnx
├── joiner-epoch-*.onnx
└── tokens.txt
''';
      case EngineType.sensevoice:
        return '''
models/${config.dirName}/
├── model.onnx / model.int8.onnx
└── tokens.txt
''';
    }
  }

  /// 获取 VAD 模型的期望结构描述
  String get vadExpectedStructure => '''
models/vad/
└── silero_vad.onnx
''';

  /// 下载指定引擎的模型
  Future<String> downloadModelForEngine(
    EngineType engineType, {
    ProgressCallback? onProgress,
    int maxRetries = 3,
    CancelToken? cancelToken,
  }) async {
    final url = getDownloadUrlForEngine(engineType);

    return _downloadFile(
      url: url,
      tempPath: tempPathForEngine(engineType),
      onProgress: onProgress,
      maxRetries: maxRetries,
      cancelToken: cancelToken,
      installedBytes: installedBytesForEngine(engineType),
    );
  }

  bool _usesDefaultUrl(EngineType engineType) =>
      getDownloadUrlForEngine(engineType) ==
      ModelConfigs.forEngine(engineType).defaultUrl;

  /// 下载的包放在哪里
  @visibleForTesting
  String tempPathForEngine(EngineType engineType) {
    // SenseVoice 换过包：不能接着以前没下完的旧包续传
    final name = engineType == EngineType.sensevoice &&
            _usesDefaultUrl(engineType)
        ? 'sensevoice_int8'
        : ModelConfigs.forEngine(engineType).dirName;
    return '$_xdgDataHome/nextalk/temp_$name.tar.bz2';
  }

  /// 引擎的模型解压后占用的空间；自定义地址的包不知道大小，算 0
  @visibleForTesting
  int installedBytesForEngine(EngineType engineType) =>
      _usesDefaultUrl(engineType)
          ? ModelConfigs.forEngine(engineType).installedBytes
          : 0;

  /// 下载 VAD 模型 (单文件)
  Future<String> downloadVadModel({
    ProgressCallback? onProgress,
    int maxRetries = 3,
    CancelToken? cancelToken,
  }) async {
    final url = vadDownloadUrl;
    final targetPath = vadModelFilePath;

    // 确保目录存在
    final vadDir = Directory(vadModelPath);
    if (!vadDir.existsSync()) {
      vadDir.createSync(recursive: true);
    }

    final downloaded = await _downloadFile(
      url: url,
      tempPath: '$targetPath.part',
      onProgress: onProgress,
      maxRetries: maxRetries,
      cancelToken: cancelToken,
    );
    if (!await _verifyChecksumForFile(
        downloaded, ModelConfigs.sileroVad.sha256!)) {
      await File(downloaded).delete();
      throw const FormatException('VAD 模型 SHA256 校验失败');
    }
    await File(downloaded).rename(targetPath);
    return targetPath;
  }

  /// 通用文件下载方法
  Future<String> _downloadFile({
    required String url,
    required String tempPath,
    ProgressCallback? onProgress,
    int maxRetries = 3,
    CancelToken? cancelToken,
    int installedBytes = 0,
  }) async {
    // 确保目录存在
    final baseDir = Directory('$_xdgDataHome/nextalk');
    if (!baseDir.existsSync()) {
      baseDir.createSync(recursive: true);
    }

    final tempFile = File(tempPath);
    Object lastException = Exception('下载失败');

    // 取消时立即断开，不等下一块数据
    HttpClient? client;
    HttpClient? headClient;
    cancelToken?.whenCancel.then((_) {
      client?.close(force: true);
      headClient?.close(force: true);
    });

    for (var attempt = 1; attempt <= maxRetries; attempt++) {
      _throwIfCancelled(cancelToken);
      try {
        client = HttpClient();
        client.connectionTimeout = const Duration(seconds: 30);

        client.findProxy = findProxy;

        // 检查已下载大小
        int downloadedBytes = 0;
        if (tempFile.existsSync()) {
          downloadedBytes = tempFile.lengthSync();
        }

        // 获取文件总大小
        final uri = Uri.parse(url);
        int totalBytes = 0;
        try {
          headClient = HttpClient();
          headClient.connectionTimeout = const Duration(seconds: 10);
          headClient.findProxy = findProxy;
          final headRequest =
              await headClient.headUrl(uri).timeout(stallTimeout);
          final headResponse = await headRequest.close().timeout(stallTimeout);
          // 出错时是错误页的长度，不是文件的
          if (headResponse.statusCode == HttpStatus.ok) {
            totalBytes = headResponse.contentLength;
          }
          await headResponse.drain<void>().timeout(stallTimeout);
        } catch (_) {
        } finally {
          headClient?.close(force: true);
        }
        _throwIfCancelled(cancelToken);

        await _checkDiskSpace(tempPath,
            totalBytes > downloadedBytes ? totalBytes - downloadedBytes : 0,
            installedBytes);
        _throwIfCancelled(cancelToken);

        // 如果已经下载完成
        if (totalBytes > 0 && downloadedBytes >= totalBytes) {
          onProgress?.call(1.0, const ModelProgress(ModelStep.downloaded));
          client.close();
          return tempPath;
        }

        // 发起 GET 请求
        onProgress?.call(0.0, ModelProgress(ModelStep.connecting,
                attempt: attempt, maxAttempts: maxRetries),
            downloaded: downloadedBytes, total: totalBytes);

        final request = await client.getUrl(uri).timeout(stallTimeout);

        // 断点续传
        if (downloadedBytes > 0) {
          request.headers.set('Range', 'bytes=$downloadedBytes-');
        }

        final response = await request.close().timeout(stallTimeout);
        final statusCode = response.statusCode;
        final isResuming = statusCode == 206;
        if (statusCode == HttpStatus.requestedRangeNotSatisfiable &&
            downloadedBytes > 0) {
          // 上次已经下载完，HEAD 又没有拿到大小；大小对不上就从头下载
          final size = response.headers.value(HttpHeaders.contentRangeHeader);
          if (size == 'bytes */$downloadedBytes') {
            client.close(force: true);
            return tempPath;
          }
          tempFile.deleteSync();
        }
        if (statusCode != 200 && statusCode != 206) {
          throw HttpException('下载失败：HTTP $statusCode', uri: uri);
        }

        if (downloadedBytes > 0 && !isResuming) {
          if (tempFile.existsSync()) {
            tempFile.deleteSync();
          }
          downloadedBytes = 0;
        }

        // 计算总大小
        final contentLength = response.contentLength;
        // 长度未知 (chunked) 时 contentLength 为 -1，此时跳过长度校验，交由 SHA256 兜底
        final expectedTotal = isResuming
            ? (contentLength > 0
                ? downloadedBytes + contentLength
                : (totalBytes > 0 ? totalBytes : -1))
            : (totalBytes > 0 ? totalBytes : contentLength);

        // 下载
        final raf = tempFile.openSync(
            mode: isResuming ? FileMode.append : FileMode.write);
        int received = isResuming ? downloadedBytes : 0;

        try {
          await for (final chunk in response.timeout(stallTimeout)) {
            _throwIfCancelled(cancelToken);
            try {
              raf.writeFromSync(chunk);
            } on FileSystemException catch (e) {
              // 磁盘写满：没下完的文件留着只会占满磁盘
              if (_fileError(e) == ModelError.diskSpaceError) {
                _cleanupTempFile(tempFile);
              }
              rethrow;
            }
            received += chunk.length;

            if (expectedTotal > 0) {
              final progress = received / expectedTotal;
              onProgress?.call(
                progress,
                ModelProgress(ModelStep.downloading, fraction: progress),
                downloaded: received,
                total: expectedTotal,
              );
            }
          }
        } finally {
          raf.closeSync();
        }

        if (expectedTotal > 0 && received != expectedTotal) {
          throw HttpException('下载文件长度不完整', uri: uri);
        }
        onProgress?.call(1.0, const ModelProgress(ModelStep.downloaded),
            downloaded: received, total: expectedTotal);
        client.close();
        return tempPath;
      } catch (e) {
        client?.close(force: true);
        lastException = e is Exception ? e : Exception(e.toString());
        _throwIfCancelled(cancelToken);

        // 磁盘满、没有权限时，重试也写不进去
        if (e is FileSystemException) rethrow;

        if (attempt < maxRetries) {
          onProgress?.call(0.0, const ModelProgress(ModelStep.retrying), downloaded: 0, total: 0);
          await Future.any([
            Future<void>.delayed(const Duration(seconds: 3)),
            if (cancelToken != null) cancelToken.whenCancel,
          ]);
        }
      }
    }

    throw lastException;
  }

  static void _throwIfCancelled(CancelToken? token) {
    final error = token?.cancelError;
    if (error != null) throw error;
  }

  /// 文件系统错误的类型；磁盘满 (ENOSPC) 或超出配额 (EDQUOT) 与没有权限分开
  static ModelError _fileError(FileSystemException e) =>
      const [28, 122].contains(e.osError?.errorCode)
          ? ModelError.diskSpaceError
          : ModelError.permissionDenied;

  /// 解压指定引擎的模型
  Future<void> extractModelForEngine(
    EngineType engineType,
    String archivePath, {
    ProgressCallback? onProgress,
    CancelToken? cancelToken,
  }) async {
    final config = ModelConfigs.forEngine(engineType);

    onProgress?.call(0.0, const ModelProgress(ModelStep.extracting),
        downloaded: 0, total: 0);
    await _installArchive(
      archivePath,
      getModelPathForEngine(engineType),
      config.archiveTopDir,
      (dir) => _isCompleteModelDir(dir, config),
      // Qwen3-ASR 的包里有很多用不到的文件，只取识别必需的六个
      members: engineType == EngineType.qwen3Asr
          ? Qwen3AsrConstants.requiredFiles
          : const [],
      cancelToken: cancelToken,
    );
    onProgress?.call(1.0, const ModelProgress(ModelStep.extracted),
        downloaded: 0, total: 0);
  }

  /// 正在解压的目标目录，清理时跳过
  static final _installing = <String>{};

  /// 用系统的 tar 解压到目标旁边的临时目录，文件齐全才替换目标。
  ///
  /// 失败、取消或中途被结束时，原来的模型不变；临时目录在这里或下次启动时删除。
  /// [members] 是只解压的文件 (相对于顶层目录)，为空时全部解压。
  Future<void> _installArchive(String archivePath, String targetPath,
      String topDir, bool Function(String dir) isComplete,
      {List<String> members = const [], CancelToken? cancelToken}) async {
    await cleanUpInterruptedInstalls();
    _throwIfCancelled(cancelToken);
    if (!_installing.add(targetPath)) {
      throw StateError('正在解压同一个模型');
    }
    Directory? staging;
    try {
      final target = Directory(targetPath);
      await target.parent.create(recursive: true);
      staging = await target.parent
          .createTemp('${targetPath.split('/').last}.extract-');
      await _runTar([
        '-xjf',
        archivePath,
        '--no-same-owner',
        '--no-same-permissions',
        '-C',
        staging.path,
        ...members.map((name) => '$topDir/$name'),
      ], cancelToken);

      // 去掉顶层目录；自定义地址的包可能没有它，或者用别的名字
      final top = Directory('${staging.path}/$topDir');
      final entries = await staging.list(followLinks: false).toList();
      final source = await top.exists()
          ? top
          : entries.length == 1 && entries.single is Directory
              ? entries.single as Directory
              : staging;
      // tar 不会经过链接写到目录外面，这里再拒绝指向别处的链接
      final hasLink = await source
          .list(recursive: true, followLinks: false)
          .any((entity) => entity is Link);
      if (hasLink || !isComplete(source.path)) {
        throw const FormatException('模型包不完整或含有链接');
      }
      _throwIfCancelled(cancelToken);
      _replaceDirectory(source, targetPath);
    } finally {
      try {
        if (staging != null && await staging.exists()) {
          await staging.delete(recursive: true);
        }
      } catch (_) {/* 下次启动时再删除 */}
      _installing.remove(targetPath);
    }
  }

  /// 用 [source] 替换目标目录。先改名备份再换入，两步之间被结束时，下次启动从备份恢复
  void _replaceDirectory(Directory source, String targetPath) {
    final backup = Directory('$targetPath.old');
    if (FileSystemEntity.isLinkSync(targetPath)) {
      // 目录被换成了链接：只去掉链接，不动它指向的文件
      Link(targetPath).deleteSync();
    } else if (Directory(targetPath).existsSync()) {
      Directory(targetPath).renameSync(backup.path);
    }
    try {
      source.renameSync(targetPath);
    } catch (_) {
      if (backup.existsSync()) backup.renameSync(targetPath);
      rethrow;
    }
    try {
      if (backup.existsSync()) backup.deleteSync(recursive: true);
    } catch (_) {/* 下次启动时再删除 */}
  }

  /// 运行 tar；取消或退出应用时结束它。缺少程序、磁盘满和没有权限分别抛出，其余按包损坏
  static Future<void> _runTar(
      List<String> arguments, CancelToken? cancelToken) async {
    final exit = exiting;
    _throwIfCancelled(exit);
    final Process process;
    try {
      process = await Process.start(tarCommand, arguments,
          // 错误说明固定用英文；不受用户的 TAR_OPTIONS 影响
          environment: {'LC_ALL': 'C', 'TAR_OPTIONS': ''});
    } on ProcessException catch (e) {
      // ENOENT
      if (e.errorCode == 2) throw const _MissingProgram(ModelError.tarMissing);
      rethrow;
    }
    for (final token in [exit, if (cancelToken != null) cancelToken]) {
      token.whenCancel.then((_) => process.kill(ProcessSignal.sigkill));
    }
    unawaited(process.stdout.drain<void>());
    // 包里每个文件都可能报一行，只留开头
    final message = StringBuffer();
    await process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .forEach((text) {
      if (message.length < 4096) message.write(text);
    });
    final exitCode = await process.exitCode;
    _throwIfCancelled(exit);
    _throwIfCancelled(cancelToken);
    if (exitCode == 0) return;
    final text = message.toString();
    DiagnosticLogger.instance.warn(
        'model', '解压失败 ($exitCode)');
    // tar 启动了，但它找不到 bzip2
    if (text.contains('bzip2: Cannot exec')) {
      throw const _MissingProgram(ModelError.bzip2Missing);
    }
    for (final (words, code) in const [
      ('No space left on device', 28),
      ('Disk quota exceeded', 122),
      ('Permission denied', 13),
    ]) {
      if (text.contains(words)) {
        throw FileSystemException('解压失败', null, OSError(words, code));
      }
    }
    throw FormatException('解压失败 ($exitCode): $text');
  }

  Future<void>? _cleaning;

  /// 处理上次解压中途被结束留下的目录：同步恢复还没有换入新模型的备份，再删除其余的
  Future<void> cleanUpInterruptedInstalls() =>
      _cleaning ??= _cleanUpInterruptedInstalls()
          .catchError((_) {/* 下次再清理 */}).whenComplete(() => _cleaning = null);

  Future<void> _cleanUpInterruptedInstalls() async {
    final targets = [
      for (final type in EngineType.values)
        if (type != EngineType.deepseek) getModelPathForEngine(type),
      punctuationModelPath,
    ].where((path) => !_installing.contains(path)).toList();
    for (final target in targets) {
      final backup = Directory('$target.old');
      if (backup.existsSync() &&
          FileSystemEntity.typeSync(target, followLinks: false) ==
              FileSystemEntityType.notFound) {
        backup.renameSync(target);
      }
    }
    final leftovers = <Directory>[];
    for (final parent in {for (final t in targets) Directory(t).parent.path}) {
      if (!Directory(parent).existsSync()) continue;
      for (final entity
          in Directory(parent).listSync(followLinks: false)) {
        if (entity is Directory &&
            (entity.path.startsWith('$parent/qwen3-asr.extract-') ||
                targets.any((t) =>
                    entity.path == '$t.old' ||
                    entity.path.startsWith('$t.extract-')))) {
          leftovers.add(entity);
        }
      }
    }
    for (final dir in leftovers) {
      await dir.delete(recursive: true);
    }
  }

  /// 确保指定引擎的模型就绪
  Future<ModelError> ensureModelReadyForEngine(
    EngineType engineType, {
    ProgressCallback? onProgress,
    CancelToken? cancelToken,
    @visibleForTesting String? sha256Override,
  }) async {
    final config = ModelConfigs.forEngine(engineType);

    // 1. 检查现有模型
    final status = checkModelStatusForEngine(engineType);
    if (status == ModelStatus.ready && !_redownload.contains(engineType)) {
      onProgress?.call(1.0, const ModelProgress(ModelStep.ready),
          downloaded: 0, total: 0);
      return ModelError.none;
    }

    final tempPath = tempPathForEngine(engineType);
    final tempFile = File(tempPath);
    bool downloadCompleted = false;

    try {
      // 2. 下载 (0% - 60%)
      onProgress?.call(0.0, const ModelProgress(ModelStep.starting),
          downloaded: 0, total: 0);
      await downloadModelForEngine(
        engineType,
        onProgress: (p, s, {int downloaded = 0, int total = 0}) =>
            onProgress?.call(p * 0.6, s, downloaded: downloaded, total: total),
        maxRetries: 3,
        cancelToken: cancelToken,
      );
      downloadCompleted = true;

      // 3. 校验 (60% - 70%)
      // SenseVoice 的自定义地址一直可以是别的包，不核对
      final expected = sha256Override ??
          (engineType == EngineType.sensevoice && !_usesDefaultUrl(engineType)
              ? null
              : config.sha256);
      if (expected != null) {
        onProgress?.call(0.6, const ModelProgress(ModelStep.verifying), downloaded: 0, total: 0);
        final valid = await _verifyChecksumForFile(tempPath, expected);
        if (!valid) {
          tempFile.deleteSync();
          return ModelError.checksumMismatch;
        }
      }
      _throwIfCancelled(cancelToken);

      // 4. 解压 (70% - 100%)
      onProgress?.call(0.7, const ModelProgress(ModelStep.extracting), downloaded: 0, total: 0);
      await extractModelForEngine(
        engineType,
        tempPath,
        cancelToken: cancelToken,
        onProgress: (p, s, {int downloaded = 0, int total = 0}) =>
            onProgress?.call(0.7 + p * 0.3, s, downloaded: 0, total: 0),
      );

      // 5. 清理临时文件
      if (tempFile.existsSync()) {
        tempFile.deleteSync();
      }

      if (!isModelReadyForEngine(engineType)) {
        return ModelError.extractionFailed;
      }
      _redownload.remove(engineType);
      onProgress?.call(1.0, const ModelProgress(ModelStep.ready),
          downloaded: 0, total: 0);
      return ModelError.none;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        return ModelError.downloadCancelled;
      }
      return ModelError.networkError;
    } on _MissingProgram catch (e) {
      // 包没有问题，装好程序后直接用
      return e.error;
    } on FileSystemException catch (e) {
      if (downloadCompleted) {
        _cleanupTempFile(tempFile);
      }
      return _fileError(e);
    } catch (e) {
      if (downloadCompleted) {
        _cleanupTempFile(tempFile);
        return ModelError.extractionFailed;
      } else {
        return ModelError.networkError;
      }
    }
  }

  /// 确保 VAD 模型就绪 (单文件下载)
  Future<ModelError> ensureVadModelReady({
    ProgressCallback? onProgress,
    CancelToken? cancelToken,
  }) async {
    // 1. 检查现有模型
    final status = checkVadModelStatus();
    if (status == ModelStatus.ready && !_redownloadVad) {
      onProgress?.call(1.0, const ModelProgress(ModelStep.ready), downloaded: 0, total: 0);
      return ModelError.none;
    }

    try {
      // 2. 下载 (0% - 100%)
      onProgress?.call(0.0, const ModelProgress(ModelStep.startingVad), downloaded: 0, total: 0);
      await downloadVadModel(
        onProgress: onProgress,
        maxRetries: 3,
        cancelToken: cancelToken,
      );
      _redownloadVad = false;

      onProgress?.call(1.0, const ModelProgress(ModelStep.ready), downloaded: 0, total: 0);
      return ModelError.none;
    } on FormatException {
      return ModelError.checksumMismatch;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        return ModelError.downloadCancelled;
      }
      return ModelError.networkError;
    } on FileSystemException catch (e) {
      return _fileError(e);
    } catch (_) {
      return ModelError.networkError;
    }
  }

  /// 润色 GGUF 模型目录
  String get polishModelDir => '$_modelBaseDir/polish';

  /// 内置润色模型文件路径
  String polishModelFilePath(PolishModel m) => '$polishModelDir/${m.fileName}';

  /// 自定义路径存在则用它，否则用已下载的内置文件，都没有返回 null
  String? resolvePolishModelPath(PolishModel m, {String? customPath}) {
    if (customPath != null &&
        customPath.isNotEmpty &&
        File(customPath).existsSync()) {
      return customPath;
    }
    final builtin = polishModelFilePath(m);
    return File(builtin).existsSync() ? builtin : null;
  }

  /// 进行中的润色模型下载 (同一模型只允许一个下载写同一个 .part 文件)
  final Map<PolishModel, Future<ModelError>> _polishDownloads = {};
  final Map<PolishModel, List<ProgressCallback>> _polishProgressListeners = {};

  /// 确保润色模型就绪 (单文件下载 + SHA-256 校验)
  ///
  /// 同一模型的并发调用共享同一次下载，后来者的 [onProgress] 也会收到进度。
  Future<ModelError> ensurePolishModelReady(
    PolishModel m, {
    ProgressCallback? onProgress,
    @visibleForTesting String? urlOverride,
    @visibleForTesting String? sha256Override,
  }) {
    final listeners = _polishProgressListeners.putIfAbsent(m, () => []);
    if (onProgress != null) listeners.add(onProgress);
    final running = _polishDownloads[m];
    if (running != null) return running;
    final future = _downloadPolishModel(
      m,
      onProgress: (progress, status, {int downloaded = 0, int total = 0}) {
        for (final l in List.of(_polishProgressListeners[m] ?? const [])) {
          l(progress, status, downloaded: downloaded, total: total);
        }
      },
      urlOverride: urlOverride,
      sha256Override: sha256Override,
    ).whenComplete(() {
      _polishDownloads.remove(m);
      _polishProgressListeners.remove(m);
    });
    return _polishDownloads[m] = future;
  }

  Future<ModelError> _downloadPolishModel(
    PolishModel m, {
    required ProgressCallback onProgress,
    String? urlOverride,
    String? sha256Override,
  }) async {
    final targetPath = polishModelFilePath(m);
    if (File(targetPath).existsSync()) {
      onProgress.call(1.0, const ModelProgress(ModelStep.ready), downloaded: 0, total: 0);
      return ModelError.none;
    }
    try {
      Directory(polishModelDir).createSync(recursive: true);
      onProgress.call(0.0, const ModelProgress(ModelStep.starting), downloaded: 0, total: 0);
      final downloaded = await _downloadFile(
        url: urlOverride ?? m.url,
        tempPath: '$targetPath.part',
        onProgress: onProgress,
      );
      if (!await _verifyChecksumForFile(
          downloaded, sha256Override ?? m.sha256)) {
        await File(downloaded).delete();
        return ModelError.checksumMismatch;
      }
      await File(downloaded).rename(targetPath);
      onProgress.call(1.0, const ModelProgress(ModelStep.ready), downloaded: 0, total: 0);
      return ModelError.none;
    } on DioException catch (e) {
      return e.type == DioExceptionType.cancel
          ? ModelError.downloadCancelled
          : ModelError.networkError;
    } on FileSystemException catch (e) {
      return _fileError(e);
    } catch (_) {
      return ModelError.networkError;
    }
  }

  /// 标点模型目录
  String get punctuationModelPath =>
      '$_modelBaseDir/${ModelConfigs.punctuation.dirName}';

  /// 标点模型文件路径
  String get punctuationModelFilePath =>
      '$punctuationModelPath/model.int8.onnx';

  /// 标点模型是否就绪
  bool get isPunctuationModelReady => _isNonEmptyFile(punctuationModelFilePath);

  static bool _isNonEmptyFile(String path) {
    final file = File(path);
    return file.existsSync() && file.lengthSync() > 0;
  }

  /// 确保标点模型就绪 (下载 → 校验 → 解压，剥离顶层目录)
  Future<ModelError> ensurePunctuationModelReady(
      {ProgressCallback? onProgress,
      @visibleForTesting String? urlOverride,
      @visibleForTesting String? sha256Override}) async {
    final config = ModelConfigs.punctuation;
    if (isPunctuationModelReady) {
      onProgress?.call(1.0, const ModelProgress(ModelStep.ready),
          downloaded: 0, total: 0);
      return ModelError.none;
    }
    final tempPath = '$_xdgDataHome/nextalk/temp_${config.dirName}.tar.bz2';
    final tempFile = File(tempPath);
    var downloadCompleted = false;
    try {
      await _downloadFile(
        url: urlOverride ?? config.defaultUrl,
        tempPath: tempPath,
        installedBytes: config.installedBytes,
        onProgress: (p, s, {int downloaded = 0, int total = 0}) =>
            onProgress?.call(p * 0.8, s, downloaded: downloaded, total: total),
      );
      downloadCompleted = true;
      if (!await _verifyChecksumForFile(
          tempPath, sha256Override ?? config.sha256!)) {
        tempFile.deleteSync();
        return ModelError.checksumMismatch;
      }
      onProgress?.call(0.8, const ModelProgress(ModelStep.extracting), downloaded: 0, total: 0);
      await _installArchive(
          tempPath,
          punctuationModelPath,
          config.archiveTopDir,
          (dir) => _isNonEmptyFile('$dir/model.int8.onnx'));
      if (tempFile.existsSync()) tempFile.deleteSync();
      if (!isPunctuationModelReady) return ModelError.extractionFailed;
      onProgress?.call(1.0, const ModelProgress(ModelStep.ready),
          downloaded: 0, total: 0);
      return ModelError.none;
    } on DioException {
      // 只会是退出应用时结束了解压
      return ModelError.downloadCancelled;
    } on _MissingProgram catch (e) {
      return e.error;
    } on FileSystemException catch (e) {
      if (downloadCompleted) _cleanupTempFile(tempFile);
      return _fileError(e);
    } catch (_) {
      // 下载不完整时保留，下次接着下载
      if (!downloadCompleted) return ModelError.networkError;
      _cleanupTempFile(tempFile);
      return ModelError.extractionFailed;
    }
  }

  /// 官方标点模型文件的 SHA256，用来判断加载失败是不是因为文件损坏
  @visibleForTesting
  static String punctuationFileSha256 =
      '65a3fb9f5ad7bfb96bf69e0dc4481df97f6ee60513c1d94ce981ba6effd524b1';

  /// 标点模型加载失败后调用：文件损坏就删除，以便重新下载；文件完好时不动。返回是否删除了
  Future<bool> discardDamagedPunctuationModel() async {
    final file = File(punctuationModelFilePath);
    if (!file.existsSync() ||
        await _verifyChecksumForFile(file.path, punctuationFileSha256)) {
      return false;
    }
    await file.delete();
    return true;
  }

  /// 确保离线引擎的识别模型和 VAD 都已就绪。
  Future<ModelError> ensureOfflineEngineReady(EngineType engineType,
      {ProgressCallback? onProgress, CancelToken? cancelToken}) async {
    final modelError = await ensureModelReadyForEngine(
      engineType,
      cancelToken: cancelToken,
      onProgress: (p, s, {int downloaded = 0, int total = 0}) =>
          onProgress?.call(p * 0.8, s, downloaded: downloaded, total: total),
    );
    if (modelError != ModelError.none) return modelError;
    return ensureVadModelReady(
      cancelToken: cancelToken,
      onProgress: (p, s, {int downloaded = 0, int total = 0}) => onProgress
          ?.call(0.8 + p * 0.2, s, downloaded: downloaded, total: total),
    );
  }

  /// 校验文件 SHA256
  Future<bool> _verifyChecksumForFile(
      String filePath, String expectedSha256) async {
    final actual = await _computeSha256(filePath);
    return actual == expectedSha256;
  }
}
