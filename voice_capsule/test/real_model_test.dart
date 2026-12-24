import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/ffi/sherpa_ffi.dart';
import 'package:voice_capsule/services/asr/asr_engine.dart';
import 'package:voice_capsule/services/asr/asr_engine_factory.dart';
import 'package:voice_capsule/services/audio_inference_pipeline.dart';
import 'package:voice_capsule/services/model_manager.dart';

/// 用真实模型和模型自带的录音识别。
///
/// 默认用本机已安装的模型，没有装就跳过；设置 NEXTALK_TEST_ZIPFORMER 时用那个目录里的
/// Zipformer 模型，缺文件算失败 (CI 用它)。
void main() {
  final models = ModelManager();
  final zipformerDir = Platform.environment['NEXTALK_TEST_ZIPFORMER'];

  /// 按录音的速度送入，返回最终文字、部分结果的个数和界面线程最长的停顿
  Future<(String, int, Duration)> recognize(
      ASREngine engine, ASRConfig config, String wav) async {
    final samples = _readWav(wav);
    var partials = 0;
    var last = '';
    (engine as BackgroundRecognizer).onResult = () {
      final text = engine.getResult().text;
      if (text != last) partials++;
      last = text;
    };
    var longest = Duration.zero;
    var running = true;
    final ticking = () async {
      final watch = Stopwatch()..start();
      while (running) {
        watch.reset();
        await Future<void>.delayed(const Duration(milliseconds: 5));
        if (watch.elapsed > longest) longest = watch.elapsed;
      }
    }();
    final buffer = calloc<Float>(1600);
    try {
      expect(await engine.initialize(config), ASRError.none);
      for (var i = 0; i < samples.length; i += 1600) {
        final n = min(1600, samples.length - i);
        buffer.asTypedList(n).setAll(0, samples.skip(i).take(n));
        engine.acceptWaveform(16000, buffer, n);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final text = (await engine.finalizeUtterance()).text;
      return (text, partials, longest);
    } finally {
      running = false;
      await ticking;
      calloc.free(buffer);
      engine.dispose();
      await (engine as BackgroundRecognizer).released;
    }
  }

  void check(EngineType type, ASREngineType asrType) {
    final forced = type == EngineType.zipformer && zipformerDir != null;
    test('${type.name} 边录边出字，界面不卡', () async {
      final config = forced
          ? ZipformerConfig(modelDir: zipformerDir, numThreads: 1)
          : AudioInferencePipeline.buildEngineConfig(
              engineType: asrType, modelManager: models);
      final wavs = [
        '${config.modelDir}/test_wavs/0.wav',
        '${models.getModelPathForEngine(EngineType.zipformer)}/test_wavs/0.wav',
      ].where((path) => File(path).existsSync());
      if (wavs.isEmpty) return markTestSkipped('没有测试录音');
      final (text, partials, stall) =
          await recognize(ASREngineFactory.create(asrType), config, wavs.first);
      // ignore: avoid_print
      print('${type.name}: $partials 次部分结果，界面最长停顿 '
          '${stall.inMilliseconds}ms：$text');
      expect(text.length, greaterThan(8));
      expect(partials, greaterThan(0));
      expect(stall, lessThan(const Duration(milliseconds: 500)));
    },
        skip: forced || (models.isEngineReady(type) && isSherpaLibraryAvailable())
            ? false
            : '没有安装模型，或找不到识别库 (LD_LIBRARY_PATH 要包含 libs)',
        timeout: const Timeout(Duration(minutes: 3)));
  }

  check(EngineType.zipformer, ASREngineType.zipformer);
  check(EngineType.sensevoice, ASREngineType.sensevoice);
  check(EngineType.qwen3Asr, ASREngineType.qwen3Asr);
}

/// 只支持 16kHz 单声道 16 位的 WAV
Float32List _readWav(String path) {
  final bytes = File(path).readAsBytesSync();
  final data = ByteData.sublistView(bytes);
  var offset = 12;
  while (String.fromCharCodes(bytes, offset, offset + 4) != 'data') {
    offset += 8 + data.getUint32(offset + 4, Endian.little);
  }
  final count = data.getUint32(offset + 4, Endian.little) ~/ 2;
  return Float32List.fromList([
    for (var i = 0; i < count; i++)
      data.getInt16(offset + 8 + i * 2, Endian.little) / 32768
  ]);
}
