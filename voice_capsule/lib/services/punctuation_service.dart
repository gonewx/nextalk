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

  /// 后台确保标点模型就绪并创建标点器；任何失败都静默降级为不加标点
  static Future<void> setUp(
      Future<bool> Function() ensureModel, String modelFile) async {
    if (current != null) return;
    try {
      if (!await ensureModel()) return;
      current ??= SherpaPunctuator.tryCreate(modelFile);
    } catch (_) {}
  }
}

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
