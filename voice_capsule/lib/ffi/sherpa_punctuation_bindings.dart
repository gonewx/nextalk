// Sherpa-onnx 离线标点 (CT-Transformer) FFI 绑定，对应 v2.0.1 c-api.h

import 'dart:ffi';
import 'package:ffi/ffi.dart';

import 'sherpa_ffi.dart';

/// 对应 C 的 SherpaOnnxOfflinePunctuationModelConfig
final class SherpaOnnxOfflinePunctuationModelConfig extends Struct {
  external Pointer<Utf8> ctTransformer;

  @Int32()
  external int numThreads;

  @Int32()
  external int debug;

  external Pointer<Utf8> provider;
}

/// 对应 C 的 SherpaOnnxOfflinePunctuationConfig
final class SherpaOnnxOfflinePunctuationConfig extends Struct {
  external SherpaOnnxOfflinePunctuationModelConfig model;
}

/// 对应 C 的 const SherpaOnnxOfflinePunctuation* (不透明句柄)
final class SherpaOnnxOfflinePunctuation extends Opaque {}

typedef _CreateNative = Pointer<SherpaOnnxOfflinePunctuation> Function(
    Pointer<SherpaOnnxOfflinePunctuationConfig>);
typedef _CreateDart = Pointer<SherpaOnnxOfflinePunctuation> Function(
    Pointer<SherpaOnnxOfflinePunctuationConfig>);
typedef _DestroyNative = Void Function(Pointer<SherpaOnnxOfflinePunctuation>);
typedef _DestroyDart = void Function(Pointer<SherpaOnnxOfflinePunctuation>);
typedef _AddPunctNative = Pointer<Utf8> Function(
    Pointer<SherpaOnnxOfflinePunctuation>, Pointer<Utf8>);
typedef _AddPunctDart = Pointer<Utf8> Function(
    Pointer<SherpaOnnxOfflinePunctuation>, Pointer<Utf8>);
typedef _FreeTextNative = Void Function(Pointer<Utf8>);
typedef _FreeTextDart = void Function(Pointer<Utf8>);

/// 标点 C API 函数表
class SherpaPunctuationBindings {
  final _CreateDart createOfflinePunctuation;
  final _DestroyDart destroyOfflinePunctuation;
  final _AddPunctDart addPunct;
  final _FreeTextDart freeText;

  SherpaPunctuationBindings._(this.createOfflinePunctuation,
      this.destroyOfflinePunctuation, this.addPunct, this.freeText);

  /// 从 Sherpa 动态库解析符号，缺失时抛出异常
  factory SherpaPunctuationBindings.load([DynamicLibrary? lib]) {
    final l = lib ?? loadSherpaLibrary();
    return SherpaPunctuationBindings._(
      l.lookupFunction<_CreateNative, _CreateDart>(
          'SherpaOnnxCreateOfflinePunctuation'),
      l.lookupFunction<_DestroyNative, _DestroyDart>(
          'SherpaOnnxDestroyOfflinePunctuation'),
      l.lookupFunction<_AddPunctNative, _AddPunctDart>(
          'SherpaOfflinePunctuationAddPunct'),
      l.lookupFunction<_FreeTextNative, _FreeTextDart>(
          'SherpaOfflinePunctuationFreeText'),
    );
  }
}
