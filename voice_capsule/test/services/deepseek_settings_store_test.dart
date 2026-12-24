import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';
import 'package:voice_capsule/services/deepseek_settings_store.dart';

void main() {
  for (final source in [
    'model:\n  engine: qwen3_asr\n  qwen3_asr:\n    num_threads: 2\ntext:\n  enabled: true\n',
    'model: {engine: qwen3_asr}\ntext: {enabled: true}\n',
    'model:\n    engine: qwen3_asr\n    deepseek: null\ntext: {enabled: true}\n',
    '{model: {engine: qwen3_asr}, text: {enabled: true}}',
    'model:\n  engine: qwen3_asr\n  deepseek:\n    api_key: old\ntext:\n  enabled: true\n',
    'model:\n  engine: qwen3_asr\n  deepseek: {}\ntext:\n  enabled: true\n',
    'model:\n  engine: qwen3_asr\n  deepseek:\n    other: true\ntext:\n  enabled: true\n',
  ]) {
    test('save preserves unrelated YAML: $source', () {
      final updated = DeepSeekSettingsStore.update(source, ' new:#"key ');
      final data = loadYaml(updated);
      expect(data['model']['engine'], 'qwen3_asr');
      expect(data['model']['deepseek']['api_key'], 'new:#"key');
      expect(data['text']['enabled'], true);
    });
  }
  test('missing model and empty map are supported', () {
    final data = loadYaml(
        DeepSeekSettingsStore.update('text: {enabled: true}\n', 'key'));
    expect(data['model']['deepseek']['api_key'], 'key');
  });
  test('empty flow root supports first save', () {
    expect(
        loadYaml(DeepSeekSettingsStore.update('{}', 'key'))['model']['deepseek']
            ['api_key'],
        'key');
  });
  test('atomic save restricts file access', () async {
    final dir = await Directory.systemTemp.createTemp('deepseek-settings-test');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/settings.yaml');
    await file.writeAsString('model: {engine: zipformer}\n');
    await DeepSeekSettingsStore.save(file, 'test-key');
    expect((await file.stat()).mode & 0x1ff, 0x180);
    expect(loadYaml(await file.readAsString())['model']['deepseek']['api_key'],
        'test-key');
    expect((await dir.list().toList()).length, 1);
  });
  test('saving engine after API key keeps both values', () async {
    final dir = await Directory.systemTemp.createTemp('deepseek-engine-test');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/settings.yaml');
    await file.writeAsString('model: {engine: qwen3_asr}\n');
    await DeepSeekSettingsStore.save(file, 'test-key');
    await DeepSeekSettingsStore.saveEngine(file, 'deepseek');
    final data = loadYaml(await file.readAsString());
    expect(data['model']['engine'], 'deepseek');
    expect(data['model']['deepseek']['api_key'], 'test-key');
    expect((await file.stat()).mode & 0x1ff, 0x180);
  });
  test('invalid config does not overwrite original', () async {
    final dir = await Directory.systemTemp.createTemp('deepseek-settings-test');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/settings.yaml');
    await file.writeAsString('model: [broken');
    await expectLater(
        DeepSeekSettingsStore.save(file, 'key'), throwsA(anything));
    expect(await file.readAsString(), 'model: [broken');
  });
  test('旧模板没有 deepseek 段：只加上密钥，注释和其余各行不变', () {
    for (final source in [
      '# 我的设置\nmodel:\n  # 引擎说明\n  engine: zipformer # 我选的\n\n'
          '  zipformer:\n    # 地址说明\n    custom_url: ""\n\n# 音频\naudio:\n  input_device: default\n',
      '# 我的设置\nmodel:\n  engine: zipformer\n  deepseek:\n    # 说明\n    other: 1\n# 音频\n',
      '# 我的设置\nmodel:\n  deepseek:\n  # 说明\n  engine: zipformer\n',
      '# 我的设置\nmodel:\n  deepseek:\n    api_key:\n  # 说明\n  engine: zipformer\n',
      '# 我的设置\ntext:\n  # 说明\n  auto_correct: true\n',
      '# 我的设置\nmodel:\n# 说明\n',
      '# 只有注释\n',
    ]) {
      final updated = DeepSeekSettingsStore.update(source, 'key: #1');
      expect(loadYaml(updated)['model']['deepseek']['api_key'], 'key: #1');
      for (final line in source.split('\n')) {
        // 只有冒号后面没有值的行可以被补上内容
        expect(updated.split('\n').any((l) => l.startsWith(line)), isTrue,
            reason: '$line\n---\n$updated');
      }
    }
  });
  test('配置文件是链接时，换掉它指向的文件', () async {
    final dir = await Directory.systemTemp.createTemp('deepseek-link-test');
    addTearDown(() => dir.delete(recursive: true));
    final real = File('${dir.path}/real.yaml')
      ..writeAsStringSync('model:\n  engine: zipformer\n');
    final link = Link('${dir.path}/settings.yaml')..createSync(real.path);
    await DeepSeekSettingsStore.save(File(link.path), 'key');
    expect(link.targetSync(), real.path);
    expect(real.readAsStringSync(), contains('key'));
  });
}
