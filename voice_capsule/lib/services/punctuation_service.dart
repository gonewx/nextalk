import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';

import '../ffi/sherpa_punctuation_bindings.dart';

/// 文本标点器
abstract class Punctuator {
  String addPunct(String text);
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
        final handle = bindings.createOfflinePunctuation(config);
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

  /// 进行中的装配；启动与设置里打开开关可能同时触发，只跑一次
  static Future<void>? _settingUp;

  /// 后台确保标点模型就绪并创建标点器；任何失败都静默降级为不加标点
  static Future<void> setUp(
      Future<bool> Function() ensureModel, String modelFile) {
    if (current != null) return Future.value();
    return _settingUp ??= _setUp(ensureModel, modelFile)
        .whenComplete(() => _settingUp = null);
  }

  static Future<void> _setUp(
      Future<bool> Function() ensureModel, String modelFile) async {
    try {
      if (!await ensureModel()) return;
      current ??= SherpaPunctuator.tryCreate(modelFile);
    } catch (_) {}
  }
}

/// 录音预览的补标点节流。标点模型在主 isolate 上同步运行，200 字约 34 ms，
/// 每个识别片段都跑会掉帧，所以最多每 [interval] 跑一次；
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

  /// 新一次录音开始时调用
  void reset() {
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
    _raw = raw;
    _out = punctuate(raw);
    _at = now;
    return _out;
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
