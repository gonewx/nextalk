import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/asr/sensevoice_engine.dart';

void main() {
  test('用哪个模型文件不看目录里的先后', () {
    final dir = Directory.systemTemp.createTempSync('nextalk_sensevoice_');
    addTearDown(() => dir.deleteSync(recursive: true));
    String? found() =>
        SenseVoiceEngine.findModelFile(dir.path)?.split('/').last;
    void add(String name) => File('${dir.path}/$name').writeAsStringSync('');

    expect(found(), isNull);
    expect(SenseVoiceEngine.findModelFile('${dir.path}/没有'), isNull);
    add('tokens.txt');
    add('z-sense.onnx');
    add('a-sense.onnx');
    expect(found(), 'a-sense.onnx');
    // 旧的大包只留下 fp32 的用户照常使用
    add('model.onnx');
    expect(found(), 'model.onnx');
    add('model.int8.onnx');
    expect(found(), 'model.int8.onnx');
  });
}
