import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import '../ffi/sherpa_punctuation_bindings.dart';
import '../utils/diagnostic_logger.dart';
import 'model_manager.dart';
import 'asr/worker_threads.dart';

/// 文本标点器
abstract class Punctuator {
  String addPunct(String text);

  /// 释放模型，之后不能再用
  void dispose() {}
}

/// 基于 sherpa-onnx CT-Transformer 的离线标点器
class SherpaPunctuator implements Punctuator {
  final SherpaPunctuationBindings _bindings;
  Pointer<SherpaOnnxOfflinePunctuation>? _handle;

  SherpaPunctuator._(this._bindings, this._handle);

  /// 创建标点器，模型缺失或加载失败时返回 null
  static SherpaPunctuator? tryCreate(String modelFile, {int numThreads = 1}) {
    if (!File(modelFile).existsSync()) return null;
    try {
      final bindings = SherpaPunctuationBindings.load();
      final config = calloc<SherpaOnnxOfflinePunctuationConfig>();
      final model = modelFile.toNativeUtf8();
      final provider = 'cpu'.toNativeUtf8();
      try {
        config.ref.model.ctTransformer = model;
        config.ref.model.numThreads = numThreads;
        config.ref.model.debug = 0;
        config.ref.model.provider = provider;
        final handle = nameWorkerThreads(
            () => bindings.createOfflinePunctuation(config));
        if (handle == nullptr) return null;
        return SherpaPunctuator._(bindings, handle);
      } finally {
        calloc.free(provider);
        calloc.free(model);
        calloc.free(config);
      }
    } catch (_) {
      return null;
    }
  }

  @override
  String addPunct(String text) {
    final handle = _handle;
    if (handle == null) throw StateError('标点器已释放');
    final input = text.toNativeUtf8();
    try {
      final result = _bindings.addPunct(handle, input);
      if (result == nullptr) return text;
      try {
        return result.toDartString();
      } finally {
        _bindings.freeText(result);
      }
    } finally {
      calloc.free(input);
    }
  }

  @override
  void dispose() {
    final handle = _handle;
    if (handle == null) return;
    _handle = null;
    _bindings.destroyOfflinePunctuation(handle);
  }
}

/// 全局标点器持有者，由 main 在 Zipformer 就绪后后台创建
class PunctuationService {
  PunctuationService._();

  static Punctuator? current;

  /// 换成不需要补标点的引擎后释放模型 (约 120MB)。正在装配的装好后也不留下
  static void release() {
    _generation++;
    current?.dispose();
    current = null;
  }

  static int _generation = 0;

  /// 进行中的装配；启动与设置里打开开关可能同时触发，只跑一次
  static Future<void>? _settingUp;

  /// 创建标点器，测试可以替换
  @visibleForTesting
  static Punctuator? Function(String modelFile) create =
      SherpaPunctuator.tryCreate;

  static final _sinceLoad = Stopwatch()..start();

  /// 单调时钟，测试可以替换
  @visibleForTesting
  static Duration Function() clock = () => _sinceLoad.elapsed;

  /// 连续的网络失败次数，和录音后可以再试的时刻
  static int _networkFailures = 0;
  static Duration _retryAt = Duration.zero;

  /// 重试也不会好的错误 (权限、磁盘、校验、解压、加载)：录音后不再试
  static bool _blocked = false;

  @visibleForTesting
  static void resetForTest() {
    current = null;
    _settingUp = null;
    _networkFailures = 0;
    _retryAt = Duration.zero;
    _blocked = false;
    create = SherpaPunctuator.tryCreate;
    clock = () => _sinceLoad.elapsed;
  }

  /// 后台确保标点模型就绪并创建标点器；任何失败都降级为不加标点，只写日志。
  ///
  /// [afterRecording] 为 true 时只重试网络错误，间隔 1、2、4 … 60 分钟，不用定时器；
  /// 启动、切换引擎和打开开关时总是再试。
  /// [discardDamaged] 在加载失败后删除损坏的文件，返回是否删除了。
  /// [waitUntilIdle] 等到没有录音和上屏：模型在界面线程加载，期间界面不动。
  static Future<void> setUp({
    required Future<ModelError> Function() ensureModel,
    required Future<bool> Function() discardDamaged,
    required String modelFile,
    bool afterRecording = false,
    Future<void> Function()? waitUntilIdle,
  }) {
    if (current != null) return Future.value();
    final running = _settingUp;
    if (running != null) return running;
    if (afterRecording && (_blocked || clock() < _retryAt)) {
      return Future.value();
    }
    return _settingUp = _setUp(
            ensureModel, discardDamaged, modelFile, waitUntilIdle)
        .whenComplete(() => _settingUp = null);
  }

  static Future<void> _setUp(Future<ModelError> Function() ensureModel,
      Future<bool> Function() discardDamaged, String modelFile,
      Future<void> Function()? waitUntilIdle) async {
    final generation = _generation;
    try {
      // 文件损坏时只重新下载一次
      for (var redownloaded = false;; redownloaded = true) {
        final error = await ensureModel();
        _blocked = error != ModelError.none && error != ModelError.networkError;
        if (error == ModelError.networkError) {
          final minutes = 1 << _networkFailures.clamp(0, 6);
          _networkFailures++;
          _retryAt = clock() + Duration(minutes: minutes.clamp(1, 60));
        }
        if (error != ModelError.none) {
          DiagnosticLogger.instance.warn('punctuation', '标点模型准备失败: ${error.name}');
          return;
        }
        _networkFailures = 0;
        _retryAt = Duration.zero;
        await waitUntilIdle?.call();
        if (generation != _generation) return;
        current ??= create(modelFile);
        if (current != null) return;
        final damaged = !redownloaded && await discardDamaged();
        DiagnosticLogger.instance.warn('punctuation',
            damaged ? '标点模型损坏，重新下载' : '标点模型加载失败，这次运行不补标点');
        if (!damaged) break;
      }
    } catch (e) {
      DiagnosticLogger.instance
          .warn('punctuation', '标点模型准备异常: ${e.runtimeType}');
    }
    _blocked = true;
  }
}

/// 录音预览的补标点节流。标点模型在主 isolate 上同步运行，200 字约 34 ms，
/// 每个识别片段都跑会掉帧，所以算完之后隔 [interval] 才再跑，并且只算末尾：
/// 末尾超过 [_maxTail] 字时，前面完整的句子就定下来，不再重算；
/// 其余时间复用上次结果里与当前原文相同的前缀，再拼上未加标点的新尾巴，
/// 对应不上时显示原文，窗口内绝不调用模型。上屏不经过本类，总是完整补标点。
class PreviewPunctuationThrottle {
  PreviewPunctuationThrottle(
      {this.interval = const Duration(milliseconds: 300),
      Duration Function()? clock})
      : _clock = clock ?? _monotonicClock();

  static Duration Function() _monotonicClock() {
    final sw = Stopwatch()..start();
    return () => sw.elapsed;
  }

  final Duration interval;
  final Duration Function() _clock;
  String? _raw;
  String _out = '';
  Duration? _at;

  static const _maxTail = 120;

  /// 定下来之后末尾至少留这么多字，标点会随后文变化
  static const _minTail = 40;

  /// 已经定下来的原文和补好标点的结果
  String _settledRaw = '';
  String _settledOut = '';

  /// 新一次录音开始时调用
  void reset() {
    _settledRaw = '';
    _settledOut = '';
    _raw = null;
    _out = '';
    _at = null;
  }

  String apply(String raw, String Function(String raw) punctuate) {
    final now = _clock();
    final last = _at;
    if (_raw == raw) return _out;
    if (_raw != null && last != null && now - last < interval) {
      return _reusePrefix(raw) ?? raw;
    }
    if (!raw.startsWith(_settledRaw)) {
      _settledRaw = '';
      _settledOut = '';
    }
    final tail = raw.substring(_settledRaw.length);
    final out = punctuate(tail);
    _raw = raw;
    _out = _settledOut + out;
    _at = _clock();
    if (tail.length > _maxTail) _settle(tail, out);
    return _out;
  }

  /// 把 [tail] 里最后一个后面还有 [_minTail] 字的句子及之前的都定下来
  void _settle(String tail, String out) {
    var j = 0;
    var settledRaw = 0;
    var settledOut = 0;
    for (var k = 0; k < tail.length - _minTail; k++) {
      if (j < out.length && out.codeUnitAt(j) == tail.codeUnitAt(k)) {
        j++;
      } else if (!_whitespace.hasMatch(tail[k])) {
        return; // 对应不上，下次仍算全部末尾
      }
      final start = j;
      while (j < out.length &&
          out.codeUnitAt(j) != tail.codeUnitAt(k + 1) &&
          _insertedByPunctuator.hasMatch(out[j])) {
        j++;
      }
      if (_sentenceEnd.hasMatch(out.substring(start, j))) {
        settledRaw = k + 1;
        settledOut = j;
      }
    }
    _settledRaw += tail.substring(0, settledRaw);
    _settledOut += out.substring(0, settledOut);
  }

  /// 把原文与上次原文的公共前缀对应到上次结果上；对应不上返回 null
  String? _reusePrefix(String raw) {
    final prev = _raw!;
    var common = 0;
    while (common < raw.length &&
        common < prev.length &&
        raw.codeUnitAt(common) == prev.codeUnitAt(common)) {
      common++;
    }
    if (common == 0) return null;
    var j = 0;
    var k = 0;
    while (k < common) {
      if (j < _out.length && _out.codeUnitAt(j) == prev.codeUnitAt(k)) {
        k++;
        j++;
      } else if (_whitespace.hasMatch(prev[k])) {
        // 标点模型会删掉中英文之间的空格
        k++;
      } else if (j < _out.length && _insertedByPunctuator.hasMatch(_out[j])) {
        j++;
      } else {
        return null;
      }
    }
    // 停在第 common 个原文字符之后，前缀末尾的标点（如句号）不带入
    return _out.substring(0, j) + raw.substring(common);
  }
}

final RegExp _insertedByPunctuator = RegExp(r'[，。？！、；：,.?!;:\s]');
final RegExp _sentenceEnd = RegExp(r'[。？！.?!]');
final RegExp _whitespace = RegExp(r'\s');

/// 仅在 Zipformer 引擎、开关打开且标点器可用时补标点；失败时返回原文
String applyPunctuation(
  String raw, {
  required Punctuator? punctuator,
  required bool enabled,
  required bool isZipformer,
}) {
  if (!isZipformer || !enabled || punctuator == null || raw.isEmpty) return raw;
  try {
    return _halfWidthIfNoCjk(punctuator.addPunct(raw));
  } catch (_) {
    return raw;
  }
}

final RegExp _hasCjk = RegExp('[㐀-䶿一-鿿豈-﫿]');
final RegExp _fullWidthPunct = RegExp(r'[，。？！；：]');
const Map<String, String> _halfWidthMap = {
  '，': ',',
  '。': '.',
  '？': '?',
  '！': '!',
  '；': ';',
  '：': ':',
};

/// 纯英文结果把全角标点转半角，并在后面缺空格时补一个空格；含中文时保持原样
String _halfWidthIfNoCjk(String text) {
  if (_hasCjk.hasMatch(text)) return text;
  return text.replaceAllMapped(_fullWidthPunct, (m) {
    final end = m.end;
    final needSpace = end < text.length && !RegExp(r'\s').hasMatch(text[end]);
    return '${_halfWidthMap[m.group(0)]}${needSpace ? ' ' : ''}';
  });
}
